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

    /// Encodes a Display P3 HEIC preserving properties and optional auxiliary items from a reference capture.
    public static func encodeHEIC(
        cgImage: CGImage,
        quality: CGFloat = 0.94,
        baseProperties: [CFString: Any]? = nil,
        auxiliaryItems: [(CFString, [CFString: Any])] = []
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
        mergedProps[kCGImagePropertyOrientation] = 1

        CGImageDestinationAddImage(dest, cgImage, mergedProps as CFDictionary)
        for (auxType, auxDict) in auxiliaryItems {
            CGImageDestinationAddAuxiliaryDataInfo(dest, auxType, auxDict as CFDictionary)
        }
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    /// Persists a `CVPixelBuffer` single-channel matte (0...255) as lossless PNG sidecar.
    public static func saveMattePNG(pixelBuffer: CVPixelBuffer, to url: URL) throws {
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let context = MetalContext.shared?.ciContext ?? CIContext(options: [.useSoftwareRenderer: false])
        guard let cg = context.createCGImage(ciImage, from: ciImage.extent) else {
            throw NSError(domain: "FinalCam.Metadata", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to render matte CGImage"])
        }
        try saveCGImagePNG(cg, to: url)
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
        dataURL: URL,
        headerURL: URL
    ) throws {
        let converted = depthData.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
        let pb = converted.depthDataMap
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }

        let width = CVPixelBufferGetWidth(pb)
        let height = CVPixelBufferGetHeight(pb)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
        guard let base = CVPixelBufferGetBaseAddress(pb) else {
            throw NSError(domain: "FinalCam.Depth", code: -1, userInfo: [NSLocalizedDescriptionKey: "Depth pixel buffer base address nil"])
        }

        var floats = [Float](repeating: 0, count: width * height)
        var minVal: Float = .greatestFiniteMagnitude
        var maxVal: Float = -.greatestFiniteMagnitude

        for y in 0..<height {
            let rowPtr = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: Float.self)
            for x in 0..<width {
                let v = rowPtr[x]
                let safe = v.isFinite ? v : 0.0
                floats[y * width + x] = safe
                if safe > 0 {
                    if safe < minVal { minVal = safe }
                    if safe > maxVal { maxVal = safe }
                }
            }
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
            isDisparity: false,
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
        let count = header.width * header.height
        let byteCount = count * MemoryLayout<Float>.size
        guard raw.count >= byteCount else { return nil }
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
