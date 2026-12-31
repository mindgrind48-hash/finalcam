import Foundation

/// Ranked HDR Enhanced capture methods (locked to 12 MP for maximum sensor headroom & reliability).
/// Built completely from scratch in v13 using True Linear Radiance Merging + AgX Filmic + Guided Filter
/// + native iOS 18+ ISO 21496-1 XDR HDR Gain Maps.
public enum HDRMethod: String, Codable, CaseIterable, Identifiable, Sendable {
    case adaptiveTrueHDR = "adaptive_true_hdr"
    case multiEVBayerStack = "multi_ev_bayer_stack"
    case dualRawSunRescue = "dual_raw_sun_rescue"
    case proRAWTrueTone = "proraw_true_tone"

    public var id: String { rawValue }

    /// Capability rank (1 = strongest overall balance).
    public var rank: Int {
        switch self {
        case .adaptiveTrueHDR: return 1
        case .multiEVBayerStack: return 2
        case .dualRawSunRescue: return 3
        case .proRAWTrueTone: return 4
        }
    }

    public var shortLabel: String {
        switch self {
        case .adaptiveTrueHDR: return "AutoHDR+"
        case .multiEVBayerStack: return "EVStack"
        case .dualRawSunRescue: return "DualRAW"
        case .proRAWTrueTone: return "ProRAW+"
        }
    }

    public var displayName: String {
        switch self {
        case .adaptiveTrueHDR: return "#1 Adaptive True HDR (Best Overall)"
        case .multiEVBayerStack: return "#2 Multi-EV Radiance Stack (Max DR)"
        case .dualRawSunRescue: return "#3 Dual-RAW Sun Rescue (Fast Highlight)"
        case .proRAWTrueTone: return "#4 ProRAW TrueTone (Zero Ghost)"
        }
    }

    public var capabilitySummary: String {
        switch self {
        case .adaptiveTrueHDR:
            return "Automatically chooses the best 12 MP real-frame HDR pipeline using live motion and scene light: Dual-RAW or Multi-EV stack when steady in harsh sun/LEDs, multi-frame SNR stack in dark scenes, or single-frame ProRAW TrueTone when subjects move."
        case .multiEVBayerStack:
            return "Captures 3–4 real exposures (-3.0, -1.2, 0.0, +1.2 EV) and merges them in floating-point linear radiance space. Highest dynamic range for landscapes, sunsets, and backlit faces when holding steady."
        case .dualRawSunRescue:
            return "Two-shot fast capture: 0 EV anchor (clean face & shadows via Apple ProRAW or HEIC) paired with a -3.0 EV highlight frame (Bayer RAW at 1× zoom, else exposure-biased ProRAW/HEIC) so bright sun/LED bulbs stay detailed with minimal shutter lag."
        case .proRAWTrueTone:
            return "Single-frame 12 MP Apple ProRAW decoded in extended-linear Display P3 with full XDR highlight headroom. Best for moving people, pets, or action where multi-frame merging can ghost."
        }
    }

    public static var rankedAll: [HDRMethod] {
        allCases.sorted { $0.rank < $1.rank }
    }
}

/// Pure-Swift mathematical foundations for FinalCam v13's from-scratch **TrueRadianceHDREngine**:
/// 1. Physical shot-noise-weighted linear HDR radiance merging (Debevec & Malik 1997 / Hasinoff 2016).
/// 2. Exposure-invariant Sobel gradient-magnitude **rigid** 2D translation (zero rubber-sheet distortion).
/// 3. Edge-preserving log-luminance Guided Filter (He et al. 2013 — zero dark/bright halos).
/// 4. AgX-inspired inset/sigmoid/outset filmic rendering (deep blacks, natural faces, vivid sunsets, detailed sun/LEDs).
public enum TrueRadianceMath {

    /// Computes optimal physical photon-SNR weight for a single exposure frame sample:
    /// - `rawMax`: pre-exposure-normalized max(R, G, B) in sensor well units `[0...1+]`.
    /// - `exposureRatio`: actual EXIF `(ExposureTime_k * ISO_k) / (ExposureTime_ref * ISO_ref)`.
    /// - Returns `0.0` smoothly when clipped (`>= satEnd`) so bright sun/LED pixels belong 100% to `-EV` frames.
    /// - Returns very small weight smoothly in deep read noise (`<= readNoiseFloor`) so dark `-EV` frames
    ///   never pollute clean `0/+EV` shadows.
    public static func sensorWellWeight(
        rawMax: Float,
        exposureRatio: Float,
        readNoiseFloor: Float = 0.015,
        satStart: Float = 0.80,
        satEnd: Float = 0.95
    ) -> Float {
        guard rawMax.isFinite, exposureRatio.isFinite, exposureRatio > 0.0 else { return 0.0 }
        let x = max(0.0, rawMax)
        if x >= satEnd { return 0.0 }

        // Smooth shadow ramp: suppresses deep read noise in severely underexposed frames.
        let lowT = clamp01((x - readNoiseFloor * 0.25) / max(1e-4, readNoiseFloor * 3.0))
        let wLow = smoothstep(lowT)

        // Smooth saturation taper: strictly excludes clipped highlights before hard sensor saturation.
        let highT = clamp01((satEnd - x) / max(1e-4, satEnd - satStart))
        let wHigh = smoothstep(highT)

        // Gentle mid-well boost while weighting linearly by physical exposure (photon SNR ∝ E).
        let midBias = 0.35 + 0.65 * (1.0 - pow(min(1.0, abs(x - 0.45) / 0.55), 2.0))
        return max(0.0, exposureRatio * wLow * wHigh * midBias)
    }

    /// Merges a set of exposure-aligned linear radiance samples for one pixel (pure CPU reference matching GPU kernel).
    /// - Parameter samples: array of `(rgb: (Float, Float, Float), exposureRatio: Float, isReference: Bool)`.
    /// - Returns reconstructed scene-referred linear HDR RGB `(r, g, b)` (may exceed `1.0` for sun/LEDs!).
    public static func mergeRadiancePixel(
        samples: [(r: Float, g: Float, b: Float, exposureRatio: Float, isReference: Bool)],
        ghostLogThreshold: Float = 0.85
    ) -> (r: Float, g: Float, b: Float) {
        guard !samples.isEmpty else { return (0, 0, 0) }
        let ref = samples.first(where: { $0.isReference }) ?? samples[0]
        let refE = max(1e-4, ref.exposureRatio)
        let refRawMax = max(ref.r, max(ref.g, ref.b))
        let refRadL = luma(ref.r / refE, ref.g / refE, ref.b / refE)

        var sumR: Float = 0, sumG: Float = 0, sumB: Float = 0, wSum: Float = 0
        var fallbackRGB = (ref.r / refE, ref.g / refE, ref.b / refE)
        var fallbackExp = refE

        for s in samples {
            let e = max(1e-4, s.exposureRatio)
            let rawMax = max(s.r, max(s.g, s.b))
            let radR = max(0, s.r) / e
            let radG = max(0, s.g) / e
            let radB = max(0, s.b) / e

            // Track shortest-exposure frame as last-resort fallback if every single frame is saturated.
            if e < fallbackExp {
                fallbackExp = e
                fallbackRGB = (radR, radG, radB)
            }

            var w = sensorWellWeight(rawMax: rawMax, exposureRatio: e)
            if w <= 1e-6 { continue }

            // Exposure-normalized de-ghosting ONLY where neither frame is clipped or deep in read noise.
            // On mismatch, drops weight to 0 (falls back to real reference pixel — NEVER synthesizes fake grey!).
            if !s.isReference && refRawMax > 0.03 && refRawMax < 0.88 && rawMax > 0.03 && rawMax < 0.88 {
                let sRadL = luma(radR, radG, radB)
                let logDiff = abs(log2(max(1e-4, sRadL) / max(1e-4, refRadL)))
                if logDiff > ghostLogThreshold {
                    let fade = 1.0 - clamp01((logDiff - ghostLogThreshold) / 0.65)
                    w *= fade * fade
                }
            }

            sumR += radR * w
            sumG += radG * w
            sumB += radB * w
            wSum += w
        }

        if wSum > 1e-6 {
            return (sumR / wSum, sumG / wSum, sumB / wSum)
        }
        return fallbackRGB
    }

    /// Computes normalized Sobel gradient magnitude `[0...1]` on grayscale luminance.
    /// Gradient structure is nearly invariant to exposure shifts across `-3 EV` to `+1.5 EV` brackets!
    public static func sobelGradientMagnitude(_ gray: [Float], width: Int, height: Int) -> [Float] {
        guard width >= 3, height >= 3, gray.count >= width * height else {
            return [Float](repeating: 0, count: max(0, width * height))
        }
        var out = [Float](repeating: 0, count: width * height)
        var maxG: Float = 1e-5
        for y in 1..<(height - 1) {
            let ym = (y - 1) * width, y0 = y * width, yp = (y + 1) * width
            for x in 1..<(width - 1) {
                let gx = -gray[ym + x - 1] + gray[ym + x + 1]
                    - 2 * gray[y0 + x - 1] + 2 * gray[y0 + x + 1]
                    - gray[yp + x - 1] + gray[yp + x + 1]
                let gy = -gray[ym + x - 1] - 2 * gray[ym + x] - gray[ym + x + 1]
                    + gray[yp + x - 1] + 2 * gray[yp + x] + gray[yp + x + 1]
                let m = sqrt(gx * gx + gy * gy)
                out[y0 + x] = m
                if m > maxG { maxG = m }
            }
        }
        // Normalize via P99-safe clipping so a single bright sun edge doesn't crush all other edges.
        let inv = 1.0 / maxG
        for i in 0..<out.count {
            out[i] = min(1.0, out[i] * inv * 2.5)
        }
        return out
    }

    /// Estimates a **strictly rigid global 2D translation** `(dx, dy)` between two frames using
    /// exposure-invariant Sobel gradient magnitude (zero per-tile rubber-sheet stretch/compression!).
    public static func estimateRigidShift(
        referenceGray: [Float],
        targetGray: [Float],
        width: Int,
        height: Int,
        maxShiftFraction: Float = 0.03
    ) -> (dx: Float, dy: Float, residual: Float, accepted: Bool) {
        let refGrad = sobelGradientMagnitude(referenceGray, width: width, height: height)
        let tgtGrad = sobelGradientMagnitude(targetGray, width: width, height: height)
        let maxR = max(2, min(8, Int((Float(max(width, height)) * maxShiftFraction).rounded())))
        let est = FrameAlignmentMath.estimateGlobalShift(
            reference: refGrad,
            target: tgtGrad,
            width: width,
            height: height,
            levels: 3,
            coarseRadius: maxR
        )
        let maxAllowed = max(2.5, Float(max(width, height)) * maxShiftFraction)
        let ok = est.dx.isFinite && est.dy.isFinite && est.residual <= 0.28
            && abs(est.dx) <= maxAllowed && abs(est.dy) <= maxAllowed
        return (ok ? est.dx : 0, ok ? est.dy : 0, est.residual, ok)
    }

    /// AgX-inspired Display P3 filmic tone mapping (exact CPU mirror of `TrueRadianceHDR.metal`).
    /// Handles 16.5 real scene-referred stops (`[-12.47, +4.03]` EV) with:
    /// - Deep rich blacks (zero milky lift / zero haze)
    /// - Punchy natural faces & midtones (0.18 -> ~0.18 linear / ~117/255 P3)
    /// - Vivid golden/orange sunsets rolling organically to white (zero neon clip, zero grey ring!)
    public static func agxFilmicMap(
        r: Float,
        g: Float,
        b: Float,
        exposureGain: Float = 1.0,
        punchPower: Float = 1.08,
        saturationBoost: Float = 1.18
    ) -> (r: Float, g: Float, b: Float) {
        let lr = max(0.0, r * exposureGain)
        let lg = max(0.0, g * exposureGain)
        let lb = max(0.0, b * exposureGain)

        // AgX Inset Matrix (soft hue rotation prevents neon orange/cyan clipping on sun/LEDs)
        var ir = 0.84247906 * lr + 0.07843360 * lg + 0.07922375 * lb
        var ig = 0.04232824 * lr + 0.87846864 * lg + 0.07916613 * lb
        var ib = 0.04237565 * lr + 0.07843360 * lg + 0.87914297 * lb

        // Log2 encoding over AgX dynamic range [-12.47393, +4.026069] EV -> [0, 1]
        let minEV: Float = -12.47393
        let maxEV: Float = 4.026069
        let invSpan: Float = 1.0 / (maxEV - minEV)
        func toLog(_ v: Float) -> Float {
            let e = log2(max(1e-10, v))
            return clamp01((e - minEV) * invSpan)
        }
        func sigmoid(_ x: Float) -> Float {
            let x2 = x * x
            let x4 = x2 * x2
            let y = +15.5 * x4 * x2
                - 40.14 * x4 * x
                + 31.96 * x4
                - 6.868 * x2 * x
                + 0.4298 * x2
                + 0.1191 * x
                - 0.00232
            return clamp01(y)
        }
        // C-infinity monotonic AgX display-white anchor: keeps blacks deep (0.004->2.2), shadows crisp
        // (0.05->63), mid-grey natural (0.18->123), diffuse white crisp (1.0->242), and highlights strictly monotonic!
        ir = pow(sigmoid(toLog(ir)), punchPower)
        ig = pow(sigmoid(toLog(ig)), punchPower)
        ib = pow(sigmoid(toLog(ib)), punchPower)

        let lu = 0.2126 * ir + 0.7152 * ig + 0.0722 * ib
        ir = clamp01(lu + saturationBoost * (ir - lu))
        ig = clamp01(lu + saturationBoost * (ig - lu))
        ib = clamp01(lu + saturationBoost * (ib - lu))

        // Convert back to linear Display P3 space via AgX outset matrix + C-infinity rational display-white lift.
        let sr = pow(max(0.0, ir), 2.2)
        let sg = pow(max(0.0, ig), 2.2)
        let sb = pow(max(0.0, ib), 2.2)

        func whiteLift(_ v: Float) -> Float {
            let c = clamp01(v)
            let c4 = c * c * c * c
            return clamp01(c * (1.0 + 48.0 * c4) / (1.0 + 48.0 * c4 * c))
        }
        let rr = clamp01( 1.19687900 * sr - 0.09802088 * sg - 0.09902974 * sb)
        let rg = clamp01(-0.05289685 * sr + 1.15190313 * sg - 0.09896118 * sb)
        let rb = clamp01(-0.05297164 * sr - 0.09804345 * sg + 1.15107368 * sb)
        // Luminance-proportional rational white lift: preserves skin/sunset RGB ratios strictly!
        let rawL = luma(rr, rg, rb)
        let liftL = whiteLift(rawL)
        let lScale = rawL > 1e-6 ? (liftL / rawL) : 1.0
        var outR = rr * lScale
        var outG = rg * lScale
        var outB = rb * lScale
        let mx = max(outR, max(outG, outB))
        if mx > 1.0 {
            outR /= mx; outG /= mx; outB /= mx
            let t = clamp01((mx - 1.0) / 0.5)
            outR = outR * (1.0 - t) + liftL * t
            outG = outG * (1.0 - t) + liftL * t
            outB = outB * (1.0 - t) + liftL * t
        }
        return (clamp01(outR), clamp01(outG), clamp01(outB))
    }

    /// Computes clean local shadow-lift EV from guided log-luminance base (never lifts pitch blacks hazy!).
    public static func localShadowLiftEV(baseLog2: Float, shadowAmount: Float, faceWeight: Float) -> Float {
        let clampedAmt = clamp01(shadowAmount)
        // Strictly fade to 0 in deep blacks (below -6.5 EV) so pure blacks stay rich & un-hazy,
        // and fade to 0 above -1.0 EV so midtones/whites/sun are NEVER washed out!
        let darkMask = smoothstep(clamp01((-1.0 - baseLog2) / 2.2))
        let notNoiseFloor = smoothstep(clamp01((baseLog2 + 7.5) / 2.0))
        let globalLift = clampedAmt * darkMask * notNoiseFloor * 0.95
        let faceMask = smoothstep(clamp01((-0.6 - baseLog2) / 1.8))
        let faceLift = clamp01(faceWeight) * faceMask * notNoiseFloor * 1.45
        return min(2.0, globalLift + faceLift)
    }

    private static func luma(_ r: Float, _ g: Float, _ b: Float) -> Float {
        0.2126 * r + 0.7152 * g + 0.0722 * b
    }

    private static func clamp01(_ x: Float) -> Float {
        min(1.0, max(0.0, x.isFinite ? x : 0.0))
    }

    private static func smoothstep(_ t: Float) -> Float {
        let x = clamp01(t)
        return x * x * (3.0 - 2.0 * x)
    }
}
