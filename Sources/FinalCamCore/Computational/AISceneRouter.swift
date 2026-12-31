import Foundation

/// Layer 1 — **Pre-Shutter AI Scene Router** (Google Scene Analyzer + Xiaomi AISPA inspired).
/// Routes each shot deterministically to the single strongest physical capture engine inside
/// FinalCam's shared 16-bit Linear Metal + AgX/Sigmoid + ISO 21496-1 Gain Map pipeline —
/// honoring every iPhone 17 Pro Max AVFoundation mutual exclusion without dropped shots.
public struct AIRouteDecision: Equatable, Sendable {
    public let engine: HDREngineProfile
    public let reasonTag: String
    public let plainEnglishReason: String
    public let requiresTopologySwitch: Bool

    public init(
        engine: HDREngineProfile,
        reasonTag: String,
        plainEnglishReason: String,
        requiresTopologySwitch: Bool = false
    ) {
        self.engine = engine
        self.reasonTag = reasonTag
        self.plainEnglishReason = plainEnglishReason
        self.requiresTopologySwitch = requiresTopologySwitch
    }
}

public enum AISceneRouter {
    /// Picks the highest-scoring HDR engine for the live scene, motion, thermal state & active session topology.
    /// When `allowTopologySwitch == false` (zero-wait default), routes strictly among engines legal inside
    /// the current `AVCaptureSession` topology (`isProRAWActive` / `isVirtualDevice` / `hasBayer1x`).
    public static func route(
        mode: CaptureMode,
        lens: CameraLens,
        isZoomAtOne: Bool,
        isVirtualDevice: Bool,
        isProRAWActive: Bool,
        hasBayerRAW: Bool,
        supportsProRAW: Bool,
        scene: SceneMetrics,
        motion: MotionEstimate,
        thermal: ThermalLevel,
        allowTopologySwitch: Bool = false
    ) -> AIRouteDecision {
        // 1. Protect OLED brightness & prevent Jetsam/throttling when device is hot.
        if thermal == .serious || thermal == .critical {
            return AIRouteDecision(
                engine: .appleSmartHDR,
                reasonTag: "thermal_safe",
                plainEnglishReason: "Phone is warm — routing to cool native Smart HDR.",
                requiresTopologySwitch: isProRAWActive
            )
        }

        // 2. Fast-moving subjects / kids / pets: zero-ghost single-shot / ISP fusion only!
        let isMoving = motion.classification == .fastAction
            || motion.classification == .movingSubject
            || motion.localSubjectMotionPX >= 2.2
            || motion.globalHandshakePX >= 2.8
        if isMoving {
            if isProRAWActive || (allowTopologySwitch && supportsProRAW && mode != .portrait && !lens.isFront) {
                return AIRouteDecision(
                    engine: .appleProRAWPure,
                    reasonTag: "action_proraw",
                    plainEnglishReason: "Motion detected — single-shot ProRAW prevents ghosting.",
                    requiresTopologySwitch: !isProRAWActive
                )
            }
            return AIRouteDecision(
                engine: .appleSmartHDR,
                reasonTag: "action_smart",
                plainEnglishReason: "Motion detected — native Smart HDR freezes action cleanly.",
                requiresTopologySwitch: false
            )
        }

        // 3. Daylight Portrait mode on virtual depth lens keeps native Apple Depth + Portrait matte + S3!
        if mode == .portrait && isVirtualDevice && !scene.isLowLight {
            return AIRouteDecision(
                engine: .appleSmartHDR,
                reasonTag: "portrait_native_depth",
                plainEnglishReason: "Daylight Portrait — keeps native Apple Depth & Styles 3.",
                requiresTopologySwitch: false
            )
        }

        let canBayerNow = hasBayerRAW && !isVirtualDevice && isZoomAtOne && !isProRAWActive && !lens.isFront
        let hasEmitter = scene.clippedHighlightFraction >= 0.012 || scene.isBacklitPortrait
        // Thresholds calibrated for linearized dynamicRangeStops (normal indoor room ~5-6.5 stops, high DR >= 7.2, extreme >= 9.2).
        let isExtremeDR = scene.dynamicRangeStops >= 9.2 || scene.clippedHighlightFraction >= 0.025
        let isStationary = motion.classification == .staticTripod || motion.globalHandshakePX < 0.75

        // 4. Inside active ProRAW session: choose between ProRAW + -2.5 EV Rescue vs Pure single ProRAW.
        if isProRAWActive && !allowTopologySwitch {
            if isExtremeDR || hasEmitter || scene.dynamicRangeStops >= 7.2 {
                return AIRouteDecision(
                    engine: .proRAWRescue,
                    reasonTag: "proraw_plus_rescue",
                    plainEnglishReason: "High contrast in ProRAW session — adds -2.5 EV highlight rescue.",
                    requiresTopologySwitch: false
                )
            }
            return AIRouteDecision(
                engine: .appleProRAWPure,
                reasonTag: "proraw_clean",
                plainEnglishReason: "Moderate contrast — single ProRAW Pure stays crisp & fast.",
                requiresTopologySwitch: false
            )
        }

        // 5. Stationary extreme DR (sun/windows/bright LEDs) -> AuraHDR 5f Bayer Poisson bracket!
        if isStationary && isExtremeDR && (canBayerNow || (allowTopologySwitch && hasBayerRAW && isZoomAtOne && !lens.isFront)) {
            return AIRouteDecision(
                engine: .auraHDRBracket,
                reasonTag: "extreme_dr_aura",
                plainEnglishReason: "Steady extreme contrast — 5f AuraHDR Bayer Poisson bracket.",
                requiresTopologySwitch: isProRAWActive || isVirtualDevice
            )
        }

        // 6. Low light / Night mode + steady at 1x physical lens -> NTIRE tiers (LEDs) or Indigo 16f (clean shadows)!
        if (scene.isLowLight || mode == .nightSight) && (canBayerNow || (allowTopologySwitch && hasBayerRAW && isZoomAtOne && !lens.isFront)) {
            if hasEmitter {
                return AIRouteDecision(
                    engine: .ntireTierFusion,
                    reasonTag: "night_emitters_ntire",
                    plainEnglishReason: "Low light with bright lights — NTIRE 3×2f denoises tiers first.",
                    requiresTopologySwitch: isProRAWActive || isVirtualDevice
                )
            }
            return AIRouteDecision(
                engine: .indigoUltraStack,
                reasonTag: "night_shadows_indigo",
                plainEnglishReason: "Dark steady scene — Adobe Indigo-style 16f Bayer stack crushes noise.",
                requiresTopologySwitch: isProRAWActive || isVirtualDevice
            )
        }

        // 7. Steady backlit or high-DR daylight!
        if hasEmitter || scene.dynamicRangeStops >= 7.2 {
            if allowTopologySwitch && supportsProRAW && !lens.isFront && mode != .portrait {
                return AIRouteDecision(
                    engine: .proRAWRescue,
                    reasonTag: "backlit_proraw_rescue",
                    plainEnglishReason: "Backlit / high DR — ProRAW + -2.5 EV rescue balances speed & stops.",
                    requiresTopologySwitch: !isProRAWActive
                )
            }
            if canBayerNow {
                return AIRouteDecision(
                    engine: .googleHDRPlusEnhanced,
                    reasonTag: "backlit_gcame",
                    plainEnglishReason: "Backlit / high DR — 4f Google HDR+ Enhanced Bayer bracket.",
                    requiresTopologySwitch: false
                )
            }
            return AIRouteDecision(
                engine: .hdrMergePoisson,
                reasonTag: "backlit_poisson",
                plainEnglishReason: "Backlit on zoomed/front lens — linear Poisson multi-EV bracket.",
                requiresTopologySwitch: false
            )
        }

        // 8. Night Sight on non-Bayer lenses still merges multi-frame brackets instead of dropping to 1-frame Smart HDR!
        if mode == .nightSight && !canBayerNow {
            return AIRouteDecision(
                engine: .hdrMergePoisson,
                reasonTag: "night_nonbayer_poisson",
                plainEnglishReason: "Night Sight on non-Bayer lens — linear Poisson multi-frame merge.",
                requiresTopologySwitch: false
            )
        }

        // 9. Normal everyday scene -> Indigo-lite Google HDR+ (6f) on 1x physical Bayer, else native Smart HDR!
        if canBayerNow {
            return AIRouteDecision(
                engine: .googleHDRPlus,
                reasonTag: "everyday_gcam_plus",
                plainEnglishReason: "Everyday steady shot — 6f Google HDR+ Bayer gives natural texture.",
                requiresTopologySwitch: false
            )
        }
        return AIRouteDecision(
            engine: .appleSmartHDR,
            reasonTag: "everyday_smart",
            plainEnglishReason: "Everyday shot — native Smart HDR stays fast & keeps Depth.",
            requiresTopologySwitch: false
        )
    }

    /// Pure-Swift test helper computing a soft sky-retention weight from RGB pixel + normalized vertical Y (`0=top`).
    public static func skyLikelihood(r: Float, g: Float, b: Float, normalizedY: Float) -> Float {
        guard normalizedY >= 0.0 && normalizedY <= 0.68 else { return 0.0 }
        let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
        guard luma > 0.22 else { return 0.0 }
        let topFade = max(0.0, min(1.0, (0.68 - normalizedY) / 0.30))
        let isBrightNeutral = luma > 0.65 && abs(r - b) < 0.22
        let isBlueOrCyan = b >= g * 0.90 && b >= r * 1.05
        let isSunsetOrange = r > g * 1.10 && g > b * 1.15 && normalizedY < 0.55
        let hueScore: Float = (isBlueOrCyan || isSunsetOrange) ? 1.0 : (isBrightNeutral ? 0.65 : 0.0)
        return topFade * hueScore
    }
}
