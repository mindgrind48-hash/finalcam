import AVFoundation
import CoreGraphics
import CoreImage
import FinalCamCore
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Extracts, preserves, and re-attaches rich ImageIO metadata and auxiliary pixel data
/// (Exif, color profile, HDR gain map, depth map, Portrait matte, semantic mattes).
public enum MetadataPreservationManager {
    public struct AuxiliarySnapshot {
        public let hasHDRGainMap: Bool
        public let hasISOGainMap: Bool
        public let hasDepthData: Bool
        public let hasPortraitEffectsMatte: Bool
        public let semanticMatteTypes: [String]
        public let properties: [CFString: Any]
        public let auxiliaryItems: [(CFString, [CFString: Any])]
    }

    public static func inspectAuxiliaryData(in imageData: Data) -> AuxiliarySnapshot? {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil) else { return nil }
        let props = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]) ?? [:]
        var auxList: [(CFString, [CFString: Any])] = []

        var hasHDR = false
        var hasISO = false
        var hasDepth = false
        var hasPortrait = false
        var semantics: [String] = []

        var checkTypes: [(CFString, String)] = [
            (kCGImageAuxiliaryDataTypeHDRGainMap, "hdrGainMap"),
            (kCGImageAuxiliaryDataTypeDepth, "depth"),
            (kCGImageAuxiliaryDataTypeDisparity, "disparity"),
            (kCGImageAuxiliaryDataTypePortraitEffectsMatte, "portraitEffectsMatte"),
            (kCGImageAuxiliaryDataTypeSemanticSegmentationSkinMatte, "skin"),
            (kCGImageAuxiliaryDataTypeSemanticSegmentationHairMatte, "hair"),
            (kCGImageAuxiliaryDataTypeSemanticSegmentationTeethMatte, "teeth"),
            (kCGImageAuxiliaryDataTypeSemanticSegmentationGlassesMatte, "glasses"),
            (kCGImageAuxiliaryDataTypeSemanticSegmentationSkyMatte, "sky")
        ]
        if #available(iOS 18.0, *) {
            checkTypes.append((kCGImageAuxiliaryDataTypeISOGainMap, "isoGainMap"))
        }

        for (auxType, name) in checkTypes {
            if let dict = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, auxType) as? [CFString: Any] {
                auxList.append((auxType, dict))
                switch name {
                case "hdrGainMap": hasHDR = true
                case "isoGainMap": hasISO = true
                case "depth", "disparity": hasDepth = true
                case "portraitEffectsMatte": hasPortrait = true
                default: semantics.append(name)
                }
            }
        }

        return AuxiliarySnapshot(
            hasHDRGainMap: hasHDR,
            hasISOGainMap: hasISO,
            hasDepthData: hasDepth,
            hasPortraitEffectsMatte: hasPortrait,
            semanticMatteTypes: semantics,
            properties: props,
            auxiliaryItems: auxList
        )
    }

    /// Removes HDR/ISO gain maps when pixels were modified or re-merged so Apple Photos never applies
    /// a stale gain map over altered tone curves (prevents colour/brightness shifts).
    public static func removingGainMaps(_ items: [(CFString, [CFString: Any])]) -> [(CFString, [CFString: Any])] {
        items.filter { type, _ in
            if type == kCGImageAuxiliaryDataTypeHDRGainMap { return false }
            if #available(iOS 18.0, *), type == kCGImageAuxiliaryDataTypeISOGainMap { return false }
            return true
        }
    }

    /// Whitelist-sanitizes source ImageIO properties for `CIImage.settingProperties(_:)` and HEIC writing.
    /// Keeps EXIF/TIFF/ExifAux/GPS metadata while resetting orientation to upright `1`, updating pixel dimensions,
    /// and stripping `{MakerApple}` / container tags that conflict with `writeHEIFRepresentation(.hdrImage)`.
    public static func sanitizedCIProperties(
        from sourceProperties: [CFString: Any]?,
        pixelWidth: Int,
        pixelHeight: Int
    ) -> [CFString: Any] {
        var clean: [CFString: Any] = [
            kCGImagePropertyOrientation: 1,
            kCGImagePropertyPixelWidth: pixelWidth,
            kCGImagePropertyPixelHeight: pixelHeight
        ]
        guard let src = sourceProperties else { return clean }
        if var tiff = src[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff[kCGImagePropertyTIFFOrientation] = 1
            clean[kCGImagePropertyTIFFDictionary] = tiff
        }
        if var exif = src[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            exif[kCGImagePropertyExifPixelXDimension] = pixelWidth
            exif[kCGImagePropertyExifPixelYDimension] = pixelHeight
            clean[kCGImagePropertyExifDictionary] = exif
        }
        if let exifAux = src[kCGImagePropertyExifAuxDictionary] as? [CFString: Any] {
            clean[kCGImagePropertyExifAuxDictionary] = exifAux
        }
        if let gps = src[kCGImagePropertyGPSDictionary] as? [CFString: Any] {
            clean[kCGImagePropertyGPSDictionary] = gps
        }
        return clean
    }

    private static let linearMatteCIContext = CIContext(options: [
        .workingColorSpace: NSNull(),
        .outputColorSpace: NSNull(),
        .useSoftwareRenderer: false
    ])

    /// Encodes a Display P3 HEIC preserving properties and optional auxiliary items from a reference capture.
    /// Always clears nested TIFF Orientation when writing an upright CGImage so Apple Photos never displays 90° sideways.
    /// Set `stripSpatialAux = true` whenever the output pixels were edited, resized, rotated upright, or cropped so
    /// Apple Photos never attaches unrotated landscape depth/gain-map/matte data onto an upright `Orientation = 1` HEIC.
    public static func encodeHEIC(
        cgImage: CGImage,
        quality: CGFloat = 0.94,
        baseProperties: [CFString: Any]? = nil,
        auxiliaryItems: [(CFString, [CFString: Any])] = [],
        preserveAuxIfAspectMatches: Bool = true,
        stripSpatialAux: Bool = false,
        orientation: Int = 1
    ) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            out,
            UTType.heic.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }

        var mergedProps: [CFString: Any] = baseProperties ?? [:]
        mergedProps[kCGImageDestinationLossyCompressionQuality] = quality
        mergedProps[kCGImagePropertyOrientation] = orientation
        mergedProps[kCGImagePropertyPixelWidth] = cgImage.width
        mergedProps[kCGImagePropertyPixelHeight] = cgImage.height
        // Keep TIFF Orientation synchronized with the encoded pixel orientation (no double 90° rotation).
        if var tiff = mergedProps[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff[kCGImagePropertyTIFFOrientation] = orientation
            mergedProps[kCGImagePropertyTIFFDictionary] = tiff
        }
        // Keep EXIF pixel dimensions synchronized with the encoded upright CGImage.
        if var exif = mergedProps[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            exif[kCGImagePropertyExifPixelXDimension] = cgImage.width
            exif[kCGImagePropertyExifPixelYDimension] = cgImage.height
            mergedProps[kCGImagePropertyExifDictionary] = exif
        }

        let filteredAux: [(CFString, [CFString: Any])] = stripSpatialAux
            ? auxiliaryItems.filter { type, _ in
                if type == kCGImageAuxiliaryDataTypeDepth
                    || type == kCGImageAuxiliaryDataTypeDisparity
                    || type == kCGImageAuxiliaryDataTypePortraitEffectsMatte
                    || type == kCGImageAuxiliaryDataTypeHDRGainMap
                    || type == kCGImageAuxiliaryDataTypeSemanticSegmentationSkinMatte
                    || type == kCGImageAuxiliaryDataTypeSemanticSegmentationHairMatte
                    || type == kCGImageAuxiliaryDataTypeSemanticSegmentationTeethMatte
                    || type == kCGImageAuxiliaryDataTypeSemanticSegmentationGlassesMatte
                    || type == kCGImageAuxiliaryDataTypeSemanticSegmentationSkyMatte {
                    return false
                }
                if #available(iOS 18.0, *), type == kCGImageAuxiliaryDataTypeISOGainMap {
                    return false
                }
                return true
            }
            : auxiliaryItems

        var allowAux = !filteredAux.isEmpty
        if allowAux && preserveAuxIfAspectMatches, let base = baseProperties,
           let bw = base[kCGImagePropertyPixelWidth] as? Int,
           let bh = base[kCGImagePropertyPixelHeight] as? Int, bw > 0, bh > 0 {
            let baseOri = (base[kCGImagePropertyOrientation] as? Int) ?? 1
            let baseSwapped = (baseOri >= 5 && baseOri <= 8)
            let outSwapped = (orientation >= 5 && orientation <= 8)
            let effW = Double(baseSwapped ? bh : bw)
            let effH = Double(baseSwapped ? bw : bh)
            let dstEffW = Double(outSwapped ? cgImage.height : cgImage.width)
            let dstEffH = Double(outSwapped ? cgImage.width : cgImage.height)
            let srcRatio = effW / max(1.0, effH)
            let dstRatio = dstEffW / max(1.0, dstEffH)
            if abs(srcRatio - dstRatio) > 0.04 {
                allowAux = false
            }
        }

        CGImageDestinationAddImage(dest, cgImage, mergedProps as CFDictionary)
        if allowAux {
            for (auxType, auxDict) in filteredAux {
                CGImageDestinationAddAuxiliaryDataInfo(dest, auxType, auxDict as CFDictionary)
            }
        }
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    /// Centered lossless aspect-ratio crop on an upright CGImage using integer even-aligned origins matching sidecars.
    public static func cropToAspectRatio(_ cgImage: CGImage, portraitRatio: Double?) -> CGImage {
        guard let targetRatio = portraitRatio, targetRatio > 0.1 else { return cgImage }
        let w = cgImage.width
        let h = cgImage.height
        guard w > 0, h > 0 else { return cgImage }
        let current = Double(w) / Double(h)
        if abs(current - targetRatio) < 0.02 { return cgImage }
        let cropRect: CGRect
        if current > targetRatio {
            let newW = max(2, min(w, Int((Double(h) * targetRatio).rounded()) & ~1))
            let x0 = ((w - newW) / 2) & ~1
            cropRect = CGRect(x: x0, y: 0, width: newW, height: h)
        } else {
            let newH = max(2, min(h, Int((Double(w) / targetRatio).rounded()) & ~1))
            let y0 = ((h - newH) / 2) & ~1
            cropRect = CGRect(x: 0, y: y0, width: w, height: newH)
        }
        return cgImage.cropping(to: cropRect) ?? cgImage
    }

    /// Returns a copy of a HEIC with depth/disparity auxiliary data removed (used ONLY on
    /// Apple Photos export copies when the user explicitly selects `Texture Only`).
    /// Keeps the stored pixel layout and original EXIF orientation intact so Portrait/Skin mattes and HDR gain maps stay aligned!
    public static func stripDepthAuxiliary(from heicData: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(heicData as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let snap = inspectAuxiliaryData(in: heicData) else {
            return nil
        }
        let baseOri = (snap.properties[kCGImagePropertyOrientation] as? Int) ?? 1
        let filtered = snap.auxiliaryItems.filter { type, _ in
            type != kCGImageAuxiliaryDataTypeDepth && type != kCGImageAuxiliaryDataTypeDisparity
        }
        return encodeHEIC(
            cgImage: cg,
            quality: 0.95,
            baseProperties: snap.properties,
            auxiliaryItems: filtered,
            stripSpatialAux: false,
            orientation: baseOri
        )
    }

    /// Centered crop of a float32 depth/disparity plane matching `cropToAspectRatio` pixel-for-pixel.
    public static func cropFloatPlane(
        _ src: [Float],
        srcW: Int,
        srcH: Int,
        portraitRatio: Double?
    ) -> (values: [Float], width: Int, height: Int) {
        guard let targetRatio = portraitRatio, targetRatio > 0.1, srcW > 0, srcH > 0, src.count >= srcW * srcH else {
            return (src, srcW, srcH)
        }
        let current = Double(srcW) / Double(srcH)
        if abs(current - targetRatio) < 0.02 { return (src, srcW, srcH) }
        let x0: Int
        let y0: Int
        let outW: Int
        let outH: Int
        if current > targetRatio {
            outW = max(2, min(srcW, Int((Double(srcH) * targetRatio).rounded()) & ~1))
            outH = srcH
            x0 = ((srcW - outW) / 2) & ~1
            y0 = 0
        } else {
            outW = srcW
            outH = max(2, min(srcH, Int((Double(srcW) / targetRatio).rounded()) & ~1))
            x0 = 0
            y0 = ((srcH - outH) / 2) & ~1
        }
        var out = [Float](repeating: 0, count: outW * outH)
        for y in 0..<outH {
            let sOff = (y0 + y) * srcW + x0
            let dOff = y * outW
            for x in 0..<outW {
                out[dOff + x] = src[sOff + x]
            }
        }
        return (out, outW, outH)
    }

    /// Persists a `CVPixelBuffer` single-channel matte (0...255) as lossless **linear** PNG sidecar
    /// (uses color-unmanaged `linearMatteCIContext` so 0.25 soft hair edges never gamma-bloat to 0.54!).
    public static func saveMattePNG(pixelBuffer: CVPixelBuffer, portraitRatio: Double? = nil, to url: URL) throws {
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let graySpace = CGColorSpaceCreateDeviceGray()
        guard let cg = linearMatteCIContext.createCGImage(ciImage, from: ciImage.extent, format: .L8, colorSpace: graySpace) else {
            throw NSError(domain: "FinalCam.Metadata", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to render linear matte CGImage"])
        }
        let finalCG = cropToAspectRatio(cg, portraitRatio: portraitRatio)
        try saveCGImagePNG(finalCG, to: url)
    }

    public static func saveCGImagePNG(_ cgImage: CGImage, to url: URL) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw NSError(domain: "FinalCam.Metadata", code: -2, userInfo: [NSLocalizedDescriptionKey: "Failed to open PNG destination"])
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "FinalCam.Metadata", code: -3, userInfo: [NSLocalizedDescriptionKey: "Failed to finalize PNG"])
        }
    }

    /// Saves a float32 depth/disparity buffer alongside JSON header with units, source provenance & intrinsics.
    public static func saveDepthSidecar(
        depthData: AVDepthData,
        sourceType: DepthSourceType,
        portraitRatio: Double? = nil,
        dataURL: URL,
        headerURL: URL
    ) throws {
        var converted = depthData.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
        var isDisparity = false
        var pb = converted.depthDataMap

        func scanBuffer(_ buf: CVPixelBuffer) -> (vals: [Float], minV: Float, maxV: Float, validCount: Int)? {
            let w = CVPixelBufferGetWidth(buf)
            let h = CVPixelBufferGetHeight(buf)
            let bpr = CVPixelBufferGetBytesPerRow(buf)
            guard let base = CVPixelBufferGetBaseAddress(buf) else { return nil }
            var out = [Float](repeating: 0, count: w * h)
            var mn: Float = .greatestFiniteMagnitude
            var mx: Float = -.greatestFiniteMagnitude
            var valid = 0
            for y in 0..<h {
                let rowPtr = base.advanced(by: y * bpr).assumingMemoryBound(to: Float.self)
                for x in 0..<w {
                    let v = rowPtr[x]
                    let safe = v.isFinite ? v : 0.0
                    out[y * w + x] = safe
                    if safe > 0 {
                        valid += 1
                        if safe < mn { mn = safe }
                        if safe > mx { mx = safe }
                    }
                }
            }
            return (out, mn, mx, valid)
        }

        guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else {
            throw NSError(domain: "FinalCam.Depth", code: -2, userInfo: [NSLocalizedDescriptionKey: "Could not lock depth pixel buffer"])
        }
        var scanned = scanBuffer(pb)
        CVPixelBufferUnlockBaseAddress(pb, .readOnly)

        // Stereo Portrait disparity buffers without metric calibration may convert to all-zeros or near-empty in DepthFloat32 (FC-BUG-0105).
        let rawPixelsTotal = max(1, CVPixelBufferGetWidth(pb) * CVPixelBufferGetHeight(pb))
        let minMeaningfulValid = max(64, Int(Double(rawPixelsTotal) * 0.05))
        if (scanned?.validCount ?? 0) < minMeaningfulValid {
            converted = depthData.converting(toDepthDataType: kCVPixelFormatType_DisparityFloat32)
            pb = converted.depthDataMap
            isDisparity = true
            guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else {
                throw NSError(domain: "FinalCam.Depth", code: -3, userInfo: [NSLocalizedDescriptionKey: "Could not lock disparity pixel buffer"])
            }
            scanned = scanBuffer(pb)
            CVPixelBufferUnlockBaseAddress(pb, .readOnly)
        }

        guard let finalScan = scanned else {
            throw NSError(domain: "FinalCam.Depth", code: -1, userInfo: [NSLocalizedDescriptionKey: "Depth pixel buffer base address nil"])
        }
        let rawW = CVPixelBufferGetWidth(pb)
        let rawH = CVPixelBufferGetHeight(pb)
        let cropped = cropFloatPlane(finalScan.vals, srcW: rawW, srcH: rawH, portraitRatio: portraitRatio)
        let width = cropped.width
        let height = cropped.height
        let floats = cropped.values
        var minVal: Float = .greatestFiniteMagnitude
        var maxVal: Float = -.greatestFiniteMagnitude
        for v in floats where v > 0 && v.isFinite {
            if v < minVal { minVal = v }
            if v > maxVal { maxVal = v }
        }
        if minVal > maxVal { minVal = 0.5; maxVal = 5.0 }

        let rawData = floats.withUnsafeBytes { Data($0) }
        try rawData.write(to: dataURL, options: [.atomic])

        var intrinsics: [Float]?
        var refW: Int?
        var refH: Int?
        if let cal = converted.cameraCalibrationData {
            let m = cal.intrinsicMatrix
            intrinsics = [
                m.columns.0.x, m.columns.1.x, m.columns.2.x,
                m.columns.0.y, m.columns.1.y, m.columns.2.y,
                m.columns.0.z, m.columns.1.z, m.columns.2.z
            ]
            refW = Int(cal.intrinsicMatrixReferenceDimensions.width)
            refH = Int(cal.intrinsicMatrixReferenceDimensions.height)
        }

        let header = DepthSidecarHeader(
            width: width,
            height: height,
            isDisparity: isDisparity,
            source: sourceType,
            minValue: minVal,
            maxValue: maxVal,
            intrinsicMatrix: intrinsics,
            referenceWidth: refW,
            referenceHeight: refH
        )
        let encoded = try JSONEncoder().encode(header)
        try encoded.write(to: headerURL, options: [.atomic])
    }

    public static func loadDepthSidecar(dataURL: URL, headerURL: URL) -> (header: DepthSidecarHeader, values: [Float])? {
        guard let hData = try? Data(contentsOf: headerURL),
              let header = try? JSONDecoder().decode(DepthSidecarHeader.self, from: hData),
              let raw = try? Data(contentsOf: dataURL) else {
            return nil
        }
        let w = header.width, h = header.height
        guard w > 0, h > 0, w <= 16384, h <= 16384 else { return nil }
        let (count, mulOverflow) = w.multipliedReportingOverflow(by: h)
        guard !mulOverflow else { return nil }
        let (byteCount, byteOverflow) = count.multipliedReportingOverflow(by: MemoryLayout<Float>.size)
        guard !byteOverflow, raw.count >= byteCount else { return nil }
        var floats = [Float](repeating: 0, count: count)
        _ = floats.withUnsafeMutableBytes { dst in
            raw.copyBytes(to: dst, count: byteCount)
        }
        return (header, floats)
    }

    public static func hashSeed(from uuid: UUID) -> UInt64 {
        let bytes = withUnsafeBytes(of: uuid.uuid) { Array($0) }
        var hash: UInt64 = 14695981039346656037
        for b in bytes {
            hash ^= UInt64(b)
            hash = hash &* 1099511628211
        }
        return hash == 0 ? 1 : hash
    }
}
