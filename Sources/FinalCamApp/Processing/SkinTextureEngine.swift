import CoreGraphics
import FinalCamCore
import Foundation
import Metal

/// FinalCam's independent GPU skin smoothing, texture, detail preservation, and film grain engine.
/// Uses 3-band edge-preserving frequency separation inside a feature-excluded skin mask so
/// eyes, eyebrows, eyelashes, lips, teeth, hair, and background ALWAYS retain original sharpness.
public final class SkinTextureEngine: Sendable {
    private struct Params {
        var smoothing: Float
        var textureAdjust: Float
        var fineDetailPreservation: Float
        var skinDetailRecovery: Float
        var naturalSkinTone: Float
        var filmGrainIntensity: Float
        var grainSeed: UInt32
        var radiusPore: UInt32
        var radiusBlemish: UInt32
    }

    public init() {}

    public func apply(
        to input: MTLTexture,
        skinMask: [Float],
        maskWidth: Int,
        maskHeight: Int,
        recipe: EditRecipe
    ) -> MTLTexture? {
        guard let metal = MetalContext.shared,
              let pipeline = try? metal.pipeline(named: "applyFrequencySeparationSkin"),
              let outTex = metal.makeTexture(width: input.width, height: input.height, pixelFormat: .rgba32Float),
              let cmd = metal.commandQueue.makeCommandBuffer(),
              let enc = cmd.makeComputeCommandEncoder() else {
            return nil
        }

        // Upsample mask if needed so Metal texture matches input dimensions exactly.
        let sizedMask: [Float]
        if maskWidth == input.width && maskHeight == input.height && skinMask.count >= input.width * input.height {
            sizedMask = skinMask
        } else {
            sizedMask = resampleMaskBilinear(skinMask, srcW: maskWidth, srcH: maskHeight, dstW: input.width, dstH: input.height)
        }
        guard let maskTex = metal.makeR32FloatTexture(values: sizedMask, width: input.width, height: input.height) else {
            return nil
        }

        let rPore = UInt32(max(1, min(3, input.width / 480)))
        let rBlemish = UInt32(max(2, min(6, input.width / 160)))

        var params = Params(
            smoothing: Float(recipe.skinSmoothing),
            textureAdjust: Float(recipe.textureAdjust),
            fineDetailPreservation: Float(recipe.fineDetailPreservation),
            skinDetailRecovery: Float(recipe.skinDetailRecovery),
            naturalSkinTone: Float(recipe.naturalSkinTone),
            filmGrainIntensity: Float(recipe.filmGrainIntensity),
            grainSeed: UInt32(truncatingIfNeeded: recipe.filmGrainSeed),
            radiusPore: rPore,
            radiusBlemish: rBlemish
        )

        enc.setComputePipelineState(pipeline)
        enc.setTexture(input, index: 0)
        enc.setTexture(maskTex, index: 1)
        enc.setTexture(outTex, index: 2)
        enc.setBytes(&params, length: MemoryLayout<Params>.stride, index: 0)
        metal.dispatch(enc, pipeline: pipeline, width: input.width, height: input.height)
        enc.endEncoding()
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
