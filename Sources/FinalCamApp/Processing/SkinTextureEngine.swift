import CoreGraphics
import FinalCamCore
import Foundation
import Metal

/// FinalCam's independent GPU skin smoothing, texture, detail preservation, and film grain engine.
/// Executes O(N) multi-pass separable Fast Guided Filters (`SkinTexture.metal`) at resolution-scaled
/// radii so real blemishes smooth cleanly while pores, eyes, brows, lashes, lips, teeth, hair,
/// glasses, and background retain authentic sharpness.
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
        guard let metal = MetalContext.shared,
              let pipeExtract = try? metal.pipeline(named: "extractLumaAndSquare"),
              let pipeBoxH = try? metal.pipeline(named: "boxFilterHorizontalR32"),
              let pipeBoxV = try? metal.pipeline(named: "boxFilterVerticalR32"),
              let pipeCoeff = try? metal.pipeline(named: "guidedFilterCoeffs"),
              let pipeApply = try? metal.pipeline(named: "guidedFilterApply"),
              let pipeSkin = try? metal.pipeline(named: "applyThreeBandSkinAndGrain"),
              let lumaTex = metal.makeTexture(width: w, height: h, pixelFormat: .r32Float),
              let lumaSqTex = metal.makeTexture(width: w, height: h, pixelFormat: .r32Float),
              let scratch1 = metal.makeTexture(width: w, height: h, pixelFormat: .r32Float),
              let scratch2 = metal.makeTexture(width: w, height: h, pixelFormat: .r32Float),
              let meanI = metal.makeTexture(width: w, height: h, pixelFormat: .r32Float),
              let meanII = metal.makeTexture(width: w, height: h, pixelFormat: .r32Float),
              let coeffA = metal.makeTexture(width: w, height: h, pixelFormat: .r32Float),
              let coeffB = metal.makeTexture(width: w, height: h, pixelFormat: .r32Float),
              let poreBase = metal.makeTexture(width: w, height: h, pixelFormat: .r32Float),
              let blemishBase = metal.makeTexture(width: w, height: h, pixelFormat: .r32Float),
              let outTex = metal.makeTexture(width: w, height: h, pixelFormat: .rgba32Float),
              let cmd = metal.commandQueue.makeCommandBuffer() else {
            return nil
        }

        let sizedMask: [Float]
        if maskWidth == w && maskHeight == h && skinMask.count >= w * h {
            sizedMask = skinMask
        } else {
            sizedMask = resampleMaskBilinear(skinMask, srcW: maskWidth, srcH: maskHeight, dstW: w, dstH: h)
        }
        guard let maskTex = metal.makeR32FloatTexture(values: sizedMask, width: w, height: h) else {
            return nil
        }

        // Resolution-scaled guided filter radii: authentic pore vs blemish separation at 1–48 MP.
        let rPore = Int32(max(2, min(6, Int((Double(w) * 0.0022).rounded()))))
        let rBlemish = Int32(max(6, min(22, Int((Double(w) * 0.0110).rounded()))))
        let meanBTarget = meanII

        // Step 1: Extract I and I^2
        if let enc = cmd.makeComputeCommandEncoder() {
            enc.setComputePipelineState(pipeExtract)
            enc.setTexture(input, index: 0)
            enc.setTexture(lumaTex, index: 1)
            enc.setTexture(lumaSqTex, index: 2)
            metal.dispatch(enc, pipeline: pipeExtract, width: w, height: h)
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
                    metal.dispatch(e, pipeline: pipeBoxH, width: w, height: h)
                    e.endEncoding()
                }
                if let e = cmd.makeComputeCommandEncoder() {
                    e.setComputePipelineState(pipeBoxV)
                    e.setTexture(tmp, index: 0)
                    e.setTexture(out, index: 1)
                    e.setBytes(&bp, length: MemoryLayout<BoxBlurParams>.stride, index: 0)
                    metal.dispatch(e, pipeline: pipeBoxV, width: w, height: h)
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
                metal.dispatch(e, pipeline: pipeCoeff, width: w, height: h)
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
                metal.dispatch(e, pipeline: pipeApply, width: w, height: h)
                e.endEncoding()
            }
        }

        runGuided(radius: rPore, epsilon: 0.0022, dst: poreBase)
        runGuided(radius: rBlemish, epsilon: 0.0120, dst: blemishBase)

        // Step 4: Combine 3 frequency bands + chroma evenness + seeded film grain.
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
        return outTex
    }

    private func resampleMaskBilinear(_ src: [Float], srcW: Int, srcH: Int, dstW: Int, dstH: Int) -> [Float] {
        guard srcW > 0, srcH > 0, src.count >= srcW * srcH else {
            return [Float](repeating: 0, count: dstW * dstH)
        }
        var out = [Float](repeating: 0, count: dstW * dstH)
        for y in 0..<dstH {
            let fy = (Float(y) + 0.5) * Float(srcH) / Float(max(1, dstH)) - 0.5
            let y0 = max(0, min(srcH - 1, Int(floor(fy))))
            let y1 = max(0, min(srcH - 1, y0 + 1))
            let wy = max(0, min(1, fy - Float(y0)))
            for x in 0..<dstW {
                let fx = (Float(x) + 0.5) * Float(srcW) / Float(max(1, dstW)) - 0.5
                let x0 = max(0, min(srcW - 1, Int(floor(fx))))
                let x1 = max(0, min(srcW - 1, x0 + 1))
                let wx = max(0, min(1, fx - Float(x0)))
                let top = src[y0 * srcW + x0] * (1 - wx) + src[y0 * srcW + x1] * wx
                let bot = src[y1 * srcW + x0] * (1 - wx) + src[y1 * srcW + x1] * wx
                out[y * dstW + x] = top * (1 - wy) + bot * wy
            }
        }
        return out
    }
}
