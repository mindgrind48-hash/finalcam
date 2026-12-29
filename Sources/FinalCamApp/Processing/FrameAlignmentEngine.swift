import FinalCamCore
import Foundation

/// Wrapper around `FrameAlignmentMath` generating green-channel alignment proxies
/// and computing sharpness scores for HDR+ / Night Sight reference selection.
public final class FrameAlignmentEngine: Sendable {
    public init() {}

    public func buildLumaProxy(bayerNormalized: [Float], width: Int, height: Int) -> (data: [Float], width: Int, height: Int) {
        FrameAlignmentMath.downsample2x(bayerNormalized, width: width, height: height)
    }

    public func selectReferenceIndex(proxies: [(data: [Float], width: Int, height: Int)]) -> Int {
        let scores = proxies.map { FrameAlignmentMath.sharpnessScore($0.data, width: $0.width, height: $0.height) }
        return FrameAlignmentMath.selectReferenceFrame(sharpnessScores: scores)
    }

    public func alignGlobal(
        reference: (data: [Float], width: Int, height: Int),
        target: (data: [Float], width: Int, height: Int)
    ) -> (dx: Float, dy: Float, residual: Float) {
        FrameAlignmentMath.estimateGlobalShift(
            reference: reference.data,
            target: target.data,
            width: reference.width,
            height: reference.height
        )
    }
}
