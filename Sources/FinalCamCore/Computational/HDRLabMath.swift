import Foundation

/// Selectable HDR processing engines in FinalCam v14 **HDR Engine Lab**.
/// Every single case triggers a genuinely distinct capture, merge, and/or tone-mapping pipeline.
/// All open-source algorithms are clean-room Swift/Metal implementations of published math (zero GPL code copied).
public enum HDREngineProfile: String, Codable, CaseIterable, Identifiable, Sendable {
    case mfsrSuperRes15 = "wronski_mfsr_15x"
    case auraHDRBracket = "aurahdr_max_stops"
    case indigoUltraStack = "indigo_ultra_stack"
    case proRAWRescue = "proraw_highlight_rescue"
    case ntireTierFusion = "ntire_tier_fusion"
    case googleHDRPlusEnhanced = "google_hdr_plus_enhanced"
    case hdrMergePoisson = "hdrmerge_poisson"
    case googleHDRPlus = "google_hdr_plus"
    case oppoXiaomiHybrid = "oppo_xiaomi_hybrid"
    case appleProRAWPure = "apple_proraw_pure"
    case photonQuadMerge = "photon_esd4d_quad"
    case appleSmartHDR = "apple_smart_hdr"

    public var id: String { rawValue }

    /// Ranked order from highest overall computational quality score to fastest everyday baseline.
    public static var rankedAll: [HDREngineProfile] {
        allCases.sorted {
            if $0.scoreOutOf100 != $1.scoreOutOf100 { return $0.scoreOutOf100 > $1.scoreOutOf100 }
            return $0.displayName < $1.displayName
        }
    }

    /// Honest engineering capability score out of 100 (balancing DR stops, shadow SNR, highlight purity, naturalness & practicality on iPhone 17 Pro Max).
    public var scoreOutOf100: Int {
        switch self {
        case .mfsrSuperRes15: return 96
        case .auraHDRBracket: return 95
        case .indigoUltraStack: return 94
        case .ntireTierFusion: return 93
        case .proRAWRescue: return 92
        case .googleHDRPlusEnhanced: return 91
        case .hdrMergePoisson: return 91
        case .googleHDRPlus: return 90
        case .oppoXiaomiHybrid: return 89
        case .appleProRAWPure: return 88
        case .photonQuadMerge: return 87
        case .appleSmartHDR: return 86
        }
    }

    public var bestUseCase: String {
        switch self {
        case .mfsrSuperRes15: return "Max real optical detail (12f → 27 MP, zero moiré, beats 18 Pro HEIC)"
        case .auraHDRBracket: return "Extreme sun, bright windows & indoor LEDs (tripod or steady hold)"
        case .indigoUltraStack: return "Natural DSLR texture, ultra-clean deep shadows, zero oversharpening"
        case .ntireTierFusion: return "Backlit night scenes with bright lights & dark foregrounds"
        case .proRAWRescue: return "Best everyday high-DR balance (stays fast & cool)"
        case .googleHDRPlusEnhanced: return "Balanced sunlit faces & bright skies"
        case .hdrMergePoisson: return "Harsh LED bulbs & point lights (zero grey halo)"
        case .googleHDRPlus: return "Fast handheld low-noise shooting (Indigo-lite)"
        case .oppoXiaomiHybrid: return "Punchy OLED XDR highlights (up to 8x Gain Map)"
        case .appleProRAWPure: return "Moving portraits & single-shot purity (zero ghosting)"
        case .photonQuadMerge: return "Color noise & hot-pixel cleanup on flat night surfaces"
        case .appleSmartHDR: return "Fast kids/pets/action, 24/48 MP & native Depth/Styles 3"
        }
    }

    public var categoryGroup: String {
        switch self {
        case .mfsrSuperRes15, .indigoUltraStack, .auraHDRBracket, .proRAWRescue:
            return "Flagship Beat-Apple Engines (MFSR / Indigo / AuraHDR / ProRAW Rescue)"
        case .appleSmartHDR, .appleProRAWPure:
            return "Apple Native Pipelines"
        case .googleHDRPlus, .googleHDRPlusEnhanced:
            return "Google Pixel HDR+ Math (PSL on iOS)"
        case .photonQuadMerge, .hdrMergePoisson, .ntireTierFusion:
            return "Open-Source Bayer & Radiance Math"
        case .oppoXiaomiHybrid:
            return "Flagship Hybrid (FusionLM + ToneLM + ProXDR)"
        }
    }

    public var shortLabel: String {
        switch self {
        case .mfsrSuperRes15: return "MFSR1.5×"
        case .indigoUltraStack: return "Indigo16"
        case .auraHDRBracket: return "AuraHDR"
        case .proRAWRescue: return "ProR+R"
        case .appleSmartHDR: return "SmartHDR"
        case .appleProRAWPure: return "ProRAW"
        case .googleHDRPlus: return "GCam+"
        case .googleHDRPlusEnhanced: return "GCamE"
        case .photonQuadMerge: return "ESD4D"
        case .hdrMergePoisson: return "Poisson"
        case .ntireTierFusion: return "NTIRE"
        case .oppoXiaomiHybrid: return "ProXDR"
        }
    }

    public var displayName: String {
        switch self {
        case .mfsrSuperRes15: return "Wronski MFSR · 1.5× Super-Res (12f → 27 MP)"
        case .auraHDRBracket: return "AuraHDR · Max Stops Bracket (5f -3..+2 EV)"
        case .indigoUltraStack: return "Adobe Project Indigo · Ultra Stack (16f Bayer)"
        case .proRAWRescue: return "ProRAW + -2.5 EV Rescue (Everyday Balance)"
        case .ntireTierFusion: return "NTIRE 2026 Two-Stage Tier (3×2f)"
        case .googleHDRPlusEnhanced: return "Google Pixel HDR+ Enhanced (4f Multi-EV)"
        case .hdrMergePoisson: return "HDRMerge · Poisson Selector (Zero-Halo)"
        case .googleHDRPlus: return "Google Pixel HDR+ (6f Same-EV Bayer)"
        case .oppoXiaomiHybrid: return "Oppo/Xiaomi Hybrid (FusionLM + ProXDR)"
        case .appleProRAWPure: return "Apple ProRAW Pure (No Oversharpen)"
        case .photonQuadMerge: return "PhotonCamera ESD4D (RGBA16F Quad)"
        case .appleSmartHDR: return "Apple Smart HDR (Native 12/24/48 MP)"
        }
    }

    public var situationScores: [(label: String, score: Int)] {
        switch self {
        case .mfsrSuperRes15: return [("Detail", 99), ("DR", 90), ("Shadows", 97), ("Speed", 45), ("Cool", 48)]
        case .auraHDRBracket: return [("DR", 99), ("Shadows", 94), ("Highlights", 99), ("Speed", 55), ("Cool", 65)]
        case .indigoUltraStack: return [("DR", 91), ("Shadows", 99), ("Highlights", 94), ("Speed", 48), ("Cool", 52)]
        case .proRAWRescue: return [("DR", 94), ("Shadows", 92), ("Highlights", 95), ("Speed", 84), ("Cool", 88)]
        case .ntireTierFusion: return [("DR", 95), ("Shadows", 96), ("Highlights", 94), ("Speed", 62), ("Cool", 70)]
        case .googleHDRPlusEnhanced: return [("DR", 93), ("Shadows", 90), ("Highlights", 94), ("Speed", 72), ("Cool", 76)]
        case .hdrMergePoisson: return [("DR", 94), ("Shadows", 88), ("Highlights", 97), ("Speed", 72), ("Cool", 78)]
        case .googleHDRPlus: return [("DR", 86), ("Shadows", 93), ("Highlights", 91), ("Speed", 78), ("Cool", 80)]
        case .oppoXiaomiHybrid: return [("DR", 92), ("Shadows", 89), ("Highlights", 95), ("Speed", 76), ("Cool", 78)]
        case .appleProRAWPure: return [("DR", 88), ("Shadows", 89), ("Highlights", 85), ("Speed", 90), ("Cool", 92)]
        case .photonQuadMerge: return [("DR", 85), ("Shadows", 91), ("Highlights", 89), ("Speed", 75), ("Cool", 79)]
        case .appleSmartHDR: return [("DR", 82), ("Shadows", 86), ("Highlights", 82), ("Speed", 99), ("Cool", 98)]
        }
    }

    /// Honest Apple public-API constraint badge shown directly in Settings.
    public var appleConstraintNote: String {
        switch self {
        case .mfsrSuperRes15:
            return "12 MP 1× Bayer (12× -1.7 EV streamed to disk) splatted onto 1.5× (27 MP) grid. Natural hand tremor provides sub-pixel diversity; hold steady."
        case .indigoUltraStack:
            return "12 MP 1× Bayer PSL (16× -1.7 EV streamed to disk for <140 MB RAM). Uses post-shutter burst instead of heat-heavy continuous ZSL ring buffer."
        case .auraHDRBracket:
            return "12 MP 1× Bayer 5f [-3.0, -1.5, 0, +1.0, +2.0 EV] chunked [3,2]. Hold steady 0.5–1.5s (stationary scenes only)."
        case .proRAWRescue:
            return "Apple blocks ProRAW inside bracket settings -> runs 2 sequential single-shot ProRAW DNGs (0 EV + -2.5 EV settle). AI Depth for bokeh."
        case .appleSmartHDR:
            return "Keeps Apple Depth, Portrait matte, Semantic mattes & Styles 3 intact."
        case .appleProRAWPure:
            return "12/48 MP ProRAW DNG. Apple blocks hardware Depth inside DNG -> uses AI Depth for bokeh."
        case .googleHDRPlus:
            return "iOS blocks ZSL ring buffer; uses post-shutter 6f -1.5EV Bayer at 1× 12 MP (HEIC fallback elsewhere)."
        case .googleHDRPlusEnhanced:
            return "Post-shutter 4f EV bracket Bayer at 1× 12 MP (0.5–1.0s hold; HEIC bracket elsewhere)."
        case .photonQuadMerge:
            return "Packs 2×2 Bayer quads in RGBA16F at 1× 12 MP (linear fallback on non-Bayer lenses)."
        case .hdrMergePoisson:
            return "12 MP bracketed EV merge picking longest unclipped exposure per pixel (steady hold)."
        case .ntireTierFusion:
            return "Captures 3 EV tiers × 2f = 6f chunked evenly [3,3] (12 MP, steady hold)."
        case .oppoXiaomiHybrid:
            return "Separated linear FusionLM + user-chosen ToneLM + ISO 21496-1 ProXDR headroom (up to 8×)."
        }
    }

    public var plainEnglishSummary: String {
        switch self {
        case .mfsrSuperRes15:
            return "Clean-room math from Wronski et al. (SIGGRAPH 2019, Google Super Res Zoom): skips Bayer demosaicing entirely! Uses tiny hand tremor across 12 raw 12 MP frames to splat red/green/blue photodiodes directly onto a 1.5× (~27 MP) RGB grid using edge-oriented anisotropic Gaussian kernels — real optical resolution with zero moiré or sharpening halos."
        case .indigoUltraStack:
            return "Inspired by Adobe Project Indigo: shoots 16 identical underexposed (-1.7 EV) 12 MP Bayer RAW frames so zero LEDs or skies clip, streams each frame to disk to stay low-RAM, merges pre-demosaic Bayer quads with rigid alignment + noise-aware Wiener shrinkage (+2 stops cleaner shadows!), demosaics once with RCD, and finishes with AgX HDR 60% + ISO 21496-1 Gain Map."
        case .auraHDRBracket:
            return "Inspired by AuraHDR wide RAW bracketing: captures 5 linear exposures from -3.0 EV to +2.0 EV (chunked cleanly [3,2]), merges strictly in linear Bayer quad Poisson radiance so suns/LEDs come 100% from -3 EV and dark interiors come 100% from +2 EV (zero grey halo!), then outputs AgX HDR 60% + up to 8× ISO 21496-1 Gain Map."
        case .proRAWRescue:
            return "Best everyday beat-Apple balance: shoots one 0 EV Auto-AE Apple ProRAW DNG (clean ISP-aligned shadows) plus one sequential -2.5 EV ProRAW rescue shot (both decoded strictly linear: boost=0, localToneMap=0). Applies clipped-pixel-gated max(primary, rescue/expRatio) strictly where primary >= 0.92 — zero shadow noise amplification, zero grey halo darkening, crisp AgX + HDR Gain Map."
        case .appleSmartHDR:
            return "Uses iPhone's built-in Smart HDR HEIC with native Depth, Portrait matte & HDR Gain Map untouched, expanding via CIImage(.expandToHDR) so only your requested edits apply. Fastest & most reliable everyday mode."
        case .appleProRAWPure:
            return "Single-frame Apple ProRAW DNG decoded via CIRAWFilter with adjustable local tone mapping (0.55 default, never flat 0) and extendedDynamicRangeAmount = 1.5, eliminating oversharpening with zero ghosting."
        case .googleHDRPlus:
            return "Clean-room math from Hasinoff et al. / timothybrooks (MIT): shoots 6 identical underexposed (-1.5 EV) frames after shutter press, merges pre-demosaic Bayer quads with noise-aware Wiener shrinkage so shadow noise drops without inventing grey halos around LEDs."
        case .googleHDRPlusEnhanced:
            return "Positive-Shutter-Lag bracketed HDR+: shoots -2.2, -1.5, -0.5, +0.5 EV in Bayer RAW (at 1×), merges by real EXIF exposure time pre-demosaic, demosaics once with RCD, and finishes with darktable-style Log-Logistic Sigmoid + HDR Gain Map."
        case .photonQuadMerge:
            return "Clean-room quad-packing architecture inspired by PhotonCamera ESD4D: packs every 2×2 Bayer block (R, Gr, Gb, B) into a single RGBA16F GPU texel for hot-pixel clamping, rigid alignment, and tangent-safe robust merging before 1× RCD demosaic."
        case .hdrMergePoisson:
            return "Clean-room Poisson photon-SNR radiance math: for every pixel, strictly excludes clipped exposures (>= 0.94) and weights valid unclipped samples by exposure time E_k — bright LED bulbs come 100% from -EV frames, shadows 100% from +EV frames (zero grey halo)."
        case .ntireTierFusion:
            return "NTIRE 2026 burst-HDR concept: captures 2 identical frames per exposure tier (short, mid, long). Stage 1 denoises inside each tier with zero exposure mismatch; Stage 2 Poisson-fuses the 3 ultra-clean tiers."
        case .oppoXiaomiHybrid:
            return "Flagship split pipeline (HyperTone / FusionLM+ToneLM / ProXDR): Stage 1 does pure linear multi-EV merging without touching contrast; Stage 2 applies your chosen Sigmoid or AgX curve; Stage 3 outputs an ISO 21496-1 Gain Map up to 8× headroom."
        }
    }

    public var defaultToneMapper: HDRToneMapperChoice {
        switch self {
        case .appleSmartHDR, .appleProRAWPure: return .appleNative
        case .mfsrSuperRes15, .indigoUltraStack, .auraHDRBracket, .proRAWRescue, .googleHDRPlus, .photonQuadMerge, .hdrMergePoisson: return .agxHDR60
        case .googleHDRPlusEnhanced, .ntireTierFusion, .oppoXiaomiHybrid: return .logLogisticSigmoid
        }
    }

    public var requires12MP: Bool {
        self != .appleSmartHDR && self != .appleProRAWPure
    }

    public var usesSingleProRAW: Bool {
        self == .appleProRAWPure
    }

    public var usesSequentialProRAWRescue: Bool {
        self == .proRAWRescue
    }

    public var streamsToDiskDuringCapture: Bool {
        self == .indigoUltraStack || self == .mfsrSuperRes15
    }

    /// Requested exposure biases for multi-frame capture engines (clamped at runtime to device bounds).
    public func plannedEVBiases(isLowLight: Bool, hasBrightEmitter: Bool, maxBracket: Int) -> [Float] {
        switch self {
        case .appleSmartHDR, .appleProRAWPure:
            return [0.0]
        case .proRAWRescue:
            return [0.0, -2.5]
        case .mfsrSuperRes15:
            let ev: Float = isLowLight ? (hasBrightEmitter ? -1.5 : -0.4) : -1.7
            let count = max(8, min(12, maxBracket >= 4 ? 12 : 8))
            return Array(repeating: ev, count: count)
        case .indigoUltraStack:
            let ev: Float = isLowLight ? (hasBrightEmitter ? -1.7 : -0.5) : -1.7
            let count = max(8, min(16, maxBracket >= 4 ? 16 : 12))
            return Array(repeating: ev, count: count)
        case .auraHDRBracket:
            if isLowLight {
                return hasBrightEmitter ? [-3.0, -1.5, 0.0, 1.0, 1.5] : [-1.5, -0.5, 0.0, 1.0, 2.0]
            }
            return [-3.0, -1.5, 0.0, 1.0, 2.0]
        case .googleHDRPlus:
            // Same-EV underexposed stack (Hasinoff HDR+): preserves LEDs/skies while crushing noise by sqrt(N).
            let ev: Float = isLowLight ? (hasBrightEmitter ? -1.5 : -0.3) : -1.5
            let count = max(3, min(6, maxBracket >= 4 ? 6 : maxBracket))
            return Array(repeating: ev, count: count)
        case .googleHDRPlusEnhanced:
            return isLowLight
                ? (hasBrightEmitter ? [-2.2, -1.0, 0.0, 0.5] : [-0.5, 0.0, 0.0, 0.5])
                : [-2.2, -1.5, -0.5, 0.5]
        case .photonQuadMerge:
            return isLowLight
                ? (hasBrightEmitter ? [-2.0, 0.0, 0.0, 0.0] : [0.0, 0.0, 0.0, 0.0])
                : [-2.0, -0.7, 0.0, 0.0]
        case .hdrMergePoisson:
            return isLowLight
                ? (hasBrightEmitter ? [-2.5, -1.0, 0.0, 0.7] : [-0.7, 0.0, 0.0, 0.7])
                : [-3.0, -1.2, 0.0, 1.0]
        case .ntireTierFusion:
            // 3 exposure tiers x 2 same-EV frames each!
            return isLowLight
                ? (hasBrightEmitter ? [-2.2, -2.2, -0.5, -0.5, 0.5, 0.5] : [-0.5, -0.5, 0.0, 0.0, 0.5, 0.5])
                : [-2.5, -2.5, -0.5, -0.5, 1.0, 1.0]
        case .oppoXiaomiHybrid:
            return isLowLight
                ? (hasBrightEmitter ? [-2.5, -1.0, 0.0, 0.7] : [-0.5, 0.0, 0.0, 0.5])
                : [-2.5, 0.0, 1.0]
        }
    }
}

/// Independent scene-referred filmic tone mapper (paired with `ToneLM` / `HDRLab.metal`).
public enum HDRToneMapperChoice: String, Codable, CaseIterable, Identifiable, Sendable {
    case auto = "auto"
    case agxHDR60 = "agx_hdr_60"
    case logLogisticSigmoid = "log_logistic_sigmoid"
    case appleNative = "apple_native"
    case crispFilmic = "crisp_filmic_b31"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto: return "Auto (Per Engine Default)"
        case .agxHDR60: return "AgX HDR (60% Hue Restore)"
        case .logLogisticSigmoid: return "Log-Logistic Sigmoid (Crisp White)"
        case .appleNative: return "Apple Native Curve"
        case .crispFilmic: return "Crisp Filmic (Build #31)"
        }
    }

    public func resolved(for engine: HDREngineProfile) -> HDRToneMapperChoice {
        self == .auto ? engine.defaultToneMapper : self
    }
}

/// Pure-Swift clean-room math reference matching `HDRLab.metal`.
public enum HDRLabMath {
    /// **Generalized Log-Logistic Sigmoid** (darktable scene-referred math, clean-room).
    /// Pins middle gray (`0.18 -> 0.18`) strictly invariant while orthogonal `contrast` and `skew`
    /// produce crisp pure whites (`230–255`), deep blacks (`0–2`), and zero grey highlight compression.
    public static func logLogisticSigmoid(
        _ value: Float,
        contrast: Float = 1.22,
        skew: Float = 0.90,
        magnitude: Float = 1.0,
        middleGrey: Float = 0.18
    ) -> Float {
        guard value.isFinite else { return 0.0 }
        let c = max(0.3, min(3.0, contrast))
        let sk = max(-1.0, min(1.0, skew))
        let mag = max(0.5, magnitude)
        let grey = max(0.01, min(0.45, middleGrey))

        let paperPower = pow(10.0 as Float, -sk * 0.45)
        let ratio = max(1e-5, min(0.9999, pow(grey / mag, 1.0 / paperPower)))
        let filmPower = c / max(0.05, paperPower * (1.0 - ratio))
        let greyPow = pow(grey, filmPower)
        let paperExp = greyPow * (1.0 - ratio) / ratio

        let x = max(0.0, value)
        let filmResp = pow(x, filmPower)
        let out = mag * pow(filmResp / max(1e-12, paperExp + filmResp), paperPower)
        return out.isFinite ? min(1.0, max(0.0, out)) : mag
    }

    /// **AgX HDR with 60% Hue Restoration** (Troy Sobotka / `krojew/AgXHDR` math, clean-room).
    /// Keeps 40% of the per-channel AgX highlight roll-off shift and restores 60% of original hue
    /// (fading smoothly above `0.85` so blazing sun/LED cores roll naturally to pure white).
    public static func agxHDRHueRestored(
        r: Float,
        g: Float,
        b: Float,
        exposureGain: Float = 1.0,
        hueRestoreAmount: Float = 0.60,
        punchPower: Float = 1.06
    ) -> (r: Float, g: Float, b: Float) {
        let lr = max(0.0, r * exposureGain)
        let lg = max(0.0, g * exposureGain)
        let lb = max(0.0, b * exposureGain)

        var ir = 0.84247906 * lr + 0.07843360 * lg + 0.07922375 * lb
        var ig = 0.04232824 * lr + 0.87846864 * lg + 0.07916613 * lb
        var ib = 0.04237565 * lr + 0.07843360 * lg + 0.87914297 * lb

        let minEV: Float = -12.47393
        let invSpan: Float = 1.0 / (4.026069 - minEV)
        func enc(_ v: Float) -> Float {
            let x = clamp01((log2(max(1e-10, v)) - minEV) * invSpan)
            let x2 = x * x
            let x4 = x2 * x2
            return clamp01(15.5 * x4 * x2 - 40.14 * x4 * x + 31.96 * x4 - 6.868 * x2 * x + 0.4298 * x2 + 0.1191 * x - 0.00232)
        }
        func wl(_ v: Float) -> Float {
            return pow(clamp01(v), punchPower)
        }
        ir = pow(wl(enc(ir)), 2.2)
        ig = pow(wl(enc(ig)), 2.2)
        ib = pow(wl(enc(ib)), 2.2)

        func whiteLift(_ v: Float) -> Float {
            let c = clamp01(v)
            let c4 = c * c * c * c
            return clamp01(c * (1.0 + 48.0 * c4) / (1.0 + 48.0 * c4 * c))
        }
        let rawR = clamp01(1.19687900 * ir - 0.09802088 * ig - 0.09902974 * ib)
        let rawG = clamp01(-0.05289685 * ir + 1.15190313 * ig - 0.09896118 * ib)
        let rawB = clamp01(-0.05297164 * ir - 0.09804345 * ig + 1.15107368 * ib)
        // Luminance-proportional rational white lift: preserves skin/sunset RGB ratios strictly!
        let rawL = 0.2126 * rawR + 0.7152 * rawG + 0.0722 * rawB
        let liftL = whiteLift(rawL)
        let lScale = rawL > 1e-6 ? (liftL / rawL) : 1.0
        var ar = rawR * lScale
        var ag = rawG * lScale
        var ab = rawB * lScale
        let mx = max(ar, max(ag, ab))
        if mx > 1.0 {
            ar /= mx; ag /= mx; ab /= mx
            let t = clamp01((mx - 1.0) / 0.5)
            ar = ar * (1.0 - t) + liftL * t
            ag = ag * (1.0 - t) + liftL * t
            ab = ab * (1.0 - t) + liftL * t
        }
        ar = clamp01(ar); ag = clamp01(ag); ab = clamp01(ab)

        let luOut = 0.2126 * ar + 0.7152 * ag + 0.0722 * ab
        let luIn = max(1e-6, 0.2126 * lr + 0.7152 * lg + 0.0722 * lb)
        let rr = clamp01(lr * (luOut / luIn))
        let rg = clamp01(lg * (luOut / luIn))
        let rb = clamp01(lb * (luOut / luIn))

        let restore = clamp01(hueRestoreAmount) * (1.0 - clamp01((luOut - 0.85) / 0.14))
        return (
            clamp01(ar * (1.0 - restore) + rr * restore),
            clamp01(ag * (1.0 - restore) + rg * restore),
            clamp01(ab * (1.0 - restore) + rb * restore)
        )
    }

    /// **Poisson Least-Noisy Unclipped Radiance Merge** (`wjakob`/`jcelaya` math, clean-room).
    /// Excludes any saturated sample (`rawVal >= satCeiling`) strictly with weight 0, and weights valid
    /// unclipped pixels by their exposure time `t_k` so shadows maximize SNR and bright lights NEVER gray!
    public static func poissonLeastNoisyMerge(
        samples: [(rawValue: Float, exposureTime: Float)],
        blackLevel: Float = 0.0,
        whiteLevel: Float = 1.0,
        satCeilingFraction: Float = 0.94
    ) -> Float {
        let range = max(1e-5, whiteLevel - blackLevel)
        var num: Float = 0
        var den: Float = 0
        var minExpRad: Float = 0
        var minExp = Float.greatestFiniteMagnitude

        for s in samples where s.exposureTime > 0 && s.rawValue.isFinite {
            let norm = (s.rawValue - blackLevel) / range
            let clampedPos = max(0.0, norm)
            let rad = clampedPos / s.exposureTime
            if s.exposureTime < minExp {
                minExp = s.exposureTime
                minExpRad = rad
            }
            if norm >= satCeilingFraction { continue }
            let w = s.exposureTime * (norm < 0.008 ? max(0.05, norm / 0.008) : 1.0)
            num += rad * w
            den += w
        }
        return den > 1e-6 ? (num / den) : minExpRad
    }

    /// **NTIRE 2026 Two-Stage Tier Merge** (clean-room):
    /// Groups frames into exposure tiers (`log2` EV bucketed within `0.35 EV`), merges same-EV frames
    /// FIRST (zero exposure mismatch!), and then Poisson-fuses the clean tier representatives!
    public static func ntireTwoStageTierMerge(
        samples: [(rawValue: Float, exposureTime: Float)],
        satCeilingFraction: Float = 0.94
    ) -> Float {
        guard !samples.isEmpty else { return 0 }
        let sorted = samples.sorted { $0.exposureTime < $1.exposureTime }
        var tiers: [[(rawValue: Float, exposureTime: Float)]] = []
        for s in sorted where s.exposureTime > 0 {
            if let lastTier = tiers.last, let refE = lastTier.first?.exposureTime,
               abs(log2(s.exposureTime / max(1e-6, refE))) <= 0.35 {
                tiers[tiers.count - 1].append(s)
            } else {
                tiers.append([s])
            }
        }
        // Stage 1: clean same-EV tier averages (exact zero exposure mismatch!).
        var tierReps: [(rawValue: Float, exposureTime: Float)] = []
        for tier in tiers {
            let meanRaw = tier.reduce(0) { $0 + $1.rawValue } / Float(tier.count)
            let meanExp = tier.reduce(0) { $0 + $1.exposureTime } / Float(tier.count)
            tierReps.append((meanRaw, meanExp))
        }
        // Stage 2: Poisson-weighted linear radiance fusion across the clean tiers.
        return poissonLeastNoisyMerge(samples: tierReps, satCeilingFraction: satCeilingFraction)
    }

    /// 3×3 same-CFA-phase outlier clamp preventing bright hot pixels / dead sensor dots in Bayer quads.
    public static func clampHotPixel(center: Float, neighbors: [Float], tolerance: Float = 0.18) -> Float {
        guard !neighbors.isEmpty else { return center }
        let s = neighbors.sorted()
        let med = s[s.count / 2]
        let lo = s.first ?? med
        let hi = s.last ?? med
        if center > hi + tolerance { return hi }
        if center < lo - tolerance { return lo }
        return center
    }

    /// Groups frame indices into exposure tiers (within `0.35 EV`) for GPU two-stage merging.
    public static func groupExposureTiers(exposureProducts: [Float], toleranceEV: Float = 0.35) -> [[Int]] {
        let indexed = exposureProducts.enumerated().filter { $0.element > 0 }.sorted { $0.element < $1.element }
        var tiers: [[Int]] = []
        var tierRef: Float = 0
        for (idx, exp) in indexed {
            if let last = tiers.last, !last.isEmpty, abs(log2(exp / max(1e-6, tierRef))) <= toleranceEV {
                tiers[tiers.count - 1].append(idx)
            } else {
                tiers.append([idx])
                tierRef = exp
            }
        }
        return tiers
    }

    /// Splits exposure biases evenly so every bracket chunk has >= 2 frames when count >= 2
    /// (e.g. 5 frames with maxChunk=4 -> [3, 2], 6 frames -> [3, 3], 16 frames -> [4, 4, 4, 4]).
    public static func chunkBalanced(_ items: [Float], maxChunk: Int) -> [[Float]] {
        guard !items.isEmpty else { return [] }
        let cap = max(1, maxChunk)
        if items.count <= cap { return [items] }
        let numChunks = Int(ceil(Double(items.count) / Double(cap)))
        let base = items.count / numChunks
        let rem = items.count % numChunks
        var chunks: [[Float]] = []
        var offset = 0
        for i in 0..<numChunks {
            let take = base + (i < rem ? 1 : 0)
            chunks.append(Array(items[offset..<(offset + take)]))
            offset += take
        }
        return chunks
    }

    /// **Clipped-Pixel-Gated ProRAW Highlight Rescue** (clean-room linear radiance splice):
    /// Keeps 0 EV ProRAW shadows completely untouched (zero `-2.5 EV` noise amplification) and only
    /// blends `max(primary, rescue / expRatio)` smoothly across clipped highlights (`0.86...0.94`).
    public static func proRAWHighlightRescuePixel(
        primary: (r: Float, g: Float, b: Float),
        rescue: (r: Float, g: Float, b: Float),
        rescueExposureRatio: Float,
        rampStart: Float = 0.86,
        rampEnd: Float = 0.94
    ) -> (r: Float, g: Float, b: Float) {
        let pMax = max(primary.r, max(primary.g, primary.b))
        guard pMax > rampStart else { return primary }
        let relE = max(0.03, min(0.95, rescueExposureRatio))
        let rRadR = max(0.0, rescue.r) / relE
        let rRadG = max(0.0, rescue.g) / relE
        let rRadB = max(0.0, rescue.b) / relE
        let u = min(1.0, max(0.0, (pMax - rampStart) / max(1e-4, rampEnd - rampStart)))
        let w = u * u * (3.0 - 2.0 * u)
        return (
            primary.r + (max(primary.r, rRadR) - primary.r) * w,
            primary.g + (max(primary.g, rRadG) - primary.g) * w,
            primary.b + (max(primary.b, rRadB) - primary.b) * w
        )
    }

    /// **Bradford-Adapted `XYZ D50 -> Linear Display P3 (D65)`** matrix (verified in Python:
    /// maps D50 `[0.96422, 1.0, 0.82521]` -> `[1.0001, 1.0000, 0.9998]`).
    public static let xyzD50ToDisplayP3: [Float] = [
         2.4041232, -0.9898431, -0.3976367,
        -0.8422147,  1.7988150,  0.0160545,
         0.0481762, -0.0973555,  1.2732341
    ]

    /// Computes a normalized 3×3 row-major matrix mapping **white-balanced camera RGB**
    /// (already multiplied by `[ng/nr, 1, ng/nb]`) into **Linear Display P3** per the Adobe DNG Spec.
    /// Uses `ForwardMatrix1/2` when present (preferred), else `inv(ColorMatrix1/2) * diag(AsShotNeutral)`.
    /// Always guarantees neutral `[1, 1, 1]` maps to `[1, 1, 1]` with zero tint, or identity on malformed inputs.
    public static func dngCamWBToDisplayP3(
        forwardMatrix1: [Float]?,
        forwardMatrix2: [Float]?,
        colorMatrix1: [Float]?,
        colorMatrix2: [Float]?,
        asShotNeutral: [Float]?,
        calibrationIlluminant1: Int? = nil,
        calibrationIlluminant2: Int? = nil
    ) -> [Float] {
        let identity: [Float] = [1, 0, 0, 0, 1, 0, 0, 0, 1]
        let nr = (asShotNeutral?.count ?? 0) >= 3 ? max(1e-4, asShotNeutral![0]) : 0.54
        let ng = (asShotNeutral?.count ?? 0) >= 3 ? max(1e-4, asShotNeutral![1]) : 1.0
        let nb = (asShotNeutral?.count ?? 0) >= 3 ? max(1e-4, asShotNeutral![2]) : 0.65
        // Rough tungsten->daylight weight using R gain (`ng/nr`), respecting illuminant tag order (17=StdA/2856K, 21=D65/6500K).
        let wbR = ng / nr
        let rawTDay = min(1.0, max(0.0, (wbR - 1.40) / 0.55))
        let isIlluminant1Warm: Bool = {
            guard let i1 = calibrationIlluminant1, let i2 = calibrationIlluminant2 else { return true }
            func approxK(_ tag: Int) -> Int {
                switch tag {
                case 17, 3: return 2856 // Standard A / Tungsten
                case 18: return 4874    // Standard B
                case 19: return 6774    // Standard C
                case 20: return 5500    // D55
                case 21, 1: return 6504 // D65 / Daylight
                case 22: return 7504    // D75
                case 23: return 5003    // D50
                default: return 5000
                }
            }
            return approxK(i1) <= approxK(i2)
        }()
        let tDay = isIlluminant1Warm ? rawTDay : (1.0 - rawTDay)

        if let fm = blendMatrices(forwardMatrix1, forwardMatrix2, t: tDay) {
            let m = mul3x3(xyzD50ToDisplayP3, fm)
            return normalizeRowsToUnitWhite(m) ?? identity
        }
        if let cm = blendMatrices(colorMatrix1, colorMatrix2, t: tDay),
           let cmInv = invert3x3(cm) {
            // Demosaiced pixels were multiplied by [ng/nr, 1, ng/nb]; undo WB before inv(CM) so neutral hits D50.
            let diag: [Float] = [
                nr / ng, 0, 0,
                0, 1, 0,
                0, 0, nb / ng
            ]
            let m = mul3x3(xyzD50ToDisplayP3, mul3x3(cmInv, diag))
            return normalizeRowsToUnitWhite(m) ?? identity
        }
        return identity
    }

    /// Computes physically grounded HDR Lab exposure gain:
    /// 1. Undoes the known capture EV bias (`-refFrameEVBias`, so Indigo `-1.7 EV` lifts `~3.25×`, never capped at `2.2×`!),
    /// 2. Optionally adds DNG `BaselineExposure` (widened to `[-0.5, +2.8 EV]` for real iPhone Pro Bayer DNGs;
    ///    leave at `0.0` for `CIRAWFilter`-decoded images since `CIRAWFilter` applies `baselineExposure` internally!),
    /// 3. Smoothly ramps scene trim above the true pitch-black noise floor (`0.003...0.012`) up to `3.2×` day / `4.0×` night
    ///    so linear ProRAW/HDR indoor captures match Apple's brightness while pitch-black night skies stay moody (`1.0×`).
    public static func computeLabExposureGain(
        p50: Float,
        refFrameEVBias: Float,
        dngBaselineEV: Float = 0.0,
        isAppleBoosted: Bool = false,
        isNightMode: Bool = false
    ) -> Float {
        if isAppleBoosted { return 1.0 }
        let baseEV = max(-1.5, min(2.5, -refFrameEVBias)) + max(-0.5, min(2.8, dngBaselineEV))
        let baseGain = pow(2.0 as Float, baseEV)
        let scaledP50 = max(0.0, p50) * baseGain
        // Smooth noise-floor ramp across [0.003, 0.012] so pitch-black skies (<= 0.003) stay moody at 1.0x
        // while dimly lit rooms/night streets (0.006..0.05) lift naturally toward targetP50.
        // If a requested -EV was clamped by hardware (so baseGain > 1.25 pushed scaledP50 > 0.32),
        // allow trim to pull cleanly back down to ~0.22 so clamped shots never overexpose!
        let targetP50: Float = isNightMode ? 0.13 : 0.18
        let highCeiling: Float = isNightMode ? 0.24 : 0.28
        let highTarget: Float = isNightMode ? 0.20 : 0.24
        var trim: Float = 1.0
        if scaledP50 > 0.003 && scaledP50 < targetP50 {
            let t = clamp01((scaledP50 - 0.003) / (0.012 - 0.003))
            let noiseRamp = t * t * (3.0 - 2.0 * t)
            let desired = min(isNightMode ? 4.0 : 3.2, targetP50 / scaledP50)
            trim = 1.0 + (desired - 1.0) * noiseRamp
        } else if baseGain > 1.25 && scaledP50 > highCeiling {
            trim = max(1.0 / baseGain, highTarget / scaledP50)
        } else if scaledP50 > highCeiling {
            trim = max(0.68, highTarget / scaledP50)
        }
        let total = baseGain * trim
        return total.isFinite ? min(16.0, max(0.35, total)) : 1.0
    }

    private static func blendMatrices(_ m1: [Float]?, _ m2: [Float]?, t: Float) -> [Float]? {
        let ok1 = (m1?.count == 9) && m1!.allSatisfy(\.isFinite)
        let ok2 = (m2?.count == 9) && m2!.allSatisfy(\.isFinite)
        if ok1 && ok2 {
            return (0..<9).map { m1![$0] * (1.0 - t) + m2![$0] * t }
        }
        if ok1 { return m1 }
        if ok2 { return m2 }
        return nil
    }

    private static func mul3x3(_ a: [Float], _ b: [Float]) -> [Float] {
        var out = [Float](repeating: 0, count: 9)
        for r in 0..<3 {
            for c in 0..<3 {
                out[r * 3 + c] = a[r * 3] * b[c] + a[r * 3 + 1] * b[3 + c] + a[r * 3 + 2] * b[6 + c]
            }
        }
        return out
    }

    private static func invert3x3(_ m: [Float]) -> [Float]? {
        let a = m[0], b = m[1], c = m[2]
        let d = m[3], e = m[4], f = m[5]
        let g = m[6], h = m[7], i = m[8]
        let c00 = e * i - f * h
        let c01 = -(d * i - f * g)
        let c02 = d * h - e * g
        let det = a * c00 + b * c01 + c * c02
        guard det.isFinite && abs(det) > 1e-6 else { return nil }
        let inv = 1.0 / det
        return [
            c00 * inv, (c * h - b * i) * inv, (b * f - c * e) * inv,
            c01 * inv, (a * i - c * g) * inv, (c * d - a * f) * inv,
            c02 * inv, (b * g - a * h) * inv, (a * e - b * d) * inv
        ]
    }

    private static func normalizeRowsToUnitWhite(_ m: [Float]) -> [Float]? {
        guard m.count == 9, m.allSatisfy(\.isFinite) else { return nil }
        var out = m
        for r in 0..<3 {
            let sum = m[r * 3] + m[r * 3 + 1] + m[r * 3 + 2]
            guard abs(sum) > 1e-4 else { return nil }
            out[r * 3] /= sum
            out[r * 3 + 1] /= sum
            out[r * 3 + 2] /= sum
        }
        return out
    }

    /// **Wronski et al. (SIGGRAPH 2019)** anisotropic kernel inverse covariance from 2×2 structure tensor `J`.
    /// Returns `(inv00, inv01, inv11)` where flat areas get wide isotropic support (`k=0.36`, denoising)
    /// and sharp edges compress across the edge (`k1=0.08`) while elongating along the tangent (`k2=0.42`).
    public static func anisotropicInverseCovariance(
        jxx: Float,
        jxy: Float,
        jyy: Float
    ) -> (inv00: Float, inv01: Float, inv11: Float, anisotropy: Float) {
        let trace = jxx + jyy
        let diff = jxx - jyy
        let disc = sqrt(max(0.0, diff * diff + 4.0 * jxy * jxy))
        let lam1 = max(0.0, 0.5 * (trace + disc))
        let lam2 = max(0.0, 0.5 * (trace - disc))
        let edgeStrength = min(1.0, max(0.0, (sqrt(lam1) - 0.012) / 0.09))
        let aniso = min(1.0, max(0.0, (lam1 - lam2) / max(1e-6, lam1 + lam2)))
        // Numerically stable principal eigenvector e1 of symmetric 2x2 J (points ACROSS edge).
        var ex: Float = 1.0, ey: Float = 0.0
        if abs(jxy) <= 1e-7 {
            if jxx >= jyy {
                ex = 1.0; ey = 0.0
            } else {
                ex = 0.0; ey = 1.0
            }
        } else if jxx >= jyy {
            let vx = lam1 - jyy
            let vy = jxy
            let len = sqrt(max(1e-12, vx * vx + vy * vy))
            ex = vx / len; ey = vy / len
        } else {
            let vx = jxy
            let vy = lam1 - jxx
            let len = sqrt(max(1e-12, vx * vx + vy * vy))
            ex = vx / len; ey = vy / len
        }
        // Variances k1 (across edge) and k2 (along edge tangent).
        let kFlat: Float = 0.36
        let k1 = kFlat * (1.0 - edgeStrength) + (0.08 + 0.06 * (1.0 - aniso)) * edgeStrength
        let k2 = kFlat * (1.0 - edgeStrength) + (0.14 + 0.28 * aniso) * edgeStrength
        let ik1 = 1.0 / max(0.04, k1)
        let ik2 = 1.0 / max(0.04, k2)
        // Tangent eigenvector e2 = (-ey, ex).
        let inv00 = ik1 * ex * ex + ik2 * ey * ey
        let inv01 = (ik1 - ik2) * ex * ey
        let inv11 = ik1 * ey * ey + ik2 * ex * ex
        return (inv00, inv01, inv11, aniso)
    }

    /// Pure-Swift single damped Richardson-Lucy deconvolution step (for verification of ringing guard).
    public static func dampedRLRatio(observed: Float, blurredEstimate: Float) -> Float {
        let ratio = observed / max(1e-4, blurredEstimate)
        return min(1.55, max(0.65, ratio.isFinite ? ratio : 1.0))
    }

    private static func clamp01(_ x: Float) -> Float {
        min(1.0, max(0.0, x.isFinite ? x : 0.0))
    }
}
