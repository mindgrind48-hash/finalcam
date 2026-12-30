import CoreGraphics
import CoreVideo
import FinalCamCore
import Foundation
import ImageIO
import Vision

/// Builds reliable person, skin, hair, teeth, and glasses masks by prioritizing Apple's
/// captured semantic mattes and falling back to Vision (always explicitly flagging estimated masks).
public final class SubjectSegmentationEngine: Sendable {
    public struct SegmentationResult: Sendable {
        public let width: Int
        public let height: Int
        public let personMask: [Float]
        public let skinMask: [Float]
        public let hairMask: [Float]?
        public let teethMask: [Float]?
        public let glassesMask: [Float]?
        public let isEstimated: Bool
    }

    public init() {}

    /// Generates a person silhouette mask using Vision, falling back to iOS 17 salient
    /// foreground instance masking (pets, flowers, cars, products on 8× telephoto!) when no person is found.
    public func estimatePersonMask(from cgImage: CGImage, width: Int, height: Int) -> [Float]? {
        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:])
        let req = VNGeneratePersonSegmentationRequest()
        req.qualityLevel = .accurate
        req.outputPixelFormat = kCVPixelFormatType_OneComponent8
        if (try? handler.perform([req])) != nil,
           let pb = req.results?.first?.pixelBuffer,
           let person = loadResizedGrayFloats(from: pb, width: width, height: height) {
            let active = person.reduce(0) { $0 + ($1 > 0.35 ? 1 : 0) }
            if active >= max(16, (width * height) / 120) {
                return person
            }
        }
        // Fallback: salient foreground object mask (handles pets, flowers, objects, and distant 8× subjects!).
        let fgReq = VNGenerateForegroundInstanceMaskRequest()
        guard (try? handler.perform([fgReq])) != nil,
              let obs = fgReq.results?.first,
              !obs.allInstances.isEmpty,
              let scaled = try? obs.generateScaledMaskForImage(forInstances: obs.allInstances, from: handler) else {
            return nil
        }
        return loadResizedGrayFloats(from: scaled, width: width, height: height)
    }

    public func loadMattePNG(from url: URL, width: Int, height: Int) -> [Float]? {
        guard FileManager.default.fileExists(atPath: url.path),
              let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return nil
        }
        return loadResizedGrayFloats(from: cg, width: width, height: height)
    }

    /// Combines captured sidecar mattes (if present) or Vision person segmentation + adaptive YCbCr skin model
    /// + landmark exclusions for eyes, eyebrows, eyelashes, lips, teeth, hair, and glasses.
    public func buildMasks(
        for cgImage: CGImage,
        assetLayout: AssetBundleLayout?,
        faceAnalysis: FaceDetectionEngine.FaceAnalysis,
        width: Int,
        height: Int
    ) -> SegmentationResult {
        var isEstimated = false

        let nativePortrait = assetLayout.flatMap { loadMattePNG(from: $0.portraitMatteURL, width: width, height: height) }
        let nativeSkin = assetLayout.flatMap { loadMattePNG(from: $0.skinMatteURL, width: width, height: height) }
        let nativeHair = assetLayout.flatMap { loadMattePNG(from: $0.hairMatteURL, width: width, height: height) }
        let nativeTeeth = assetLayout.flatMap { loadMattePNG(from: $0.teethMatteURL, width: width, height: height) }
        let nativeGlasses = assetLayout.flatMap { loadMattePNG(from: $0.glassesMatteURL, width: width, height: height) }

        let personMask: [Float]
        if let np = nativePortrait {
            personMask = np
        } else if let est = estimatePersonMask(from: cgImage, width: width, height: height) {
            personMask = est
            isEstimated = true
        } else {
            personMask = [Float](repeating: 0, count: width * height)
            isEstimated = true
        }

        // Build unified exclusion mask (1 = keep crisp, never smooth!).
        var exclusion = [Float](repeating: 0, count: width * height)
        if let lmEx = faceAnalysis.landmarkExclusionMask, lmEx.count == width * height {
            for i in 0..<(width * height) { exclusion[i] = max(exclusion[i], lmEx[i]) }
        }
        for protectMatte in [nativeHair, nativeTeeth, nativeGlasses] {
            if let m = protectMatte, m.count == width * height {
                for i in 0..<(width * height) { exclusion[i] = max(exclusion[i], m[i]) }
            }
        }

        let skinMask: [Float]
        if let ns = nativeSkin, ns.count == width * height {
            var refined = [Float](repeating: 0, count: width * height)
            for i in 0..<(width * height) {
                refined[i] = ns[i] * (1.0 - exclusion[i])
            }
            skinMask = refined
        } else if let rgb = extractRGBFloats(from: cgImage, width: width, height: height) {
            skinMask = SkinTextureMath.estimateSkinMask(
                image: LinearRGBImage(width: width, height: height, pixels: rgb),
                faceBoxes: faceAnalysis.faceBoxes,
                personMask: personMask,
                exclusionMask: exclusion
            )
            isEstimated = true
        } else {
            skinMask = [Float](repeating: 0, count: width * height)
            isEstimated = true
        }

        return SegmentationResult(
            width: width,
            height: height,
            personMask: personMask,
            skinMask: skinMask,
            hairMask: nativeHair,
            teethMask: nativeTeeth,
            glassesMask: nativeGlasses,
            isEstimated: isEstimated
        )
    }

    private func loadResizedGrayFloats(from pb: CVPixelBuffer, width: Int, height: Int) -> [Float]? {
        guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let srcW = CVPixelBufferGetWidth(pb)
        let srcH = CVPixelBufferGetHeight(pb)
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        if fmt == kCVPixelFormatType_OneComponent32Float {
            let ptr = base.assumingMemoryBound(to: Float.self)
            let stride = bpr / MemoryLayout<Float>.stride
            var out = [Float](repeating: 0, count: width * height)
            for y in 0..<height {
                let sy = min(srcH - 1, (y * srcH) / max(1, height))
                for x in 0..<width {
                    let sx = min(srcW - 1, (x * srcW) / max(1, width))
                    let v = ptr[sy * stride + sx]
                    out[y * width + x] = v.isFinite ? min(1, max(0, v)) : 0
                }
            }
            return out
        }
        guard let ctx = CGContext(
            data: base,
            width: srcW,
            height: srcH,
            bitsPerComponent: 8,
            bytesPerRow: bpr,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ), let cg = ctx.makeImage() else {
            return nil
        }
        return loadResizedGrayFloats(from: cg, width: width, height: height)
    }

    private func loadResizedGrayFloats(from cg: CGImage, width: Int, height: Int) -> [Float]? {
        var bytes = [UInt8](repeating: 0, count: width * height)
        let ok = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(
                data: raw.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return ok ? bytes.map { Float($0) / 255.0 } : nil
    }

    private func extractRGBFloats(from cg: CGImage, width: Int, height: Int) -> [Float]? {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let ok = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let space = CGColorSpace(name: CGColorSpace.displayP3),
                  let ctx = CGContext(
                    data: raw.baseAddress,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: space,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                  ) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard ok else { return nil }
        var rgb = [Float](repeating: 0, count: width * height * 3)
        for i in 0..<(width * height) {
            let s = i * 4
            let d = i * 3
            rgb[d] = Float(bytes[s]) / 255.0
            rgb[d + 1] = Float(bytes[s + 1]) / 255.0
            rgb[d + 2] = Float(bytes[s + 2]) / 255.0
        }
        return rgb
    }
}
