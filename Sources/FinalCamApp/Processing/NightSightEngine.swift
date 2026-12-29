import CoreGraphics
import FinalCamCore
import Foundation

/// Google Night Sight-inspired adaptive low-light coordinator (Liba et al., 2019).
/// Dynamically plans burst counts and exposure caps from live motion metering and thermal state,
/// merges noise-aware frames, and preserves authentic night atmosphere (not fake daylight).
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

    public func processBurst(
        frameImages: [CGImage],
        isoEstimate: Double,
        faceBoxes: [NormalizedRect]
    ) -> HDRMergeEngine.MergeResult? {
        hdrMerger.mergeAndToneMap(
            frameImages: frameImages,
            isoEstimate: isoEstimate,
            isNightMode: true,
            hdrStrength: 0.55,
            faceBoxes: faceBoxes
        )
    }
}
