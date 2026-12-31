import CoreGraphics
import CoreImage
import FinalCamCore
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers

/// FinalCam v14.2 — **Multi-Engine HDR Lab** (100% clean-room published math; zero GPL code).
/// Runs 11 genuinely distinct pipelines:
///   - AuraHDR Max Stops Bracket (`auraHDRBracket` — 5f -3..+2 EV Bayer Poisson)
///   - Adobe Project Indigo Ultra Stack (`indigoUltraStack` — 16f -1.7 EV Bayer streamed to disk)
///   - ProRAW + -2.5 EV Rescue (`proRAWRescue` — 2 sequential linear ProRAW DNGs + clipped max())
///   - Apple Smart HDR Native (`appleSmartHDR`)
///   - Apple ProRAW Pure (`appleProRAWPure`)
///   - Google Pixel HDR+ Same-EV Bayer (`googleHDRPlus`)
///   - Google Pixel HDR+ Enhanced Multi-EV Bayer (`googleHDRPlusEnhanced`)
///   - PhotonCamera ESD4D RGBA16F (`photonQuadMerge`)
///   - HDRMerge Poisson Selector (`hdrMergePoisson`)
///   - NTIRE 2026 Two-Stage Tier (`ntireTierFusion`)
///   - Oppo/Xiaomi Hybrid FusionLM + ToneLM + ProXDR (`oppoXiaomiHybrid`)
///
/// Key v14 guarantees:
/// - **True pre-demosaic Bayer merging** via `BayerDNGReader` (`AVCapturePhoto.pixelBuffer`)
///   + `RGBA16F` 2×2 quad packing + hot-pixel suppression + single-pass `Demosaic.metal` RCD demosaic!
/// - **Zero silent gain-map failures**: logs exact error string into `appliedStages` & `CameraDiagnostics`!
/// - **Clean `CIImage(cgImage:)` SDR base** before `writeHEIFRepresentation(.hdrImage)` to avoid
///   Apple `PhotoCompressionSession Code=10` metadata conflicts!
/// - **Strictly rigid global Sobel alignment** (constant `(dx, dy)` in quad coordinates -> zero stretch,
///   exact Bayer CFA phase preservation!).
public final class HDRLabEngine: Sendable {
    public struct LabFrame: Sendable {
        public let bayer: BayerDNGReader.RawBayerFrame?
        public let bayerURL: URL?
        public let data: Data?
        public let dataURL: URL?
        public let isDNG: Bool
        public let requestedEV: Float
        public let exifExposureProduct: Double?

        public init(
            bayer: BayerDNGReader.RawBayerFrame? = nil,
            bayerURL: URL? = nil,
            data: Data? = nil,
            dataURL: URL? = nil,
            isDNG: Bool,
            requestedEV: Float,
            exifExposureProduct: Double? = nil
        ) {
            self.bayer = bayer
            self.bayerURL = bayerURL
            self.data = data
            self.dataURL = dataURL
            self.isDNG = isDNG
            self.requestedEV = requestedEV
            self.exifExposureProduct = exifExposureProduct
        }

        func loadBayer() -> BayerDNGReader.RawBayerFrame? {
            if let b = bayer { return b }
            if let u = bayerURL { return BayerDNGReader.loadBayerSidecar(baseURL: u) }
            return nil
        }

        func loadData() -> Data? {
            if let d = data { return d }
            if let u = dataURL { return try? Data(contentsOf: u) }
            return nil
        }

        var hasBayerSource: Bool {
            if bayer != nil { return true }
            guard let u = bayerURL else { return false }
            return FileManager.default.fileExists(atPath: u.appendingPathExtension("bayer16").path)
                && FileManager.default.fileExists(atPath: u.appendingPathExtension("bayer.json").path)
        }
    }

    public struct LabResult: Sendable {
        public let sdrImage: CGImage
        public let encodedHEIC: Data
        public let hasISOGainMap: Bool
        public let framesMerged: Int
        public let framesRejected: Int
        public let meanResidual: Double
        public let usedTrueBayerDomain: Bool
        public let appliedStages: [String]
    }

    private struct QuadPackParams {
        var blackLevel4: SIMD4<Float>
        var invRange: Float
        var pattern: UInt32
        var pad0: UInt32 = 0
        var pad1: UInt32 = 0
    }
    private struct HDRLabGuideParams {
        var blackFloor: Float
        var hasColorMatrix: UInt32
        var m00: Float; var m01: Float; var m02: Float
        var m10: Float; var m11: Float; var m12: Float
        var m20: Float; var m21: Float; var m22: Float
    }
    private struct QuadTierAccumParams { var shiftDX: Float; var shiftDY: Float; var shotAlpha: Float; var readBeta: Float; var shrinkageC: Float; var isReference: UInt32 }
    private struct QuadPoissonParams { var exposureTime: Float; var shiftDX: Float; var shiftDY: Float; var satCeiling: Float; var readFloor: Float; var isReference: UInt32; var useStrictMaxUnclipped: UInt32; var isRGBATex: UInt32 }
    private struct DemosaicParams { var width: UInt32; var height: UInt32; var pattern: UInt32; var wbR: Float; var wbG: Float; var wbB: Float }
    private struct ProRAWRescueParams { var rescueExposureRatio: Float; var shiftDX: Float; var shiftDY: Float; var rampStart: Float; var rampEnd: Float }
    private struct MFSRSplatParams {
        var scaleFactor: Float; var shiftDX: Float; var shiftDY: Float
        var wbR: Float; var wbG: Float; var wbB: Float
        var blackLevel: Float; var invRange: Float
        var pattern: UInt32; var isReference: UInt32
    }
    private struct RLDeconvParams { var sigmaPX: Float; var minRatio: Float; var maxRatio: Float; var dampingBlend: Float }
    private struct LanczosDownParams { var scaleX: Float; var scaleY: Float }
    private struct HDRLabRenderParams {
        var exposureGain: Float; var blackFloor: Float; var shadowLift: Float
        var sigmoidContrast: Float; var sigmoidSkew: Float
        var agxPunch: Float; var agxHueRestore: Float
        var xdrHeadroom: Float; var ditherStrength: Float
        var toneMapper: UInt32; var hasFaceMask: UInt32; var faceLiftEV: Float
        var hasSkyMask: UInt32; var skyPullEV: Float
        var hasGuidedBase: UInt32
        var hasColorMatrix: UInt32
        var m00: Float; var m01: Float; var m02: Float
        var m10: Float; var m11: Float; var m12: Float
        var m20: Float; var m21: Float; var m22: Float
    }

    public init() {}

    public func process(
        engine: HDREngineProfile,
        toneMapperChoice: HDRToneMapperChoice,
        proRAWLocalToneMap: Double,
        frames: [LabFrame],
        isoEstimate: Double,
        isNightMode: Bool,
        faceBoxes: [FinalCamCore.NormalizedRect] = [],
        targetPortraitAspectRatio: Double? = nil,
        orientation: CGImagePropertyOrientation = .up,
        pinnedReferenceIndex: Int? = nil,
        useAISemanticFinishing: Bool = true,
        aiRouteReason: String? = nil,
        enableOpticalDeconv: Bool = false,
        supersample48To24: Bool = true,
        zeroArtificialSharpening: Bool = true,
        sourceProperties: [CFString: Any]? = nil
    ) -> LabResult? {
        guard !frames.isEmpty, MetalContext.shared != nil else { return nil }
        let resolvedTone = toneMapperChoice.resolved(for: engine)
        var stages: [String] = ["hdrlab:\(engine.shortLabel)", "tone:\(resolvedTone.rawValue)"]
        if let ar = aiRouteReason, !ar.isEmpty {
            stages.append("ai_route(\(ar))")
        }

        // === Path A: Single-frame Apple ProRAW Pure (adjustable localToneMapAmount + 48->24 MP Supersample + RL!) ===
        if engine == .appleProRAWPure, let rawData = frames.first?.loadData() {
            return processSingleProRAWPure(
                dngData: rawData,
                localToneMapAmount: Float(min(1.0, max(0.0, proRAWLocalToneMap))),
                toneMapper: resolvedTone,
                isNightMode: isNightMode,
                faceBoxes: faceBoxes,
                targetPortraitAspectRatio: targetPortraitAspectRatio,
                useAISemanticFinishing: useAISemanticFinishing,
                enableOpticalDeconv: enableOpticalDeconv,
                supersample48To24: supersample48To24,
                zeroArtificialSharpening: zeroArtificialSharpening,
                sourceProperties: sourceProperties,
                stages: &stages
            )
        }

        // === Path A2: ProRAW + -2.5 EV Highlight Rescue (2 sequential single-shot linear ProRAW DNGs!) ===
        if engine == .proRAWRescue {
            let dngs = frames.compactMap { f -> (data: Data, ev: Float, exp: Double?)? in
                guard let d = f.loadData() else { return nil }
                return (d, f.requestedEV, f.exifExposureProduct)
            }
            let sorted = dngs.sorted { $0.ev > $1.ev }
            if let primary = sorted.first {
                let rescue = sorted.count >= 2 ? sorted.last : nil
                if let res = processProRAWHighlightRescue(
                    primaryData: primary.data,
                    rescueData: rescue?.data,
                    rescueRequestedEV: rescue?.ev ?? -2.5,
                    toneMapper: resolvedTone,
                    isNightMode: isNightMode,
                    faceBoxes: faceBoxes,
                    targetPortraitAspectRatio: targetPortraitAspectRatio,
                    useAISemanticFinishing: useAISemanticFinishing,
                    sourceProperties: sourceProperties,
                    stages: &stages
                ) {
                    return res
                }
            }
        }

        // === Path B0: Wronski et al. (SIGGRAPH 2019) Handheld MFSR 1.5× Real Super-Resolution (NO demosaic!) ===
        if engine == .mfsrSuperRes15 {
            let bayerSources = frames.filter { $0.hasBayerSource }
            let availMB = Int64(os_proc_available_memory()) / (1024 * 1024)
            if bayerSources.count >= 2 && (availMB == 0 || availMB >= 950),
               let res = processMFSRSuperRes(
                   toneMapper: resolvedTone,
                   bayerSources: bayerSources,
                   isNightMode: isNightMode,
                   faceBoxes: faceBoxes,
                   orientation: orientation,
                   targetPortraitAspectRatio: targetPortraitAspectRatio,
                   pinnedReferenceIndex: pinnedReferenceIndex,
                   useAISemanticFinishing: useAISemanticFinishing,
                   sourceProperties: sourceProperties,
                   stages: &stages
               ) {
                return res
            }
            stages.append("mfsr_fallback_to_indigo_quad")
        }

        // === Path B: True Pre-Demosaic Bayer Quad Pipeline (14-bit/16-bit sensor samples, streamed 1-by-1!) ===
        let bayerSources = frames.filter { $0.hasBayerSource }
        let useBayerDomain = (bayerSources.count >= 2)
            && (engine == .mfsrSuperRes15 || engine == .indigoUltraStack || engine == .auraHDRBracket || engine == .googleHDRPlus || engine == .googleHDRPlusEnhanced || engine == .photonQuadMerge || engine == .hdrMergePoisson || engine == .ntireTierFusion || engine == .oppoXiaomiHybrid)

        if useBayerDomain,
           let res = processBayerQuadPipeline(
               engine: engine,
               toneMapper: resolvedTone,
               bayerSources: bayerSources,
               isoEstimate: isoEstimate,
               isNightMode: isNightMode,
               faceBoxes: faceBoxes,
               orientation: orientation,
               targetPortraitAspectRatio: targetPortraitAspectRatio,
               pinnedReferenceIndex: pinnedReferenceIndex,
               useAISemanticFinishing: useAISemanticFinishing,
               sourceProperties: sourceProperties,
               stages: &stages
           ) {
            return res
        }

        // === Path C: Extended-Linear Multi-Frame Fallback (for zoomed/0.5x/4x/Front non-Bayer lenses!) ===
        stages.append("linear_nonbayer_fallback")
        let maxFallbackFrames = (engine == .indigoUltraStack || engine == .mfsrSuperRes15) ? 6 : frames.count
        let selectedFrames = Array(frames.prefix(maxFallbackFrames))
        guard !selectedFrames.isEmpty else { return nil }
        return processLinearRGBFallback(
            engine: engine,
            toneMapper: resolvedTone,
            frames: selectedFrames,
            isNightMode: isNightMode,
            faceBoxes: faceBoxes,
            targetPortraitAspectRatio: targetPortraitAspectRatio,
            pinnedReferenceIndex: pinnedReferenceIndex,
            useAISemanticFinishing: useAISemanticFinishing,
            sourceProperties: sourceProperties,
            stages: &stages
        )
    }

    // MARK: - Path A: Apple ProRAW Pure

    private func processSingleProRAWPure(
        dngData: Data,
        localToneMapAmount: Float,
        toneMapper: HDRToneMapperChoice,
        isNightMode: Bool,
        faceBoxes: [FinalCamCore.NormalizedRect],
        targetPortraitAspectRatio: Double?,
        useAISemanticFinishing: Bool,
        enableOpticalDeconv: Bool,
        supersample48To24: Bool,
        zeroArtificialSharpening: Bool,
        sourceProperties: [CFString: Any]?,
        stages: inout [String]
    ) -> LabResult? {
        guard let metal = MetalContext.shared,
              let filter = CIRAWFilter(imageData: dngData, identifierHint: nil) else { return nil }
        filter.isDraftModeEnabled = false
        let useCustomLinear = (toneMapper != .appleNative) || (zeroArtificialSharpening && localToneMapAmount <= 0.15)
        filter.boostAmount = useCustomLinear ? 0.0 : min(1.0, max(0.0, localToneMapAmount + 0.25))
        if filter.isLocalToneMapSupported {
            filter.localToneMapAmount = useCustomLinear ? 0.0 : localToneMapAmount
        }
        if zeroArtificialSharpening {
            if filter.isLuminanceNoiseReductionSupported { filter.luminanceNoiseReductionAmount = 0.05 }
            if filter.isColorNoiseReductionSupported { filter.colorNoiseReductionAmount = 0.15 }
            if filter.isSharpnessSupported { filter.sharpnessAmount = 0.0 }
            stages.append("zero_sharpen_nr")
        }
        filter.extendedDynamicRangeAmount = useCustomLinear ? 0.0 : 1.5
        filter.isGamutMappingEnabled = true
        filter.isLensCorrectionEnabled = true
        guard let ciOut = filter.outputImage else { return nil }

        let ext = ciOut.extent.integral
        let w = max(1, Int(ext.width)), h = max(1, Int(ext.height))
        guard var tex = metal.makeTexture(width: w, height: h, pixelFormat: .rgba16Float, usage: [.shaderRead, .shaderWrite, .renderTarget]) else { return nil }
        let extP3 = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) ?? CGColorSpaceCreateDeviceRGB()
        let upright = ciOut
            .transformed(by: CGAffineTransform(translationX: -ext.minX, y: -ext.minY))
            .transformed(by: CGAffineTransform(scaleX: 1, y: -1).translatedBy(x: 0, y: -CGFloat(h)))
        metal.ciContext.render(upright, to: tex, commandBuffer: nil, bounds: CGRect(x: 0, y: 0, width: w, height: h), colorSpace: extP3)

        // Clean 48 MP -> 24 MP Lanczos-2 supersampling FIRST so optional RL Deconv runs at 24 MP (4x lower RAM!).
        let availMB = Int64(os_proc_available_memory()) / (1024 * 1024)
        let is48MP = max(w, h) >= 7000
        var curW = w, curH = h
        if supersample48To24 && is48MP,
           let pLan = try? metal.pipeline(named: "downsampleLanczos2") {
            let dw = Int((Double(curW) * 5712.0 / Double(max(curW, curH))).rounded())
            let dh = Int((Double(curH) * 5712.0 / Double(max(curW, curH))).rounded())
            if dw >= 2000, dh >= 2000,
               let out24 = metal.makeTexture(width: dw, height: dh, pixelFormat: .rgba16Float, usage: [.shaderRead, .shaderWrite]),
               let cmd = metal.commandQueue.makeCommandBuffer(),
               let e = cmd.makeComputeCommandEncoder() {
                var lp = LanczosDownParams(scaleX: Float(curW) / Float(dw), scaleY: Float(curH) / Float(dh))
                e.setComputePipelineState(pLan)
                e.setTexture(tex, index: 0); e.setTexture(out24, index: 1)
                e.setBytes(&lp, length: MemoryLayout<LanczosDownParams>.stride, index: 0)
                metal.dispatch(e, pipeline: pLan, width: dw, height: dh); e.endEncoding()
                cmd.commit(); cmd.waitUntilCompleted()
                if cmd.status == .completed && cmd.error == nil {
                    tex = out24
                    curW = dw; curH = dh
                    stages.append("supersample_48to24")
                }
            }
        }

        // Optional damped 2-iteration Richardson-Lucy optical deconvolution (ratio + symmetric P^T backprojection).
        let still48MP = max(curW, curH) >= 7000
        if enableOpticalDeconv && (!still48MP ? (availMB == 0 || availMB >= 950) : (availMB == 0 || availMB >= 1900)),
           let pRatio = try? metal.pipeline(named: "richardsonLucyRatio"),
           let pBack = try? metal.pipeline(named: "richardsonLucyBackproject"),
           let ratioTex = metal.makeTexture(width: curW, height: curH, pixelFormat: .rgba16Float, usage: [.shaderRead, .shaderWrite]),
           let estA = metal.makeTexture(width: curW, height: curH, pixelFormat: .rgba16Float, usage: [.shaderRead, .shaderWrite]),
           let estB = metal.makeTexture(width: curW, height: curH, pixelFormat: .rgba16Float, usage: [.shaderRead, .shaderWrite]) {
            var rlParams = RLDeconvParams(sigmaPX: 0.65, minRatio: 0.65, maxRatio: 1.55, dampingBlend: 0.72)
            var rlOK = true
            for iter in 0..<2 {
                let srcEst = (iter == 0) ? tex : estA
                let dstEst = (iter == 0) ? estA : estB
                if let cmd = metal.commandQueue.makeCommandBuffer() {
                    if let e = cmd.makeComputeCommandEncoder() {
                        e.setComputePipelineState(pRatio)
                        e.setTexture(tex, index: 0); e.setTexture(srcEst, index: 1); e.setTexture(ratioTex, index: 2)
                        e.setBytes(&rlParams, length: MemoryLayout<RLDeconvParams>.stride, index: 0)
                        metal.dispatch(e, pipeline: pRatio, width: curW, height: curH); e.endEncoding()
                    }
                    if let e = cmd.makeComputeCommandEncoder() {
                        e.setComputePipelineState(pBack)
                        e.setTexture(srcEst, index: 0); e.setTexture(ratioTex, index: 1); e.setTexture(dstEst, index: 2)
                        e.setBytes(&rlParams, length: MemoryLayout<RLDeconvParams>.stride, index: 0)
                        metal.dispatch(e, pipeline: pBack, width: curW, height: curH); e.endEncoding()
                    }
                    cmd.commit(); cmd.waitUntilCompleted()
                    if cmd.status != .completed || cmd.error != nil { rlOK = false; break }
                } else { rlOK = false; break }
            }
            if rlOK {
                tex = estB
                stages.append("rl_deconv_2x")
            }
        }

        stages.append(String(format: "proraw_ltm(%.2f,%@)", localToneMapAmount, useCustomLinear ? "linear" : "edr=1.5"))
        return finalizeRenderAndEncode(
            linearHDRTex: tex,
            toneMapper: toneMapper,
            isAppleBoosted: !useCustomLinear,
            isNightMode: isNightMode,
            faceBoxes: faceBoxes,
            targetPortraitAspectRatio: targetPortraitAspectRatio,
            xdrCapHint: 5.5,
            framesMerged: 1,
            framesRejected: 0,
            meanResidual: 0.0,
            usedTrueBayerDomain: false,
            useAISemanticFinishing: useAISemanticFinishing,
            sourceProperties: sourceProperties,
            stages: &stages
        )
    }

    // MARK: - Path B0: Wronski et al. (SIGGRAPH 2019) Handheld MFSR 1.5× (Direct Bayer Splat, Zero Demosaic!)

    private func processMFSRSuperRes(
        toneMapper: HDRToneMapperChoice,
        bayerSources: [LabFrame],
        isNightMode: Bool,
        faceBoxes: [FinalCamCore.NormalizedRect],
        orientation: CGImagePropertyOrientation,
        targetPortraitAspectRatio: Double?,
        pinnedReferenceIndex: Int?,
        useAISemanticFinishing: Bool,
        sourceProperties: [CFString: Any]?,
        stages: inout [String]
    ) -> LabResult? {
        guard let metal = MetalContext.shared,
              let pPack = try? metal.pipeline(named: "packBayerToQuadRGBA16F"),
              let pHot = try? metal.pipeline(named: "quadHotPixelSuppress"),
              let pTensor = try? metal.pipeline(named: "computeStructureTensorQuad"),
              let pSplat = try? metal.pipeline(named: "mfsrAnisotropicSplatAccum") else { return nil }

        let refIdx: Int = {
            if let pin = pinnedReferenceIndex, pin >= 0, pin < bayerSources.count { return pin }
            let minAbsEV = bayerSources.map { abs($0.requestedEV) }.min() ?? 0
            let candidates = bayerSources.indices.filter { abs(bayerSources[$0].requestedEV) <= minAbsEV + 0.35 }
            let pool = candidates.isEmpty ? Array(bayerSources.indices) : candidates
            var bestIdx = pool[pool.count / 2]
            var bestScore = -1.0
            let step = max(1, pool.count / 6)
            for k in stride(from: 0, to: pool.count, by: step) {
                let i = pool[k]
                autoreleasepool {
                    guard let bf = bayerSources[i].loadBayer() else { return }
                    let sw = 128, sh = max(24, Int((Double(sw) * Double(bf.height) / Double(max(1, bf.width))).rounded()))
                    var g = [Float](repeating: 0, count: sw * sh)
                    let invR = 1.0 / max(1.0, bf.whiteLevel - bf.blackLevel)
                    for y in 0..<sh {
                        let sy = min(bf.height - 1, (y * bf.height) / sh)
                        for x in 0..<sw {
                            let sx = min(bf.width - 1, (x * bf.width) / sw)
                            let v = max(0, min(1, (bf.floatPixels[sy * bf.width + sx] - bf.blackLevel) * invR))
                            g[y * sw + x] = pow(v, 1.0 / 2.2)
                        }
                    }
                    let sc = FrameAlignmentMath.sharpnessScore(g, width: sw, height: sh)
                    if sc > bestScore { bestScore = sc; bestIdx = i }
                }
            }
            return bestIdx
        }()
        guard let refLoaded = bayerSources[refIdx].loadBayer() else { return nil }
        let bw = refLoaded.width, bh = refLoaded.height
        let qw = bw / 2, qh = bh / 2
        let scaleF: Float = 1.5
        let ow = Int((Float(bw) * scaleF).rounded())
        let oh = Int((Float(bh) * scaleF).rounded())
        guard qw >= 32, qh >= 32, ow <= 6400, oh <= 6400 else { return nil }

        let patID: UInt32 = {
            switch refLoaded.pattern {
            case .rggb: return 0; case .bggr: return 1; case .grbg: return 2; case .gbrg: return 3
            }
        }()
        let refCamToP3 = refLoaded.camToDisplayP3
        let refBaselineEV = refLoaded.baselineExposureEV
        let refEVBias = bayerSources[refIdx].requestedEV
        let wbR = refLoaded.wbGainR, wbG = refLoaded.wbGainG, wbB = refLoaded.wbGainB

        func makeQuad(_ bf: BayerDNGReader.RawBayerFrame) -> MTLTexture? {
            guard bf.width == bw, bf.height == bh,
                  let rawTex = metal.makeR32FloatTexture(values: bf.floatPixels, width: bw, height: bh),
                  let packed = metal.makeTexture(width: qw, height: qh, pixelFormat: .rgba16Float, usage: [.shaderRead, .shaderWrite]),
                  let clean = metal.makeTexture(width: qw, height: qh, pixelFormat: .rgba16Float, usage: [.shaderRead, .shaderWrite]),
                  let cmd = metal.commandQueue.makeCommandBuffer() else { return nil }
            let bl4 = bf.blackLevel4.count == 4 ? SIMD4<Float>(bf.blackLevel4[0], bf.blackLevel4[1], bf.blackLevel4[2], bf.blackLevel4[3]) : SIMD4<Float>(repeating: bf.blackLevel)
            var pp = QuadPackParams(blackLevel4: bl4, invRange: 1.0 / max(1.0, bf.whiteLevel - bf.blackLevel), pattern: patID)
            if let e = cmd.makeComputeCommandEncoder() {
                e.setComputePipelineState(pPack)
                e.setTexture(rawTex, index: 0); e.setTexture(packed, index: 1)
                e.setBytes(&pp, length: MemoryLayout<QuadPackParams>.stride, index: 0)
                metal.dispatch(e, pipeline: pPack, width: qw, height: qh); e.endEncoding()
            }
            if let e = cmd.makeComputeCommandEncoder() {
                e.setComputePipelineState(pHot)
                e.setTexture(packed, index: 0); e.setTexture(clean, index: 1)
                metal.dispatch(e, pipeline: pHot, width: qw, height: qh); e.endEncoding()
            }
            cmd.commit(); cmd.waitUntilCompleted()
            guard cmd.status == .completed, cmd.error == nil else { return nil }
            return clean
        }

        func grayProxy(_ tex: MTLTexture, dstW: Int, dstH: Int) -> [Float] {
            var row = [Float16](repeating: 0, count: qw * 4)
            var out = [Float](repeating: 0, count: dstW * dstH)
            for y in 0..<dstH {
                let sy = min(qh - 1, Int((Float(y) + 0.5) * Float(qh) / Float(max(1, dstH))))
                row.withUnsafeMutableBytes { if let b = $0.baseAddress { tex.getBytes(b, bytesPerRow: qw * 8, from: MTLRegionMake2D(0, sy, qw, 1), mipmapLevel: 0) } }
                for x in 0..<dstW {
                    let sx = min(qw - 1, Int((Float(x) + 0.5) * Float(qw) / Float(max(1, dstW))))
                    let b = sx * 4
                    let l = 0.25 * (Float(row[b]) + Float(row[b + 1]) + Float(row[b + 2]) + Float(row[b + 3]))
                    out[y * dstW + x] = l.isFinite ? min(1.0, pow(max(0.0, l), 1.0 / 2.2)) : 0
                }
            }
            return out
        }

        guard let refQuad = makeQuad(refLoaded),
              let tensorTex = metal.makeTexture(width: qw, height: qh, pixelFormat: .rgba16Float, usage: [.shaderRead, .shaderWrite]),
              let accumRGB = metal.makeTexture(width: ow, height: oh, pixelFormat: .rgba16Float, usage: [.shaderRead, .shaderWrite]),
              let accumW = metal.makeTexture(width: ow, height: oh, pixelFormat: .rgba16Float, usage: [.shaderRead, .shaderWrite]) else { return nil }

        // Zero-initialize 27 MP RGBA16F running accumulators (`bytesPerRow: ow * 8`!).
        let zeroHalfRow = [UInt16](repeating: 0, count: ow * 4)
        for y in 0..<oh {
            zeroHalfRow.withUnsafeBytes { ptr in
                if let b = ptr.baseAddress {
                    accumRGB.replace(region: MTLRegionMake2D(0, y, ow, 1), mipmapLevel: 0, withBytes: b, bytesPerRow: ow * 8)
                    accumW.replace(region: MTLRegionMake2D(0, y, ow, 1), mipmapLevel: 0, withBytes: b, bytesPerRow: ow * 8)
                }
            }
        }

        guard let cmdTensor = metal.commandQueue.makeCommandBuffer(), let eTensor = cmdTensor.makeComputeCommandEncoder() else { return nil }
        eTensor.setComputePipelineState(pTensor)
        eTensor.setTexture(refQuad, index: 0); eTensor.setTexture(tensorTex, index: 1)
        metal.dispatch(eTensor, pipeline: pTensor, width: qw, height: qh); eTensor.endEncoding()
        cmdTensor.commit(); cmdTensor.waitUntilCompleted()
        guard cmdTensor.status == .completed, cmdTensor.error == nil else { return nil }

        let pw = 200, ph = max(24, Int((Float(pw) * Float(qh) / Float(max(1, qw))).rounded()))
        let scaleBX = Float(bw) / Float(max(1, pw))
        let scaleBY = Float(bh) / Float(max(1, ph))
        let rProxy = grayProxy(refQuad, dstW: pw, dstH: ph)

        // Precompute central 256×256 quad-resolution patch normalized to zero-mean/unit-variance (FC-BUG-0013).
        let patchW = min(256, qw - 16), patchH = min(256, qh - 16)
        let pOx = max(8, (qw - patchW) / 2), pOy = max(8, (qh - patchH) / 2)
        func extractQuadPatch(_ tex: MTLTexture) -> [Float] {
            var row = [Float16](repeating: 0, count: patchW * 4)
            var out = [Float](repeating: 0, count: patchW * patchH)
            var sum: Double = 0, sumSq: Double = 0
            for y in 0..<patchH {
                row.withUnsafeMutableBytes { if let b = $0.baseAddress { tex.getBytes(b, bytesPerRow: patchW * 8, from: MTLRegionMake2D(pOx, pOy + y, patchW, 1), mipmapLevel: 0) } }
                let off = y * patchW
                for x in 0..<patchW {
                    let b = x * 4
                    let l = 0.25 * (Float(row[b]) + Float(row[b + 1]) + Float(row[b + 2]) + Float(row[b + 3]))
                    let v = l.isFinite ? min(1.0, pow(max(0.0, l), 1.0 / 2.2)) : 0
                    out[off + x] = v
                    sum += Double(v); sumSq += Double(v) * Double(v)
                }
            }
            let n = Double(max(1, out.count))
            let mean = sum / n
            let std = max(1e-3, sqrt(max(0.0, sumSq / n - mean * mean)))
            let invStd = Float(1.0 / std), mF = Float(mean)
            for i in out.indices { out[i] = (out[i] - mF) * invStd }
            return out
        }
        let refPatch = (patchW >= 64 && patchH >= 64) ? extractQuadPatch(refQuad) : []
        func refineSubpixelShift(altQuad: MTLTexture, seedQuadDX: Float, seedQuadDY: Float) -> (dx: Float, dy: Float) {
            guard !refPatch.isEmpty else { return (seedQuadDX, seedQuadDY) }
            let altPatch = extractQuadPatch(altQuad)
            let bdx = Int(seedQuadDX.rounded()), bdy = Int(seedQuadDY.rounded())
            let rad = 3
            var grid = [[Double]](repeating: [Double](repeating: 1e9, count: 2 * rad + 1), count: 2 * rad + 1)
            var best = Double.greatestFiniteMagnitude
            var bestX = bdx, bestY = bdy
            for ry in -rad...rad {
                for rx in -rad...rad {
                    let dx = bdx + rx, dy = bdy + ry
                    var ssd = 0.0; var cnt = 0
                    for y in 4..<(patchH - 4) {
                        let sy = y + dy; guard sy >= 0 && sy < patchH else { continue }
                        let rRow = y * patchW; let aRow = sy * patchW
                        for x in 4..<(patchW - 4) {
                            let sx = x + dx; guard sx >= 0 && sx < patchW else { continue }
                            let d = Double(refPatch[rRow + x] - altPatch[aRow + sx])
                            ssd += d * d; cnt += 1
                        }
                    }
                    if cnt > 256 {
                        let mse = ssd / Double(cnt)
                        grid[ry + rad][rx + rad] = mse
                        if mse < best { best = mse; bestX = dx; bestY = dy }
                    }
                }
            }
            let gx = bestX - bdx + rad, gy = bestY - bdy + rad
            var subX: Float = 0, subY: Float = 0
            if gx > 0 && gx < 2 * rad {
                let d = 2.0 * (grid[gy][gx - 1] - 2.0 * grid[gy][gx] + grid[gy][gx + 1])
                if abs(d) > 1e-9 && grid[gy][gx - 1] < 1e8 && grid[gy][gx + 1] < 1e8 {
                    subX = Float(min(max((grid[gy][gx - 1] - grid[gy][gx + 1]) / d, -0.5), 0.5))
                }
            }
            if gy > 0 && gy < 2 * rad {
                let d = 2.0 * (grid[gy - 1][gx] - 2.0 * grid[gy][gx] + grid[gy + 1][gx])
                if abs(d) > 1e-9 && grid[gy - 1][gx] < 1e8 && grid[gy + 1][gx] < 1e8 {
                    subY = Float(min(max((grid[gy - 1][gx] - grid[gy + 1][gx]) / d, -0.5), 0.5))
                }
            }
            return (Float(bestX) + subX, Float(bestY) + subY)
        }

        func splatFrame(_ bf: BayerDNGReader.RawBayerFrame, dx: Float, dy: Float, isRef: Bool) -> Bool {
            guard bf.width == bw, bf.height == bh,
                  let rawTex = metal.makeR32FloatTexture(values: bf.floatPixels, width: bw, height: bh),
                  let cmd = metal.commandQueue.makeCommandBuffer(),
                  let e = cmd.makeComputeCommandEncoder() else { return false }
            var sp = MFSRSplatParams(
                scaleFactor: scaleF, shiftDX: dx, shiftDY: dy,
                wbR: wbR, wbG: wbG, wbB: wbB,
                blackLevel: bf.blackLevel, invRange: 1.0 / max(1.0, bf.whiteLevel - bf.blackLevel),
                pattern: patID, isReference: isRef ? 1 : 0
            )
            e.setComputePipelineState(pSplat)
            e.setTexture(rawTex, index: 0); e.setTexture(refQuad, index: 1); e.setTexture(tensorTex, index: 2)
            e.setTexture(accumRGB, index: 3); e.setTexture(accumW, index: 4)
            e.setBytes(&sp, length: MemoryLayout<MFSRSplatParams>.stride, index: 0)
            metal.dispatch(e, pipeline: pSplat, width: ow, height: oh); e.endEncoding()
            cmd.commit(); cmd.waitUntilCompleted()
            return cmd.status == .completed && cmd.error == nil
        }

        guard splatFrame(refLoaded, dx: 0, dy: 0, isRef: true) else { return nil }
        var merged = 1, rejected = 0
        var residuals: [Double] = []
        for idx in bayerSources.indices where idx != refIdx {
            autoreleasepool {
                guard let loaded = bayerSources[idx].loadBayer(),
                      let altQ = makeQuad(loaded) else { rejected += 1; return }
                let aProxy = grayProxy(altQ, dstW: pw, dstH: ph)
                let sh = TrueRadianceMath.estimateRigidShift(referenceGray: rProxy, targetGray: aProxy, width: pw, height: ph, maxShiftFraction: 0.03)
                residuals.append(Double(sh.residual))
                guard sh.accepted else { rejected += 1; return }
                let seedQDX = (sh.dx * scaleBX) * 0.5
                let seedQDY = (sh.dy * scaleBY) * 0.5
                let fineQ = refineSubpixelShift(altQuad: altQ, seedQuadDX: seedQDX, seedQuadDY: seedQDY)
                if splatFrame(loaded, dx: fineQ.dx * 2.0, dy: fineQ.dy * 2.0, isRef: false) {
                    merged += 1
                } else {
                    rejected += 1
                }
            }
        }

        let meanRes = residuals.isEmpty ? 0.0 : residuals.reduce(0, +) / Double(residuals.count)
        let sensorFaceBoxes = Self.unorientFaceBoxes(faceBoxes, for: orientation)
        stages.append("mfsr_1.5x_splat(\(merged)f,\(ow)x\(oh))")
        return finalizeRenderAndEncode(
            linearHDRTex: accumRGB,
            toneMapper: toneMapper,
            isAppleBoosted: false,
            isNightMode: isNightMode,
            faceBoxes: sensorFaceBoxes,
            targetPortraitAspectRatio: targetPortraitAspectRatio,
            xdrCapHint: 6.0,
            framesMerged: merged,
            framesRejected: rejected,
            meanResidual: meanRes,
            usedTrueBayerDomain: true,
            orientation: orientation,
            useAISemanticFinishing: useAISemanticFinishing,
            refFrameEVBias: refEVBias,
            dngBaselineEV: refBaselineEV,
            camToDisplayP3: refCamToP3,
            sourceProperties: sourceProperties,
            stages: &stages
        )
    }

    // MARK: - Path A2: ProRAW + -2.5 EV Highlight Rescue (Linear Clipped-Pixel max())

    private func processProRAWHighlightRescue(
        primaryData: Data,
        rescueData: Data?,
        rescueRequestedEV: Float,
        toneMapper: HDRToneMapperChoice,
        isNightMode: Bool,
        faceBoxes: [FinalCamCore.NormalizedRect],
        targetPortraitAspectRatio: Double?,
        useAISemanticFinishing: Bool,
        sourceProperties: [CFString: Any]?,
        stages: inout [String]
    ) -> LabResult? {
        guard let metal = MetalContext.shared,
              let pRescue = try? metal.pipeline(named: "proRAWHighlightRescueMerge") else { return nil }
        let tr = TrueRadianceHDREngine()
        let pIn = TrueRadianceHDREngine.InputFrame(data: primaryData, isDNG: true, requestedEV: 0.0)
        // Decode strictly linear (`boostAmount = 0, localToneMapAmount = 0, EDR = 0`) so shadows stay pure & clip >= 0.92 is real!
        guard let primDec = tr.decodeLinearFrame(pIn, maxLongEdge: 4032, useAppleToneMapForSingleShot: false, allowExpandToHDR: false) else { return nil }

        guard let rBytes = rescueData else {
            stages.append("proraw_rescue_single_fallback")
            return finalizeRenderAndEncode(
                linearHDRTex: primDec.texture, toneMapper: toneMapper, isAppleBoosted: false, isNightMode: isNightMode,
                faceBoxes: faceBoxes, targetPortraitAspectRatio: targetPortraitAspectRatio, xdrCapHint: 5.5,
                framesMerged: 1, framesRejected: 0, meanResidual: 0.0, usedTrueBayerDomain: false,
                useAISemanticFinishing: useAISemanticFinishing, sourceProperties: sourceProperties, stages: &stages
            )
        }
        let rIn = TrueRadianceHDREngine.InputFrame(data: rBytes, isDNG: true, requestedEV: rescueRequestedEV)
        guard let rescDec = tr.decodeLinearFrame(rIn, maxLongEdge: 4032, useAppleToneMapForSingleShot: false, allowExpandToHDR: false),
              rescDec.texture.width == primDec.texture.width,
              rescDec.texture.height == primDec.texture.height,
              let outTex = metal.makeTexture(width: primDec.texture.width, height: primDec.texture.height, pixelFormat: .rgba16Float, usage: [.shaderRead, .shaderWrite]) else {
            stages.append("proraw_rescue_mismatch_single")
            return finalizeRenderAndEncode(
                linearHDRTex: primDec.texture, toneMapper: toneMapper, isAppleBoosted: false, isNightMode: isNightMode,
                faceBoxes: faceBoxes, targetPortraitAspectRatio: targetPortraitAspectRatio, xdrCapHint: 5.5,
                framesMerged: 1, framesRejected: 0, meanResidual: 0.0, usedTrueBayerDomain: false,
                useAISemanticFinishing: useAISemanticFinishing, sourceProperties: sourceProperties, stages: &stages
            )
        }

        if let pe = primDec.exposureProduct, let re = rescDec.exposureProduct, pe > 0, re >= pe * 0.85 {
            stages.append("proraw_rescue_skipped_clamped_ev")
            return finalizeRenderAndEncode(
                linearHDRTex: primDec.texture, toneMapper: toneMapper, isAppleBoosted: false, isNightMode: isNightMode,
                faceBoxes: faceBoxes, targetPortraitAspectRatio: targetPortraitAspectRatio, xdrCapHint: 5.5,
                framesMerged: 1, framesRejected: 1, meanResidual: 0.0, usedTrueBayerDomain: false,
                useAISemanticFinishing: useAISemanticFinishing, sourceProperties: sourceProperties, stages: &stages
            )
        }

        let relExp: Float = {
            if let pe = primDec.exposureProduct, let re = rescDec.exposureProduct, pe > 0, re > 0 {
                return Float(max(0.03, min(0.95, re / pe)))
            }
            return Float(max(0.03, min(0.95, pow(2.0, Double(rescueRequestedEV)))))
        }()

        // Rigid global Sobel alignment between 0 EV ProRAW and -2.5 EV ProRAW rescue.
        let tw = primDec.texture.width, th = primDec.texture.height
        let pw = 200, ph = max(24, Int((Float(pw) * Float(th) / Float(max(1, tw))).rounded()))
        func lumaProxy(_ tex: MTLTexture) -> [Float] {
            var row = [Float16](repeating: 0, count: tw * 4)
            var out = [Float](repeating: 0, count: pw * ph)
            for y in 0..<ph {
                let sy = min(th - 1, Int((Float(y) + 0.5) * Float(th) / Float(max(1, ph))))
                row.withUnsafeMutableBytes { if let b = $0.baseAddress { tex.getBytes(b, bytesPerRow: tw * 8, from: MTLRegionMake2D(0, sy, tw, 1), mipmapLevel: 0) } }
                for x in 0..<pw {
                    let sx = min(tw - 1, Int((Float(x) + 0.5) * Float(tw) / Float(max(1, pw))))
                    let idx = sx * 4
                    let l = 0.2126 * Float(row[idx]) + 0.7152 * Float(row[idx + 1]) + 0.0722 * Float(row[idx + 2])
                    out[y * pw + x] = l.isFinite ? min(1.0, pow(max(0.0, l), 1.0 / 2.2)) : 0
                }
            }
            return out
        }
        let sh = TrueRadianceMath.estimateRigidShift(referenceGray: lumaProxy(primDec.texture), targetGray: lumaProxy(rescDec.texture), width: pw, height: ph, maxShiftFraction: 0.03)
        let dx = sh.accepted ? sh.dx * Float(tw) / Float(max(1, pw)) : 0
        let dy = sh.accepted ? sh.dy * Float(th) / Float(max(1, ph)) : 0

        if !sh.accepted {
            stages.append("proraw_rescue_rejected_motion")
            return finalizeRenderAndEncode(
                linearHDRTex: primDec.texture, toneMapper: toneMapper, isAppleBoosted: false, isNightMode: isNightMode,
                faceBoxes: faceBoxes, targetPortraitAspectRatio: targetPortraitAspectRatio, xdrCapHint: 5.5,
                framesMerged: 1, framesRejected: 1, meanResidual: Double(sh.residual), usedTrueBayerDomain: false,
                useAISemanticFinishing: useAISemanticFinishing, sourceProperties: sourceProperties, stages: &stages
            )
        }

        guard let cmd = metal.commandQueue.makeCommandBuffer(), let e = cmd.makeComputeCommandEncoder() else { return nil }
        var rp = ProRAWRescueParams(rescueExposureRatio: relExp, shiftDX: dx, shiftDY: dy, rampStart: 0.86, rampEnd: 0.94)
        e.setComputePipelineState(pRescue)
        e.setTexture(primDec.texture, index: 0); e.setTexture(rescDec.texture, index: 1); e.setTexture(outTex, index: 2)
        e.setBytes(&rp, length: MemoryLayout<ProRAWRescueParams>.stride, index: 0)
        metal.dispatch(e, pipeline: pRescue, width: tw, height: th); e.endEncoding()
        cmd.commit(); cmd.waitUntilCompleted()
        guard cmd.status == .completed, cmd.error == nil else { return nil }

        stages.append(String(format: "proraw_rescue_merge(e=%.2f)", relExp))
        return finalizeRenderAndEncode(
            linearHDRTex: outTex, toneMapper: toneMapper, isAppleBoosted: false, isNightMode: isNightMode,
            faceBoxes: faceBoxes, targetPortraitAspectRatio: targetPortraitAspectRatio, xdrCapHint: 6.5,
            framesMerged: 2, framesRejected: 0, meanResidual: Double(sh.residual), usedTrueBayerDomain: false,
            useAISemanticFinishing: useAISemanticFinishing, sourceProperties: sourceProperties, stages: &stages
        )
    }

    // MARK: - Path B: True Pre-Demosaic RGBA16F 2×2 Bayer Quad Pipeline (Disk-Streaming!)

    private func processBayerQuadPipeline(
        engine: HDREngineProfile,
        toneMapper: HDRToneMapperChoice,
        bayerSources: [LabFrame],
        isoEstimate: Double,
        isNightMode: Bool,
        faceBoxes: [FinalCamCore.NormalizedRect],
        orientation: CGImagePropertyOrientation,
        targetPortraitAspectRatio: Double?,
        pinnedReferenceIndex: Int?,
        useAISemanticFinishing: Bool,
        sourceProperties: [CFString: Any]?,
        stages: inout [String]
    ) -> LabResult? {
        guard let metal = MetalContext.shared,
              let pPack = try? metal.pipeline(named: "packBayerToQuadRGBA16F"),
              let pHot = try? metal.pipeline(named: "quadHotPixelSuppress"),
              let pTierAcc = try? metal.pipeline(named: "quadSameEVTierAccumulate"),
              let pTierRes = try? metal.pipeline(named: "quadSameEVTierResolve"),
              let pPoisAcc = try? metal.pipeline(named: "quadPoissonRadianceMerge"),
              let pPoisRes = try? metal.pipeline(named: "quadPoissonResolve"),
              let pUnpack = try? metal.pipeline(named: "quadUnpackToBayerR32"),
              let pDemG = try? metal.pipeline(named: "demosaicGreenPass"),
              let pDemC = try? metal.pipeline(named: "demosaicColorPass") else { return nil }

        let refIdx: Int = {
            if let pin = pinnedReferenceIndex, pin >= 0, pin < bayerSources.count { return pin }
            let minAbsEV = bayerSources.map { abs($0.requestedEV) }.min() ?? 0
            let candidates = bayerSources.indices.filter { abs(bayerSources[$0].requestedEV) <= minAbsEV + 0.35 }
            let pool = candidates.isEmpty ? Array(bayerSources.indices) : candidates
            var bestIdx = pool[pool.count / 2]
            var bestScore = -1.0
            let step = max(1, pool.count / 6)
            for k in stride(from: 0, to: pool.count, by: step) {
                let i = pool[k]
                autoreleasepool {
                    guard let bf = bayerSources[i].loadBayer() else { return }
                    let sw = 128, sh = max(24, Int((Double(sw) * Double(bf.height) / Double(max(1, bf.width))).rounded()))
                    var g = [Float](repeating: 0, count: sw * sh)
                    let invR = 1.0 / max(1.0, bf.whiteLevel - bf.blackLevel)
                    for y in 0..<sh {
                        let sy = min(bf.height - 1, (y * bf.height) / sh)
                        for x in 0..<sw {
                            let sx = min(bf.width - 1, (x * bf.width) / sw)
                            let v = max(0, min(1, (bf.floatPixels[sy * bf.width + sx] - bf.blackLevel) * invR))
                            g[y * sw + x] = pow(v, 1.0 / 2.2)
                        }
                    }
                    let sc = FrameAlignmentMath.sharpnessScore(g, width: sw, height: sh)
                    if sc > bestScore { bestScore = sc; bestIdx = i }
                }
            }
            return bestIdx
        }()
        // Load ONLY the reference metadata/frame first -> keeps peak RAM < 140 MB even for 16-frame Indigo stacks!
        guard let refFrame = bayerSources[refIdx].loadBayer() else { return nil }
        let bw = refFrame.width, bh = refFrame.height
        let qw = bw / 2, qh = bh / 2
        guard qw >= 32, qh >= 32 else { return nil }
        let refPattern = refFrame.pattern
        let wbR = refFrame.wbGainR, wbG = refFrame.wbGainG, wbB = refFrame.wbGainB
        let refCamToP3 = refFrame.camToDisplayP3
        let refBaselineEV = refFrame.baselineExposureEV
        let refEVBias = bayerSources[refIdx].requestedEV

        let patID: UInt32 = {
            switch refPattern {
            case .rggb: return 0; case .bggr: return 1; case .grbg: return 2; case .gbrg: return 3
            }
        }()

        func makePackedCleanQuad(_ bf: BayerDNGReader.RawBayerFrame) -> MTLTexture? {
            guard bf.width == bw, bf.height == bh,
                  let rawTex = metal.makeR32FloatTexture(values: bf.floatPixels, width: bw, height: bh),
                  let packed = metal.makeTexture(width: qw, height: qh, pixelFormat: .rgba16Float, usage: [.shaderRead, .shaderWrite]),
                  let clean = metal.makeTexture(width: qw, height: qh, pixelFormat: .rgba16Float, usage: [.shaderRead, .shaderWrite]),
                  let cmd = metal.commandQueue.makeCommandBuffer() else { return nil }
            let bl4 = bf.blackLevel4.count == 4 ? SIMD4<Float>(bf.blackLevel4[0], bf.blackLevel4[1], bf.blackLevel4[2], bf.blackLevel4[3]) : SIMD4<Float>(repeating: bf.blackLevel)
            var pp = QuadPackParams(blackLevel4: bl4, invRange: 1.0 / max(1.0, bf.whiteLevel - bf.blackLevel), pattern: patID)
            if let e = cmd.makeComputeCommandEncoder() {
                e.setComputePipelineState(pPack)
                e.setTexture(rawTex, index: 0); e.setTexture(packed, index: 1)
                e.setBytes(&pp, length: MemoryLayout<QuadPackParams>.stride, index: 0)
                metal.dispatch(e, pipeline: pPack, width: qw, height: qh); e.endEncoding()
            }
            if let e = cmd.makeComputeCommandEncoder() {
                e.setComputePipelineState(pHot)
                e.setTexture(packed, index: 0); e.setTexture(clean, index: 1)
                metal.dispatch(e, pipeline: pHot, width: qw, height: qh); e.endEncoding()
            }
            cmd.commit(); cmd.waitUntilCompleted()
            guard cmd.status == .completed, cmd.error == nil else { return nil }
            return clean
        }

        func zeroTex(_ tex: MTLTexture) {
            let zeroRow = [Float](repeating: 0, count: qw * 4)
            for y in 0..<qh {
                zeroRow.withUnsafeBytes { ptr in
                    if let base = ptr.baseAddress {
                        tex.replace(region: MTLRegionMake2D(0, y, qw, 1), mipmapLevel: 0, withBytes: base, bytesPerRow: qw * 16)
                    }
                }
            }
        }

        func quadGrayProxy(_ tex: MTLTexture, dstW: Int, dstH: Int) -> [Float] {
            var row = [Float16](repeating: 0, count: qw * 4)
            var out = [Float](repeating: 0, count: dstW * dstH)
            for y in 0..<dstH {
                let sy = min(qh - 1, Int((Float(y) + 0.5) * Float(qh) / Float(max(1, dstH))))
                row.withUnsafeMutableBytes { ptr in
                    if let base = ptr.baseAddress {
                        tex.getBytes(base, bytesPerRow: qw * 8, from: MTLRegionMake2D(0, sy, qw, 1), mipmapLevel: 0)
                    }
                }
                for x in 0..<dstW {
                    let sx = min(qw - 1, Int((Float(x) + 0.5) * Float(qw) / Float(max(1, dstW))))
                    let b = sx * 4
                    let l = 0.25 * (Float(row[b]) + Float(row[b + 1]) + Float(row[b + 2]) + Float(row[b + 3]))
                    out[y * dstW + x] = l.isFinite ? min(1.0, pow(max(0.0, l), 1.0 / 2.2)) : 0
                }
            }
            return out
        }

        let pw = 200
        let ph = max(24, Int((Float(pw) * Float(qh) / Float(max(1, qw))).rounded()))
        let scaleX = Float(qw) / Float(max(1, pw))
        let scaleY = Float(qh) / Float(max(1, ph))
        let refCapturedISO = refFrame.capturedISO.map(Double.init) ?? isoEstimate
        let noise = WienerNoiseModel.fromISO(refCapturedISO)

        let exposureProducts: [Float] = bayerSources.map { src in
            if let ep = src.exifExposureProduct, ep > 0 { return Float(ep) }
            if let ep = src.bayer?.exposureProduct, ep > 0 { return Float(ep) }
            if let u = src.bayerURL,
               let mData = try? Data(contentsOf: u.appendingPathExtension("bayer.json")),
               let m = try? JSONDecoder().decode(BayerDNGReader.SavedRawMeta.self, from: mData),
               let ep = m.exposureProduct, ep > 0 { return Float(ep) }
            return Float(pow(2.0, Double(src.requestedEV)))
        }
        let refExp = max(1e-6, exposureProducts[refIdx])

        // Helper: merges a same-EV subset of quad frames streaming 1 frame from disk at a time!
        func mergeSameEVTier(indices: [Int], preferredRef: Int? = nil) -> (tex: MTLTexture, merged: Int, rejected: Int, residuals: [Double])? {
            guard !indices.isEmpty else { return nil }
            let tierRefIdx: Int = (preferredRef.flatMap { indices.contains($0) ? $0 : nil }) ?? indices[0]
            guard let refLoaded = bayerSources[tierRefIdx].loadBayer(),
                  let refQ = makePackedCleanQuad(refLoaded) else { return nil }
            if indices.count == 1 { return (refQ, 1, 0, []) }
            guard let accS = metal.makeTexture(width: qw, height: qh, pixelFormat: .rgba32Float, usage: [.shaderRead, .shaderWrite]),
                  let accW = metal.makeTexture(width: qw, height: qh, pixelFormat: .r32Float, usage: [.shaderRead, .shaderWrite]),
                  let outQ = metal.makeTexture(width: qw, height: qh, pixelFormat: .rgba16Float, usage: [.shaderRead, .shaderWrite]) else { return nil }
            zeroTex(accS)
            let zeroR = [Float](repeating: 0, count: qw)
            for y in 0..<qh {
                zeroR.withUnsafeBytes { ptr in
                    if let base = ptr.baseAddress {
                        accW.replace(region: MTLRegionMake2D(0, y, qw, 1), mipmapLevel: 0, withBytes: base, bytesPerRow: qw * 4)
                    }
                }
            }
            let rProxy = quadGrayProxy(refQ, dstW: pw, dstH: ph)
            func runAcc(_ cur: MTLTexture, _ dx: Float, _ dy: Float, _ isRef: Bool) -> Bool {
                guard let cmd = metal.commandQueue.makeCommandBuffer(), let e = cmd.makeComputeCommandEncoder() else { return false }
                var tp = QuadTierAccumParams(
                    shiftDX: dx, shiftDY: dy,
                    shotAlpha: Float(noise.shotNoiseAlpha), readBeta: Float(noise.readNoiseBeta),
                    shrinkageC: 4.0, isReference: isRef ? 1 : 0
                )
                e.setComputePipelineState(pTierAcc)
                e.setTexture(refQ, index: 0); e.setTexture(cur, index: 1)
                e.setTexture(accS, index: 2); e.setTexture(accW, index: 3)
                e.setBytes(&tp, length: MemoryLayout<QuadTierAccumParams>.stride, index: 0)
                metal.dispatch(e, pipeline: pTierAcc, width: qw, height: qh); e.endEncoding()
                cmd.commit(); cmd.waitUntilCompleted()
                return cmd.status == .completed && cmd.error == nil
            }
            guard runAcc(refQ, 0, 0, true) else { return nil }
            var merged = 1, rej = 0
            var resList: [Double] = []
            for idx in indices where idx != tierRefIdx {
                autoreleasepool {
                    guard let loaded = bayerSources[idx].loadBayer(),
                          let altQ = makePackedCleanQuad(loaded) else { rej += 1; return }
                    let aProxy = quadGrayProxy(altQ, dstW: pw, dstH: ph)
                    let shift = TrueRadianceMath.estimateRigidShift(referenceGray: rProxy, targetGray: aProxy, width: pw, height: ph, maxShiftFraction: 0.03)
                    resList.append(Double(shift.residual))
                    guard shift.accepted else { rej += 1; return }
                    if runAcc(altQ, shift.dx * scaleX, shift.dy * scaleY, false) {
                        merged += 1
                    } else {
                        rej += 1
                    }
                }
            }
            guard let cmd = metal.commandQueue.makeCommandBuffer(), let e = cmd.makeComputeCommandEncoder() else { return nil }
            e.setComputePipelineState(pTierRes)
            e.setTexture(accS, index: 0); e.setTexture(accW, index: 1); e.setTexture(outQ, index: 2)
            metal.dispatch(e, pipeline: pTierRes, width: qw, height: qh); e.endEncoding()
            cmd.commit(); cmd.waitUntilCompleted()
            guard cmd.status == .completed, cmd.error == nil else { return nil }
            return (outQ, merged, rej, resList)
        }

        // === Engine-Specific Merging Topology ===
        let finalQuad: MTLTexture
        var totalMerged = 0
        var totalRejected = 0
        var allResiduals: [Double] = []
        var effectiveRefEVBias: Float = refEVBias
        let strictSelector: UInt32 = (engine == .hdrMergePoisson || engine == .auraHDRBracket) ? 1 : 0

        if engine == .ntireTierFusion {
            // Two-Stage NTIRE 2026 concept: merge same-EV frames inside each tier FIRST, then Poisson-fuse tiers!
            let tiers = HDRLabMath.groupExposureTiers(exposureProducts: exposureProducts, toleranceEV: 0.35)
            var tierOutputs: [(tex: MTLTexture, relExp: Float, meanAbsEV: Float)] = []
            for tier in tiers {
                let tierPref = tier.contains(refIdx) ? refIdx : nil
                guard let tRes = mergeSameEVTier(indices: tier, preferredRef: tierPref) else {
                    totalRejected += tier.count
                    continue
                }
                let meanE = tier.reduce(Float(0)) { $0 + exposureProducts[$1] } / Float(max(1, tier.count))
                let meanAbsEV = tier.reduce(Float(0)) { $0 + abs(bayerSources[$1].requestedEV) } / Float(max(1, tier.count))
                tierOutputs.append((tRes.tex, max(1e-4, meanE / refExp), meanAbsEV))
                totalMerged += tRes.merged; totalRejected += tRes.rejected; allResiduals.append(contentsOf: tRes.residuals)
            }
            stages.append("bayer_ntire_tiers(\(tierOutputs.count))")
            let nomIdx = tierOutputs.indices.min(by: { tierOutputs[$0].meanAbsEV < tierOutputs[$1].meanAbsEV }) ?? 0
            if !tierOutputs.isEmpty {
                effectiveRefEVBias = refEVBias + log2(max(1e-4, tierOutputs[nomIdx].relExp))
            }
            guard let fused = runPoissonAcrossQuads(
                items: tierOutputs.map { ($0.tex, $0.relExp) }, refItemIdx: nomIdx,
                strictMaxUnclipped: strictSelector,
                pPoisAcc: pPoisAcc, pPoisRes: pPoisRes, qw: qw, qh: qh, pw: pw, ph: ph,
                scaleX: scaleX, scaleY: scaleY, zeroTex: zeroTex, quadGrayProxy: quadGrayProxy,
                residuals: &allResiduals, rejected: &totalRejected
            ) else { return nil }
            finalQuad = fused
        } else if engine == .indigoUltraStack || engine == .googleHDRPlus || engine == .photonQuadMerge {
            // Pre-demosaic same-EV Wiener shrinkage quad merge (or mixed-EV Photon Poisson fallback)!
            let tiers = HDRLabMath.groupExposureTiers(exposureProducts: exposureProducts, toleranceEV: 0.35)
            if tiers.count <= 1 {
                guard let tRes = mergeSameEVTier(indices: Array(bayerSources.indices), preferredRef: refIdx) else { return nil }
                finalQuad = tRes.tex
                totalMerged = tRes.merged; totalRejected = tRes.rejected; allResiduals = tRes.residuals
                let tag: String
                switch engine {
                case .indigoUltraStack: tag = "bayer_indigo_stack(\(totalMerged)f)"
                case .photonQuadMerge: tag = "bayer_esd4d_quad(\(totalMerged)f)"
                default: tag = "bayer_hdrplus_wiener(\(totalMerged)f)"
                }
                stages.append(tag)
            } else {
                var tierOutputs: [(tex: MTLTexture, relExp: Float, meanAbsEV: Float)] = []
                for tier in tiers {
                    let tierPref = tier.contains(refIdx) ? refIdx : nil
                    guard let tRes = mergeSameEVTier(indices: tier, preferredRef: tierPref) else {
                        totalRejected += tier.count
                        continue
                    }
                    let meanE = tier.reduce(Float(0)) { $0 + exposureProducts[$1] } / Float(max(1, tier.count))
                    let meanAbsEV = tier.reduce(Float(0)) { $0 + abs(bayerSources[$1].requestedEV) } / Float(max(1, tier.count))
                    tierOutputs.append((tRes.tex, max(1e-4, meanE / refExp), meanAbsEV))
                    totalMerged += tRes.merged; totalRejected += tRes.rejected; allResiduals.append(contentsOf: tRes.residuals)
                }
                stages.append("bayer_quad_poisson(\(tierOutputs.count)t)")
                let nominalTierIdx = tierOutputs.indices.min(by: { tierOutputs[$0].meanAbsEV < tierOutputs[$1].meanAbsEV }) ?? 0
                if !tierOutputs.isEmpty {
                    effectiveRefEVBias = refEVBias + log2(max(1e-4, tierOutputs[nominalTierIdx].relExp))
                }
                guard let fused = runPoissonAcrossQuads(
                    items: tierOutputs.map { ($0.tex, $0.relExp) }, refItemIdx: nominalTierIdx, strictMaxUnclipped: 0,
                    pPoisAcc: pPoisAcc, pPoisRes: pPoisRes, qw: qw, qh: qh, pw: pw, ph: ph,
                    scaleX: scaleX, scaleY: scaleY, zeroTex: zeroTex, quadGrayProxy: quadGrayProxy,
                    residuals: &allResiduals, rejected: &totalRejected
                ) else { return nil }
                finalQuad = fused
            }
        } else {
            // AuraHDR Max Stops / Google HDR+ Enhanced / HDRMerge Poisson / Oppo-Xiaomi FusionLM:
            // Direct Poisson least-noisy unclipped radiance merge across all Bayer quads!
            var items: [(tex: MTLTexture, relExp: Float)] = []
            var mappedRefIdx: Int? = nil
            for idx in bayerSources.indices {
                autoreleasepool {
                    if let loaded = bayerSources[idx].loadBayer(), let q = makePackedCleanQuad(loaded) {
                        if idx == refIdx { mappedRefIdx = items.count }
                        items.append((q, max(1e-4, exposureProducts[idx] / refExp)))
                    } else {
                        totalRejected += 1
                    }
                }
            }
            let safeRefItemIdx = mappedRefIdx ?? (items.indices.min(by: { abs(log2(items[$0].relExp)) < abs(log2(items[$1].relExp)) }) ?? 0)
            if !items.isEmpty {
                effectiveRefEVBias = refEVBias + log2(max(1e-4, items[safeRefItemIdx].relExp))
            }
            guard let fused = runPoissonAcrossQuads(
                items: items,
                refItemIdx: safeRefItemIdx,
                strictMaxUnclipped: strictSelector,
                pPoisAcc: pPoisAcc, pPoisRes: pPoisRes, qw: qw, qh: qh, pw: pw, ph: ph,
                scaleX: scaleX, scaleY: scaleY, zeroTex: zeroTex, quadGrayProxy: quadGrayProxy,
                residuals: &allResiduals, rejected: &totalRejected
            ) else { return nil }
            finalQuad = fused
            totalMerged = max(1, items.count - totalRejected)
            let pTag: String
            switch engine {
            case .auraHDRBracket: pTag = "bayer_aurahdr_stops(\(totalMerged)f)"
            case .hdrMergePoisson: pTag = "bayer_poisson_strict(\(totalMerged)f)"
            default: pTag = "bayer_fusionlm(\(totalMerged)f)"
            }
            stages.append(pTag)
        }

        // === Single-Pass Unpack -> Demosaic.metal RCD Green + Color-Difference + WB! ===
        guard let bayerR32 = metal.makeTexture(width: bw, height: bh, pixelFormat: .r32Float, usage: [.shaderRead, .shaderWrite]),
              let greenTex = metal.makeTexture(width: bw, height: bh, pixelFormat: .r32Float, usage: [.shaderRead, .shaderWrite]),
              let linearRGBTex = metal.makeTexture(width: bw, height: bh, pixelFormat: .rgba16Float, usage: [.shaderRead, .shaderWrite]),
              let cmd = metal.commandQueue.makeCommandBuffer() else { return nil }
        var pp = QuadPackParams(blackLevel4: SIMD4<Float>(repeating: 0), invRange: 1, pattern: patID)
        var dp = DemosaicParams(width: UInt32(bw), height: UInt32(bh), pattern: patID, wbR: wbR, wbG: wbG, wbB: wbB)
        if let e = cmd.makeComputeCommandEncoder() {
            e.setComputePipelineState(pUnpack)
            e.setTexture(finalQuad, index: 0); e.setTexture(bayerR32, index: 1)
            e.setBytes(&pp, length: MemoryLayout<QuadPackParams>.stride, index: 0)
            metal.dispatch(e, pipeline: pUnpack, width: bw, height: bh); e.endEncoding()
        }
        if let e = cmd.makeComputeCommandEncoder() {
            e.setComputePipelineState(pDemG)
            e.setTexture(bayerR32, index: 0); e.setTexture(greenTex, index: 1)
            e.setBytes(&dp, length: MemoryLayout<DemosaicParams>.stride, index: 0)
            metal.dispatch(e, pipeline: pDemG, width: bw, height: bh); e.endEncoding()
        }
        if let e = cmd.makeComputeCommandEncoder() {
            e.setComputePipelineState(pDemC)
            e.setTexture(bayerR32, index: 0); e.setTexture(greenTex, index: 1); e.setTexture(linearRGBTex, index: 2)
            e.setBytes(&dp, length: MemoryLayout<DemosaicParams>.stride, index: 0)
            metal.dispatch(e, pipeline: pDemC, width: bw, height: bh); e.endEncoding()
        }
        cmd.commit(); cmd.waitUntilCompleted()
        guard cmd.status == .completed, cmd.error == nil else { return nil }

        stages.append("rcd_demosaic_1x")
        let xdrCap: Float = (engine == .oppoXiaomiHybrid || engine == .auraHDRBracket) ? 8.0 : 6.0
        let meanRes = allResiduals.isEmpty ? 0.0 : allResiduals.reduce(0, +) / Double(allResiduals.count)
        let sensorFaceBoxes = Self.unorientFaceBoxes(faceBoxes, for: orientation)
        return finalizeRenderAndEncode(
            linearHDRTex: linearRGBTex,
            toneMapper: toneMapper,
            isAppleBoosted: false,
            isNightMode: isNightMode,
            faceBoxes: sensorFaceBoxes,
            targetPortraitAspectRatio: targetPortraitAspectRatio,
            xdrCapHint: xdrCap,
            framesMerged: max(1, totalMerged),
            framesRejected: totalRejected,
            meanResidual: meanRes,
            usedTrueBayerDomain: true,
            orientation: orientation,
            useAISemanticFinishing: useAISemanticFinishing,
            refFrameEVBias: effectiveRefEVBias,
            dngBaselineEV: refBaselineEV,
            camToDisplayP3: refCamToP3,
            sourceProperties: sourceProperties,
            stages: &stages
        )
    }

    private func runPoissonAcrossQuads(
        items: [(tex: MTLTexture, relExp: Float)],
        refItemIdx: Int,
        strictMaxUnclipped: UInt32,
        isRGBATex: UInt32 = 0,
        pPoisAcc: MTLComputePipelineState,
        pPoisRes: MTLComputePipelineState,
        qw: Int, qh: Int, pw: Int, ph: Int,
        scaleX: Float, scaleY: Float,
        zeroTex: (MTLTexture) -> Void,
        quadGrayProxy: (MTLTexture, Int, Int) -> [Float],
        residuals: inout [Double],
        rejected: inout Int
    ) -> MTLTexture? {
        guard !items.isEmpty, let metal = MetalContext.shared else { return nil }
        if items.count == 1 { return items[0].tex }
        guard let accRad = metal.makeTexture(width: qw, height: qh, pixelFormat: .rgba32Float, usage: [.shaderRead, .shaderWrite]),
              let accEW = metal.makeTexture(width: qw, height: qh, pixelFormat: .rgba32Float, usage: [.shaderRead, .shaderWrite]),
              let minFB = metal.makeTexture(width: qw, height: qh, pixelFormat: .rgba32Float, usage: [.shaderRead, .shaderWrite]),
              let outQ = metal.makeTexture(width: qw, height: qh, pixelFormat: .rgba16Float, usage: [.shaderRead, .shaderWrite]) else { return nil }
        zeroTex(accRad); zeroTex(accEW); zeroTex(minFB)

        let refIdx = max(0, min(items.count - 1, refItemIdx))
        let refQ = items[refIdx].tex
        // Re-normalize strictly to refIdx so `ref` always represents exposureTime == 1.0 inside de-ghosting!
        let refItemRelE = max(1e-4, items[refIdx].relExp)
        let rProxy = quadGrayProxy(refQ, pw, ph)

        func runAcc(_ cur: MTLTexture, _ relExp: Float, _ dx: Float, _ dy: Float, _ isRef: Bool) -> Bool {
            guard let cmd = metal.commandQueue.makeCommandBuffer(), let e = cmd.makeComputeCommandEncoder() else { return false }
            var qp = QuadPoissonParams(
                exposureTime: max(1e-4, relExp / refItemRelE), shiftDX: dx, shiftDY: dy,
                satCeiling: 0.94, readFloor: 0.015, isReference: isRef ? 1 : 0,
                useStrictMaxUnclipped: strictMaxUnclipped,
                isRGBATex: isRGBATex
            )
            e.setComputePipelineState(pPoisAcc)
            e.setTexture(refQ, index: 0); e.setTexture(cur, index: 1)
            e.setTexture(accRad, index: 2); e.setTexture(accEW, index: 3); e.setTexture(minFB, index: 4)
            e.setBytes(&qp, length: MemoryLayout<QuadPoissonParams>.stride, index: 0)
            metal.dispatch(e, pipeline: pPoisAcc, width: qw, height: qh); e.endEncoding()
            cmd.commit(); cmd.waitUntilCompleted()
            return cmd.status == .completed && cmd.error == nil
        }

        guard runAcc(refQ, items[refIdx].relExp, 0, 0, true) else { return nil }
        for i in items.indices where i != refIdx {
            let aProxy = quadGrayProxy(items[i].tex, pw, ph)
            let sh = TrueRadianceMath.estimateRigidShift(referenceGray: rProxy, targetGray: aProxy, width: pw, height: ph, maxShiftFraction: 0.03)
            residuals.append(Double(sh.residual))
            guard sh.accepted else { rejected += 1; continue }
            if !runAcc(items[i].tex, items[i].relExp, sh.dx * scaleX, sh.dy * scaleY, false) {
                rejected += 1
            }
        }
        guard let cmd = metal.commandQueue.makeCommandBuffer(), let e = cmd.makeComputeCommandEncoder() else { return nil }
        e.setComputePipelineState(pPoisRes)
        e.setTexture(accRad, index: 0); e.setTexture(accEW, index: 1); e.setTexture(minFB, index: 2); e.setTexture(outQ, index: 3)
        metal.dispatch(e, pipeline: pPoisRes, width: qw, height: qh); e.endEncoding()
        cmd.commit(); cmd.waitUntilCompleted()
        guard cmd.status == .completed, cmd.error == nil else { return nil }
        return outQ
    }

    // MARK: - Path C: Extended-Linear Non-Bayer Fallback (0.5× / 4× / Front!)

    private func processLinearRGBFallback(
        engine: HDREngineProfile,
        toneMapper: HDRToneMapperChoice,
        frames: [LabFrame],
        isNightMode: Bool,
        faceBoxes: [FinalCamCore.NormalizedRect],
        targetPortraitAspectRatio: Double?,
        pinnedReferenceIndex: Int?,
        useAISemanticFinishing: Bool,
        sourceProperties: [CFString: Any]?,
        stages: inout [String]
    ) -> LabResult? {
        guard let metal = MetalContext.shared,
              let pPoisAcc = try? metal.pipeline(named: "quadPoissonRadianceMerge"),
              let pPoisRes = try? metal.pipeline(named: "quadPoissonResolve") else { return nil }
        let tr = TrueRadianceHDREngine()
        // Pick reference index BEFORE decoding so pinnedReferenceIndex stays exact & Path C streams 1 frame at a time!
        let refIdx: Int = {
            if let pin = pinnedReferenceIndex, pin >= 0, pin < frames.count { return pin }
            return frames.indices.min { abs(frames[$0].requestedEV) < abs(frames[$1].requestedEV) } ?? 0
        }()
        guard let refData = frames[refIdx].loadData(),
              let refDec = tr.decodeLinearFrame(
                  TrueRadianceHDREngine.InputFrame(data: refData, isDNG: frames[refIdx].isDNG, requestedEV: frames[refIdx].requestedEV, exifExposureProduct: frames[refIdx].exifExposureProduct),
                  maxLongEdge: 4032,
                  useAppleToneMapForSingleShot: false,
                  allowExpandToHDR: false
              ) else { return nil }
        let refTex = refDec.texture
        let qw = refTex.width, qh = refTex.height
        let refEVBias = frames[refIdx].requestedEV
        let refExp = max(1e-6, refDec.exposureProduct ?? 1.0)
        guard let accRad = metal.makeTexture(width: qw, height: qh, pixelFormat: .rgba32Float, usage: [.shaderRead, .shaderWrite]),
              let accEW = metal.makeTexture(width: qw, height: qh, pixelFormat: .rgba32Float, usage: [.shaderRead, .shaderWrite]),
              let minFB = metal.makeTexture(width: qw, height: qh, pixelFormat: .rgba32Float, usage: [.shaderRead, .shaderWrite]),
              let merged = metal.makeTexture(width: qw, height: qh, pixelFormat: .rgba16Float, usage: [.shaderRead, .shaderWrite]) else { return nil }
        let zr = [Float](repeating: 0, count: qw * 4)
        for y in 0..<qh {
            zr.withUnsafeBytes { if let b = $0.baseAddress {
                accRad.replace(region: MTLRegionMake2D(0, y, qw, 1), mipmapLevel: 0, withBytes: b, bytesPerRow: qw * 16)
                accEW.replace(region: MTLRegionMake2D(0, y, qw, 1), mipmapLevel: 0, withBytes: b, bytesPerRow: qw * 16)
                minFB.replace(region: MTLRegionMake2D(0, y, qw, 1), mipmapLevel: 0, withBytes: b, bytesPerRow: qw * 16)
            } }
        }
        let pw = 200, ph = max(24, Int((Float(pw) * Float(qh) / Float(max(1, qw))).rounded()))
        let scaleX = Float(qw) / Float(max(1, pw)), scaleY = Float(qh) / Float(max(1, ph))
        func lumaProxy(_ tex: MTLTexture) -> [Float] {
            var row = [Float16](repeating: 0, count: qw * 4)
            var out = [Float](repeating: 0, count: pw * ph)
            for y in 0..<ph {
                let sy = min(qh - 1, Int((Float(y) + 0.5) * Float(qh) / Float(max(1, ph))))
                row.withUnsafeMutableBytes { if let b = $0.baseAddress { tex.getBytes(b, bytesPerRow: qw * 8, from: MTLRegionMake2D(0, sy, qw, 1), mipmapLevel: 0) } }
                for x in 0..<pw {
                    let sx = min(qw - 1, Int((Float(x) + 0.5) * Float(qw) / Float(max(1, pw))))
                    let idx = sx * 4
                    let l = 0.2126 * Float(row[idx]) + 0.7152 * Float(row[idx + 1]) + 0.0722 * Float(row[idx + 2])
                    out[y * pw + x] = l.isFinite ? min(1.0, pow(max(0.0, l), 1.0 / 2.2)) : 0
                }
            }
            return out
        }
        let strictSel: UInt32 = (engine == .hdrMergePoisson || engine == .auraHDRBracket) ? 1 : 0
        func runStreamAcc(_ cur: MTLTexture, relExp: Float, dx: Float, dy: Float, isRef: Bool) -> Bool {
            guard let cmd = metal.commandQueue.makeCommandBuffer(), let e = cmd.makeComputeCommandEncoder() else { return false }
            var qp = QuadPoissonParams(
                exposureTime: max(1e-4, relExp), shiftDX: dx, shiftDY: dy,
                satCeiling: 0.94, readFloor: 0.015, isReference: isRef ? 1 : 0,
                useStrictMaxUnclipped: strictSel, isRGBATex: 1
            )
            e.setComputePipelineState(pPoisAcc)
            e.setTexture(refTex, index: 0); e.setTexture(cur, index: 1)
            e.setTexture(accRad, index: 2); e.setTexture(accEW, index: 3); e.setTexture(minFB, index: 4)
            e.setBytes(&qp, length: MemoryLayout<QuadPoissonParams>.stride, index: 0)
            metal.dispatch(e, pipeline: pPoisAcc, width: qw, height: qh); e.endEncoding()
            cmd.commit(); cmd.waitUntilCompleted()
            return cmd.status == .completed && cmd.error == nil
        }
        let rProxy = lumaProxy(refTex)
        guard runStreamAcc(refTex, relExp: 1.0, dx: 0, dy: 0, isRef: true) else { return nil }
        var resList: [Double] = [], rej = 0, mergedCount = 1
        for i in frames.indices where i != refIdx {
            autoreleasepool {
                guard let d = frames[i].loadData(),
                      let dec = tr.decodeLinearFrame(
                          TrueRadianceHDREngine.InputFrame(data: d, isDNG: frames[i].isDNG, requestedEV: frames[i].requestedEV, exifExposureProduct: frames[i].exifExposureProduct),
                          maxLongEdge: 4032,
                          useAppleToneMapForSingleShot: false,
                          allowExpandToHDR: false
                      ),
                      dec.texture.width == qw && dec.texture.height == qh else { rej += 1; return }
                let aProxy = lumaProxy(dec.texture)
                let sh = TrueRadianceMath.estimateRigidShift(referenceGray: rProxy, targetGray: aProxy, width: pw, height: ph, maxShiftFraction: 0.03)
                resList.append(Double(sh.residual))
                guard sh.accepted else { rej += 1; return }
                let fallbackExp = Double(pow(2.0, Double(frames[i].requestedEV - refEVBias))) * refExp
                let relE = Float(max(0.03, min(32.0, (dec.exposureProduct ?? fallbackExp) / refExp)))
                if runStreamAcc(dec.texture, relExp: relE, dx: sh.dx * scaleX, dy: sh.dy * scaleY, isRef: false) {
                    mergedCount += 1
                } else {
                    rej += 1
                }
            }
        }
        guard let cmdRes = metal.commandQueue.makeCommandBuffer(), let eRes = cmdRes.makeComputeCommandEncoder() else { return nil }
        eRes.setComputePipelineState(pPoisRes)
        eRes.setTexture(accRad, index: 0); eRes.setTexture(accEW, index: 1); eRes.setTexture(minFB, index: 2); eRes.setTexture(merged, index: 3)
        metal.dispatch(eRes, pipeline: pPoisRes, width: qw, height: qh); eRes.endEncoding()
        cmdRes.commit(); cmdRes.waitUntilCompleted()
        guard cmdRes.status == .completed, cmdRes.error == nil else { return nil }
        return finalizeRenderAndEncode(
            linearHDRTex: merged,
            toneMapper: toneMapper,
            isAppleBoosted: false,
            isNightMode: isNightMode,
            faceBoxes: faceBoxes,
            targetPortraitAspectRatio: targetPortraitAspectRatio,
            xdrCapHint: (engine == .oppoXiaomiHybrid || engine == .auraHDRBracket) ? 8.0 : 5.5,
            framesMerged: mergedCount,
            framesRejected: rej,
            meanResidual: resList.isEmpty ? 0.0 : resList.reduce(0, +) / Double(resList.count),
            usedTrueBayerDomain: false,
            useAISemanticFinishing: useAISemanticFinishing,
            refFrameEVBias: refEVBias,
            sourceProperties: sourceProperties,
            stages: &stages
        )
    }

    // MARK: - Dual Output Tone Mapper + Explicit ISO 21496-1 Gain Map Writer (Zero Silent Catch!)

    private struct GuidedBoxParams { var radius: Int32 }
    private struct GuidedCoeffParams { var epsilon: Float }

    private static func buildGuidedBaseLog(
        linearHDRTex: MTLTexture,
        camToDisplayP3: [Float]?,
        blackFloor: Float,
        metal: MetalContext
    ) -> MTLTexture? {
        let qw = max(16, linearHDRTex.width / 4)
        let qh = max(16, linearHDRTex.height / 4)
        guard let pExtract = try? metal.pipeline(named: "hdrLabLogLumaGuideExtract"),
              let pBoxH = try? metal.pipeline(named: "guidedBoxH"),
              let pBoxV = try? metal.pipeline(named: "guidedBoxV"),
              let pCoeff = try? metal.pipeline(named: "guidedCoeffs"),
              let pApply = try? metal.pipeline(named: "guidedApplyBase"),
              let gI = metal.makeTexture(width: qw, height: qh, pixelFormat: .r32Float),
              let gII = metal.makeTexture(width: qw, height: qh, pixelFormat: .r32Float),
              let tmp = metal.makeTexture(width: qw, height: qh, pixelFormat: .r32Float),
              let mI = metal.makeTexture(width: qw, height: qh, pixelFormat: .r32Float),
              let mII = metal.makeTexture(width: qw, height: qh, pixelFormat: .r32Float),
              let cA = metal.makeTexture(width: qw, height: qh, pixelFormat: .r32Float),
              let cB = metal.makeTexture(width: qw, height: qh, pixelFormat: .r32Float),
              let guidedBase = metal.makeTexture(width: qw, height: qh, pixelFormat: .r32Float),
              let cmd = metal.commandQueue.makeCommandBuffer() else { return nil }
        let hasCM = (camToDisplayP3?.count == 9)
        let cm = hasCM ? camToDisplayP3! : [1, 0, 0, 0, 1, 0, 0, 0, 1]
        var gp = HDRLabGuideParams(
            blackFloor: blackFloor,
            hasColorMatrix: hasCM ? 1 : 0,
            m00: cm[0], m01: cm[1], m02: cm[2],
            m10: cm[3], m11: cm[4], m12: cm[5],
            m20: cm[6], m21: cm[7], m22: cm[8]
        )
        if let e = cmd.makeComputeCommandEncoder() {
            e.setComputePipelineState(pExtract)
            e.setTexture(linearHDRTex, index: 0); e.setTexture(gI, index: 1); e.setTexture(gII, index: 2)
            e.setBytes(&gp, length: MemoryLayout<HDRLabGuideParams>.stride, index: 0)
            metal.dispatch(e, pipeline: pExtract, width: qw, height: qh); e.endEncoding()
        }
        var bp = GuidedBoxParams(radius: Int32(max(4, min(14, qw / 40))))
        func runBox(_ src: MTLTexture, _ dst: MTLTexture) {
            if let e = cmd.makeComputeCommandEncoder() {
                e.setComputePipelineState(pBoxH)
                e.setTexture(src, index: 0); e.setTexture(tmp, index: 1)
                e.setBytes(&bp, length: MemoryLayout<GuidedBoxParams>.stride, index: 0)
                metal.dispatch(e, pipeline: pBoxH, width: qw, height: qh); e.endEncoding()
            }
            if let e = cmd.makeComputeCommandEncoder() {
                e.setComputePipelineState(pBoxV)
                e.setTexture(tmp, index: 0); e.setTexture(dst, index: 1)
                e.setBytes(&bp, length: MemoryLayout<GuidedBoxParams>.stride, index: 0)
                metal.dispatch(e, pipeline: pBoxV, width: qw, height: qh); e.endEncoding()
            }
        }
        runBox(gI, mI); runBox(gII, mII)
        if let e = cmd.makeComputeCommandEncoder() {
            var cp = GuidedCoeffParams(epsilon: 0.08)
            e.setComputePipelineState(pCoeff)
            e.setTexture(mI, index: 0); e.setTexture(mII, index: 1)
            e.setTexture(cA, index: 2); e.setTexture(cB, index: 3)
            e.setBytes(&cp, length: MemoryLayout<GuidedCoeffParams>.stride, index: 0)
            metal.dispatch(e, pipeline: pCoeff, width: qw, height: qh); e.endEncoding()
        }
        runBox(cA, mI); runBox(cB, mII)
        if let e = cmd.makeComputeCommandEncoder() {
            e.setComputePipelineState(pApply)
            e.setTexture(gI, index: 0); e.setTexture(mI, index: 1); e.setTexture(mII, index: 2)
            e.setTexture(guidedBase, index: 3)
            metal.dispatch(e, pipeline: pApply, width: qw, height: qh); e.endEncoding()
        }
        cmd.commit(); cmd.waitUntilCompleted()
        guard cmd.status == .completed, cmd.error == nil else { return nil }
        return guidedBase
    }

    private func finalizeRenderAndEncode(
        linearHDRTex: MTLTexture,
        toneMapper: HDRToneMapperChoice,
        isAppleBoosted: Bool,
        isNightMode: Bool,
        faceBoxes: [FinalCamCore.NormalizedRect],
        targetPortraitAspectRatio: Double?,
        xdrCapHint: Float,
        framesMerged: Int,
        framesRejected: Int,
        meanResidual: Double,
        usedTrueBayerDomain: Bool,
        orientation: CGImagePropertyOrientation = .up,
        useAISemanticFinishing: Bool = true,
        refFrameEVBias: Float = 0.0,
        dngBaselineEV: Float = 0.0,
        camToDisplayP3: [Float]? = nil,
        sourceProperties: [CFString: Any]? = nil,
        stages: inout [String]
    ) -> LabResult? {
        guard let metal = MetalContext.shared,
              let pRender = try? metal.pipeline(named: "renderHDRLabDual") else { return nil }
        let w = linearHDRTex.width, h = linearHDRTex.height
        let hasCM = (camToDisplayP3?.count == 9)
        let cm = hasCM ? camToDisplayP3! : [1, 0, 0, 0, 1, 0, 0, 0, 1]
        let stats = Self.measureStats(from: linearHDRTex, camToDisplayP3: hasCM ? cm : nil)

        let exposureGain = HDRLabMath.computeLabExposureGain(
            p50: stats.p50,
            refFrameEVBias: refFrameEVBias,
            dngBaselineEV: dngBaselineEV,
            isAppleBoosted: isAppleBoosted,
            isNightMode: isNightMode
        )
        let blackFloor: Float = isAppleBoosted ? 0.0 : min(0.004, stats.p01 * 0.45)

        // === Layer 3: Lightweight AI-Guided Semantic Masks (<= 256 px, < 2 MB RAM, zero hallucination!) ===
        var fmArr: [Float]? = nil
        var fmW = 256, fmH = max(64, Int((Double(fmW) * Double(h) / Double(max(1, w))).rounded()))
        var skyArr: [Float]? = nil
        var skyW = 256, skyH = fmH
        if useAISemanticFinishing && !isAppleBoosted,
           let thumbCG = Self.makeTinyPreviewCGImage(fromLinearTex: linearHDRTex, exposureGain: exposureGain, camToDisplayP3: hasCM ? cm : nil, orientation: orientation, maxLongEdge: 256) {
            let masks = SemanticSceneMaskBuilder.build(from: thumbCG, hintedFaceBoxes: [], targetWidth: 256)
            if let fm = masks.faceMask {
                let mapped = Self.unorientMask(fm, width: masks.width, height: masks.height, for: orientation)
                fmArr = mapped.pixels; fmW = mapped.width; fmH = mapped.height
            }
            if let sm = masks.skyMask {
                let mapped = Self.unorientMask(sm, width: masks.width, height: masks.height, for: orientation)
                skyArr = mapped.pixels; skyW = mapped.width; skyH = mapped.height
            }
            stages.append(String(format: "ai_mask(f=%d,sky=%.0f%%)", masks.faceCount, masks.skyCoverage * 100.0))
        }
        // Union live viewfinder faceBoxes with Vision 256 px faceMask so backlit secondary faces aren't missed (FC-BUG-0094).
        if let liveFM = TrueRadianceHDREngine.makeFeatheredFaceMask(faceBoxes: faceBoxes, width: fmW, height: fmH) {
            if var existing = fmArr, existing.count == liveFM.count {
                for i in existing.indices { existing[i] = max(existing[i], liveFM[i]) }
                fmArr = existing
            } else {
                fmArr = liveFM
            }
        }
        // Note: `dngBaselineEV` is intentionally 0.0 on CIRAWFilter-decoded paths (ProRAW Pure, Rescue, Path C)
        // because CIRAWFilter automatically applies DNG `BaselineExposure` internally; BayerDNGReader paths pass it explicitly.
        let guidedBaseTex = isAppleBoosted ? nil : Self.buildGuidedBaseLog(linearHDRTex: linearHDRTex, camToDisplayP3: hasCM ? cm : nil, blackFloor: blackFloor, metal: metal)
        if guidedBaseTex != nil { stages.append("guided_base") }
        guard let fmTex = fmArr.flatMap({ metal.makeR32FloatTexture(values: $0, width: fmW, height: fmH) })
                ?? metal.makeConstantMaskTexture(value: 0, width: 4, height: 4),
              let skyTex = skyArr.flatMap({ metal.makeR32FloatTexture(values: $0, width: skyW, height: skyH) })
                ?? metal.makeConstantMaskTexture(value: 0, width: 4, height: 4),
              let gBaseBind = guidedBaseTex ?? metal.makeConstantMaskTexture(value: 0, width: 4, height: 4),
              let sdrTex = metal.makeTexture(width: w, height: h, pixelFormat: .rgba16Float, usage: [.shaderRead, .shaderWrite]),
              let hdrTex = metal.makeTexture(width: w, height: h, pixelFormat: .rgba16Float, usage: [.shaderRead, .shaderWrite]),
              let cmd = metal.commandQueue.makeCommandBuffer(),
              let e = cmd.makeComputeCommandEncoder() else { return nil }

        let tmIdx: UInt32 = {
            switch toneMapper {
            case .agxHDR60, .auto: return 0
            case .logLogisticSigmoid: return 1
            case .appleNative: return 2
            case .crispFilmic: return 3
            }
        }()
        let xdrCap = min(xdrCapHint, max(2.0, stats.whiteRef * exposureGain * 1.1))
        var rp = HDRLabRenderParams(
            exposureGain: exposureGain, blackFloor: blackFloor,
            shadowLift: isAppleBoosted ? 0.0 : (isNightMode ? 0.72 : 0.55),
            sigmoidContrast: 1.22, sigmoidSkew: 0.90,
            agxPunch: 1.06, agxHueRestore: 0.60,
            xdrHeadroom: xdrCap, ditherStrength: 0.90,
            toneMapper: tmIdx, hasFaceMask: fmArr != nil ? 1 : 0,
            faceLiftEV: (isAppleBoosted || fmArr == nil) ? 0.0 : (isNightMode ? 0.85 : 0.65),
            hasSkyMask: skyArr != nil ? 1 : 0,
            skyPullEV: (isAppleBoosted || skyArr == nil) ? 0.0 : 0.35,
            hasGuidedBase: guidedBaseTex != nil ? 1 : 0,
            hasColorMatrix: hasCM ? 1 : 0,
            m00: cm[0], m01: cm[1], m02: cm[2],
            m10: cm[3], m11: cm[4], m12: cm[5],
            m20: cm[6], m21: cm[7], m22: cm[8]
        )
        e.setComputePipelineState(pRender)
        e.setTexture(linearHDRTex, index: 0); e.setTexture(fmTex, index: 1)
        e.setTexture(sdrTex, index: 2); e.setTexture(hdrTex, index: 3)
        e.setTexture(skyTex, index: 4); e.setTexture(gBaseBind, index: 5)
        e.setBytes(&rp, length: MemoryLayout<HDRLabRenderParams>.stride, index: 0)
        metal.dispatch(e, pipeline: pRender, width: w, height: h); e.endEncoding()
        cmd.commit(); cmd.waitUntilCompleted()
        guard cmd.status == .completed, cmd.error == nil else { return nil }

        guard var sdrCG = Self.makeDisplayP3CGImage(fromOETFTex: sdrTex) else { return nil }
        let p3 = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        let extP3 = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) ?? p3
        var hdrCI = CIImage(mtlTexture: hdrTex, options: [.colorSpace: extP3])?
            .transformed(by: CGAffineTransform(scaleX: 1, y: -1).translatedBy(x: 0, y: -CGFloat(h)))

        // Rotate raw Bayer sensor orientation upright when needed!
        if orientation != .up {
            let sdrOriented = CIImage(cgImage: sdrCG).oriented(orientation)
            let oe = sdrOriented.extent.integral
            let sNorm = sdrOriented.transformed(by: CGAffineTransform(translationX: -oe.minX, y: -oe.minY))
            if let rotCG = metal.ciContext.createCGImage(sNorm, from: CGRect(x: 0, y: 0, width: oe.width, height: oe.height), format: .RGBA8, colorSpace: p3) {
                sdrCG = rotCG
                hdrCI = hdrCI?.oriented(orientation).transformed(by: CGAffineTransform(translationX: -oe.minX, y: -oe.minY))
                stages.append("rot(\(orientation.rawValue))")
            }
        }

        if let ratio = targetPortraitAspectRatio {
            let origH = sdrCG.height
            let cropped = MetadataPreservationManager.cropToAspectRatio(sdrCG, portraitRatio: ratio)
            if cropped.width != sdrCG.width || cropped.height != sdrCG.height {
                let cx = ((sdrCG.width - cropped.width) / 2) & ~1
                let cy = ((origH - cropped.height) / 2) & ~1
                let ciY = CGFloat(origH - cy - cropped.height)
                let rect = CGRect(x: CGFloat(cx), y: ciY, width: CGFloat(cropped.width), height: CGFloat(cropped.height))
                sdrCG = cropped
                hdrCI = hdrCI?.cropped(to: rect).transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
            }
        }

        // === Write Adaptive HDR HEIC (Clean CGImage-backed SDR + sanitized EXIF/GPS + Extended-Linear HDR Gain Map!) ===
        // ZERO silent catch: exact error string recorded in Diagnostics & appliedStages!
        let cleanProps = MetadataPreservationManager.sanitizedCIProperties(
            from: sourceProperties,
            pixelWidth: sdrCG.width,
            pixelHeight: sdrCG.height
        )
        var finalHEIC: Data? = nil
        var isoOK = false
        var gmErrText: String? = nil
        if #available(iOS 18.0, *), let hCI = hdrCI {
            let cleanSDRCI = CIImage(cgImage: sdrCG).settingProperties(cleanProps)
            let tmpURL = FileManager.default.temporaryDirectory.appendingPathComponent("FinalCam_LabHDR_\(UUID().uuidString).heic")
            defer { try? FileManager.default.removeItem(at: tmpURL) }
            let opts: [CIImageRepresentationOption: Any] = [
                .hdrImage: hCI,
                .hdrGainMapAsRGB: true,
                CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.94
            ]
            do {
                try metal.ciContext.writeHEIFRepresentation(of: cleanSDRCI, to: tmpURL, format: .RGBA8, colorSpace: p3, options: opts)
                let d = try Data(contentsOf: tmpURL)
                if !d.isEmpty {
                    finalHEIC = d
                    let aux = MetadataPreservationManager.inspectAuxiliaryData(in: d)
                    isoOK = (aux?.hasHDRGainMap ?? false) || (aux?.hasISOGainMap ?? false)
                }
            } catch {
                gmErrText = error.localizedDescription
            }
        }
        if finalHEIC == nil {
            finalHEIC = MetadataPreservationManager.encodeHEIC(cgImage: sdrCG, quality: 0.95, baseProperties: cleanProps, stripSpatialAux: true)
        }
        guard let encoded = finalHEIC else { return nil }

        if let gmErr = gmErrText {
            Task { @MainActor in
                CameraDiagnostics.shared.log(category: .hdrMerge, severity: .warning, message: "ISO 21496-1 Gain Map write failed: \(gmErr)")
            }
        }
        let gmTag = isoOK ? "isoGM=1" : (gmErrText != nil ? "isoGM=0(\(gmErrText!.prefix(40)))" : "isoGM=0")
        let cmTag = hasCM ? ",cm=1" : ""
        stages.append(String(format: "hdrlab_out(g=%.2f,w=%.1f,p50=%.2f,xdr=%.1fx,%@%@)", exposureGain, stats.whiteRef, stats.p50, xdrCap, gmTag, cmTag))

        return LabResult(
            sdrImage: sdrCG,
            encodedHEIC: encoded,
            hasISOGainMap: isoOK,
            framesMerged: framesMerged,
            framesRejected: framesRejected,
            meanResidual: meanResidual,
            usedTrueBayerDomain: usedTrueBayerDomain,
            appliedStages: stages
        )
    }

    private static func measureStats(from tex: MTLTexture, camToDisplayP3: [Float]? = nil) -> (whiteRef: Float, p01: Float, p50: Float) {
        let w = tex.width, h = tex.height
        guard w >= 8, h >= 8 else { return (1.0, 0.0, 0.18) }
        let sy = max(1, h / 64), sx = max(1, w / 64)
        var row = [Float16](repeating: 0, count: w * 4)
        var samples: [Float] = []
        let useCM = (camToDisplayP3?.count == 9)
        let m = camToDisplayP3 ?? []
        var y = 0
        while y < h {
            row.withUnsafeMutableBytes { if let b = $0.baseAddress { tex.getBytes(b, bytesPerRow: w * 8, from: MTLRegionMake2D(0, y, w, 1), mipmapLevel: 0) } }
            var x = 0
            while x < w {
                let i = x * 4
                var r = max(0, Float(row[i]))
                var g = max(0, Float(row[i + 1]))
                var bl = max(0, Float(row[i + 2]))
                if useCM {
                    let mr = m[0] * r + m[1] * g + m[2] * bl
                    let mg = m[3] * r + m[4] * g + m[5] * bl
                    let mb = m[6] * r + m[7] * g + m[8] * bl
                    r = max(0, mr); g = max(0, mg); bl = max(0, mb)
                }
                let l = 0.2126 * r + 0.7152 * g + 0.0722 * bl
                if l.isFinite { samples.append(min(32.0, l)) }
                x += sx
            }
            y += sy
        }
        guard samples.count >= 64 else { return (1.0, 0.0, 0.18) }
        samples.sort()
        return (
            max(0.90, min(32.0, samples[min(samples.count - 1, Int(Float(samples.count - 1) * 0.999))])),
            samples[min(samples.count - 1, Int(Float(samples.count - 1) * 0.01))],
            samples[samples.count / 2]
        )
    }

    private static func makeDisplayP3CGImage(fromOETFTex tex: MTLTexture) -> CGImage? {
        let w = tex.width, h = tex.height
        var row = [Float16](repeating: 0, count: w * 4)
        var bytes = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h {
            row.withUnsafeMutableBytes { if let b = $0.baseAddress { tex.getBytes(b, bytesPerRow: w * 8, from: MTLRegionMake2D(0, y, w, 1), mipmapLevel: 0) } }
            let off = y * w * 4
            for x in 0..<w {
                let s = x * 4, d = off + x * 4
                let r = Float(row[s]), g = Float(row[s + 1]), b = Float(row[s + 2])
                bytes[d] = UInt8(min(255, max(0, ((r.isFinite ? r : 0) * 255.0).rounded())))
                bytes[d + 1] = UInt8(min(255, max(0, ((g.isFinite ? g : 0) * 255.0).rounded())))
                bytes[d + 2] = UInt8(min(255, max(0, ((b.isFinite ? b : 0) * 255.0).rounded())))
                bytes[d + 3] = 255
            }
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let space = CGColorSpace(name: CGColorSpace.displayP3) else { return nil }
        return CGImage(
            width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: w * 4, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }

    /// Maps upright normalized face rects `[0,1]` (top-left origin) back into unrotated raw sensor
    /// coordinates so `renderHDRLabDual` lifts faces accurately before upright rotation.
    private static func unorientFaceBoxes(
        _ boxes: [FinalCamCore.NormalizedRect],
        for orientation: CGImagePropertyOrientation
    ) -> [FinalCamCore.NormalizedRect] {
        guard orientation != .up else { return boxes }
        return boxes.map { r in
            let x = r.x, y = r.y, w = r.width, h = r.height
            switch orientation {
            case .right: // 90 CW: ux = 1 - sy, uy = sx -> sx = uy, sy = 1 - ux
                return FinalCamCore.NormalizedRect(x: y, y: 1.0 - (x + w), width: h, height: w)
            case .left: // 90 CCW: ux = sy, uy = 1 - sx -> sx = 1 - uy, sy = ux
                return FinalCamCore.NormalizedRect(x: 1.0 - (y + h), y: x, width: h, height: w)
            case .down: // 180 deg
                return FinalCamCore.NormalizedRect(x: 1.0 - (x + w), y: 1.0 - (y + h), width: w, height: h)
            default:
                return r
            }
        }
    }

    /// Generates a tiny upright `<= 256 px` sRGB-ish preview from linear HDR float texture for Vision AI mask inference.
    private static func makeTinyPreviewCGImage(
        fromLinearTex tex: MTLTexture,
        exposureGain: Float,
        camToDisplayP3: [Float]?,
        orientation: CGImagePropertyOrientation,
        maxLongEdge: Int
    ) -> CGImage? {
        let sw = tex.width, sh = tex.height
        guard sw >= 8, sh >= 8 else { return nil }
        let scale = Double(maxLongEdge) / Double(max(sw, sh))
        let dw = max(16, Int((Double(sw) * min(1.0, scale)).rounded()))
        let dh = max(16, Int((Double(sh) * min(1.0, scale)).rounded()))
        var row = [Float16](repeating: 0, count: sw * 4)
        var bytes = [UInt8](repeating: 255, count: dw * dh * 4)
        for y in 0..<dh {
            let sy = min(sh - 1, Int((Double(y) + 0.5) * Double(sh) / Double(dh)))
            row.withUnsafeMutableBytes { if let b = $0.baseAddress { tex.getBytes(b, bytesPerRow: sw * 8, from: MTLRegionMake2D(0, sy, sw, 1), mipmapLevel: 0) } }
            for x in 0..<dw {
                let sx = min(sw - 1, Int((Double(x) + 0.5) * Double(sw) / Double(dw)))
                let i = sx * 4, o = (y * dw + x) * 4
                var lr = max(0.0, Float(row[i]))
                var lg = max(0.0, Float(row[i + 1]))
                var lb = max(0.0, Float(row[i + 2]))
                if let m = camToDisplayP3, m.count == 9 {
                    let mr = m[0] * lr + m[1] * lg + m[2] * lb
                    let mg = m[3] * lr + m[4] * lg + m[5] * lb
                    let mb = m[6] * lr + m[7] * lg + m[8] * lb
                    lr = max(0.0, mr); lg = max(0.0, mg); lb = max(0.0, mb)
                }
                let r = min(1.0, max(0.0, lr * exposureGain))
                let g = min(1.0, max(0.0, lg * exposureGain))
                let b = min(1.0, max(0.0, lb * exposureGain))
                bytes[o] = UInt8((pow(r.isFinite ? r : 0, 1.0 / 2.2) * 255.0).rounded())
                bytes[o + 1] = UInt8((pow(g.isFinite ? g : 0, 1.0 / 2.2) * 255.0).rounded())
                bytes[o + 2] = UInt8((pow(b.isFinite ? b : 0, 1.0 / 2.2) * 255.0).rounded())
                bytes[o + 3] = 255
            }
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let p3 = CGColorSpace(name: CGColorSpace.displayP3),
              let rawCG = CGImage(
                  width: dw, height: dh, bitsPerComponent: 8, bitsPerPixel: 32,
                  bytesPerRow: dw * 4, space: p3,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
              ) else { return nil }
        guard orientation != .up, let ctx = MetalContext.shared?.ciContext else { return rawCG }
        let oriCI = CIImage(cgImage: rawCG).oriented(orientation)
        let ext = oriCI.extent.integral
        let norm = oriCI.transformed(by: CGAffineTransform(translationX: -ext.minX, y: -ext.minY))
        return ctx.createCGImage(norm, from: CGRect(x: 0, y: 0, width: ext.width, height: ext.height), format: .RGBA8, colorSpace: p3)
    }

    /// Maps an upright `[0,1]` float mask back into unrotated raw sensor orientation for `renderHDRLabDual`.
    private static func unorientMask(
        _ src: [Float],
        width: Int,
        height: Int,
        for orientation: CGImagePropertyOrientation
    ) -> (pixels: [Float], width: Int, height: Int) {
        guard orientation != .up, width > 0, height > 0, src.count == width * height else { return (src, width, height) }
        switch orientation {
        case .right:
            let nw = height, nh = width
            var dst = [Float](repeating: 0, count: nw * nh)
            for sy in 0..<nh {
                for sx in 0..<nw {
                    let ux = min(width - 1, max(0, width - 1 - sy))
                    let uy = min(height - 1, max(0, sx))
                    dst[sy * nw + sx] = src[uy * width + ux]
                }
            }
            return (dst, nw, nh)
        case .left:
            let nw = height, nh = width
            var dst = [Float](repeating: 0, count: nw * nh)
            for sy in 0..<nh {
                for sx in 0..<nw {
                    let ux = min(width - 1, max(0, sy))
                    let uy = min(height - 1, max(0, height - 1 - sx))
                    dst[sy * nw + sx] = src[uy * width + ux]
                }
            }
            return (dst, nw, nh)
        case .down:
            return (src.reversed(), width, height)
        default:
            return (src, width, height)
        }
    }
}
