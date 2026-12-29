import Accelerate
import AVFoundation
import CoreGraphics
import CoreImage
import CoreVideo
import FinalCamCore
import Foundation
import ImageIO
import Metal

/// Full GPU-accelerated HDR+ computational photography engine.
///
/// Primary Path (Bayer RAW bursts from physical iPhone cameras):
///   `AVCapturePhoto.pixelBuffer` + `kCGImagePropertyDNGDictionary`
///   → Metal `normalizeBayer` → Metal `buildBayerProxy`
///   → `FrameAlignmentMath.alignTiles` (per-tile pyramid L1/L2 + subpixel refinement)
///   → Metal `wienerTemporalAccumulate` (per-tile even-parity CFA Wiener merge)
///   → Metal `wienerNormalizeOutput`
///   → Metal `demosaicGreenPass` + `demosaicColorPass` (RCD-inspired + WB gains)
///   → Metal `applyBalancedToneMap` + `applyMertensLocalFusion`
///
/// Secondary / Fallback Path (processed exposure brackets or single frames):
///   Accelerate `vDSP_fft2d_zip` 2D FFT Wiener merge / Mertens fusion + Metal ToneMapping.
public final class HDRMergeEngine: Sendable {
    /// Raw un-demosaiced 14-bit sensor data stored compactly as `UInt16` (50% lower RAM than Float).
    public struct BayerFrame: @unchecked Sendable {
        public let width: Int
        public let height: Int
        public let rawValues: [UInt16]
        public let calibration: DNGCalibrationMetadata
    }

    public struct MergeResult: Sendable {
        public let image: CGImage
        public let framesMerged: Int
        public let framesRejected: Int
        public let meanAlignmentResidual: Double
        public let estimatedSNRBoostDB: Double
        public let appliedStages: [String]
    }

    private struct BayerNormParams {
        var blackLevel: Float
        var invRange: Float
        var width: UInt32
        var height: UInt32
    }

    private struct TemporalMergeParams {
        var shotAlpha: Float
        var readBeta: Float
        var shrinkageC: Float
        var blendWeight: Float
        var width: UInt32
        var height: UInt32
        var tileStride: UInt32
        var tilesX: UInt32
        var tilesY: UInt32
    }

    private struct DemosaicParams {
        var width: UInt32
        var height: UInt32
        var pattern: UInt32
        var wbR: Float
        var wbG: Float
        var wbB: Float
    }

    private let toneMapper = ToneMappingEngine()

    public init() {}

    /// Extracts raw un-demosaiced Bayer floats and real DNG calibration metadata straight from `AVCapturePhoto`.
    public func extractBayerFrame(from photo: AVCapturePhoto, isoHint: Double) -> BayerFrame? {
        guard photo.isRawPhoto, let pb = photo.pixelBuffer else { return nil }
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        guard AVCapturePhotoOutput.isBayerRAWPixelFormat(fmt) else { return nil }

        let cfa: BayerPattern
        switch fmt {
        case kCVPixelFormatType_14Bayer_RGGB: cfa = .rggb
        case kCVPixelFormatType_14Bayer_BGGR: cfa = .bggr
        case kCVPixelFormatType_14Bayer_GRBG: cfa = .grbg
        case kCVPixelFormatType_14Bayer_GBRG: cfa = .gbrg
        default: cfa = .rggb
        }

        let calibration = parseDNGCalibration(metadata: photo.metadata, defaultCFA: cfa, isoHint: isoHint)

        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
        var raw = [UInt16](repeating: 0, count: w * h)

        for y in 0..<h {
            let rowPtr = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt16.self)
            let dstRow = y * w
            for x in 0..<w {
                raw[dstRow + x] = rowPtr[x]
            }
        }
        return BayerFrame(width: w, height: h, rawValues: raw, calibration: calibration)
    }

    /// Parses real DNG calibration keys (`BlackLevel`, `WhiteLevel`, `AsShotNeutral`, `NoiseProfile`).
    private func parseDNGCalibration(metadata: [String: Any], defaultCFA: BayerPattern, isoHint: Double) -> DNGCalibrationMetadata {
        let dng = (metadata[kCGImagePropertyDNGDictionary as String] as? [String: Any]) ?? [:]
        var black: Float = 0.0
        if let bArr = dng[kCGImagePropertyDNGBlackLevel as String] as? [NSNumber], !bArr.isEmpty {
            black = bArr.map { $0.floatValue }.reduce(0, +) / Float(bArr.count)
        } else if let bNum = dng[kCGImagePropertyDNGBlackLevel as String] as? NSNumber {
            black = bNum.floatValue
        }

        var white: Float = 16383.0
        if let wNum = dng[kCGImagePropertyDNGWhiteLevel as String] as? NSNumber {
            white = wNum.floatValue
        } else if let wArr = dng[kCGImagePropertyDNGWhiteLevel as String] as? [NSNumber], let first = wArr.first {
            white = first.floatValue
        }

        var wbR: Float = 1.0, wbG: Float = 1.0, wbB: Float = 1.0
        if let neutral = dng[kCGImagePropertyDNGAsShotNeutral as String] as? [NSNumber], neutral.count >= 3 {
            let nR = max(0.05, neutral[0].floatValue)
            let nG = max(0.05, neutral[1].floatValue)
            let nB = max(0.05, neutral[2].floatValue)
            wbR = min(4.0, max(0.5, nG / nR))
            wbG = 1.0
            wbB = min(4.0, max(0.5, nG / nB))
        }

        let fallbackNoise = WienerNoiseModel.fromISO(isoHint)
        var shotAlpha = fallbackNoise.shotNoiseAlpha
        var readBeta = fallbackNoise.readNoiseBeta
        if let profile = dng[kCGImagePropertyDNGNoiseProfile as String] as? [NSNumber], profile.count >= 2 {
            let sVal = profile[0].doubleValue
            let oVal = profile[1].doubleValue
            if sVal > 0 { shotAlpha = sVal }
            if oVal > 0 { readBeta = oVal }
        }

        return DNGCalibrationMetadata(
            blackLevel: black,
            whiteLevel: max(black + 1.0, white),
            cfaPattern: defaultCFA,
            wbGainR: wbR,
            wbGainG: wbG,
            wbGainB: wbB,
            noiseShotAlpha: shotAlpha,
            noiseReadBeta: readBeta
        )
    }

    /// True end-to-end GPU Metal Bayer RAW HDR+ / Night Sight pipeline.
    public func mergeRawBayerBurst(
        frames: [BayerFrame],
        isNightMode: Bool,
        hdrStrength: Double,
        faceBoxes: [NormalizedRect] = [],
        wbOverride: (r: Float, g: Float, b: Float)? = nil
    ) -> MergeResult? {
        guard let first = frames.first else { return nil }
        let w = first.width
        let h = first.height
        guard let metal = MetalContext.shared,
              let pipeNorm = try? metal.pipeline(named: "normalizeBayer"),
              let pipeProxy = try? metal.pipeline(named: "buildBayerProxy"),
              let pipeAccum = try? metal.pipeline(named: "wienerTemporalAccumulate"),
              let pipeNormOut = try? metal.pipeline(named: "wienerNormalizeOutput"),
              let pipeDemG = try? metal.pipeline(named: "demosaicGreenPass"),
              let pipeDemC = try? metal.pipeline(named: "demosaicColorPass") else {
            return nil
        }

        var stages: [String] = ["raw_bayer_input(\(frames.count))"]

        // Normalize each Bayer frame on GPU & extract 2x2 alias-free proxy for alignment.
        func uploadNormalizedAndProxy(_ frame: BayerFrame) -> (norm: MTLTexture, proxyData: [Float], pw: Int, ph: Int)? {
            var floatScratch = [Float](repeating: 0, count: w * h)
            for i in 0..<(w * h) { floatScratch[i] = Float(frame.rawValues[i]) }
            guard let rawTex = metal.makeR32FloatTexture(values: floatScratch, width: w, height: h),
                  let normTex = metal.makeTexture(width: w, height: h, pixelFormat: .r32Float),
                  let proxyTex = metal.makeTexture(width: max(1, w / 2), height: max(1, h / 2), pixelFormat: .r32Float),
                  let cmd = metal.commandQueue.makeCommandBuffer() else {
                return nil
            }
            var np = BayerNormParams(
                blackLevel: frame.calibration.blackLevel,
                invRange: 1.0 / max(1.0, frame.calibration.whiteLevel - frame.calibration.blackLevel),
                width: UInt32(w),
                height: UInt32(h)
            )
            if let e = cmd.makeComputeCommandEncoder() {
                e.setComputePipelineState(pipeNorm)
                e.setTexture(rawTex, index: 0)
                e.setTexture(normTex, index: 1)
                e.setBytes(&np, length: MemoryLayout<BayerNormParams>.stride, index: 0)
                metal.dispatch(e, pipeline: pipeNorm, width: w, height: h)
                e.endEncoding()
            }
            if let e = cmd.makeComputeCommandEncoder() {
                e.setComputePipelineState(pipeProxy)
                e.setTexture(normTex, index: 0)
                e.setTexture(proxyTex, index: 1)
                metal.dispatch(e, pipeline: pipeProxy, width: proxyTex.width, height: proxyTex.height)
                e.endEncoding()
            }
            cmd.commit()
            cmd.waitUntilCompleted()

            var proxy = [Float](repeating: 0, count: proxyTex.width * proxyTex.height)
            proxy.withUnsafeMutableBytes { ptr in
                proxyTex.getBytes(ptr.baseAddress!, bytesPerRow: proxyTex.width * MemoryLayout<Float>.size, from: MTLRegionMake2D(0, 0, proxyTex.width, proxyTex.height), mipmapLevel: 0)
            }
            // Downsample proxy to alignment resolution (~240 px wide) for rapid hierarchical search.
            var small = proxy
            var sw = proxyTex.width
            var sh = proxyTex.height
            while sw > 320 && sh > 240 {
                let d = FrameAlignmentMath.downsample2x(small, width: sw, height: sh)
                small = d.data; sw = d.width; sh = d.height
            }
            return (normTex, small, sw, sh)
        }

        // Prepare reference frame selection using proxy Laplacian sharpness.
        guard let refBundle = uploadNormalizedAndProxy(first) else { return nil }
        var refNormTex = refBundle.norm
        var refProxy = refBundle.proxyData
        let pw = refBundle.pw
        let ph = refBundle.ph
        let proxyToFullScale = Float(w) / Float(max(1, pw))
        var bestSharp = FrameAlignmentMath.sharpnessScore(refProxy, width: pw, height: ph)
        var refIdx = 0
        var refCal = first.calibration

        // Streaming check for sharper reference only if burst small (keeps RAM bounded).
        var cachedNorms: [Int: (MTLTexture, [Float])] = [0: (refNormTex, refProxy)]
        if frames.count > 1 {
            for k in 1..<min(frames.count, 4) {
                if let b = uploadNormalizedAndProxy(frames[k]) {
                    let s = FrameAlignmentMath.sharpnessScore(b.proxyData, width: b.pw, height: b.ph)
                    cachedNorms[k] = (b.norm, b.proxyData)
                    if s > bestSharp {
                        bestSharp = s
                        refIdx = k
                        refNormTex = b.norm
                        refProxy = b.proxyData
                        refCal = frames[k].calibration
                    }
                }
            }
        }
        stages.append("gpu_normalize_bayer")

        // Streaming GPU per-tile Wiener accumulation.
        var accumA = refNormTex
        var weightA = metal.makeConstantMaskTexture(value: 1.0, width: w, height: h)
        var mergedCount = 1
        var rejectedCount = 0
        var residuals: [Double] = []

        if frames.count > 1, let wStart = weightA {
            weightA = wStart
            for k in 0..<frames.count where k != refIdx {
                autoreleasepool {
                    let pair: (MTLTexture, [Float])
                    if let cached = cachedNorms.removeValue(forKey: k) {
                        pair = cached
                    } else if let uploaded = uploadNormalizedAndProxy(frames[k]) {
                        pair = (uploaded.norm, uploaded.proxyData)
                    } else {
                        rejectedCount += 1
                        return
                    }

                    let align = FrameAlignmentMath.alignTiles(
                        reference: refProxy,
                        target: pair.1,
                        width: pw,
                        height: ph,
                        tileSize: 16,
                        searchRadius: 2
                    )
                    residuals.append(align.meanResidual)
                    if align.meanResidual > 0.24 {
                        rejectedCount += 1
                        return
                    }

                    // Upload per-tile (dx, dy) RG32Float shift texture mapped to full Bayer resolution.
                    guard let shiftTex = metal.makeTexture(width: align.tilesX, height: align.tilesY, pixelFormat: .rg32Float),
                          let nextAccum = metal.makeTexture(width: w, height: h, pixelFormat: .r32Float),
                          let nextWeight = metal.makeTexture(width: w, height: h, pixelFormat: .r32Float),
                          let cmd = metal.commandQueue.makeCommandBuffer(),
                          let enc = cmd.makeComputeCommandEncoder() else {
                        rejectedCount += 1
                        return
                    }

                    var shiftVals = [Float](repeating: 0, count: align.tilesX * align.tilesY * 2)
                    for sh in align.shifts {
                        let idx = (sh.tileY * align.tilesX + sh.tileX) * 2
                        shiftVals[idx] = sh.dx * proxyToFullScale
                        shiftVals[idx + 1] = sh.dy * proxyToFullScale
                    }
                    shiftVals.withUnsafeBytes { ptr in
                        shiftTex.replace(
                            region: MTLRegionMake2D(0, 0, align.tilesX, align.tilesY),
                            mipmapLevel: 0,
                            withBytes: ptr.baseAddress!,
                            bytesPerRow: align.tilesX * 2 * MemoryLayout<Float>.size
                        )
                    }

                    let fullTileStride = UInt32(max(16, Int((Float(align.tileStride) * proxyToFullScale).rounded())))
                    var tp = TemporalMergeParams(
                        shotAlpha: Float(refCal.noiseShotAlpha),
                        readBeta: Float(refCal.noiseReadBeta),
                        shrinkageC: 8.0,
                        blendWeight: 1.0,
                        width: UInt32(w),
                        height: UInt32(h),
                        tileStride: fullTileStride,
                        tilesX: UInt32(align.tilesX),
                        tilesY: UInt32(align.tilesY)
                    )

                    enc.setComputePipelineState(pipeAccum)
                    enc.setTexture(refNormTex, index: 0)
                    enc.setTexture(pair.0, index: 1)
                    enc.setTexture(accumA, index: 2)
                    enc.setTexture(nextAccum, index: 3)
                    enc.setTexture(weightA, index: 4)
                    enc.setTexture(nextWeight, index: 5)
                    enc.setTexture(shiftTex, index: 6)
                    enc.setBytes(&tp, length: MemoryLayout<TemporalMergeParams>.stride, index: 0)
                    metal.dispatch(enc, pipeline: pipeAccum, width: w, height: h)
                    enc.endEncoding()
                    cmd.commit()
                    cmd.waitUntilCompleted()

                    accumA = nextAccum
                    weightA = nextWeight
                    mergedCount += 1
                }
            }
            stages.append("gpu_tile_wiener_merge(\(mergedCount))")
        }

        // Normalize merged Bayer plane & run 2-pass RCD GPU Demosaic.
        guard let mergedBayerTex = metal.makeTexture(width: w, height: h, pixelFormat: .r32Float),
              let greenTex = metal.makeTexture(width: w, height: h, pixelFormat: .r32Float),
              let linearRGBTex = metal.makeTexture(width: w, height: h, pixelFormat: .rgba32Float),
              let cmd = metal.commandQueue.makeCommandBuffer() else {
            return nil
        }

        if let e = cmd.makeComputeCommandEncoder(), let wt = weightA {
            e.setComputePipelineState(pipeNormOut)
            e.setTexture(accumA, index: 0)
            e.setTexture(wt, index: 1)
            e.setTexture(mergedBayerTex, index: 2)
            metal.dispatch(e, pipeline: pipeNormOut, width: w, height: h)
            e.endEncoding()
        }

        let wb = wbOverride ?? (refCal.wbGainR, refCal.wbGainG, refCal.wbGainB)
        let patIdx: UInt32
        switch refCal.cfaPattern {
        case .rggb: patIdx = 0
        case .bggr: patIdx = 1
        case .grbg: patIdx = 2
        case .gbrg: patIdx = 3
        }
        var dp = DemosaicParams(width: UInt32(w), height: UInt32(h), pattern: patIdx, wbR: wb.r, wbG: wb.g, wbB: wb.b)

        if let e = cmd.makeComputeCommandEncoder() {
            e.setComputePipelineState(pipeDemG)
            e.setTexture(mergedBayerTex, index: 0)
            e.setTexture(greenTex, index: 1)
            e.setBytes(&dp, length: MemoryLayout<DemosaicParams>.stride, index: 0)
            metal.dispatch(e, pipeline: pipeDemG, width: w, height: h)
            e.endEncoding()
        }
        if let e = cmd.makeComputeCommandEncoder() {
            e.setComputePipelineState(pipeDemC)
            e.setTexture(mergedBayerTex, index: 0)
            e.setTexture(greenTex, index: 1)
            e.setTexture(linearRGBTex, index: 2)
            e.setBytes(&dp, length: MemoryLayout<DemosaicParams>.stride, index: 0)
            metal.dispatch(e, pipeline: pipeDemC, width: w, height: h)
            e.endEncoding()
        }
        cmd.commit()
        cmd.waitUntilCompleted()
        stages.append("gpu_rcd_demosaic(\(refCal.cfaPattern.rawValue))")

        // Balanced HDR+ / Night Sight tone mapping + synthetic Mertens local fusion.
        let scene = SceneAnalyzer.analyzeLuma(luma: refProxy, width: pw, height: ph, faceBoxes: faceBoxes)
        let faceLift = scene.isBacklitPortrait
            ? ToneMappingMath.computeBacklitFaceLiftEV(faceMeanLuma: scene.primaryFaceMeanLuma)
            : 0.0
        var faceMaskTex: MTLTexture?
        if faceLift > 0.01 && !faceBoxes.isEmpty {
            faceMaskTex = metal.makeR32FloatTexture(values: buildSoftFaceMask(width: w, height: h, faceBoxes: faceBoxes), width: w, height: h)
        }
        let targetMedian = ToneMappingMath.targetMedianLuma(isNightMode: isNightMode, sceneP50: scene.p50Luma)
        let exposureEV = scene.p50Luma > 0.01
            ? min(1.2, max(-0.8, log2(targetMedian / scene.p50Luma) * (isNightMode ? 0.45 : 0.35)))
            : 0.0

        var tonedTex = toneMapper.applyMertensLocalFusion(
            input: linearRGBTex,
            strength: isNightMode ? 0.35 : min(0.80, hdrStrength * 0.85)
        ) ?? linearRGBTex
        stages.append("gpu_mertens_local_fusion")

        tonedTex = toneMapper.applyToneMap(
            input: tonedTex,
            faceMask: faceMaskTex,
            exposureEV: exposureEV,
            highlightRecovery: isNightMode ? 0.55 : min(0.85, 0.35 + hdrStrength * 0.45),
            shadowLift: isNightMode ? 0.22 : min(0.60, 0.14 + hdrStrength * 0.32),
            hdrBalance: hdrStrength,
            contrast: isNightMode ? 0.14 : 0.10,
            vibrance: isNightMode ? 0.04 : 0.08,
            faceLiftEV: faceLift
        ) ?? tonedTex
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

    /// Decodes a DNG/Bayer frame using Core Image linear raw output (for single-frame preview or fallback).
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

    /// Secondary fallback path for processed exposure brackets / non-Bayer frames.
    /// Uses Accelerate `vDSP_fft2d_zip` accelerated tile-based 2D FFT Wiener shrinkage + Mertens local fusion.
    public func mergeAndToneMap(
        frameImages: [CGImage],
        isoEstimate: Double,
        isNightMode: Bool,
        hdrStrength: Double,
        faceBoxes: [NormalizedRect] = [],
        wbOverride: (r: Float, g: Float, b: Float)? = nil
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

        let proxyScale = max(1, max(w, h) / 240)
        let pw = max(24, w / proxyScale)
        let ph = max(24, h / proxyScale)
        let proxies = frameImages.compactMap { grayProxy($0, width: pw, height: ph).map { ($0, pw, ph) } }
        let refIdx = proxies.count == frameImages.count
            ? FrameAlignmentMath.selectReferenceFrame(sharpnessScores: proxies.map { FrameAlignmentMath.sharpnessScore($0.0, width: $0.1, height: $0.2) })
            : 0

        guard let refTex = metal.makeRGBAFloatTexture(from: frameImages[refIdx]) else { return nil }
        var mergedTex = refTex
        var mergedCount = 1
        var rejectedCount = 0
        var residuals: [Double] = []
        var stages: [String] = []

        if frameImages.count > 1,
           let outTex = metal.makeTexture(width: w, height: h, pixelFormat: .rgba32Float) {
            // Execute true 2D FFT Wiener shrinkage on RGB luminance/channels using Accelerate `vDSP_fft2d_zip`.
            let refRGBA = readRGBA(refTex)
            var altFrames: [(pixels: [Float], dx: Float, dy: Float)] = []
            let scaleX = Float(w) / Float(max(1, pw))
            let scaleY = Float(h) / Float(max(1, ph))
            for k in 0..<frameImages.count where k != refIdx {
                autoreleasepool {
                    var shiftDX: Float = 0
                    var shiftDY: Float = 0
                    if proxies.count == frameImages.count {
                        let sh = FrameAlignmentMath.estimateGlobalShift(reference: proxies[refIdx].0, target: proxies[k].0, width: pw, height: ph)
                        residuals.append(Double(sh.residual))
                        if sh.residual > 0.25 { rejectedCount += 1; return }
                        shiftDX = sh.dx * scaleX
                        shiftDY = sh.dy * scaleY
                    }
                    if let t = metal.makeRGBAFloatTexture(from: frameImages[k]) {
                        altFrames.append((pixels: readRGBA(t), dx: shiftDX, dy: shiftDY))
                        mergedCount += 1
                    } else {
                        rejectedCount += 1
                    }
                }
            }
            if !altFrames.isEmpty {
                let noise = WienerNoiseModel.fromISO(isoEstimate)
                let merged = mergeRGBAWithVDSPFFT(ref: refRGBA, alts: altFrames, width: w, height: h, noise: noise, wbGains: wbOverride)
                merged.withUnsafeBytes { ptr in
                    outTex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: ptr.baseAddress!, bytesPerRow: w * 4 * MemoryLayout<Float>.size)
                }
                mergedTex = outTex
                stages.append("vdsp_fft2d_wiener_merge(\(mergedCount))")
            }
        }

        var toned = toneMapper.applyMertensLocalFusion(
            input: mergedTex,
            strength: isNightMode ? 0.35 : min(0.80, hdrStrength * 0.85)
        ) ?? mergedTex
        stages.append("gpu_mertens_local_fusion")

        let lumaProxy = proxies.count > refIdx ? proxies[refIdx].0 : []
        let scene = SceneAnalyzer.analyzeLuma(luma: lumaProxy, width: pw, height: ph, faceBoxes: faceBoxes)
        let faceLift = scene.isBacklitPortrait
            ? ToneMappingMath.computeBacklitFaceLiftEV(faceMeanLuma: scene.primaryFaceMeanLuma)
            : 0.0
        var faceMaskTex: MTLTexture?
        if faceLift > 0.01 && !faceBoxes.isEmpty {
            faceMaskTex = metal.makeR32FloatTexture(values: buildSoftFaceMask(width: w, height: h, faceBoxes: faceBoxes), width: w, height: h)
        }
        let targetMedian = ToneMappingMath.targetMedianLuma(isNightMode: isNightMode, sceneP50: scene.p50Luma)
        let exposureEV = scene.p50Luma > 0.01
            ? min(1.2, max(-0.8, log2(targetMedian / scene.p50Luma) * (isNightMode ? 0.45 : 0.35)))
            : 0.0

        toned = toneMapper.applyToneMap(
            input: toned,
            faceMask: faceMaskTex,
            exposureEV: exposureEV,
            highlightRecovery: isNightMode ? 0.55 : min(0.85, 0.35 + hdrStrength * 0.45),
            shadowLift: isNightMode ? 0.22 : min(0.60, 0.14 + hdrStrength * 0.32),
            hdrBalance: hdrStrength,
            contrast: isNightMode ? 0.14 : 0.10,
            vibrance: isNightMode ? 0.04 : 0.08,
            faceLiftEV: faceLift
        ) ?? toned
        stages.append(isNightMode ? "night_balanced_tonemap" : "hdr_balanced_tonemap")
        if faceLift > 0.05 { stages.append("backlit_face_lift(\(String(format: "%.2f", faceLift))EV)") }

        guard let finalCG = metal.makeCGImage(from: toned) else { return nil }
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

    /// Hardware-accelerated ARM64 NEON 2D FFT Wiener merge (`vDSP_fft2d_zip`) over overlapping 32×32 tiles.
    private func mergeRGBAWithVDSPFFT(
        ref: [Float],
        alts: [(pixels: [Float], dx: Float, dy: Float)],
        width: Int,
        height: Int,
        noise: WienerNoiseModel,
        wbGains: (r: Float, g: Float, b: Float)?
    ) -> [Float] {
        let tileN = 32
        let strideStep = 16
        let log2N = vDSP_Length(5) // 2^5 = 32
        guard width >= tileN, height >= tileN,
              let setup = vDSP_create_fftsetup(log2N, FFTRadix(kFFTRadix2)) else {
            return ref
        }
        defer { vDSP_destroy_fftsetup(setup) }

        let win = WienerMergeMath.raisedCosineWindow(size: tileN).map { Float($0) }
        var out = ref
        let count = 1 + alts.count
        let invCount = 1.0 / Float(count)
        let wb = wbGains ?? (1.0, 1.0, 1.0)
        let wbArr: [Float] = [wb.r, wb.g, wb.b]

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
                            let val = ref[(rOff + px) * 4 + ch]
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
                        for py in 0..<tileN {
                            let sy = min(height - 1, max(0, y0 + py + Int(alt.dy.rounded())))
                            for px in 0..<tileN {
                                let sx = min(width - 1, max(0, x0 + px + Int(alt.dx.rounded())))
                                altR[py * tileN + px] = pxBuf[(sy * width + sx) * 4 + ch] * win[py * tileN + px]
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

        for i in 0..<(width * height) {
            let iw = wAcc[i] > 1e-6 ? 1.0 / wAcc[i] : 1.0
            let dst = i * 4
            let src = i * 3
            out[dst] = min(1.0, max(0.0, accumRGB[src] * iw * wbArr[0]))
            out[dst + 1] = min(1.0, max(0.0, accumRGB[src + 1] * iw * wbArr[1]))
            out[dst + 2] = min(1.0, max(0.0, accumRGB[src + 2] * iw * wbArr[2]))
        }
        return out
    }

    private func readRGBA(_ tex: MTLTexture) -> [Float] {
        var px = [Float](repeating: 0, count: tex.width * tex.height * 4)
        px.withUnsafeMutableBytes { raw in
            tex.getBytes(raw.baseAddress!, bytesPerRow: tex.width * 4 * MemoryLayout<Float>.size, from: MTLRegionMake2D(0, 0, tex.width, tex.height), mipmapLevel: 0)
        }
        return px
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
