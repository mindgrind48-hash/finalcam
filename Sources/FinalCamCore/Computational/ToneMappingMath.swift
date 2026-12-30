import Foundation

/// Balanced HDR+ / Night Sight tone mapping, highlight shoulder roll-off,
/// face-aware backlit exposure balancing, and low-light gray-edge AWB.
public enum ToneMappingMath {
    /// Unit-preserving monotonic soft-knee highlight shoulder curve.
    /// Keeps values `<= knee` (e.g., shadows, midtones, skin tones at `170/255`) **strictly identical (`f(x) = x`)**,
    /// and rolls off ONLY highlights above `knee` smoothly toward `1.0` — NEVER darkening pure white SDR
    /// (`1.0 → 0.99+`) or creating dark rings around lifted faces!
    public static func highlightShoulder(_ x: Double, whitePoint: Double = 4.0) -> Double {
        let v = max(0.0, x)
        if whitePoint <= 1.01 { return min(1.0, v) }
        // Knee at 0.94 keeps pure white SDR bright (`f(1.0) = 0.986`, `f(0.85) = 0.85`, C1-continuous)
        // instead of greying whites down to 0.945!
        let knee = whitePoint >= 4.0 ? 0.94 : 0.88
        if v <= knee { return v }
        let headroom = 1.0 - knee
        let u = (v - knee) / headroom
        return min(1.0, knee + headroom * tanh(u))
    }

    /// Scene-adaptive Durand & Dorsey log-domain base compression curve (matches `applyDurandLocalToneMapToSDR`).
    /// Preserves crisp SDR white walls (`0.85` when `whiteRef <= 1.05`) while smoothly allocating upper
    /// display range across 4+ stops when bright LED bulbs or sunlight push `whiteRef` to `4..16+`.
    public static func compressHDRBase(linearLuma: Double, whiteRef: Double, shadowLift: Double = 0.22) -> Double {
        let safeL = max(1e-4, linearLuma)
        let wRef = max(0.90, whiteRef)
        let excess = max(0.0, log2(max(1.0, wRef)))
        let hdrT = min(1.0, max(0.0, excess / 3.0))
        let kneeLin = 0.90 - 0.36 * hdrT
        let targetPeak = 0.99 - 0.08 * hdrT
        let shLift = min(0.45, max(0.0, shadowLift)) * (1.0 - 0.15 * hdrT)

        var bc = log2(safeL)
        if bc < -1.2 {
            bc = -1.2 + (bc + 1.2) * (1.0 - shLift)
        }
        let baseLin = pow(2.0, bc)
        var comp = baseLin
        if baseLin > kneeLin && excess > 0.05 {
            let hr = max(0.05, targetPeak - kneeLin)
            let st = log2(baseLin / kneeLin)
            let stMax = max(0.8, log2(max(kneeLin * 1.5, wRef) / kneeLin))
            let u = st / stMax
            let compNorm = (u / (u + 0.70)) * 1.70
            comp = kneeLin + hr * compNorm
        }
        if comp > 0.88 {
            comp = 0.88 + 0.12 * tanh((comp - 0.88) / 0.12)
        }
        return min(1.0, max(0.0, comp))
    }

    /// Computes balanced face-aware exposure lift EV for backlit portraits.
    /// Never boosts faces aggressively into unnatural flat white or blows sky highlights.
    public static func computeBacklitFaceLiftEV(
        faceMeanLuma: Double?,
        targetFaceLuma: Double = 0.34,
        maxLiftEV: Double = 1.65
    ) -> Double {
        guard let fl = faceMeanLuma, fl > 0.005 else { return 0.0 }
        if fl >= targetFaceLuma { return 0.0 }
        let ratio = targetFaceLuma / fl
        return min(maxLiftEV, max(0.0, log2(ratio) * 0.72))
    }

    /// Computes natural ambient target median luma (Night mode intentionally stays darker than daylight HDR).
    public static func targetMedianLuma(isNightMode: Bool, sceneP50: Double) -> Double {
        if isNightMode {
            // Preserve authentic night atmosphere: never lift darkness to daytime brightness.
            return min(0.24, max(0.11, sceneP50 * 1.45 + 0.05))
        }
        return min(0.42, max(0.24, sceneP50 * 1.15 + 0.04))
    }

    /// Applies tone mapping to a linear RGB image with optional feathered face-lift mask
    /// and gentle highlight desaturation so bright skies stay natural instead of neon cyan/white.
    public static func toneMap(
        image: LinearRGBImage,
        exposureEV: Double = 0.0,
        highlightShoulderWhite: Double = 4.5,
        faceMask: [Float]? = nil,
        faceLiftEV: Double = 0.0,
        contrast: Double = 0.08
    ) -> LinearRGBImage {
        let count = image.width * image.height
        let globalGain = pow(2.0, exposureEV)
        var out = image.pixels

        for i in 0..<count {
            let base = i * 3
            let fWeight = (faceMask != nil && i < faceMask!.count) ? Double(min(max(faceMask![i], 0), 1)) : 0.0
            let gain = globalGain * pow(2.0, faceLiftEV * fWeight)

            let rIn = Double(image.pixels[base]) * gain
            let gIn = Double(image.pixels[base + 1]) * gain
            let bIn = Double(image.pixels[base + 2]) * gain

            let lumaIn = 0.2126 * rIn + 0.7152 * gIn + 0.0722 * bIn
            let lumaOut = highlightShoulder(lumaIn, whitePoint: highlightShoulderWhite)
            let scale = lumaIn > 1e-6 ? lumaOut / lumaIn : 1.0

            // Subtle highlight desaturation prevents harsh hue shifts near bright sun/sky.
            let desat = min(0.35, max(0.0, (lumaOut - 0.78) * 1.6))
            var r = (rIn * scale) * (1.0 - desat) + lumaOut * desat
            var g = (gIn * scale) * (1.0 - desat) + lumaOut * desat
            var b = (bIn * scale) * (1.0 - desat) + lumaOut * desat

            // Mild S-curve contrast centered near middle gray.
            if abs(contrast) > 0.001 {
                let cFactor = 1.0 + contrast * 0.45
                func scurve(_ x: Double) -> Double {
                    let clamped = min(max(x, 0.0), 1.0)
                    let shifted = (clamped - 0.18) * cFactor + 0.18
                    return min(max(shifted, 0.0), 1.0)
                }
                r = scurve(r)
                g = scurve(g)
                b = scurve(b)
            }

            out[base] = Float(min(max(r, 0.0), 1.0))
            out[base + 1] = Float(min(max(g, 0.0), 1.0))
            out[base + 2] = Float(min(max(b, 0.0), 1.0))
        }

        return LinearRGBImage(width: image.width, height: image.height, pixels: out)
    }

    /// Night-safe robust Minkowski-norm (p=6) illuminant estimation excluding clipped highlights
    /// and deep read-noise blacks, softly blended to preserve warm evening character.
    public static func estimateLowLightWhiteBalance(
        image: LinearRGBImage,
        blendWithNeutral: Double = 0.65
    ) -> (r: Float, g: Float, b: Float) {
        let count = image.width * image.height
        let p = 6.0
        var sumR = 0.0, sumG = 0.0, sumB = 0.0
        var used = 0

        for i in 0..<count {
            let base = i * 3
            let r = Double(image.pixels[base])
            let g = Double(image.pixels[base + 1])
            let b = Double(image.pixels[base + 2])
            let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
            guard luma > 0.025 && luma < 0.90 else { continue }
            sumR += pow(max(r, 1e-6), p)
            sumG += pow(max(g, 1e-6), p)
            sumB += pow(max(b, 1e-6), p)
            used += 1
        }

        guard used > 16 else { return (1.0, 1.0, 1.0) }
        let nR = pow(sumR / Double(used), 1.0 / p)
        let nG = pow(sumG / Double(used), 1.0 / p)
        let nB = pow(sumB / Double(used), 1.0 / p)
        let avg = (nR + nG + nB) / 3.0

        let rawGR = min(max(avg / max(nR, 1e-5), 0.72), 1.45)
        let rawGB = min(max(avg / max(nB, 1e-5), 0.72), 1.45)
        let gR = Float(1.0 + (rawGR - 1.0) * blendWithNeutral)
        let gB = Float(1.0 + (rawGB - 1.0) * blendWithNeutral)
        return (gR, 1.0, gB)
    }
}
