import CoreGraphics
import FinalCamCore
import Foundation

/// Google Night Sight-inspired adaptive low-light engine (v3 — calibrated Display P3).
/// Delegates multi-frame merging to `HDRMergeEngine` using Apple's `CIRAWFilter` calibrated DNG
/// decoding so night colors stay natural and true (zero uncalibrated Bayer color casts!).
public final class NightSightEngine: Sendable {
    private let hdrMerger = HDRMergeEngine()

    public init() {}

    public func planCapture(
        scene: SceneMetrics,
        motion: MotionEstimate,
        behavior: NightCaptureBehavior,
        capability: LensCapability,
        thermal: ThermalLevel,
        desiredFrameCount: Int = 0,
        strategyPref: ExposureStrategyPreference = .auto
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
            thermal: thermal,
            desiredFrameCount: desiredFrameCount,
            strategyPref: strategyPref
        )
    }

    public func processCalibratedDNGs(
        dngFrames: [(data: Data, evBias: Float)],
        isoEstimate: Double,
        faceBoxes: [FinalCamCore.NormalizedRect],
        targetPortraitAspectRatio: Double? = nil
    ) -> HDRMergeEngine.MergeResult? {
        hdrMerger.mergeCalibratedDNGFrames(
            dngFrames: dngFrames,
            isoEstimate: isoEstimate,
            isNightMode: true,
            hdrStrength: 0.70,
            faceBoxes: faceBoxes,
            targetPortraitAspectRatio: targetPortraitAspectRatio
        )
    }

    public func processBurst(
        frameImages: [CGImage],
        evBiases: [Float]? = nil,
        isoEstimate: Double,
        faceBoxes: [FinalCamCore.NormalizedRect],
        targetPortraitAspectRatio: Double? = nil
    ) -> HDRMergeEngine.MergeResult? {
        hdrMerger.mergeAndToneMap(
            frameImages: frameImages,
            isoEstimate: isoEstimate,
            isNightMode: true,
            hdrStrength: 0.70,
            faceBoxes: faceBoxes,
            evBiases: evBiases,
            targetPortraitAspectRatio: targetPortraitAspectRatio
        )
    }
}
