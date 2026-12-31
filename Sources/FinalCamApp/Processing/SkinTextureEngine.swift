import CoreGraphics
import FinalCamCore
import Foundation
import Metal

/// FinalCam's independent GPU skin smoothing, texture, detail preservation, and film grain engine (v6).
/// Runs the separable Fast Guided Filter on a **normalized ~1200 px proxy resolution** so
/// 1200 px editor preview and 48 MP full-res export match **100% identically** in visual smoothing
/// radius, while preserving hue via multiplicative luminance ratio scaling in `SkinTexture.metal`.
public final class SkinTextureEngine: Sendable {
    private struct BoxBlurParams {
        var radius: Int32
    }

    private struct GuidedCoeffParams {
        var epsilon: Float
    }

    private struct Params {
        var smoothing: Float
        var textureAdjust: Float
        var fineDetailPreservation: Float
        var skinDetailRecovery: Float
        var naturalSkinTone: Float
        var filmGrainIntensity: Float
        var grainSeed: UInt32
    }

    public init() {}

    public func apply(
        to input: MTLTexture,
        skinMask: [Float],
        maskWidth: Int,
        maskHeight: Int,
        recipe: EditRecipe
    ) -> MTLTexture? {
        let w = input.width
        let h = input.height
        // Normalized proxy size ensures identical visual pore/blemish scale at 1200 px preview AND 48 MP export!
        let proxyLong = min(1200, max(w, h))
        let scale = Double(proxyLong) / Double(max(1, max(w, h)))
        let pw = max(32, Int((Double(w) * scale).rounded()))
        let ph = max(32, Int((Double(h) * scale).rounded()))

        guard let metal = MetalContext.shared,
              let pipeExtract = try? metal.pipeline(named: "extractLumaAndSquare"),
              let pipeBoxH = try? metal.pipeline(named: "boxFilterHorizontalR32"),
              let pipeBoxV = try? metal.pipeline(named: "boxFilterVerticalR32"),
              let pipeCoeff = try? metal.pipeline(named: "guidedFilterCoeffs"),
              let pipeApply = try? metal.pipeline(named: "guidedFilterApply"),
              let pipeSkin = try? metal.pipeline(named: "applyThreeBandSkinAndGrain"),
              let lumaTex = metal.makeTexture(width: pw, height: ph, pixelFormat: .r32Float),
              let lumaSqTex = metal.makeTexture(width: pw, height: ph, pixelFormat: .r32Float),
              let scratch1 = metal.makeTexture(width: pw, height: ph, pixelFormat: .r32Float),
              let scratch2 = metal.makeTexture(width: pw, height: ph, pixelFormat: .r32Float),
              let meanI = metal.makeTexture(width: pw, height: ph, pixelFormat: .r32Float),
              let meanII = metal.makeTexture(width: pw, height: ph, pixelFormat: .r32Float),
              let coeffA = metal.makeTexture(width: pw, height: ph, pixelFormat: .r32Float),
              let coeffB = metal.makeTexture(width: pw, height: ph, pixelFormat: .r32Float),
              let poreBase = metal.makeTexture(width: pw, height: ph, pixelFormat: .r32Float, usage: [.shaderRead, .shaderWrite]),
              let blemishBase = metal.makeTexture(width: pw, height: ph, pixelFormat: .r32Float, usage: [.shaderRead, .shaderWrite]),
              let outTex = metal.makeTexture(width: w, height: h, pixelFormat: .rgba16Float),
              let cmd = metal.commandQueue.makeCommandBuffer() else {
            return nil
        }

        // Upload skin mask directly at proxy/mask dimensions (GPU bilinear sampler handles full-res smoothly!).
        let safeMW = max(1, maskWidth)
        let safeMH = max(1, maskHeight)
        let maskBuf = skinMask.count >= safeMW * safeMH ? skinMask : [Float](repeating: 0, count: safeMW * safeMH)
        guard let maskTex = metal.makeR32FloatTexture(values: maskBuf, width: safeMW, height: safeMH) else {
            return nil
        }

        // Proxy-normalized radii: matches ~0.22% and ~1.10% of image long edge identically in portrait & landscape!
        let rPore = Int32(max(2, min(6, Int((Double(proxyLong) * 0.0022).rounded()))))
        let rBlemish = Int32(max(6, min(20, Int((Double(proxyLong) * 0.0110).rounded()))))
        let meanBTarget = meanII

        if let enc = cmd.makeComputeCommandEncoder() {
            enc.setComputePipelineState(pipeExtract)
            enc.setTexture(input, index: 0)
            enc.setTexture(lumaTex, index: 1)
            enc.setTexture(lumaSqTex, index: 2)
            metal.dispatch(enc, pipeline: pipeExtract, width: pw, height: ph)
            enc.endEncoding()
        }

        func runGuided(radius: Int32, epsilon: Float, dst: MTLTexture) {
            var bp = BoxBlurParams(radius: radius)
            var cp = GuidedCoeffParams(epsilon: epsilon)

            func boxBlur(_ src: MTLTexture, _ out: MTLTexture, _ tmp: MTLTexture) {
                if let e = cmd.makeComputeCommandEncoder() {
                    e.setComputePipelineState(pipeBoxH)
                    e.setTexture(src, index: 0)
                    e.setTexture(tmp, index: 1)
                    e.setBytes(&bp, length: MemoryLayout<BoxBlurParams>.stride, index: 0)
                    metal.dispatch(e, pipeline: pipeBoxH, width: pw, height: ph)
                    e.endEncoding()
                }
                if let e = cmd.makeComputeCommandEncoder() {
                    e.setComputePipelineState(pipeBoxV)
                    e.setTexture(tmp, index: 0)
                    e.setTexture(out, index: 1)
                    e.setBytes(&bp, length: MemoryLayout<BoxBlurParams>.stride, index: 0)
                    metal.dispatch(e, pipeline: pipeBoxV, width: pw, height: ph)
                    e.endEncoding()
                }
            }

            boxBlur(lumaTex, meanI, scratch1)
            boxBlur(lumaSqTex, meanII, scratch1)

            if let e = cmd.makeComputeCommandEncoder() {
                e.setComputePipelineState(pipeCoeff)
                e.setTexture(meanI, index: 0)
                e.setTexture(meanII, index: 1)
                e.setTexture(coeffA, index: 2)
                e.setTexture(coeffB, index: 3)
                e.setBytes(&cp, length: MemoryLayout<GuidedCoeffParams>.stride, index: 0)
                metal.dispatch(e, pipeline: pipeCoeff, width: pw, height: ph)
                e.endEncoding()
            }

            boxBlur(coeffA, scratch2, scratch1)
            boxBlur(coeffB, meanBTarget, scratch1)

            if let e = cmd.makeComputeCommandEncoder() {
                e.setComputePipelineState(pipeApply)
                e.setTexture(lumaTex, index: 0)
                e.setTexture(scratch2, index: 1)
                e.setTexture(meanBTarget, index: 2)
                e.setTexture(dst, index: 3)
                metal.dispatch(e, pipeline: pipeApply, width: pw, height: ph)
                e.endEncoding()
            }
        }

        runGuided(radius: rPore, epsilon: 0.0022, dst: poreBase)
        runGuided(radius: rBlemish, epsilon: 0.0120, dst: blemishBase)

        if let enc = cmd.makeComputeCommandEncoder() {
            var params = Params(
                smoothing: Float(recipe.skinSmoothing),
                textureAdjust: Float(recipe.textureAdjust),
                fineDetailPreservation: Float(recipe.fineDetailPreservation),
                skinDetailRecovery: Float(recipe.skinDetailRecovery),
                naturalSkinTone: Float(recipe.naturalSkinTone),
                filmGrainIntensity: Float(recipe.filmGrainIntensity),
                grainSeed: UInt32(truncatingIfNeeded: recipe.filmGrainSeed)
            )
            enc.setComputePipelineState(pipeSkin)
            enc.setTexture(input, index: 0)
            enc.setTexture(poreBase, index: 1)
            enc.setTexture(blemishBase, index: 2)
            enc.setTexture(maskTex, index: 3)
            enc.setTexture(outTex, index: 4)
            enc.setBytes(&params, length: MemoryLayout<Params>.stride, index: 0)
            metal.dispatch(enc, pipeline: pipeSkin, width: w, height: h)
            enc.endEncoding()
        }

        cmd.commit()
        cmd.waitUntilCompleted()
        guard cmd.status == .completed, cmd.error == nil else { return nil }
        return outTex
    }
}
