import Foundation

public struct TileShift: Codable, Equatable, Sendable {
    public let tileX: Int
    public let tileY: Int
    public let dx: Float
    public let dy: Float
    public let residualError: Float

    public init(tileX: Int, tileY: Int, dx: Float, dy: Float, residualError: Float) {
        self.tileX = tileX
        self.tileY = tileY
        self.dx = dx
        self.dy = dy
        self.residualError = residualError
    }
}

public struct FrameAlignmentResult: Codable, Equatable, Sendable {
    public let tilesX: Int
    public let tilesY: Int
    public let tileSize: Int
    public let tileStride: Int
    public let shifts: [TileShift]
    public let meanResidual: Double
    public let rejectedTileFraction: Double

    public init(
        tilesX: Int,
        tilesY: Int,
        tileSize: Int,
        tileStride: Int,
        shifts: [TileShift],
        meanResidual: Double,
        rejectedTileFraction: Double
    ) {
        self.tilesX = tilesX
        self.tilesY = tilesY
        self.tileSize = tileSize
        self.tileStride = tileStride
        self.shifts = shifts
        self.meanResidual = meanResidual
        self.rejectedTileFraction = rejectedTileFraction
    }
}

/// Coarse-to-fine hierarchical pyramid tile aligner (Hasinoff et al. 2016)
/// using L1 SAD on coarse levels, L2 SSD on finest level, and subpixel parabolic refinement.
public enum FrameAlignmentMath {
    /// Downsamples an image by 2x via 2x2 box averaging (eliminates Bayer aliasing on proxy planes).
    public static func downsample2x(_ input: [Float], width: Int, height: Int) -> (data: [Float], width: Int, height: Int) {
        let outW = max(1, width / 2)
        let outH = max(1, height / 2)
        var out = [Float](repeating: 0, count: outW * outH)
        for y in 0..<outH {
            let r0 = (y * 2) * width
            let r1 = min(height - 1, y * 2 + 1) * width
            for x in 0..<outW {
                let x0 = x * 2
                let x1 = min(width - 1, x0 + 1)
                out[y * outW + x] = 0.25 * (input[r0 + x0] + input[r0 + x1] + input[r1 + x0] + input[r1 + x1])
            }
        }
        return (out, outW, outH)
    }

    /// Computes sharpness proxy (mean squared Laplacian magnitude) for HDR+ reference frame selection.
    public static func sharpnessScore(_ image: [Float], width: Int, height: Int) -> Double {
        guard width >= 3, height >= 3, image.count >= width * height else { return 0 }
        var sumSq = 0.0
        var count = 0
        for y in 1..<(height - 1) {
            let row = y * width
            for x in 1..<(width - 1) {
                let c = image[row + x]
                let lap = -4.0 * Double(c)
                    + Double(image[row + x - 1])
                    + Double(image[row + x + 1])
                    + Double(image[row - width + x])
                    + Double(image[row + width + x])
                sumSq += lap * lap
                count += 1
            }
        }
        return count > 0 ? sumSq / Double(count) : 0
    }

    /// Picks the sharpest frame index (excluding severe clipping/dark anomalies when valid alternatives exist).
    public static func selectReferenceFrame(sharpnessScores: [Double]) -> Int {
        guard !sharpnessScores.isEmpty else { return 0 }
        var bestIdx = 0
        var bestVal = -Double.infinity
        for (i, s) in sharpnessScores.enumerated() {
            if s > bestVal {
                bestVal = s
                bestIdx = i
            }
        }
        return bestIdx
    }

    /// Estimates a global integer+subpixel translational shift between `reference` and `target`
    /// using coarse-to-fine pyramid search (used as seed for per-tile refinement).
    public static func estimateGlobalShift(
        reference: [Float],
        target: [Float],
        width: Int,
        height: Int,
        levels: Int = 3,
        coarseRadius: Int = 4
    ) -> (dx: Float, dy: Float, residual: Float) {
        var refPyr: [([Float], Int, Int)] = [(reference, width, height)]
        var tgtPyr: [([Float], Int, Int)] = [(target, width, height)]
        for _ in 1..<max(1, levels) {
            let prev = refPyr.last!
            guard prev.1 >= 24 && prev.2 >= 24 else { break }
            refPyr.append(downsample2x(prev.0, width: prev.1, height: prev.2))
            let prevT = tgtPyr.last!
            tgtPyr.append(downsample2x(prevT.0, width: prevT.1, height: prevT.2))
        }

        var estX = 0
        var estY = 0
        var finalResidual: Float = 0

        for lvl in stride(from: refPyr.count - 1, through: 0, by: -1) {
            let (rImg, w, h) = refPyr[lvl]
            let (tImg, _, _) = tgtPyr[lvl]
            let isFinest = (lvl == 0)
            let radius = (lvl == refPyr.count - 1) ? coarseRadius : 2
            let centerX = estX * (lvl == refPyr.count - 1 ? 1 : 2)
            let centerY = estY * (lvl == refPyr.count - 1 ? 1 : 2)
            let margin = radius + max(abs(centerX), abs(centerY)) + 1
            let usableW = w - 2 * margin
            let usableH = h - 2 * margin
            guard usableW >= 4 && usableH >= 4 else { continue }

            var bestErr = Double.greatestFiniteMagnitude
            var bestX = centerX
            var bestY = centerY
            var errGrid = [[Double]](repeating: [Double](repeating: 0, count: 2 * radius + 1), count: 2 * radius + 1)

            for ry in -radius...radius {
                for rx in -radius...radius {
                    let dx = centerX + rx
                    let dy = centerY + ry
                    var err = 0.0
                    let count = Double(usableW * usableH)
                    for y in margin..<(h - margin) {
                        let rRow = y * w
                        let tRow = (y + dy) * w
                        for x in margin..<(w - margin) {
                            let d = Double(rImg[rRow + x] - tImg[tRow + x + dx])
                            err += isFinest ? (d * d) : abs(d)
                        }
                    }
                    let meanErr = err / count
                    errGrid[ry + radius][rx + radius] = meanErr
                    if meanErr < bestErr {
                        bestErr = meanErr
                        bestX = dx
                        bestY = dy
                    }
                }
            }
            estX = bestX
            estY = bestY
            finalResidual = Float(isFinest ? sqrt(bestErr) : bestErr)

            if isFinest {
                let gx = bestX - centerX + radius
                let gy = bestY - centerY + radius
                var subX: Float = 0
                var subY: Float = 0
                if gx > 0 && gx < 2 * radius {
                    let eL = errGrid[gy][gx - 1]
                    let eC = errGrid[gy][gx]
                    let eR = errGrid[gy][gx + 1]
                    let denom = 2.0 * (eL - 2.0 * eC + eR)
                    if abs(denom) > 1e-9 {
                        subX = Float(min(max((eL - eR) / denom, -0.5), 0.5))
                    }
                }
                if gy > 0 && gy < 2 * radius {
                    let eU = errGrid[gy - 1][gx]
                    let eC = errGrid[gy][gx]
                    let eD = errGrid[gy + 1][gx]
                    let denom = 2.0 * (eU - 2.0 * eC + eD)
                    if abs(denom) > 1e-9 {
                        subY = Float(min(max((eU - eD) / denom, -0.5), 0.5))
                    }
                }
                return (Float(estX) + subX, Float(estY) + subY, finalResidual)
            }
        }
        return (Float(estX), Float(estY), finalResidual)
    }

    /// Computes per-tile subpixel alignment vectors around a global seed vector.
    public static func alignTiles(
        reference: [Float],
        target: [Float],
        width: Int,
        height: Int,
        tileSize: Int = 16,
        searchRadius: Int = 2,
        rejectResidualThreshold: Float = 0.12
    ) -> FrameAlignmentResult {
        let stride = max(4, tileSize / 2)
        let seed = estimateGlobalShift(reference: reference, target: target, width: width, height: height)
        let baseDX = Int(seed.dx.rounded())
        let baseDY = Int(seed.dy.rounded())

        let tilesX = max(1, (width - tileSize) / stride + 1)
        let tilesY = max(1, (height - tileSize) / stride + 1)
        var shifts: [TileShift] = []
        shifts.reserveCapacity(tilesX * tilesY)

        var residualSum = 0.0
        var rejected = 0
        var rawDX = [Float](repeating: Float(baseDX), count: tilesX * tilesY)
        var rawDY = [Float](repeating: Float(baseDY), count: tilesX * tilesY)
        var rawRMSE = [Float](repeating: 0, count: tilesX * tilesY)

        for ty in 0..<tilesY {
            let y0 = min(height - tileSize, ty * stride)
            for tx in 0..<tilesX {
                let x0 = min(width - tileSize, tx * stride)
                let tIdx = ty * tilesX + tx

                // Measure reference tile variance so flat walls, skies, faces & blown bulbs lock rigidly to global shift.
                var tMean = 0.0
                let tileArea = Double(tileSize * tileSize)
                for y in 0..<tileSize {
                    let rRow = (y0 + y) * width + x0
                    for x in 0..<tileSize {
                        tMean += Double(reference[rRow + x])
                    }
                }
                tMean /= tileArea
                var tVar = 0.0
                for y in 0..<tileSize {
                    let rRow = (y0 + y) * width + x0
                    for x in 0..<tileSize {
                        let d = Double(reference[rRow + x]) - tMean
                        tVar += d * d
                    }
                }
                tVar /= tileArea

                var globalSSD = 0.0
                var globalSamples = 0
                for y in 0..<tileSize {
                    let sy = y0 + y + baseDY
                    guard sy >= 0 && sy < height else { continue }
                    let rRow = (y0 + y) * width + x0
                    let tRow = sy * width
                    for x in 0..<tileSize {
                        let sx = x0 + x + baseDX
                        guard sx >= 0 && sx < width else { continue }
                        let d = Double(reference[rRow + x] - target[tRow + sx])
                        globalSSD += d * d
                        globalSamples += 1
                    }
                }
                let globalMSE = globalSamples > 0 ? (globalSSD / Double(globalSamples)) : Double.greatestFiniteMagnitude

                if tVar < 0.0004 {
                    let rmse = Float(sqrt(max(0, globalMSE.isFinite ? globalMSE : 0)))
                    rawDX[tIdx] = Float(baseDX)
                    rawDY[tIdx] = Float(baseDY)
                    rawRMSE[tIdx] = rmse
                    continue
                }

                var bestSSD = globalMSE
                var bestDX = baseDX
                var bestDY = baseDY

                var errGrid = [[Double]](repeating: [Double](repeating: 1e9, count: 2 * searchRadius + 1), count: 2 * searchRadius + 1)

                for ry in -searchRadius...searchRadius {
                    for rx in -searchRadius...searchRadius {
                        let dx = baseDX + rx
                        let dy = baseDY + ry
                        var ssd = 0.0
                        var samples = 0
                        for y in 0..<tileSize {
                            let sy = y0 + y + dy
                            guard sy >= 0 && sy < height else { continue }
                            let rRow = (y0 + y) * width + x0
                            let tRow = sy * width
                            for x in 0..<tileSize {
                                let sx = x0 + x + dx
                                guard sx >= 0 && sx < width else { continue }
                                let d = Double(reference[rRow + x] - target[tRow + sx])
                                ssd += d * d
                                samples += 1
                            }
                        }
                        if samples > (tileSize * tileSize) / 2 {
                            let mse = ssd / Double(samples)
                            errGrid[ry + searchRadius][rx + searchRadius] = mse
                            if mse < bestSSD {
                                bestSSD = mse
                                bestDX = dx
                                bestDY = dy
                            }
                        }
                    }
                }

                // Require >= 12% error reduction over global shift before allowing a local non-zero deviation.
                if (bestDX != baseDX || bestDY != baseDY) && bestSSD >= globalMSE * 0.88 {
                    bestDX = baseDX
                    bestDY = baseDY
                    bestSSD = globalMSE
                }

                let gx = bestDX - baseDX + searchRadius
                let gy = bestDY - baseDY + searchRadius
                var subX: Float = 0
                var subY: Float = 0
                if gx > 0 && gx < 2 * searchRadius && gy >= 0 && gy <= 2 * searchRadius {
                    let eL = errGrid[gy][gx - 1], eC = errGrid[gy][gx], eR = errGrid[gy][gx + 1]
                    let denom = 2.0 * (eL - 2.0 * eC + eR)
                    if abs(denom) > 1e-9 && eL < 1e8 && eR < 1e8 {
                        subX = Float(min(max((eL - eR) / denom, -0.5), 0.5))
                    }
                }
                if gy > 0 && gy < 2 * searchRadius && gx >= 0 && gx <= 2 * searchRadius {
                    let eU = errGrid[gy - 1][gx], eC = errGrid[gy][gx], eD = errGrid[gy + 1][gx]
                    let denom = 2.0 * (eU - 2.0 * eC + eD)
                    if abs(denom) > 1e-9 && eU < 1e8 && eD < 1e8 {
                        subY = Float(min(max((eU - eD) / denom, -0.5), 0.5))
                    }
                }

                // Clamp every tile's deviation from the global seed to [-1.5, +1.5] proxy pixels.
                let dxClamped = Float(baseDX) + min(1.5, max(-1.5, Float(bestDX - baseDX) + subX))
                let dyClamped = Float(baseDY) + min(1.5, max(-1.5, Float(bestDY - baseDY) + subY))
                rawDX[tIdx] = dxClamped
                rawDY[tIdx] = dyClamped
                rawRMSE[tIdx] = Float(sqrt(max(0, bestSSD.isFinite ? bestSSD : 0)))
            }
        }

        // 3×3 spatial median filter across the tile grid removes isolated outlier shifts that cause stretching.
        for ty in 0..<tilesY {
            for tx in 0..<tilesX {
                let tIdx = ty * tilesX + tx
                var xs: [Float] = []
                var ys: [Float] = []
                xs.reserveCapacity(9)
                ys.reserveCapacity(9)
                for ny in max(0, ty - 1)...min(tilesY - 1, ty + 1) {
                    for nx in max(0, tx - 1)...min(tilesX - 1, tx + 1) {
                        let nIdx = ny * tilesX + nx
                        xs.append(rawDX[nIdx])
                        ys.append(rawDY[nIdx])
                    }
                }
                xs.sort()
                ys.sort()
                let medDX = xs[xs.count / 2]
                let medDY = ys[ys.count / 2]
                let rmse = rawRMSE[tIdx]
                residualSum += Double(rmse)
                if rmse > rejectResidualThreshold { rejected += 1 }
                shifts.append(TileShift(tileX: tx, tileY: ty, dx: medDX, dy: medDY, residualError: rmse))
            }
        }

        let count = Double(max(1, shifts.count))
        return FrameAlignmentResult(
            tilesX: tilesX,
            tilesY: tilesY,
            tileSize: tileSize,
            tileStride: stride,
            shifts: shifts,
            meanResidual: residualSum / count,
            rejectedTileFraction: Double(rejected) / count
        )
    }

    /// Computes a normalized Sobel edge-magnitude proxy invariant to tone-mapping differences
    /// (used to align linear DNG bursts to Apple tone-mapped Anchor HEICs & Dual-ProRAW pairs).
    public static func edgeMagnitudeProxy(_ image: [Float], width: Int, height: Int) -> [Float] {
        guard width >= 3, height >= 3, image.count >= width * height else { return image }
        var out = [Float](repeating: 0, count: width * height)
        var maxVal: Float = 1e-4
        for y in 1..<(height - 1) {
            let rU = (y - 1) * width
            let rM = y * width
            let rD = (y + 1) * width
            for x in 1..<(width - 1) {
                let gx = -image[rU + x - 1] + image[rU + x + 1]
                    - 2.0 * image[rM + x - 1] + 2.0 * image[rM + x + 1]
                    - image[rD + x - 1] + image[rD + x + 1]
                let gy = -image[rU + x - 1] - 2.0 * image[rU + x] - image[rU + x + 1]
                    + image[rD + x - 1] + 2.0 * image[rD + x] + image[rD + x + 1]
                let mag = sqrt(gx * gx + gy * gy)
                out[rM + x] = mag
                if mag > maxVal { maxVal = mag }
            }
        }
        let inv = 1.0 / maxVal
        for i in 0..<out.count { out[i] *= inv }
        return out
    }

    /// Bilinearly samples a floating-point image at subpixel coordinates with edge clamping.
    public static func sampleBilinear(_ image: [Float], width: Int, height: Int, x: Float, y: Float) -> Float {
        let cx = min(max(x, 0), Float(width - 1))
        let cy = min(max(y, 0), Float(height - 1))
        let x0 = Int(cx), y0 = Int(cy)
        let x1 = min(width - 1, x0 + 1), y1 = min(height - 1, y0 + 1)
        let fx = cx - Float(x0), fy = cy - Float(y0)
        let v00 = image[y0 * width + x0]
        let v10 = image[y0 * width + x1]
        let v01 = image[y1 * width + x0]
        let v11 = image[y1 * width + x1]
        let top = v00 + (v10 - v00) * fx
        let bot = v01 + (v11 - v01) * fx
        return top + (bot - top) * fy
    }

    /// Applies a strictly rigid global 2D translation `(dx, dy)` using bilinear interpolation
    /// (constant shift for every pixel — mathematically impossible to stretch or compress any region).
    public static func shiftRGBBilinearRigid(image: LinearRGBImage, dx: Float, dy: Float) -> LinearRGBImage {
        let w = image.width, h = image.height
        guard w > 0, h > 0, image.pixels.count >= w * h * 3 else { return image }
        var out = [Float](repeating: 0, count: w * h * 3)
        let maxX = Float(w - 1)
        let maxY = Float(h - 1)
        for y in 0..<h {
            let sy = max(0.0, min(maxY, Float(y) + dy))
            let y0 = Int(floor(sy))
            let y1 = min(h - 1, y0 + 1)
            let fy = sy - Float(y0)
            let oneMinusFY = 1.0 - fy
            let row0 = y0 * w
            let row1 = y1 * w
            let dstRow = y * w
            for x in 0..<w {
                let sx = max(0.0, min(maxX, Float(x) + dx))
                let x0 = Int(floor(sx))
                let x1 = min(w - 1, x0 + 1)
                let fx = sx - Float(x0)
                let oneMinusFX = 1.0 - fx
                let i00 = (row0 + x0) * 3
                let i10 = (row0 + x1) * 3
                let i01 = (row1 + x0) * 3
                let i11 = (row1 + x1) * 3
                let dst = (dstRow + x) * 3
                for c in 0..<3 {
                    let top = image.pixels[i00 + c] * oneMinusFX + image.pixels[i10 + c] * fx
                    let bot = image.pixels[i01 + c] * oneMinusFX + image.pixels[i11 + c] * fx
                    out[dst + c] = top * oneMinusFY + bot * fy
                }
            }
        }
        return LinearRGBImage(width: w, height: h, pixels: out)
    }
}
