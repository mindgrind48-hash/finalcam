import Foundation
import Metal

/// GPU wrapper for `ToneMapping.metal` (`applyMertensLocalFusion` + `applyBalancedToneMap`).
public final class ToneMappingEngine: Sendable {
    private struct Params {
        var exposureEV: Float
        var highlightWhitePoint: Float
        var highlightRecovery: Float
        var shadowLift: Float
        var contrast: Float
        var vibrance: Float
        var faceLiftEV: Float
        var hdrBalance: Float
        var hasFaceMask: UInt32
    }

    public init() {}

    public func applyMertensLocalFusion(input: MTLTexture, strength: Double) -> MTLTexture? {
        guard strength > 0.001,
              let metal = MetalContext.shared,
              let pipeline = try? metal.pipeline(named: "applyMertensLocalFusion"),
              let outTex = metal.makeTexture(width: input.width, height: input.height, pixelFormat: .rgba16Float),
              let cmd = metal.commandQueue.makeCommandBuffer(),
              let enc = cmd.makeComputeCommandEncoder() else {
            return nil
        }

        var amt = Float(min(max(strength, 0.0), 1.0))
        enc.setComputePipelineState(pipeline)
        enc.setTexture(input, index: 0)
        enc.setTexture(outTex, index: 1)
        enc.setBytes(&amt, length: MemoryLayout<Float>.stride, index: 0)
        metal.dispatch(enc, pipeline: pipeline, width: input.width, height: input.height)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        guard cmd.status == .completed, cmd.error == nil else { return nil }
        return outTex
    }

    public func applyToneMap(
        input: MTLTexture,
        faceMask: MTLTexture?,
        exposureEV: Double,
        highlightRecovery: Double,
        shadowLift: Double,
        hdrBalance: Double,
        contrast: Double,
        vibrance: Double,
        faceLiftEV: Double = 0.0,
        whitePoint: Double = 4.5
    ) -> MTLTexture? {
        guard let metal = MetalContext.shared,
              let pipeline = try? metal.pipeline(named: "applyBalancedToneMap"),
              let outTex = metal.makeTexture(width: input.width, height: input.height, pixelFormat: .rgba16Float),
              let cmd = metal.commandQueue.makeCommandBuffer(),
              let enc = cmd.makeComputeCommandEncoder() else {
            return nil
        }

        let maskTex = faceMask ?? metal.makeConstantMaskTexture(value: 0, width: 1, height: 1)
        guard let safeMask = maskTex else { return nil }

        var params = Params(
            exposureEV: Float(exposureEV),
            highlightWhitePoint: Float(whitePoint),
            highlightRecovery: Float(highlightRecovery),
            shadowLift: Float(shadowLift),
            contrast: Float(contrast),
            vibrance: Float(vibrance),
            faceLiftEV: Float(faceLiftEV),
            hdrBalance: Float(hdrBalance),
            hasFaceMask: faceMask != nil ? 1 : 0
        )

        enc.setComputePipelineState(pipeline)
        enc.setTexture(input, index: 0)
        enc.setTexture(safeMask, index: 1)
        enc.setTexture(outTex, index: 2)
        enc.setBytes(&params, length: MemoryLayout<Params>.stride, index: 0)
        metal.dispatch(enc, pipeline: pipeline, width: input.width, height: input.height)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        guard cmd.status == .completed, cmd.error == nil else { return nil }
        return outTex
    }
}
