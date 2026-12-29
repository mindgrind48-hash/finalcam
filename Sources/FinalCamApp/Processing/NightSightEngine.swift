import CoreGraphics
import FinalCamCore
import Foundation

/// Google Night Sight-inspired adaptive low-light engine (Liba et al., SIGGRAPH Asia 2019).
/// Computes Minkowski-norm (p=6) low-light AWB avoiding saturated streetlights & noise floor,
/// preserves warm evening atmosphere, and runs noise-aware multi-frame GPU/FFT merging.
public final class NightSightEngine: Sendable {
    private let hdrMerger = HDRMergeEngine()

    public init() {}

    public func planCapture(
        scene: SceneMetrics,
        motion: MotionEstimate,
        behavior: NightCaptureBehavior,
        capability: LensCapability,
        thermal: ThermalLevel
    ) -> NightBurstPlan {
        MotionMeterMath.planNightBurst(
            scene: scene,
            motion: motion,
            behavior: behavior,
            minExposureSeconds: capability.minExposureSeconds,
            maxExposureSeconds: capability.maxExposureSeconds,
            minISO: capability.minISO,
            maxISO: capability.maxISO,
            maxSingleBracketCount: max(1, capability.maxBracketedPhotoCount),
            thermal: thermal
        )
    }

    public func processRawBurst(
        bayerFrames: [HDRMergeEngine.BayerFrame],
        faceBoxes: [NormalizedRect]
    ) -> HDRMergeEngine.MergeResult? {
        guard let first = bayerFrames.first else { return nil }
        // Sample downscaled RGB preview via DemosaicMath on 64x48 crop to run true Night AWB (Minkowski p=6).
        let wb = estimateNightWBFromBayer(first)
        return hdrMerger.mergeRawBayerBurst(
            frames: bayerFrames,
            isNightMode: true,
            hdrStrength: 0.55,
            faceBoxes: faceBoxes,
            wbOverride: wb
        )
    }

    public func processBurst(
        frameImages: [CGImage],
        isoEstimate: Double,
        faceBoxes: [NormalizedRect]
    ) -> HDRMergeEngine.MergeResult? {
        guard let first = frameImages.first else { return nil }
        let wb = estimateNightWB(from: first)
        return hdrMerger.mergeAndToneMap(
            frameImages: frameImages,
            isoEstimate: isoEstimate,
            isNightMode: true,
            hdrStrength: 0.55,
            faceBoxes: faceBoxes,
            wbOverride: wb
        )
    }

    private func estimateNightWBFromBayer(_ frame: HDRMergeEngine.BayerFrame) -> (r: Float, g: Float, b: Float) {
        let stepX = max(2, (frame.width / 64) & ~1)
        let stepY = max(2, (frame.height / 48) & ~1)
        let sw = max(4, frame.width / stepX)
        let sh = max(4, frame.height / stepY)
        var rgb = [Float](repeating: 0, count: sw * sh * 3)
        let range = max(1.0, frame.calibration.whiteLevel - frame.calibration.blackLevel)
        for y in 0..<sh {
            let fy = min(frame.height - 2, y * stepY)
            for x in 0..<sw {
                let fx = min(frame.width - 2, x * stepX)
                var r: Float = 0, g: Float = 0, b: Float = 0, gCount: Float = 0
                for dy in 0...1 {
                    for dx in 0...1 {
                        let v = max(0.0, (Float(frame.rawValues[(fy + dy) * frame.width + (fx + dx)]) - frame.calibration.blackLevel) / range)
                        let ch = frame.calibration.cfaPattern.channel(atX: fx + dx, y: fy + dy)
                        if ch == 0 { r = v } else if ch == 2 { b = v } else { g += v; gCount += 1 }
                    }
                }
                let d = (y * sw + x) * 3
                rgb[d] = r * frame.calibration.wbGainR
                rgb[d + 1] = (g / max(1, gCount)) * frame.calibration.wbGainG
                rgb[d + 2] = b * frame.calibration.wbGainB
            }
        }
        let awb = ToneMappingMath.estimateLowLightWhiteBalance(image: LinearRGBImage(width: sw, height: sh, pixels: rgb), blendWithNeutral: 0.55)
        return (frame.calibration.wbGainR * awb.r, frame.calibration.wbGainG, frame.calibration.wbGainB * awb.b)
    }

    private func estimateNightWB(from cgImage: CGImage) -> (r: Float, g: Float, b: Float) {
        let sw = 64, sh = 48
        var bytes = [UInt8](repeating: 0, count: sw * sh * 4)
        let ok = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let space = CGColorSpace(name: CGColorSpace.displayP3),
                  let ctx = CGContext(data: raw.baseAddress, width: sw, height: sh, bitsPerComponent: 8, bytesPerRow: sw * 4, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
                return false
            }
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: sw, height: sh))
            return true
        }
        guard ok else { return (1.0, 1.0, 1.0) }
        var rgb = [Float](repeating: 0, count: sw * sh * 3)
        func toLinear(_ byte: UInt8) -> Float {
            let v = Float(byte) / 255.0
            return v <= 0.04045 ? (v / 12.92) : pow((v + 0.055) / 1.055, 2.4)
        }
        for i in 0..<(sw * sh) {
            rgb[i * 3] = toLinear(bytes[i * 4])
            rgb[i * 3 + 1] = toLinear(bytes[i * 4 + 1])
            rgb[i * 3 + 2] = toLinear(bytes[i * 4 + 2])
        }
        return ToneMappingMath.estimateLowLightWhiteBalance(image: LinearRGBImage(width: sw, height: sh, pixels: rgb), blendWithNeutral: 0.55)
    }
}
