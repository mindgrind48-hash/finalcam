import Foundation

/// Mertens et al. (Pacific Graphics 2007) Multi-Scale Laplacian Pyramid Exposure Fusion.
/// Combines multiple exposure frames (or synthetic EV brackets from a single linear HDR composite)
/// using well-exposedness, local Laplacian contrast, and mild saturation weights — keeping
/// sun/sky detail AND natural midtone contrast without flat HDR halos or nuclear brightness.
public enum ExposureFusionMath {
    /// Computes normalized per-pixel Mertens fusion weights across `frames` (interleaved RGB `[0...1]`).
    public static func computeWeights(
        frames: [LinearRGBImage],
        contrastPower: Double = 1.0,
        saturationPower: Double = 0.65,
        exposednessPower: Double = 1.0,
        exposednessSigma: Double = 0.28
    ) -> [[Float]] {
        guard let first = frames.first else { return [] }
        let w = first.width
        let h = first.height
        let count = w * h
        let nFrames = frames.count
        guard nFrames > 0, count > 0 else { return [] }

        // Precompute min/max peak channel across all frames per pixel to identify genuine bright emitters (LED bulbs/speculars).
        var minPeakAcrossFrames = [Float](repeating: 1.0, count: count)
        var maxPeakAcrossFrames = [Float](repeating: 0.0, count: count)
        for f in 0..<nFrames {
            let px = frames[f].pixels
            guard px.count >= count * 3 else { continue }
            for i in 0..<count {
                let b = i * 3
                let pk = max(px[b], max(px[b + 1], px[b + 2]))
                if pk < minPeakAcrossFrames[i] { minPeakAcrossFrames[i] = pk }
                if pk > maxPeakAcrossFrames[i] { maxPeakAcrossFrames[i] = pk }
            }
        }

        var rawWeights = frames.map { _ in [Float](repeating: 0, count: count) }
        let twoSigma2 = 2.0 * exposednessSigma * exposednessSigma

        for f in 0..<nFrames {
            let px = frames[f].pixels
            guard px.count >= count * 3 else { continue }
            var luma = [Float](repeating: 0, count: count)
            for i in 0..<count {
                let b = i * 3
                luma[i] = 0.2126 * px[b] + 0.7152 * px[b + 1] + 0.0722 * px[b + 2]
            }

            for y in 0..<h {
                for x in 0..<w {
                    let i = y * w + x
                    let b = i * 3
                    let r = Double(min(max(px[b], 0), 1))
                    let g = Double(min(max(px[b + 1], 0), 1))
                    let bl = Double(min(max(px[b + 2], 0), 1))

                    // 1) Local Laplacian contrast on luminance (additive floor prevents weight underflow on flat skies/walls)
                    let cL = luma[y * w + max(0, x - 1)]
                    let cR = luma[y * w + min(w - 1, x + 1)]
                    let cU = luma[max(0, y - 1) * w + x]
                    let cD = luma[min(h - 1, y + 1) * w + x]
                    let lap = abs(Double(4.0 * luma[i] - cL - cR - cU - cD))
                    let wC = pow(lap + 0.02, contrastPower)

                    // 2) Saturation (standard deviation across RGB; additive floor preserves neutral-gray well-exposedness)
                    let mean = (r + g + bl) / 3.0
                    let sat = sqrt(max(0.0, ((r - mean) * (r - mean) + (g - mean) * (g - mean) + (bl - mean) * (bl - mean)) / 3.0))
                    let wS = pow(sat + 0.02, saturationPower)

                    // 3) Well-exposedness Gaussian centered at 0.54 (wider sigma keeps pure whites luminous, not grey!)
                    let eR = exp(-pow(r - 0.54, 2.0) / twoSigma2)
                    let eG = exp(-pow(g - 0.54, 2.0) / twoSigma2)
                    let eB = exp(-pow(bl - 0.54, 2.0) / twoSigma2)
                    var wE = pow(max(1e-8, eR * eG * eB), exposednessPower)

                    // Bright-emitter highlight detail balance (C1-smooth): prevents BOTH grey blob collapse
                    // AND clipped white blowout by keeping natural luminous weight across detailed (-EV) and bright (0/+EV) frames.
                    let peak = max(r, max(g, bl))
                    let minP = Double(minPeakAcrossFrames[i])
                    let maxP = Double(maxPeakAcrossFrames[i])
                    if minP > 0.50 && maxP > 0.90 {
                        let tMin = min(1.0, max(0.0, (minP - 0.50) / 0.15))
                        let tMax = min(1.0, max(0.0, (maxP - 0.90) / 0.06))
                        let emitStrength = (tMin * tMin * (3.0 - 2.0 * tMin)) * (tMax * tMax * (3.0 - 2.0 * tMax))
                        // Favor detailed unclipped highlights (0.60..0.90) over clipped 1.0 white while keeping luminous brightness (~0.80..0.92).
                        let tClip = min(1.0, max(0.0, (peak - 0.88) / 0.12))
                        let sClip = tClip * tClip * (3.0 - 2.0 * tClip)
                        let desiredE = 0.78 - 0.36 * sClip
                        wE = wE + (desiredE - wE) * emitStrength
                    }

                    rawWeights[f][i] = Float(max(1e-12, wC * wS * wE))
                }
            }
        }

        // Normalize weights across all exposures per pixel so sum == 1.0.
        for i in 0..<count {
            var sum: Float = 0
            for f in 0..<nFrames { sum += rawWeights[f][i] }
            let inv = sum > 1e-12 ? 1.0 / sum : (1.0 / Float(nFrames))
            for f in 0..<nFrames { rawWeights[f][i] *= inv }
        }
        return rawWeights
    }

    /// Generates 3 synthetic linear exposures (`-evSpread`, `0`, `+evSpread`) from a single linear HDR image.
    public static func makeSyntheticBracket(from hdr: LinearRGBImage, evSpread: Double = 1.65) -> [LinearRGBImage] {
        let gains = [pow(2.0, -evSpread), 1.0, pow(2.0, evSpread)]
        return gains.map { g in
            let gf = Float(g)
            let pixels = hdr.pixels.map { Float(ToneMappingMath.highlightShoulder(Double($0 * gf), whitePoint: 6.0)) }
            return LinearRGBImage(width: hdr.width, height: hdr.height, pixels: pixels)
        }
    }

    /// Full multi-scale Laplacian pyramid exposure fusion (up to `levels` pyramid tiers).
    public static func fuse(frames: [LinearRGBImage], levels: Int = 5) -> LinearRGBImage {
        guard let first = frames.first else {
            return LinearRGBImage(width: 0, height: 0, pixels: [])
        }
        if frames.count == 1 { return first }
        let weights = computeWeights(frames: frames)
        let w = first.width
        let h = first.height
        let maxLevels = max(1, min(levels, Int(floor(log2(Double(min(w, h))))) - 1))

        // Build Gaussian pyramids for weights and Laplacian pyramids for RGB images.
        var fusedLap: [LinearRGBImage] = []
        let weightPyramids = weights.map { buildGaussianPyramidGray($0, width: w, height: h, levels: maxLevels) }
        let imgLapPyramids = frames.map { buildLaplacianPyramidRGB($0, levels: maxLevels) }

        for lvl in 0..<maxLevels {
            let lw = imgLapPyramids[0][lvl].width
            let lh = imgLapPyramids[0][lvl].height
            var acc = [Float](repeating: 0, count: lw * lh * 3)
            for i in 0..<(lw * lh) {
                var wSum: Float = 0
                for f in 0..<frames.count { wSum += weightPyramids[f][lvl].data[i] }
                let invW = wSum > 1e-12 ? (1.0 / wSum) : (1.0 / Float(frames.count))
                let b = i * 3
                for f in 0..<frames.count {
                    let wt = weightPyramids[f][lvl].data[i] * invW
                    let lapLvl = imgLapPyramids[f][lvl].pixels
                    acc[b] += lapLvl[b] * wt
                    acc[b + 1] += lapLvl[b + 1] * wt
                    acc[b + 2] += lapLvl[b + 2] * wt
                }
            }
            fusedLap.append(LinearRGBImage(width: lw, height: lh, pixels: acc))
        }

        // Collapse Laplacian pyramid from coarsest back to full resolution.
        var current = fusedLap[maxLevels - 1]
        for lvl in stride(from: maxLevels - 2, through: 0, by: -1) {
            let target = fusedLap[lvl]
            let up = upsampleRGB(current, toWidth: target.width, toHeight: target.height)
            var sum = [Float](repeating: 0, count: target.pixels.count)
            for i in 0..<sum.count {
                sum[i] = up.pixels[i] + target.pixels[i]
            }
            current = LinearRGBImage(width: target.width, height: target.height, pixels: sum)
        }

        let clamped = current.pixels.map { min(1.0, max(0.0, $0)) }
        return LinearRGBImage(width: w, height: h, pixels: clamped)
    }

    private struct GrayPlane { let data: [Float]; let width: Int; let height: Int }

    private static func buildGaussianPyramidGray(_ data: [Float], width: Int, height: Int, levels: Int) -> [GrayPlane] {
        var pyr: [GrayPlane] = [GrayPlane(data: data, width: width, height: height)]
        for _ in 1..<levels {
            let prev = pyr.last!
            let blurred = SkinTextureMath.boxFilter(prev.data, width: prev.width, height: prev.height, radius: 1)
            let down = FrameAlignmentMath.downsample2x(blurred, width: prev.width, height: prev.height)
            pyr.append(GrayPlane(data: down.data, width: down.width, height: down.height))
        }
        return pyr
    }

    private static func buildLaplacianPyramidRGB(_ img: LinearRGBImage, levels: Int) -> [LinearRGBImage] {
        var gauss: [LinearRGBImage] = [img]
        for _ in 1..<levels {
            let prev = gauss.last!
            gauss.append(blurAndDownsampleRGB(prev))
        }
        var lap: [LinearRGBImage] = []
        for lvl in 0..<(levels - 1) {
            let cur = gauss[lvl]
            let up = upsampleRGB(gauss[lvl + 1], toWidth: cur.width, toHeight: cur.height)
            var diff = [Float](repeating: 0, count: cur.pixels.count)
            for i in 0..<diff.count { diff[i] = cur.pixels[i] - up.pixels[i] }
            lap.append(LinearRGBImage(width: cur.width, height: cur.height, pixels: diff))
        }
        lap.append(gauss[levels - 1])
        return lap
    }

    private static func blurAndDownsampleRGB(_ img: LinearRGBImage) -> LinearRGBImage {
        let outW = max(1, img.width / 2)
        let outH = max(1, img.height / 2)
        var out = [Float](repeating: 0, count: outW * outH * 3)
        for y in 0..<outH {
            let r0 = (y * 2) * img.width
            let r1 = min(img.height - 1, y * 2 + 1) * img.width
            for x in 0..<outW {
                let x0 = x * 2
                let x1 = min(img.width - 1, x0 + 1)
                let d = (y * outW + x) * 3
                for c in 0..<3 {
                    let s00 = img.pixels[(r0 + x0) * 3 + c]
                    let s10 = img.pixels[(r0 + x1) * 3 + c]
                    let s01 = img.pixels[(r1 + x0) * 3 + c]
                    let s11 = img.pixels[(r1 + x1) * 3 + c]
                    out[d + c] = 0.25 * (s00 + s10 + s01 + s11)
                }
            }
        }
        return LinearRGBImage(width: outW, height: outH, pixels: out)
    }

    private static func upsampleRGB(_ img: LinearRGBImage, toWidth dstW: Int, toHeight dstH: Int) -> LinearRGBImage {
        var out = [Float](repeating: 0, count: dstW * dstH * 3)
        for y in 0..<dstH {
            let fy = (Float(y) + 0.5) * Float(img.height) / Float(max(1, dstH)) - 0.5
            let y0 = max(0, min(img.height - 1, Int(floor(fy))))
            let y1 = max(0, min(img.height - 1, y0 + 1))
            let wy = max(0, min(1, fy - Float(y0)))
            for x in 0..<dstW {
                let fx = (Float(x) + 0.5) * Float(img.width) / Float(max(1, dstW)) - 0.5
                let x0 = max(0, min(img.width - 1, Int(floor(fx))))
                let x1 = max(0, min(img.width - 1, x0 + 1))
                let wx = max(0, min(1, fx - Float(x0)))
                let d = (y * dstW + x) * 3
                for c in 0..<3 {
                    let top = img.pixels[(y0 * img.width + x0) * 3 + c] * (1 - wx) + img.pixels[(y0 * img.width + x1) * 3 + c] * wx
                    let bot = img.pixels[(y1 * img.width + x0) * 3 + c] * (1 - wx) + img.pixels[(y1 * img.width + x1) * 3 + c] * wx
                    out[d + c] = top * (1 - wy) + bot * wy
                }
            }
        }
        return LinearRGBImage(width: dstW, height: dstH, pixels: out)
    }
}
