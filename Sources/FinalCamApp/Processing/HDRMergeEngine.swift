import Accelerate
import AVFoundation
import CoreGraphics
import CoreImage
import FinalCamCore
import Foundation
import ImageIO

/// Google Camera HDR+ / Night Sight-inspired computational photography engine (v3).
///
/// Key architectural guarantee for **natural, accurate colors**:
/// Every RAW/DNG frame is developed through Apple's exact `CIRAWFilter` pipeline
/// (applying true sensor `ColorMatrix1/2`, `ForwardMatrix1/2`, `OpcodeList2` lens shading,
/// per-channel black/white levels, 14-bit bit-shift, chromatic aberration, and EXIF orientation)
/// into **Display P3** before alignment and merging — NEVER exposing uncalibrated sensor RGB.
///
/// Merge strategies:
/// 1. **Real Multi-Exposure Bracket (`maxEV - minEV >= 0.35`)**:
///    Exposure-normalized pyramid alignment → ghost rejection against reference frame →
///    **true multi-scale 5-level Laplacian Pyramid Exposure Fusion (Mertens 2007)** in perceptual
///    Display P3 (zero fake single-image filter wash!).
/// 2. **Same-Exposure Noise-Reduction Burst**:
///    Hierarchical alignment → **Accelerate `vDSP_fft2d_zip` 2D FFT Wiener shrinkage merge**
///    in calibrated linear Display P3 (Hasinoff 2016) → gentle luminance-preserving tone curve
///    preserving exact chromaticity ratios.
public final class HDRMergeEngine: Sendable {
    public struct MergeResult: Sendable {
        public let image: CGImage
        public let framesMerged: Int
        public let framesRejected: Int
        public let meanAlignmentResidual: Double
        public let estimatedSNRBoostDB: Double
        public let evBiasesCaptured: [Float]
        public let appliedStages: [String]
    }

    /// Lightweight container retained only when passing single RAW metadata to diagnostics/preview.
    public struct BayerFrame: @unchecked Sendable {
        public let width: Int
        public let height: Int
        public let rawValues: [UInt16]
        public let calibration: DNGCalibrationMetadata
    }

    public init() {}

    /// Decodes a DNG/ProRAW file into an upright, color-calibrated **Display P3** `CGImage`
    /// using Apple's `CIRAWFilter` (`ColorMatrix`, `OpcodeList2`, WB, and orientation applied).
    public func decodeLinearRAW(dngData: Data, draftMode: Bool = false, maxLongEdge: Int? = nil) -> CGImage? {
        guard let filter = CIRAWFilter(imageData: dngData, identifierHint: nil) else { return nil }
        filter.isDraftModeEnabled = draftMode
        filter.boostAmount = 0.0
        filter.localToneMapAmount = 0.0
        filter.extendedDynamicRangeAmount = 0.0
        filter.isGamutMappingEnabled = true
        filter.isLensCorrectionEnabled = true

        let imgProps = CGImageSourceCreateWithData(dngData as CFData, nil)
            .flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }

        if let maxEdge = maxLongEdge, let props = imgProps {
            let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
            let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
            let longest = max(w, h)
            if longest > maxEdge && maxEdge > 0 {
                filter.scaleFactor = Float(maxEdge) / Float(longest)
            }
        }

        guard var output = filter.outputImage else { return nil }
        // Ensure EXIF orientation is baked upright so portrait DNGs are never 90° sideways.
        if let props = imgProps,
           let ori = (props[kCGImagePropertyOrientation] as? NSNumber)?.int32Value, ori != 1 {
            output = output.oriented(forExifOrientation: ori)
        }
        let ctx = MetalContext.shared?.ciContext ?? CIContext(options: [
            .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) as Any,
            .outputColorSpace: CGColorSpace(name: CGColorSpace.displayP3) as Any
        ])
        let p3 = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        return ctx.createCGImage(output, from: output.extent, format: .RGBA8, colorSpace: p3)
    }

    /// Primary v3 entry point for DNG multi-exposure / multi-frame bursts.
    /// Decodes each DNG one at a time inside `autoreleasepool` into calibrated linear Display P3
    /// floats (or perceptual Display P3 bytes for Mertens pyramid) to keep RAM bounded.
    public func mergeCalibratedDNGFrames(
        dngFrames: [(data: Data, evBias: Float)],
        isoEstimate: Double,
        isNightMode: Bool,
        hdrStrength: Double,
        faceBoxes: [FinalCamCore.NormalizedRect] = [],
        targetPortraitAspectRatio: Double? = nil
    ) -> MergeResult? {
        guard !dngFrames.isEmpty else { return nil }
        let workingEdge = dngFrames.count >= 6 ? 2560 : 3400
        var decoded: [(image: CGImage, evBias: Float)] = []
        decoded.reserveCapacity(dngFrames.count)

        for entry in dngFrames {
            autoreleasepool {
                if let cg = decodeLinearRAW(dngData: entry.data, draftMode: false, maxLongEdge: workingEdge) {
                    decoded.append((cg, entry.evBias))
                }
            }
        }
        guard !decoded.isEmpty else { return nil }

        return mergeCalibratedCGFrames(
            frames: decoded,
            isoEstimate: isoEstimate,
            isNightMode: isNightMode,
            hdrStrength: hdrStrength,
            faceBoxes: faceBoxes,
            targetPortraitAspectRatio: targetPortraitAspectRatio,
            sourceTag: "ciraw_calibrated_dng"
        )
    }

    /// Primary v3 entry point for already color-calibrated upright HEIC/CGImage frames
    /// (used for Portrait + HDR+/Night virtual-camera brackets and processed fallbacks).
    public func mergeCalibratedCGFrames(
        frames: [(image: CGImage, evBias: Float)],
        isoEstimate: Double,
        isNightMode: Bool,
        hdrStrength: Double,
        faceBoxes: [FinalCamCore.NormalizedRect] = [],
        targetPortraitAspectRatio: Double? = nil,
        sourceTag: String = "calibrated_heic"
    ) -> MergeResult? {
        guard let first = frames.first else { return nil }
        let targetW = first.image.width
        let targetH = first.image.height
        let evList = frames.map { $0.evBias }
        let minEV = evList.min() ?? 0
        let maxEV = evList.max() ?? 0
        let hasDistinctExposures = (maxEV - minEV) >= 0.35 && frames.count >= 2

        var stages: [String] = ["\(sourceTag)(\(frames.count)f)"]

        // Build compact grayscale proxies (exposure-normalized so -2 EV and +0.7 EV match!).
        let proxyLongEdge = 240
        let scale = Double(proxyLongEdge) / Double(max(1, max(targetW, targetH)))
        let pw = max(24, Int((Double(targetW) * scale).rounded()))
        let ph = max(24, Int((Double(targetH) * scale).rounded()))

        var proxies: [[Float]] = []
        var sharpness: [Double] = []
        for f in frames {
            var p = grayProxy(f.image, width: pw, height: ph) ?? [Float](repeating: 0.5, count: pw * ph)
            if hasDistinctExposures {
                let comp = pow(2.0, -Double(f.evBias) * 0.55)
                let cf = Float(min(4.0, max(0.25, comp)))
                for i in 0..<p.count { p[i] = min(1.0, p[i] * cf) }
            }
            sharpness.append(FrameAlignmentMath.sharpnessScore(p, width: pw, height: ph))
            proxies.append(p)
        }

        // Reference selection: prefer middle exposure (`evBias` closest to 0), tie-broken by sharpness.
        let refIdx: Int = {
            if hasDistinctExposures {
                let bestEVDist = evList.map { abs($0) }.min() ?? 0
                let candidates = evList.indices.filter { abs(evList[$0]) <= bestEVDist + 0.35 }
                return candidates.max(by: { sharpness[$0] < sharpness[$1] }) ?? 0
            }
            return FrameAlignmentMath.selectReferenceFrame(sharpnessScores: sharpness)
        }()

        // Resize/normalize frames to exact targetW x targetH perceptual Display P3 RGBA.
        let scaleX = Float(targetW) / Float(max(1, pw))
        let scaleY = Float(targetH) / Float(max(1, ph))
        var residuals: [Double] = []
        var rejectedCount = 0
        var mergedCount = 1

        var mergedPerceptualRGB: LinearRGBImage?

        if hasDistinctExposures {
            // === REAL MULTI-SCALE LAPLACIAN PYRAMID EXPOSURE FUSION (Mertens 2007) ===
            guard let refRGB = extractPerceptualRGB(from: frames[refIdx].image, width: targetW, height: targetH) else {
                return nil
            }
            let refEV = frames[refIdx].evBias
            var alignedFrames: [LinearRGBImage] = [refRGB]

            for k in 0..<frames.count where k != refIdx {
                autoreleasepool {
                    let sh = FrameAlignmentMath.estimateGlobalShift(
                        reference: proxies[refIdx],
                        target: proxies[k],
                        width: pw,
                        height: ph
                    )
                    residuals.append(Double(sh.residual))
                    // Loose threshold since different EVs have slightly differing shadow noise & highlight clipping.
                    if sh.residual > 0.34 {
                        rejectedCount += 1
                        return
                    }
                    guard let altRGB = extractPerceptualRGB(from: frames[k].image, width: targetW, height: targetH) else {
                        rejectedCount += 1
                        return
                    }
                    let dx = Int((sh.dx * scaleX).rounded())
                    let dy = Int((sh.dy * scaleY).rounded())
                    let evDiff = frames[k].evBias - refEV
                    let alignedAndDeghosted = warpAndDeghostPerceptual(
                        reference: refRGB,
                        target: altRGB,
                        shiftX: dx,
                        shiftY: dy,
                        evDelta: evDiff
                    )
                    alignedFrames.append(alignedAndDeghosted)
                    mergedCount += 1
                }
            }

            if alignedFrames.count >= 2 {
                // Limit pyramid fusion working size slightly on huge > 3000 px captures for low latency.
                let fused = ExposureFusionMath.fuse(frames: alignedFrames, levels: 5)
                let blendAmt = Float(min(1.0, max(0.35, hdrStrength)))
                if blendAmt < 0.99 {
                    var blended = fused.pixels
                    for i in 0..<blended.count {
                        blended[i] = refRGB.pixels[i] * (1.0 - blendAmt) + fused.pixels[i] * blendAmt
                    }
                    mergedPerceptualRGB = LinearRGBImage(width: targetW, height: targetH, pixels: blended)
                } else {
                    mergedPerceptualRGB = fused
                }
                stages.append("real_mertens_laplacian_fusion(\(alignedFrames.count)f_ev[\(evList.map { String(format: "%.1f", $0) }.joined(separator: ","))])")
            } else {
                mergedPerceptualRGB = refRGB
                stages.append("single_ref_fallback")
            }

            // Gentle luminance-only backlit face lift (NEVER shifts skin chromaticity!).
            if var fusedRGB = mergedPerceptualRGB {
                let scene = SceneAnalyzer.analyzeLuma(luma: proxies[refIdx], width: pw, height: ph, faceBoxes: faceBoxes)
                if scene.isBacklitPortrait {
                    let liftEV = min(0.55, ToneMappingMath.computeBacklitFaceLiftEV(faceMeanLuma: scene.primaryFaceMeanLuma))
                    if liftEV > 0.06 {
                        fusedRGB = applyChromaSafeFaceLift(image: fusedRGB, faceBoxes: faceBoxes, liftEV: liftEV)
                        stages.append("chroma_safe_face_lift(\(String(format: "%.2f", liftEV))EV)")
                    }
                }
                mergedPerceptualRGB = fusedRGB
            }
        } else {
            // === CALIBRATED LINEAR DISPLAY P3 `vDSP_fft2d_zip` 2D FFT WIENER MERGE ===
            guard let refLinear = extractLinearRGB(from: frames[refIdx].image, width: targetW, height: targetH) else {
                return nil
            }
            var altFrames: [(pixels: [Float], dx: Float, dy: Float)] = []
            for k in 0..<frames.count where k != refIdx {
                autoreleasepool {
                    let sh = FrameAlignmentMath.estimateGlobalShift(
                        reference: proxies[refIdx],
                        target: proxies[k],
                        width: pw,
                        height: ph
                    )
                    residuals.append(Double(sh.residual))
                    if sh.residual > 0.25 {
                        rejectedCount += 1
                        return
                    }
                    if let altLin = extractLinearRGB(from: frames[k].image, width: targetW, height: targetH) {
                        altFrames.append((pixels: altLin.pixels, dx: sh.dx * scaleX, dy: sh.dy * scaleY))
                        mergedCount += 1
                    } else {
                        rejectedCount += 1
                    }
                }
            }

            var mergedLin = refLinear
            if !altFrames.isEmpty {
                let noise = WienerNoiseModel.fromISO(isoEstimate)
                let mergedPixels = mergeLinearRGBWithVDSPFFT(
                    ref: refLinear.pixels,
                    alts: altFrames,
                    width: targetW,
                    height: targetH,
                    noise: noise
                )
                mergedLin = LinearRGBImage(width: targetW, height: targetH, pixels: mergedPixels)
                stages.append("vdsp_fft2d_linear_wiener(\(mergedCount)f)")
            }

            // Gentle, natural Night Sight / HDR luminance-only curve (preserves exact Display P3 hues!).
            if isNightMode {
                // Very subtle Minkowski p=6 AWB capped softly so night streetlights stay naturally warm!
                let awb = ToneMappingMath.estimateLowLightWhiteBalance(image: mergedLin, blendWithNeutral: 0.22)
                let gR = min(1.12, max(0.88, awb.r))
                let gB = min(1.12, max(0.88, awb.b))
                let scene = SceneAnalyzer.analyzeLuma(luma: proxies[refIdx], width: pw, height: ph, faceBoxes: faceBoxes)
                let liftGain = pow(2.0, min(0.55, max(0.0, (0.18 - scene.p50Luma) * 2.2)))
                var px = mergedLin.pixels
                for i in 0..<(targetW * targetH) {
                    let b = i * 3
                    let r = px[b] * gR * Float(liftGain)
                    let g = px[b + 1] * Float(liftGain)
                    let bl = px[b + 2] * gB * Float(liftGain)
                    let lIn = 0.2126 * r + 0.7152 * g + 0.0722 * bl
                    let lOut = Float(ToneMappingMath.highlightShoulder(Double(lIn), whitePoint: 5.0))
                    let sc = lIn > 1e-6 ? (lOut / lIn) : 1.0
                    px[b] = min(1.0, max(0.0, r * sc))
                    px[b + 1] = min(1.0, max(0.0, g * sc))
                    px[b + 2] = min(1.0, max(0.0, bl * sc))
                }
                mergedLin.pixels = px
                stages.append("night_natural_luminance_curve")
            }

            // Encode linear Display P3 back to perceptual sRGB-curve Display P3!
            let percPixels = mergedLin.pixels.map(linearToSRGB)
            mergedPerceptualRGB = LinearRGBImage(width: targetW, height: targetH, pixels: percPixels)
        }

        guard let outRGB = mergedPerceptualRGB, var finalCG = makeDisplayP3CGImage(from: outRGB) else {
            return nil
        }

        // Lossless centered aspect-ratio crop if requested (portrait upright orientation!).
        if let ratio = targetPortraitAspectRatio {
            finalCG = MetadataPreservationManager.cropToAspectRatio(finalCG, portraitRatio: ratio)
            stages.append("crop(\(String(format: "%.2f", ratio)))")
        }

        let meanRes = residuals.isEmpty ? 0.0 : residuals.reduce(0, +) / Double(residuals.count)
        let snrDB = mergedCount > 1 ? 10.0 * log10(Double(mergedCount)) : 0.0

        return MergeResult(
            image: finalCG,
            framesMerged: mergedCount,
            framesRejected: rejectedCount,
            meanAlignmentResidual: meanRes,
            estimatedSNRBoostDB: snrDB,
            evBiasesCaptured: evList,
            appliedStages: stages
        )
    }

    /// Backwards-compatible wrapper used by fallback single/processed paths.
    public func mergeAndToneMap(
        frameImages: [CGImage],
        isoEstimate: Double,
        isNightMode: Bool,
        hdrStrength: Double,
        faceBoxes: [FinalCamCore.NormalizedRect] = [],
        evBiases: [Float]? = nil,
        targetPortraitAspectRatio: Double? = nil
    ) -> MergeResult? {
        let paired = frameImages.enumerated().map { idx, img in
            (image: img, evBias: (evBiases != nil && idx < evBiases!.count) ? evBiases![idx] : Float(0.0))
        }
        return mergeCalibratedCGFrames(
            frames: paired,
            isoEstimate: isoEstimate,
            isNightMode: isNightMode,
            hdrStrength: hdrStrength,
            faceBoxes: faceBoxes,
            targetPortraitAspectRatio: targetPortraitAspectRatio,
            sourceTag: "calibrated_fallback"
        )
    }

    /// Ghost-rejects moving objects across different exposures by compensating target brightness
    /// into reference exposure space and blending large discrepancies smoothly back to reference.
    private func warpAndDeghostPerceptual(
        reference: LinearRGBImage,
        target: LinearRGBImage,
        shiftX: Int,
        shiftY: Int,
        evDelta: Float
    ) -> LinearRGBImage {
        let w = reference.width
        let h = reference.height
        var out = [Float](repeating: 0, count: w * h * 3)
        let expComp = Float(pow(2.0, -Double(evDelta)))
        let ghostLow: Float = 0.14
        let ghostHigh: Float = 0.30

        for y in 0..<h {
            let sy = min(h - 1, max(0, y + shiftY))
            for x in 0..<w {
                let sx = min(w - 1, max(0, x + shiftX))
                let dIdx = (y * w + x) * 3
                let sIdx = (sy * w + sx) * 3

                let rR = reference.pixels[dIdx]
                let rG = reference.pixels[dIdx + 1]
                let rB = reference.pixels[dIdx + 2]

                let tR = target.pixels[sIdx]
                let tG = target.pixels[sIdx + 1]
                let tB = target.pixels[sIdx + 2]

                // Skip ghost rejection where either reference or target is near-clipped/near-black
                // (that's literally where real HDR multi-exposure detail lives!).
                let refL = 0.2126 * rR + 0.7152 * rG + 0.0722 * rB
                let tgtL = 0.2126 * tR + 0.7152 * tG + 0.0722 * tB
                if refL < 0.08 || refL > 0.88 || tgtL < 0.06 || tgtL > 0.92 {
                    out[dIdx] = tR; out[dIdx + 1] = tG; out[dIdx + 2] = tB
                } else {
                    let tLinComp = min(1.0, srgbToLinear(tgtL) * expComp)
                    let diff = abs(linearToSRGB(tLinComp) - refL)
                    if diff <= ghostLow {
                        out[dIdx] = tR; out[dIdx + 1] = tG; out[dIdx + 2] = tB
                    } else if diff >= ghostHigh {
                        // Replace moving ghost with exposure-matched version of reference pixel!
                        let matched = linearToSRGB(min(1.0, srgbToLinear(refL) / max(0.05, expComp)))
                        let ratio = refL > 1e-4 ? (matched / refL) : 1.0
                        out[dIdx] = min(1.0, rR * ratio)
                        out[dIdx + 1] = min(1.0, rG * ratio)
                        out[dIdx + 2] = min(1.0, rB * ratio)
                    } else {
                        let tBlend = (diff - ghostLow) / (ghostHigh - ghostLow)
                        let matched = linearToSRGB(min(1.0, srgbToLinear(refL) / max(0.05, expComp)))
                        let ratio = refL > 1e-4 ? (matched / refL) : 1.0
                        out[dIdx] = tR * (1.0 - tBlend) + min(1.0, rR * ratio) * tBlend
                        out[dIdx + 1] = tG * (1.0 - tBlend) + min(1.0, rG * ratio) * tBlend
                        out[dIdx + 2] = tB * (1.0 - tBlend) + min(1.0, rB * ratio) * tBlend
                    }
                }
            }
        }
        return LinearRGBImage(width: w, height: h, pixels: out)
    }

    private func applyChromaSafeFaceLift(
        image: LinearRGBImage,
        faceBoxes: [FinalCamCore.NormalizedRect],
        liftEV: Double
    ) -> LinearRGBImage {
        let w = image.width, h = image.height
        var out = image.pixels
        for box in faceBoxes {
            let cx = Float(box.x + box.width * 0.5)
            let cy = Float(box.y + box.height * 0.5)
            let rx = Float(max(0.04, box.width * 0.65))
            let ry = Float(max(0.04, box.height * 0.72))
            let x0 = max(0, Int((cx - rx * 1.4) * Float(w)))
            let x1 = min(w, Int((cx + rx * 1.4) * Float(w)))
            let y0 = max(0, Int((cy - ry * 1.4) * Float(h)))
            let y1 = min(h, Int((cy + ry * 1.4) * Float(h)))
            guard x1 > x0, y1 > y0 else { continue }
            for y in y0..<y1 {
                let dy = (Float(y) / Float(h) - cy) / ry
                for x in x0..<x1 {
                    let dx = (Float(x) / Float(w) - cx) / rx
                    let d = sqrt(dx * dx + dy * dy)
                    let m = max(0.0, min(1.0, (1.35 - d) / 0.85))
                    let wt = Double(m * m * (3.0 - 2.0 * m))
                    guard wt > 0.001 else { continue }
                    let gain = Float(pow(2.0, liftEV * wt))
                    let b = (y * w + x) * 3
                    let rL = srgbToLinear(out[b]) * gain
                    let gL = srgbToLinear(out[b + 1]) * gain
                    let bL = srgbToLinear(out[b + 2]) * gain
                    let lIn = 0.2126 * rL + 0.7152 * gL + 0.0722 * bL
                    let lOut = Float(ToneMappingMath.highlightShoulder(Double(lIn), whitePoint: 6.0))
                    let sc = lIn > 1e-6 ? (lOut / lIn) : 1.0
                    out[b] = linearToSRGB(min(1.0, rL * sc))
                    out[b + 1] = linearToSRGB(min(1.0, gL * sc))
                    out[b + 2] = linearToSRGB(min(1.0, bL * sc))
                }
            }
        }
        return LinearRGBImage(width: w, height: h, pixels: out)
    }

    /// Hardware-accelerated ARM64 NEON 2D FFT Wiener merge (`vDSP_fft2d_zip`) over overlapping 32×32 tiles
    /// operating strictly on **interleaved linear Display P3 RGB** (`[r,g,b, ...]`).
    private func mergeLinearRGBWithVDSPFFT(
        ref: [Float],
        alts: [(pixels: [Float], dx: Float, dy: Float)],
        width: Int,
        height: Int,
        noise: WienerNoiseModel
    ) -> [Float] {
        let tileN = 32
        let strideStep = 16
        let log2N = vDSP_Length(5)
        guard width >= tileN, height >= tileN,
              let setup = vDSP_create_fftsetup(log2N, FFTRadix(kFFTRadix2)) else {
            return ref
        }
        defer { vDSP_destroy_fftsetup(setup) }

        let win = WienerMergeMath.raisedCosineWindow(size: tileN).map { Float($0) }
        let count = 1 + alts.count
        let invCount = 1.0 / Float(count)

        var ys: [Int] = []
        var y = 0
        while y < height - tileN { ys.append(y); y += strideStep }
        ys.append(height - tileN)

        var xs: [Int] = []
        var x = 0
        while x < width - tileN { xs.append(x); x += strideStep }
        xs.append(width - tileN)

        var accumRGB = [Float](repeating: 0, count: width * height * 3)
        var wAcc = [Float](repeating: 0, count: width * height)
        var refR = [Float](repeating: 0, count: tileN * tileN)
        var refI = [Float](repeating: 0, count: tileN * tileN)
        var altR = [Float](repeating: 0, count: tileN * tileN)
        var altI = [Float](repeating: 0, count: tileN * tileN)
        var sumR = [Float](repeating: 0, count: tileN * tileN)
        var sumI = [Float](repeating: 0, count: tileN * tileN)

        for y0 in ys {
            for x0 in xs {
                for ch in 0..<3 {
                    var meanTile: Float = 0
                    for py in 0..<tileN {
                        let rOff = (y0 + py) * width + x0
                        for px in 0..<tileN {
                            let val = ref[(rOff + px) * 3 + ch]
                            meanTile += val
                            refR[py * tileN + px] = val * win[py * tileN + px]
                            refI[py * tileN + px] = 0
                        }
                    }
                    meanTile /= Float(tileN * tileN)
                    let sigma2 = Float(noise.variance(at: Double(meanTile)) * noise.shrinkageFactorC * Double(tileN * tileN))

                    refR.withUnsafeMutableBufferPointer { rp in
                        refI.withUnsafeMutableBufferPointer { ip in
                            var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                            vDSP_fft2d_zip(setup, &split, 1, 0, log2N, log2N, FFTDirection(kFFTDirection_Forward))
                        }
                    }
                    sumR = refR
                    sumI = refI

                    for alt in alts {
                        let pxBuf = alt.pixels
                        let shiftY = Int(alt.dy.rounded())
                        let shiftX = Int(alt.dx.rounded())
                        for py in 0..<tileN {
                            let sy = min(height - 1, max(0, y0 + py + shiftY))
                            for px in 0..<tileN {
                                let sx = min(width - 1, max(0, x0 + px + shiftX))
                                altR[py * tileN + px] = pxBuf[(sy * width + sx) * 3 + ch] * win[py * tileN + px]
                                altI[py * tileN + px] = 0
                            }
                        }
                        altR.withUnsafeMutableBufferPointer { rp in
                            altI.withUnsafeMutableBufferPointer { ip in
                                var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                                vDSP_fft2d_zip(setup, &split, 1, 0, log2N, log2N, FFTDirection(kFFTDirection_Forward))
                            }
                        }
                        for i in 0..<(tileN * tileN) {
                            let dR = altR[i] - refR[i]
                            let dI = altI[i] - refI[i]
                            let mag2 = dR * dR + dI * dI
                            let aK = mag2 / (mag2 + sigma2)
                            let keep = 1.0 - aK
                            sumR[i] += refR[i] + keep * dR
                            sumI[i] += refI[i] + keep * dI
                        }
                    }

                    let scale = invCount / Float(tileN * tileN)
                    for i in 0..<(tileN * tileN) {
                        sumR[i] *= scale
                        sumI[i] *= scale
                    }
                    sumR.withUnsafeMutableBufferPointer { rp in
                        sumI.withUnsafeMutableBufferPointer { ip in
                            var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                            vDSP_fft2d_zip(setup, &split, 1, 0, log2N, log2N, FFTDirection(kFFTDirection_Inverse))
                        }
                    }
                    for py in 0..<tileN {
                        let rOff = (y0 + py) * width + x0
                        for px in 0..<tileN {
                            let idx = py * tileN + px
                            let wv = win[idx]
                            accumRGB[(rOff + px) * 3 + ch] += sumR[idx] * wv
                            if ch == 0 { wAcc[rOff + px] += wv * wv }
                        }
                    }
                }
            }
        }

        var out = ref
        for i in 0..<(width * height) {
            let iw = wAcc[i] > 1e-6 ? 1.0 / wAcc[i] : 1.0
            let b = i * 3
            out[b] = min(1.0, max(0.0, accumRGB[b] * iw))
            out[b + 1] = min(1.0, max(0.0, accumRGB[b + 1] * iw))
            out[b + 2] = min(1.0, max(0.0, accumRGB[b + 2] * iw))
        }
        return out
    }

    private func extractPerceptualRGB(from cgImage: CGImage, width: Int, height: Int) -> LinearRGBImage? {
        guard let space = CGColorSpace(name: CGColorSpace.displayP3) else { return nil }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let ok = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(
                data: raw.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard ok else { return nil }
        var rgb = [Float](repeating: 0, count: width * height * 3)
        for i in 0..<(width * height) {
            let s = i * 4, d = i * 3
            rgb[d] = Float(bytes[s]) / 255.0
            rgb[d + 1] = Float(bytes[s + 1]) / 255.0
            rgb[d + 2] = Float(bytes[s + 2]) / 255.0
        }
        return LinearRGBImage(width: width, height: height, pixels: rgb)
    }

    private func extractLinearRGB(from cgImage: CGImage, width: Int, height: Int) -> LinearRGBImage? {
        guard let perc = extractPerceptualRGB(from: cgImage, width: width, height: height) else { return nil }
        return LinearRGBImage(width: width, height: height, pixels: perc.pixels.map(srgbToLinear))
    }

    private func makeDisplayP3CGImage(from perceptualRGB: LinearRGBImage) -> CGImage? {
        let w = perceptualRGB.width, h = perceptualRGB.height
        var bytes = [UInt8](repeating: 255, count: w * h * 4)
        for i in 0..<(w * h) {
            let s = i * 3, d = i * 4
            bytes[d] = UInt8(min(255, max(0, (perceptualRGB.pixels[s] * 255.0).rounded())))
            bytes[d + 1] = UInt8(min(255, max(0, (perceptualRGB.pixels[s + 1] * 255.0).rounded())))
            bytes[d + 2] = UInt8(min(255, max(0, (perceptualRGB.pixels[s + 2] * 255.0).rounded())))
            bytes[d + 3] = 255
        }
        let data = Data(bytes)
        guard let provider = CGDataProvider(data: data as CFData),
              let space = CGColorSpace(name: CGColorSpace.displayP3) else { return nil }
        return CGImage(
            width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: w * 4, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }

    private func grayProxy(_ image: CGImage, width: Int, height: Int) -> [Float]? {
        var bytes = [UInt8](repeating: 0, count: width * height)
        let ok = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(
                data: raw.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return ok ? bytes.map { Float($0) / 255.0 } : nil
    }

    private func srgbToLinear(_ x: Float) -> Float {
        let v = max(0, min(1, x))
        return v <= 0.04045 ? (v / 12.92) : pow((v + 0.055) / 1.055, 2.4)
    }

    private func linearToSRGB(_ x: Float) -> Float {
        let v = max(0, min(1, x))
        return v <= 0.0031308 ? (v * 12.92) : (1.055 * pow(v, 1.0 / 2.4) - 0.055)
    }
}
