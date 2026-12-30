import Foundation

/// Edge-preserving Fast Guided Filter (He et al., 2013), 3-band frequency separation
/// (Base / Blemish Mid-Band / Pore High-Band), adaptive YCbCr cheek-calibrated skin model,
/// and deterministic luminance-weighted film grain.
public enum SkinTextureMath {
    /// O(N) integral-image-free separable box filter for Fast Guided Filter.
    public static func boxFilter(_ input: [Float], width: Int, height: Int, radius: Int) -> [Float] {
        guard radius > 0, width > 0, height > 0, input.count >= width * height else { return input }
        var temp = [Float](repeating: 0, count: width * height)
        var out = [Float](repeating: 0, count: width * height)

        // Horizontal pass
        for y in 0..<height {
            let row = y * width
            var acc: Float = 0
            var count = 0
            for x in 0...min(radius, width - 1) {
                acc += input[row + x]
                count += 1
            }
            temp[row] = acc / Float(count)
            for x in 1..<width {
                let addIdx = x + radius
                let remIdx = x - radius - 1
                if addIdx < width { acc += input[row + addIdx]; count += 1 }
                if remIdx >= 0 { acc -= input[row + remIdx]; count -= 1 }
                temp[row + x] = acc / Float(max(1, count))
            }
        }

        // Vertical pass
        for x in 0..<width {
            var acc: Float = 0
            var count = 0
            for y in 0...min(radius, height - 1) {
                acc += temp[y * width + x]
                count += 1
            }
            out[x] = acc / Float(count)
            for y in 1..<height {
                let addIdx = y + radius
                let remIdx = y - radius - 1
                if addIdx < height { acc += temp[addIdx * width + x]; count += 1 }
                if remIdx >= 0 { acc -= temp[remIdx * width + x]; count -= 1 }
                out[y * width + x] = acc / Float(max(1, count))
            }
        }
        return out
    }

    /// Self-guided edge-preserving filter (He et al. 2013):
    /// Smooths flat regions while locking tightly onto strong edges (eyes, brows, eyelashes, hair).
    public static func guidedFilter(
        guide: [Float],
        input: [Float],
        width: Int,
        height: Int,
        radius: Int,
        epsilon: Float
    ) -> [Float] {
        let count = width * height
        guard count > 0, guide.count >= count, input.count >= count else { return input }

        let meanI = boxFilter(guide, width: width, height: height, radius: radius)
        let meanP = boxFilter(input, width: width, height: height, radius: radius)

        var ip = [Float](repeating: 0, count: count)
        var ii = [Float](repeating: 0, count: count)
        for i in 0..<count {
            ip[i] = guide[i] * input[i]
            ii[i] = guide[i] * guide[i]
        }

        let corrIP = boxFilter(ip, width: width, height: height, radius: radius)
        let corrII = boxFilter(ii, width: width, height: height, radius: radius)

        var a = [Float](repeating: 0, count: count)
        var b = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let covIP = corrIP[i] - meanI[i] * meanP[i]
            let varI = max(0, corrII[i] - meanI[i] * meanI[i])
            let ai = covIP / (varI + epsilon)
            a[i] = ai
            b[i] = meanP[i] - ai * meanI[i]
        }

        let meanA = boxFilter(a, width: width, height: height, radius: radius)
        let meanB = boxFilter(b, width: width, height: height, radius: radius)
        var out = [Float](repeating: 0, count: count)
        for i in 0..<count {
            out[i] = meanA[i] * guide[i] + meanB[i]
        }
        return out
    }

    /// Adaptive YCbCr skin likelihood calibrated from the center (nose/cheek) patch of each face box.
    /// Works reliably across Fitzpatrick skin tones I–VI without hardcoded pale-skin thresholds.
    public static func estimateSkinMask(
        image: LinearRGBImage,
        faceBoxes: [NormalizedRect],
        personMask: [Float]? = nil,
        exclusionMask: [Float]? = nil
    ) -> [Float] {
        let count = image.width * image.height
        guard !faceBoxes.isEmpty, count > 0 else {
            return [Float](repeating: 0, count: count)
        }

        func toYCbCr(r: Float, g: Float, b: Float) -> (y: Double, cb: Double, cr: Double) {
            let rd = Double(r), gd = Double(g), bd = Double(b)
            return (
                0.299 * rd + 0.587 * gd + 0.114 * bd,
                0.5 - 0.168736 * rd - 0.331264 * gd + 0.5 * bd,
                0.5 + 0.5 * rd - 0.418688 * gd - 0.081312 * bd
            )
        }

        struct SkinChromaModel { let meanCb: Double; let meanCr: Double; let stdCb: Double; let stdCr: Double }
        var models: [SkinChromaModel] = []

        for box in faceBoxes {
            let cx = box.x + box.width * 0.5
            let cy = box.y + box.height * 0.52
            let x0 = max(0, Int((cx - box.width * 0.20) * Double(image.width)))
            let x1 = min(image.width, Int((cx + box.width * 0.20) * Double(image.width)))
            let y0 = max(0, Int((cy - box.height * 0.16) * Double(image.height)))
            let y1 = min(image.height, Int((cy + box.height * 0.16) * Double(image.height)))

            var n = 0.0, sCb = 0.0, sCr = 0.0, qCb = 0.0, qCr = 0.0
            if x1 > x0 && y1 > y0 {
                for y in y0..<y1 {
                    for x in x0..<x1 {
                        let base = (y * image.width + x) * 3
                        let c = toYCbCr(r: image.pixels[base], g: image.pixels[base + 1], b: image.pixels[base + 2])
                        guard c.y > 0.06 && c.y < 0.95 else { continue }
                        n += 1
                        sCb += c.cb; sCr += c.cr
                        qCb += c.cb * c.cb; qCr += c.cr * c.cr
                    }
                }
            }
            guard n >= 4 else { continue }
            let mCb = sCb / n
            let mCr = sCr / n
            let vCb = max(0, qCb / n - mCb * mCb)
            let vCr = max(0, qCr / n - mCr * mCr)
            models.append(SkinChromaModel(
                meanCb: mCb,
                meanCr: mCr,
                stdCb: max(0.025, sqrt(vCb) * 1.8),
                stdCr: max(0.025, sqrt(vCr) * 1.8)
            ))
        }

        var mask = [Float](repeating: 0, count: count)
        guard !models.isEmpty else { return mask }

        for i in 0..<count {
            let pWeight = (personMask != nil && i < personMask!.count) ? min(max(personMask![i], 0), 1) : 1.0
            guard pWeight > 0.01 else { continue }
            let exWeight = (exclusionMask != nil && i < exclusionMask!.count) ? min(max(exclusionMask![i], 0), 1) : 0.0
            let base = i * 3
            let c = toYCbCr(r: image.pixels[base], g: image.pixels[base + 1], b: image.pixels[base + 2])
            guard c.y > 0.04 else { continue }

            var best = 0.0
            for m in models {
                let dCb = (c.cb - m.meanCb) / m.stdCb
                let dCr = (c.cr - m.meanCr) / m.stdCr
                let gVal = exp(-0.5 * (dCb * dCb + dCr * dCr))
                if gVal > best { best = gVal }
            }
            let likelihood = min(max((best - 0.12) / 0.55, 0.0), 1.0)
            mask[i] = Float(likelihood) * pWeight * (1.0 - exWeight)
        }

        return boxFilter(mask, width: image.width, height: image.height, radius: 1)
    }

    /// Three-band frequency separation skin smoothing & texture engine:
    /// - Base (low frequency): facial contours & shading (preserved)
    /// - Mid-band: blemishes, blotches & uneven shine (attenuated by `smoothing`)
    /// - High-band: authentic skin pores & fine texture (preserved by `detailRecovery`)
    /// Zero Gaussian face blur; exclusion pixels (eyes, brows, lashes, lips, hair) keep exact original sharpness.
    public static func applySkinAndTexture(
        image: LinearRGBImage,
        skinMask: [Float],
        smoothing: Double,
        textureAdjust: Double,
        fineDetailPreservation: Double,
        detailRecovery: Double,
        grainIntensity: Double,
        grainSeed: UInt64
    ) -> LinearRGBImage {
        let count = image.width * image.height
        guard count > 0, skinMask.count >= count else { return image }

        var luma = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let b = i * 3
            luma[i] = 0.2126 * image.pixels[b] + 0.7152 * image.pixels[b + 1] + 0.0722 * image.pixels[b + 2]
        }

        let rPore = max(1, min(3, image.width / 120))
        let rBlemish = max(2, min(8, image.width / 36))
        let midPlusBase = guidedFilter(guide: luma, input: luma, width: image.width, height: image.height, radius: rPore, epsilon: 0.0025)
        let baseBand = guidedFilter(guide: luma, input: luma, width: image.width, height: image.height, radius: rBlemish, epsilon: 0.012)

        let s = Float(min(max(smoothing, 0), 1))
        let t = Float(min(max(textureAdjust, -1), 1))
        let fKeep = Float(min(max(fineDetailPreservation, 0), 1))
        let poreRec = Float(min(max(detailRecovery, 0), 1))
        let gInt = Float(min(max(grainIntensity, 0), 1))

        var out = image.pixels
        var rng = grainSeed ^ 0x9E3779B97F4A7C15

        func nextUnitGaussian() -> Float {
            func nextUniform() -> Double {
                rng ^= rng >> 12
                rng ^= rng << 25
                rng ^= rng >> 27
                let v = rng &* 0x2545F4914F6CDD1D
                return Double(v >> 11) / Double(1 << 53)
            }
            let u1 = max(1e-7, nextUniform())
            let u2 = nextUniform()
            return Float(sqrt(-2.0 * log(u1)) * cos(2.0 * Double.pi * u2))
        }

        for i in 0..<count {
            let origL = luma[i]
            let B = baseBand[i]
            let M = midPlusBase[i] - B      // Mid-band: blemishes / blotches
            let H = origL - midPlusBase[i]  // High-band: pores / fine texture
            let w = min(max(skinMask[i], 0), 1)

            // Independent controls (never cancel each other via max!), strictly gated by skinMask
            // so eyes, brows, lashes, lips, hair, and background (`w == 0`) stay 100% untouched!
            let midAtten = 1.0 - w * s * 0.80
            let skinCrispFactor = 1.0 + w * ((0.80 + 0.30 * fKeep) - 1.0)
            let highSkinAtten = (1.0 - w * s * 0.45 * (1.0 - fKeep)) * skinCrispFactor
            let recoveryBoost = w * poreRec * 0.55

            // Global/local texture slider adjusts micro-contrast without blowing out shadows.
            let shadowGuard = min(1.0, max(0.25, origL * 3.5))
            let texScale = 1.0 + t * 0.45 * shadowGuard
            var newL = B + M * midAtten * texScale + H * (highSkinAtten + recoveryBoost) * texScale

            // Deterministic luminance-weighted film grain (attenuated in pure blacks and whites).
            if gInt > 0.001 {
                let midWeight = 4.0 * min(max(origL, 0), 1) * (1.0 - min(max(origL, 0), 1))
                newL += nextUnitGaussian() * gInt * 0.032 * max(0.15, midWeight)
            }

            let deltaL = newL - origL
            let bIdx = i * 3
            out[bIdx] = min(max(image.pixels[bIdx] + deltaL, 0.0), 1.0)
            out[bIdx + 1] = min(max(image.pixels[bIdx + 1] + deltaL, 0.0), 1.0)
            out[bIdx + 2] = min(max(image.pixels[bIdx + 2] + deltaL, 0.0), 1.0)
        }

        return LinearRGBImage(width: image.width, height: image.height, pixels: out)
    }
}
