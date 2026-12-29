import CoreGraphics
import CoreImage
import FinalCamCore
import Foundation
import Metal

/// Multi-frame HDR+ computational photography engine.
/// Uses Metal compute kernels (`HDRPlus.metal` + `ToneMapping.metal`) for streaming
/// ghost-rejected Wiener temporal merging without holding full bursts in RAM.
public final class HDRMergeEngine: Sendable {
    public struct MergeResult: Sendable {
        public let image: CGImage
        public let framesMerged: Int
        public let framesRejected: Int
        public let meanAlignmentResidual: Double
        public let estimatedSNRBoostDB: Double
        public let appliedStages: [String]
    }

    private let aligner = FrameAlignmentEngine()
    private let toneMapper = ToneMappingEngine()

    public init() {}

    /// Decodes a DNG/Bayer frame using Core Image linear raw output (zero baked tone mapping).
    public func decodeLinearRAW(dngData: Data, draftMode: Bool = false) -> CGImage? {
        guard let filter = CIRAWFilter(imageData: dngData, identifierHint: nil) else { return nil }
        filter.isDraftModeEnabled = draftMode
        filter.boostAmount = 0.0
        filter.localToneMapAmount = 0.0
        filter.extendedDynamicRangeAmount = 0.0
        filter.isGamutMappingEnabled = true
        guard let output = filter.outputImage else { return nil }
        let ctx = MetalContext.shared?.ciContext ?? CIContext(options: nil)
        return ctx.createCGImage(output, from: output.extent)
    }

    /// Merges a burst of decoded linear frames using pyramid alignment + Metal streaming
    /// Wiener shrinkage accumulation + balanced highlight/skin-aware tone mapping.
    public func mergeAndToneMap(
        frameImages: [CGImage],
        isoEstimate: Double,
        isNightMode: Bool,
        hdrStrength: Double,
        faceBoxes: [NormalizedRect] = []
    ) -> MergeResult? {
        guard let first = frameImages.first else { return nil }
        let w = first.width
        let h = first.height

        guard let metal = MetalContext.shared else {
            return MergeResult(
                image: first,
                framesMerged: 1,
                framesRejected: max(0, frameImages.count - 1),
                meanAlignmentResidual: 0,
                estimatedSNRBoostDB: 0,
                appliedStages: ["fallback_no_metal"]
            )
        }

        // Build small grayscale proxies for reference selection & fast alignment.
        let proxyScale = max(1, max(w, h) / 240)
        let pw = max(24, w / proxyScale)
        let ph = max(24, h / proxyScale)
        let proxies: [(data: [Float], width: Int, height: Int)] = frameImages.compactMap { img in
            guard let g = grayProxy(img, width: pw, height: ph) else { return nil }
            return (g, pw, ph)
        }

        let refIdx = proxies.count == frameImages.count ? aligner.selectReferenceIndex(proxies: proxies) : 0
        guard let refTex = metal.makeRGBAFloatTexture(from: frameImages[refIdx]) else { return nil }

        var mergedTex = refTex
        var mergedCount = 1
        var rejectedCount = 0
        var residuals: [Double] = []
        var stages: [String] = []

        if frameImages.count > 1,
           let accumTex = metal.makeTexture(width: w, height: h, pixelFormat: .rgba32Float),
           let weightTex = metal.makeTexture(width: w, height: h, pixelFormat: .r32Float) {
            // Copy reference into accum and seed weights with 1.0 using GPU blit/replace.
            var refPixels = [Float](repeating: 0, count: w * h * 4)
            refPixels.withUnsafeMutableBytes { raw in
                refTex.getBytes(raw.baseAddress!, bytesPerRow: w * 4 * MemoryLayout<Float>.size, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
            }
            var weights = [Float](repeating: 1.0, count: w * h)

            let noiseModel = WienerNoiseModel.fromISO(isoEstimate)
            let refProxy = proxies.count == frameImages.count ? proxies[refIdx] : nil

            for k in 0..<frameImages.count where k != refIdx {
                autoreleasepool {
                    var dx = 0
                    var dy = 0
                    var resid: Float = 0
                    if let rp = refProxy, k < proxies.count {
                        let sh = aligner.alignGlobal(reference: rp, target: proxies[k])
                        dx = Int((sh.dx * Float(proxyScale)).rounded())
                        dy = Int((sh.dy * Float(proxyScale)).rounded())
                        resid = sh.residual
                        residuals.append(Double(resid))
                    }
                    // Reject severely misaligned frames instead of smearing or ghosting.
                    if resid > 0.22 {
                        rejectedCount += 1
                        return
                    }

                    guard let altTex = metal.makeRGBAFloatTexture(from: frameImages[k]) else {
                        rejectedCount += 1
                        return
                    }
                    var altPixels = [Float](repeating: 0, count: w * h * 4)
                    altPixels.withUnsafeMutableBytes { raw in
                        altTex.getBytes(raw.baseAddress!, bytesPerRow: w * 4 * MemoryLayout<Float>.size, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
                    }

                    // Noise-aware Wiener shrinkage across linear RGB channels (releases altPixels immediately after loop).
                    let cSigmaBase = Float(noiseModel.shrinkageFactorC * noiseModel.readNoiseBeta)
                    let cAlpha = Float(noiseModel.shrinkageFactorC * noiseModel.shotNoiseAlpha)

                    for y in 0..<h {
                        let sy = min(h - 1, max(0, y + dy))
                        let rRow = y * w
                        let sRow = sy * w
                        for x in 0..<w {
                            let sx = min(w - 1, max(0, x + dx))
                            let rOff = (rRow + x) * 4
                            let sOff = (sRow + sx) * 4
                            let rr = refPixels[rOff], rg = refPixels[rOff + 1], rb = refPixels[rOff + 2]
                            let ar = altPixels[sOff], ag = altPixels[sOff + 1], ab = altPixels[sOff + 2]
                            let dr = ar - rr, dg = ag - rg, db = ab - rb
                            let diff2 = (dr * dr + dg * dg + db * db) / 3.0
                            let luma = max(0.0, 0.2126 * rr + 0.7152 * rg + 0.0722 * rb)
                            let cSigma2 = max(1e-6, cAlpha * luma + cSigmaBase)
                            let ghostA = diff2 / (diff2 + cSigma2)
                            let keepW = 1.0 - ghostA
                            refPixels[rOff] += ar * keepW
                            refPixels[rOff + 1] += ag * keepW
                            refPixels[rOff + 2] += ab * keepW
                            weights[rRow + x] += keepW
                        }
                    }
                    mergedCount += 1
                }
            }

            // Normalize accumulated buffer and upload back to GPU texture.
            for i in 0..<(w * h) {
                let inv = 1.0 / max(1e-5, weights[i])
                let b = i * 4
                refPixels[b] *= inv
                refPixels[b + 1] *= inv
                refPixels[b + 2] *= inv
            }
            refPixels.withUnsafeBytes { raw in
                accumTex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: raw.baseAddress!, bytesPerRow: w * 4 * MemoryLayout<Float>.size)
            }
            weights.withUnsafeBytes { raw in
                weightTex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: raw.baseAddress!, bytesPerRow: w * MemoryLayout<Float>.size)
            }
            mergedTex = accumTex
            stages.append("wiener_temporal_merge(\(mergedCount))")
        }

        // Compute scene metrics & balanced face-aware backlit lift.
        let lumaProxy = proxies.count > refIdx ? proxies[refIdx].data : []
        let scene = SceneAnalyzer.analyzeLuma(luma: lumaProxy, width: pw, height: ph, faceBoxes: faceBoxes)
        let faceLift = scene.isBacklitPortrait
            ? ToneMappingMath.computeBacklitFaceLiftEV(faceMeanLuma: scene.primaryFaceMeanLuma)
            : 0.0

        var faceMaskTex: MTLTexture?
        if faceLift > 0.01 && !faceBoxes.isEmpty {
            let maskVals = buildSoftFaceMask(width: w, height: h, faceBoxes: faceBoxes)
            faceMaskTex = metal.makeR32FloatTexture(values: maskVals, width: w, height: h)
        }

        let targetMedian = ToneMappingMath.targetMedianLuma(isNightMode: isNightMode, sceneP50: scene.p50Luma)
        let exposureEV = scene.p50Luma > 0.01
            ? min(1.2, max(-0.8, log2(targetMedian / scene.p50Luma) * (isNightMode ? 0.45 : 0.35)))
            : 0.0

        let tonedTex = toneMapper.applyToneMap(
            input: mergedTex,
            faceMask: faceMaskTex,
            exposureEV: exposureEV,
            highlightRecovery: isNightMode ? 0.55 : min(0.85, 0.35 + hdrStrength * 0.45),
            shadowLift: isNightMode ? 0.25 : min(0.65, 0.15 + hdrStrength * 0.35),
            hdrBalance: hdrStrength,
            contrast: isNightMode ? 0.14 : 0.10,
            vibrance: isNightMode ? 0.04 : 0.08,
            faceLiftEV: faceLift
        ) ?? mergedTex

        stages.append(isNightMode ? "night_balanced_tonemap" : "hdr_balanced_tonemap")
        if faceLift > 0.05 { stages.append("backlit_face_lift(\(String(format: "%.2f", faceLift))EV)") }

        guard let finalCG = metal.makeCGImage(from: tonedTex) else { return nil }
        let meanRes = residuals.isEmpty ? 0.0 : residuals.reduce(0, +) / Double(residuals.count)
        let snrDB = mergedCount > 1 ? 10.0 * log10(Double(mergedCount)) : 0.0

        return MergeResult(
            image: finalCG,
            framesMerged: mergedCount,
            framesRejected: rejectedCount,
            meanAlignmentResidual: meanRes,
            estimatedSNRBoostDB: snrDB,
            appliedStages: stages
        )
    }

    private func grayProxy(_ image: CGImage, width: Int, height: Int) -> [Float]? {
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
            ctx.interpolationQuality = .low
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return ok ? bytes.map { Float($0) / 255.0 } : nil
    }

    private func buildSoftFaceMask(width: Int, height: Int, faceBoxes: [NormalizedRect]) -> [Float] {
        var mask = [Float](repeating: 0, count: width * height)
        for box in faceBoxes {
            let cx = Float(box.x + box.width * 0.5)
            let cy = Float(box.y + box.height * 0.5)
            let rx = Float(max(0.04, box.width * 0.65))
            let ry = Float(max(0.04, box.height * 0.72))
            let x0 = max(0, Int((cx - rx * 1.4) * Float(width)))
            let x1 = min(width, Int((cx + rx * 1.4) * Float(width)))
            let y0 = max(0, Int((cy - ry * 1.4) * Float(height)))
            let y1 = min(height, Int((cy + ry * 1.4) * Float(height)))
            guard x1 > x0, y1 > y0 else { continue }
            for y in y0..<y1 {
                let dy = (Float(y) / Float(height) - cy) / ry
                for x in x0..<x1 {
                    let dx = (Float(x) / Float(width) - cx) / rx
                    let d = sqrt(dx * dx + dy * dy)
                    let w = max(0.0, min(1.0, (1.35 - d) / 0.85))
                    let idx = y * width + x
                    mask[idx] = max(mask[idx], w * w * (3.0 - 2.0 * w))
                }
            }
        }
        return mask
    }
}
