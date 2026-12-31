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

        // When personMask is nil, gate skin smoothing strictly to expanded face ellipses so walls/wood stay untouched!
        var faceGate: [Float]? = nil
        if personMask == nil {
            var g = [Float](repeating: 0, count: count)
            for box in faceBoxes {
                let cx = box.x + box.width * 0.5
                let cy = box.y + box.height * 0.5
                let rx = max(0.02, box.width * 0.68)
                let ry = max(0.02, box.height * 0.78)
                let x0 = max(0, Int((cx - rx * 1.15) * Double(image.width)))
                let x1 = min(image.width, Int((cx + rx * 1.15) * Double(image.width)))
                let y0 = max(0, Int((cy - ry * 1.15) * Double(image.height)))
                let y1 = min(image.height, Int((cy + ry * 1.15) * Double(image.height)))
                for y in y0..<y1 {
                    let ny = (Double(y) / Double(max(1, image.height)) - cy) / ry
                    for x in x0..<x1 {
                        let nx = (Double(x) / Double(max(1, image.width)) - cx) / rx
                        let d = sqrt(nx * nx + ny * ny)
                        let w = max(0.0, min(1.0, (1.15 - d) / 0.30))
                        let sm = Float(w * w * (3.0 - 2.0 * w))
                        if sm > g[y * image.width + x] { g[y * image.width + x] = sm }
                    }
                }
            }
            faceGate = g
        }

        for i in 0..<count {
            let pWeight: Float
            if let pm = personMask, i < pm.count {
                pWeight = min(max(pm[i], 0), 1)
            } else if let fg = faceGate {
                pWeight = fg[i]
            } else {
                pWeight = 0.0
            }
            guard pWeight > 0.01 else { continue }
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
            mask[i] = Float(likelihood) * pWeight
        }

        // Feather BEFORE applying exclusion mask so eyes/brows/lips never get blurred bleed!
        var feathered = boxFilter(mask, width: image.width, height: image.height, radius: 1)
        if let ex = exclusionMask {
            for i in 0..<min(count, ex.count) {
                feathered[i] *= (1.0 - min(max(ex[i], 0), 1))
            }
        }
        return feathered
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
        naturalSkinTone: Double = 0.0,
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
        let nTone = Float(min(max(naturalSkinTone, 0), 1))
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

            // Independent controls (Build #31): fineDetailPreservation resists smoothing; skinDetailRecovery actively restores micro-texture.
            let midAtten = 1.0 - w * s * 0.80
            let highAtten = 1.0 - w * s * 0.82 * (1.0 - fKeep)
            let shadowGuard = min(1.0, max(0.25, origL * 3.5))
            let texScale = 1.0 + t * 0.45 * shadowGuard
            let highOut = H * highAtten * texScale + H * w * poreRec * 0.75 * shadowGuard
            var newL = B + M * midAtten * texScale + highOut

            // Deterministic luminance-weighted film grain (attenuated in pure blacks and whites).
            if gInt > 0.001 {
                let midWeight = 4.0 * min(max(origL, 0), 1) * (1.0 - min(max(origL, 0), 1))
                newL += nextUnitGaussian() * gInt * 0.032 * max(0.15, midWeight)
            }

            // Hue-preserving luminance ratio scaling matching SkinTexture.metal.
            let bIdx = i * 3
            let lScale = origL > 1e-4 ? min(4.0, max(0.0, newL / origL)) : 1.0
            var rOut = min(max(origL > 1e-4 ? image.pixels[bIdx] * lScale : max(0.0, newL), 0.0), 1.0)
            var gOut = min(max(origL > 1e-4 ? image.pixels[bIdx + 1] * lScale : max(0.0, newL), 0.0), 1.0)
            var bOut = min(max(origL > 1e-4 ? image.pixels[bIdx + 2] * lScale : max(0.0, newL), 0.0), 1.0)

            // Independent Fitzpatrick-safe perceptual redness calming (works even when skinSmoothing == 0!).
            if nTone > 0.001 && w > 0.001 {
                let pr = pow(rOut, 1.0 / 2.2)
                let pg = pow(gOut, 1.0 / 2.2)
                let pb = pow(bOut, 1.0 / 2.2)
                let pL = max(0.08, 0.2126 * pr + 0.7152 * pg + 0.0722 * pb)
                let redRatio = (pr - pg) / pL
                let excess = max(0.0, redRatio - 0.18)
                if excess > 0.0 {
                    let calm = w * nTone * min(1.0, excess * 2.2) * 0.55
                    let targetR = pg + 0.18 * pL
                    let nr = pr + (targetR - pr) * calm
                    let ng = pg + (pL - pg) * calm * 0.15
                    let nb = pb + (pL - pb) * calm * 0.08
                    rOut = min(max(pow(max(0, nr), 2.2), 0.0), 1.0)
                    gOut = min(max(pow(max(0, ng), 2.2), 0.0), 1.0)
                    bOut = min(max(pow(max(0, nb), 2.2), 0.0), 1.0)
                }
            }

            out[bIdx] = rOut
            out[bIdx + 1] = gOut
            out[bIdx + 2] = bOut
        }

        return LinearRGBImage(width: image.width, height: image.height, pixels: out)
    }
}
