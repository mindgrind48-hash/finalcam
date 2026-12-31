import CoreGraphics
import CoreVideo
import FinalCamCore
import Foundation
import Vision

/// Layer 3 — **Lightweight AI-Guided Semantic Mask Builder** (`<= 256 px` inference, `< 2 MB` RAM).
/// Zero pixel hallucination: strictly computes smooth low-resolution face/person/sky weights to guide
/// FinalCam's mathematical 16-bit linear Metal exposure & highlight shoulder inside `renderHDRLabDual`.
public enum SemanticSceneMaskBuilder {
    public struct Masks: Sendable {
        public let width: Int
        public let height: Int
        public let faceMask: [Float]?
        public let skyMask: [Float]?
        public let faceCount: Int
        public let skyCoverage: Float
    }

    /// Builds `<= 256 px` feathered face + sky masks directly from an upright SDR-viewable `CGImage` or linear RGB texture proxy.
    public static func build(
        from image: CGImage,
        hintedFaceBoxes: [FinalCamCore.NormalizedRect] = [],
        targetWidth: Int = 256
    ) -> Masks {
        let longCap = max(64, min(256, targetWidth))
        let imgW = max(1, image.width), imgH = max(1, image.height)
        let w: Int
        let h: Int
        if imgW >= imgH {
            w = longCap
            h = max(48, Int((Double(longCap) * Double(imgH) / Double(imgW)).rounded()))
        } else {
            h = longCap
            w = max(48, Int((Double(longCap) * Double(imgW) / Double(imgH)).rounded()))
        }

        // 1. Downsample upright RGBA8 buffer (tiny: 256×192 = 196 KB!)
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let colorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        rgba.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                      data: base, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                      space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return }
            ctx.interpolationQuality = .low
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }

        // 2. Vision face boxes (if none hinted from viewfinder) + fast person mask to avoid misclassifying skin/shirts as sky!
        var faceBoxes = hintedFaceBoxes
        if faceBoxes.isEmpty {
            let faceReq = VNDetectFaceRectanglesRequest()
            let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
            if (try? handler.perform([faceReq])) != nil, let found = faceReq.results {
                faceBoxes = found.map { obs in
                    let b = obs.boundingBox // Vision bottom-left origin -> flip Y to top-left!
                    return FinalCamCore.NormalizedRect(
                        x: Double(b.origin.x),
                        y: Double(1.0 - b.origin.y - b.size.height),
                        width: Double(b.size.width),
                        height: Double(b.size.height)
                    )
                }
            }
        }

        var personMask = [Float](repeating: 0, count: w * h)
        let segReq = VNGeneratePersonSegmentationRequest()
        segReq.qualityLevel = .fast
        segReq.outputPixelFormat = kCVPixelFormatType_OneComponent8
        let segHandler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
        if (try? segHandler.perform([segReq])) != nil,
           let pb = segReq.results?.first?.pixelBuffer,
           CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess {
            defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
            let pw = CVPixelBufferGetWidth(pb)
            let ph = CVPixelBufferGetHeight(pb)
            let bpr = CVPixelBufferGetBytesPerRow(pb)
            if let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self), pw > 0, ph > 0 {
                for y in 0..<h {
                    let sy = min(ph - 1, y * ph / h)
                    let row = base.advanced(by: sy * bpr)
                    for x in 0..<w {
                        let sx = min(pw - 1, x * pw / w)
                        personMask[y * w + x] = Float(row[sx]) / 255.0
                    }
                }
            }
        }

        // 3. Soft feathered face mask (strictly protecting natural bright skin without lifting entire background).
        let faceArr = TrueRadianceHDREngine.makeFeatheredFaceMask(faceBoxes: faceBoxes, width: w, height: h)

        // 4. Sky probability map (upper 68% excluding foreground people/faces!).
        var sky = [Float](repeating: 0, count: w * h)
        var skySum: Float = 0
        for y in 0..<h {
            let ny = Float(y) / Float(max(1, h - 1))
            for x in 0..<w {
                let idx = y * w + x
                let p = personMask[idx]
                if p > 0.35 { continue }
                let bi = idx * 4
                let r = Float(rgba[bi]) / 255.0
                let g = Float(rgba[bi + 1]) / 255.0
                let b = Float(rgba[bi + 2]) / 255.0
                let s = AISceneRouter.skyLikelihood(r: r, g: g, b: b, normalizedY: ny) * (1.0 - p)
                sky[idx] = s
                skySum += s
            }
        }
        let skyCoverage = skySum / Float(max(1, w * h))

        // Separable box smooth (radius 4) keeps sky transitions completely halo-free.
        var smoothSky: [Float]? = nil
        if skyCoverage >= 0.03 {
            let pass1 = boxSmooth(sky, width: w, height: h, radius: 4, horizontal: true)
            smoothSky = boxSmooth(pass1, width: w, height: h, radius: 4, horizontal: false)
        }

        return Masks(
            width: w,
            height: h,
            faceMask: faceArr,
            skyMask: smoothSky,
            faceCount: faceBoxes.count,
            skyCoverage: skyCoverage
        )
    }

    private static func boxSmooth(_ src: [Float], width: Int, height: Int, radius: Int, horizontal: Bool) -> [Float] {
        var dst = [Float](repeating: 0, count: src.count)
        let r = max(1, radius)
        if horizontal {
            for y in 0..<height {
                let row = y * width
                for x in 0..<width {
                    var sum: Float = 0, cnt: Float = 0
                    for k in -r...r {
                        let nx = min(width - 1, max(0, x + k))
                        sum += src[row + nx]; cnt += 1
                    }
                    dst[row + x] = sum / cnt
                }
            }
        } else {
            for y in 0..<height {
                for x in 0..<width {
                    var sum: Float = 0, cnt: Float = 0
                    for k in -r...r {
                        let ny = min(height - 1, max(0, y + k))
                        sum += src[ny * width + x]; cnt += 1
                    }
                    dst[y * width + x] = sum / cnt
                }
            }
        }
        return dst
    }
}
