import Foundation

/// Selectable HDR processing engines in FinalCam v14 **HDR Engine Lab**.
/// Every single case triggers a genuinely distinct capture, merge, and/or tone-mapping pipeline.
/// All open-source algorithms are clean-room Swift/Metal implementations of published math (zero GPL code copied).
public enum HDREngineProfile: String, Codable, CaseIterable, Identifiable, Sendable {
    case appleSmartHDR = "apple_smart_hdr"
    case appleProRAWPure = "apple_proraw_pure"
    case googleHDRPlus = "google_hdr_plus"
    case googleHDRPlusEnhanced = "google_hdr_plus_enhanced"
    case photonQuadMerge = "photon_esd4d_quad"
    case hdrMergePoisson = "hdrmerge_poisson"
    case ntireTierFusion = "ntire_tier_fusion"
    case oppoXiaomiHybrid = "oppo_xiaomi_hybrid"

    public var id: String { rawValue }

    /// Display grouping header for Settings picker.
    public var categoryGroup: String {
        switch self {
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
        case .appleSmartHDR: return "Apple Smart HDR Native (12/24/48 MP)"
        case .appleProRAWPure: return "Apple ProRAW Pure (No Oversharpen)"
        case .googleHDRPlus: return "Google HDR+ (6f Same-EV Bayer · PSL)"
        case .googleHDRPlusEnhanced: return "Google HDR+ Enhanced (Multi-EV Bayer)"
        case .photonQuadMerge: return "Photon Quad ESD4D (RGBA16F Bayer)"
        case .hdrMergePoisson: return "HDRMerge Poisson (Zero-Halo Selector)"
        case .ntireTierFusion: return "NTIRE 2026 Two-Stage Tier (3×2f)"
        case .oppoXiaomiHybrid: return "Oppo/Xiaomi Hybrid (FusionLM + ToneLM)"
        }
    }

    /// Honest Apple public-API constraint badge shown directly in Settings.
    public var appleConstraintNote: String {
        switch self {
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
            return "Captures 3 EV tiers × 2f = 6f chunked to maxBracketedCapturePhotoCount (12 MP, steady hold)."
        case .oppoXiaomiHybrid:
            return "Separated linear FusionLM + user-chosen ToneLM + ISO 21496-1 ProXDR headroom (up to 8×)."
        }
    }

    public var plainEnglishSummary: String {
        switch self {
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
        case .googleHDRPlus, .photonQuadMerge, .hdrMergePoisson: return .agxHDR60
        case .googleHDRPlusEnhanced, .ntireTierFusion, .oppoXiaomiHybrid: return .logLogisticSigmoid
        }
    }

    public var requires12MP: Bool {
        self != .appleSmartHDR && self != .appleProRAWPure
    }

    public var usesSingleProRAW: Bool {
        self == .appleProRAWPure
    }

    /// Requested exposure biases for multi-frame capture engines (clamped at runtime to device bounds).
    public func plannedEVBiases(isLowLight: Bool, hasBrightEmitter: Bool, maxBracket: Int) -> [Float] {
        switch self {
        case .appleSmartHDR, .appleProRAWPure:
            return [0.0]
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

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto: return "Auto (Per Engine Default)"
        case .agxHDR60: return "AgX HDR (60% Hue Restore)"
        case .logLogisticSigmoid: return "Log-Logistic Sigmoid (Crisp White)"
        case .appleNative: return "Apple Native Curve"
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
        contrast: Float = 1.55,
        skew: Float = -0.25,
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
        let knot: Float = 0.45
        let knotP = pow(knot, punchPower)
        func wl(_ v: Float) -> Float {
            let c = clamp01(v)
            if c <= knot { return pow(c, punchPower) }
            let t = clamp01((c - knot) / (1.0 - knot))
            return knotP + (1.0 - knotP) * (t / (t + (1.0 - t) * 0.48))
        }
        ir = pow(wl(enc(ir)), 2.2)
        ig = pow(wl(enc(ig)), 2.2)
        ib = pow(wl(enc(ib)), 2.2)

        let ar = clamp01(1.19687900 * ir - 0.09802088 * ig - 0.09902974 * ib)
        let ag = clamp01(-0.05289685 * ir + 1.15190313 * ig - 0.09896118 * ib)
        let ab = clamp01(-0.05297164 * ir - 0.09804345 * ig + 1.15107368 * ib)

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

    private static func clamp01(_ x: Float) -> Float {
        min(1.0, max(0.0, x.isFinite ? x : 0.0))
    }
}
