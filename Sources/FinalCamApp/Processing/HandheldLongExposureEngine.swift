import CoreGraphics
import FinalCamCore
import Foundation

/// Handheld Long Exposure engine (built cleanly on existing rigid Sobel alignment):
/// - `.waterCrowdAvg`: Averages 10–20 rigidly aligned short frames to silk-smooth water & remove moving crowds.
/// - `.lightTrailsMax`: Takes max pixel luminance across rigidly aligned frames for car light trails & sparklers.
public final class HandheldLongExposureEngine: Sendable {
    public struct Result: Sendable {
        public let image: CGImage
        public let framesMerged: Int
        public let framesRejected: Int
    }

    public init() {}

    public func merge(frames: [Data], mode: LongExposureMode, maxLongEdge: Int = 3024) -> Result? {
        guard mode != .off, frames.count >= 2 else { return nil }
        guard let refCG = HDRMergeEngine.decodeUprightData(frames[0], maxLongEdge: maxLongEdge) else { return nil }
        let w = refCG.width, h = refCG.height
        let pxCount = w * h
        guard pxCount > 0, let refBytes = Self.extractLinearRGBA(refCG) else { return nil }

        let pw = 192
        let ph = max(24, Int((Double(pw) * Double(h) / Double(max(1, w))).rounded()))
        let refGray = Self.makeGrayProxy(from: refBytes, srcW: w, srcH: h, dstW: pw, dstH: ph)
        let sxScale = Float(w) / Float(max(1, pw))
        let syScale = Float(h) / Float(max(1, ph))

        var accum = refBytes
        var maxLuma: [Float]? = (mode == .lightTrailsMax) ? Self.computeLuma(refBytes, count: pxCount) : nil
        var merged = 1
        var rejected = 0

        for i in 1..<frames.count {
            autoreleasepool {
                guard let curCG = HDRMergeEngine.decodeUprightData(frames[i], maxLongEdge: maxLongEdge),
                      curCG.width == w, curCG.height == h,
                      let curBytes = Self.extractLinearRGBA(curCG) else {
                    rejected += 1
                    return
                }
                let curGray = Self.makeGrayProxy(from: curBytes, srcW: w, srcH: h, dstW: pw, dstH: ph)
                let shift = TrueRadianceMath.estimateRigidShift(referenceGray: refGray, targetGray: curGray, width: pw, height: ph, maxShiftFraction: 0.04)
                guard shift.accepted else {
                    rejected += 1
                    return
                }
                let dx = shift.dx * sxScale
                let dy = shift.dy * syScale
                let idxX = Int(dx.rounded())
                let idxY = Int(dy.rounded())

                if mode == .waterCrowdAvg {
                    for y in 0..<h {
                        let sy = max(0, min(h - 1, y + idxY))
                        for x in 0..<w {
                            let sx = max(0, min(w - 1, x + idxX))
                            let d = (y * w + x) * 3
                            let s = (sy * w + sx) * 3
                            accum[d] += curBytes[s]
                            accum[d + 1] += curBytes[s + 1]
                            accum[d + 2] += curBytes[s + 2]
                        }
                    }
                } else if var mL = maxLuma {
                    maxLuma = nil // Drop extra CoW retain before mutating so 12 MP buffer isn't deep-copied per frame.
                    for y in 0..<h {
                        let sy = max(0, min(h - 1, y + idxY))
                        for x in 0..<w {
                            let sx = max(0, min(w - 1, x + idxX))
                            let p = y * w + x
                            let s = (sy * w + sx) * 3
                            let r = curBytes[s], g = curBytes[s + 1], b = curBytes[s + 2]
                            let l = 0.2126 * r + 0.7152 * g + 0.0722 * b
                            if l > mL[p] {
                                mL[p] = l
                                let d = p * 3
                                accum[d] = r
                                accum[d + 1] = g
                                accum[d + 2] = b
                            }
                        }
                    }
                    maxLuma = mL
                }
                merged += 1
            }
        }

        if mode == .waterCrowdAvg {
            let inv = 1.0 / Float(max(1, merged))
            for i in accum.indices { accum[i] *= inv }
        }

        guard let outCG = Self.makeDisplayP3CGImage(from: accum, width: w, height: h) else { return nil }
        return Result(image: outCG, framesMerged: merged, framesRejected: rejected)
    }

    private static func extractLinearRGBA(_ cg: CGImage) -> [Float]? {
        let w = cg.width, h = cg.height
        let p3 = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        var u8 = [UInt8](repeating: 0, count: w * h * 4)
        let drew = u8.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                      data: base, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                      space: p3, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drew else { return nil }
        var out = [Float](repeating: 0, count: w * h * 3)
        for i in 0..<(w * h) {
            let s = i * 4, d = i * 3
            out[d] = pow(Float(u8[s]) / 255.0, 2.2)
            out[d + 1] = pow(Float(u8[s + 1]) / 255.0, 2.2)
            out[d + 2] = pow(Float(u8[s + 2]) / 255.0, 2.2)
        }
        return out
    }

    private static func computeLuma(_ rgb: [Float], count: Int) -> [Float] {
        var l = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let s = i * 3
            l[i] = 0.2126 * rgb[s] + 0.7152 * rgb[s + 1] + 0.0722 * rgb[s + 2]
        }
        return l
    }

    private static func makeGrayProxy(from rgb: [Float], srcW: Int, srcH: Int, dstW: Int, dstH: Int) -> [Float] {
        var out = [Float](repeating: 0, count: dstW * dstH)
        for y in 0..<dstH {
            let sy = min(srcH - 1, (y * srcH) / max(1, dstH))
            for x in 0..<dstW {
                let sx = min(srcW - 1, (x * srcW) / max(1, dstW))
                let s = (sy * srcW + sx) * 3
                let l = 0.2126 * rgb[s] + 0.7152 * rgb[s + 1] + 0.0722 * rgb[s + 2]
                out[y * dstW + x] = min(1, pow(max(0, l), 1.0 / 2.2))
            }
        }
        return out
    }

    private static func makeDisplayP3CGImage(from rgb: [Float], width: Int, height: Int) -> CGImage? {
        var u8 = [UInt8](repeating: 255, count: width * height * 4)
        for i in 0..<(width * height) {
            let s = i * 3, d = i * 4
            u8[d] = UInt8(min(255, max(0, (pow(max(0, rgb[s]), 1.0 / 2.2) * 255.0).rounded())))
            u8[d + 1] = UInt8(min(255, max(0, (pow(max(0, rgb[s + 1]), 1.0 / 2.2) * 255.0).rounded())))
            u8[d + 2] = UInt8(min(255, max(0, (pow(max(0, rgb[s + 2]), 1.0 / 2.2) * 255.0).rounded())))
            u8[d + 3] = 255
        }
        let data = Data(u8)
        guard let provider = CGDataProvider(data: data as CFData),
              let p3 = CGColorSpace(name: CGColorSpace.displayP3) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: p3,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }
}
