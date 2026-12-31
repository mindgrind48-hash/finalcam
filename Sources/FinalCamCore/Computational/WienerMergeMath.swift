import Foundation

public struct WienerNoiseModel: Codable, Equatable, Sendable {
    public let shotNoiseAlpha: Double
    public let readNoiseBeta: Double
    public let blackLevel: Double
    public let shrinkageFactorC: Double

    public init(
        shotNoiseAlpha: Double = 0.0008,
        readNoiseBeta: Double = 0.00012,
        blackLevel: Double = 0.0,
        shrinkageFactorC: Double = 8.0
    ) {
        self.shotNoiseAlpha = shotNoiseAlpha
        self.readNoiseBeta = readNoiseBeta
        self.blackLevel = blackLevel
        self.shrinkageFactorC = shrinkageFactorC
    }

    /// Computes expected per-pixel noise variance at normalized intensity `meanIntensity`.
    public func variance(at meanIntensity: Double) -> Double {
        let signal = max(0.0, meanIntensity - blackLevel)
        return max(1e-7, shotNoiseAlpha * signal + readNoiseBeta)
    }

    /// Calibrates a conservative noise model from sensor ISO when DNG NoiseProfile is absent.
    public static func fromISO(_ iso: Double) -> WienerNoiseModel {
        let scale = max(0.5, iso / 100.0)
        return WienerNoiseModel(
            shotNoiseAlpha: 0.00045 * scale,
            readNoiseBeta: 0.00004 * scale * scale,
            blackLevel: 0.0,
            shrinkageFactorC: 8.0
        )
    }
}

public struct WienerMergeOutput: Sendable {
    public let merged: [Float]
    public let averageGhostRejectionWeight: Double
    public let mergedFrameCount: Int

    public init(merged: [Float], averageGhostRejectionWeight: Double, mergedFrameCount: Int) {
        self.merged = merged
        self.averageGhostRejectionWeight = averageGhostRejectionWeight
        self.mergedFrameCount = mergedFrameCount
    }
}

/// Overlapping raised-cosine windowed 2D DFT Wiener temporal merge engine
/// implementing Hasinoff et al. (SIGGRAPH Asia 2016) Equation 4:
///   A_k(w) = |D_k(w)|^2 / (|D_k(w)|^2 + c * sigma^2)
///   F_hat(w) = F_r(w) + (1 / N) * sum_{k != r} (1 - A_k(w)) * (F_k(w) - F_r(w))
public enum WienerMergeMath {
    /// Modified raised-cosine analysis/synthesis window for 50%-overlap COLA reconstruction.
    public static func raisedCosineWindow(size N: Int) -> [Double] {
        var w = [Double](repeating: 0, count: N * N)
        let denom = Double(N)
        for y in 0..<N {
            let wy = sin(Double.pi * (Double(y) + 0.5) / denom)
            for x in 0..<N {
                let wx = sin(Double.pi * (Double(x) + 0.5) / denom)
                w[y * N + x] = wx * wy
            }
        }
        return w
    }

    /// 1D Radix-2 Cooley-Tukey FFT (size must be power of 2).
    static func fft1D(_ real: inout [Double], _ imag: inout [Double], inverse: Bool) {
        let n = real.count
        precondition(n > 0 && (n & (n - 1)) == 0, "FFT size must be a power of 2")

        var j = 0
        for i in 1..<n {
            var bit = n >> 1
            while (j & bit) != 0 {
                j ^= bit
                bit >>= 1
            }
            j ^= bit
            if i < j {
                real.swapAt(i, j)
                imag.swapAt(i, j)
            }
        }

        var len = 2
        while len <= n {
            let ang = 2.0 * Double.pi / Double(len) * (inverse ? 1.0 : -1.0)
            let wlenR = cos(ang)
            let wlenI = sin(ang)
            var i = 0
            while i < n {
                var wR = 1.0
                var wI = 0.0
                for k in 0..<(len / 2) {
                    let uR = real[i + k], uI = imag[i + k]
                    let vIdx = i + k + len / 2
                    let vR = real[vIdx] * wR - imag[vIdx] * wI
                    let vI = real[vIdx] * wI + imag[vIdx] * wR
                    real[i + k] = uR + vR
                    imag[i + k] = uI + vI
                    real[vIdx] = uR - vR
                    imag[vIdx] = uI - vI
                    let nextR = wR * wlenR - wI * wlenI
                    wI = wR * wlenI + wI * wlenR
                    wR = nextR
                }
                i += len
            }
            len <<= 1
        }

        if inverse {
            let invN = 1.0 / Double(n)
            for i in 0..<n {
                real[i] *= invN
                imag[i] *= invN
            }
        }
    }

    static func fft2D(_ real: inout [Double], _ imag: inout [Double], size N: Int, inverse: Bool) {
        var rowR = [Double](repeating: 0, count: N)
        var rowI = [Double](repeating: 0, count: N)
        for y in 0..<N {
            let off = y * N
            for x in 0..<N {
                rowR[x] = real[off + x]
                rowI[x] = imag[off + x]
            }
            fft1D(&rowR, &rowI, inverse: inverse)
            for x in 0..<N {
                real[off + x] = rowR[x]
                imag[off + x] = rowI[x]
            }
        }
        var colR = [Double](repeating: 0, count: N)
        var colI = [Double](repeating: 0, count: N)
        for x in 0..<N {
            for y in 0..<N {
                colR[y] = real[y * N + x]
                colI[y] = imag[y * N + x]
            }
            fft1D(&colR, &colI, inverse: inverse)
            for y in 0..<N {
                real[y * N + x] = colR[y]
                imag[y * N + x] = colI[y]
            }
        }
    }

    /// Merges a burst of grayscale/single-channel frames onto `referenceIndex`
    /// using 50%-overlap Hann-windowed 2D FFT Wiener shrinkage to boost SNR while suppressing ghosts.
    public static func mergeBurst(
        frames: [[Float]],
        width: Int,
        height: Int,
        referenceIndex: Int,
        noiseModel: WienerNoiseModel,
        tileSize: Int = 16,
        perFrameAlignments: [FrameAlignmentResult]? = nil
    ) -> WienerMergeOutput {
        guard !frames.isEmpty else {
            return WienerMergeOutput(merged: [], averageGhostRejectionWeight: 0, mergedFrameCount: 0)
        }
        let safeRef = min(max(referenceIndex, 0), frames.count - 1)
        let ref = frames[safeRef]
        let requestedTile = max(4, tileSize)
        var pow2Tile = 4
        while pow2Tile * 2 <= requestedTile { pow2Tile <<= 1 }
        let N = pow2Tile
        guard frames.count > 1, width >= N, height >= N else {
            return WienerMergeOutput(merged: ref, averageGhostRejectionWeight: 0, mergedFrameCount: 1)
        }
        let stride = N / 2
        let win = raisedCosineWindow(size: N)
        let count = frames.count

        var outAcc = [Double](repeating: 0, count: width * height)
        var wAcc = [Double](repeating: 0, count: width * height)
        var totalRejection = 0.0
        var totalFreqBins = 0

        // Ensure border coverage by clamping the final tile origin to width-N / height-N.
        var ys: [Int] = []
        var y = 0
        while y < height - N {
            ys.append(y)
            y += stride
        }
        ys.append(height - N)

        var xs: [Int] = []
        var x = 0
        while x < width - N {
            xs.append(x)
            x += stride
        }
        xs.append(width - N)

        for (tyIdx, y0) in ys.enumerated() {
            for (txIdx, x0) in xs.enumerated() {
                var refR = [Double](repeating: 0, count: N * N)
                var refI = [Double](repeating: 0, count: N * N)
                var meanTile = 0.0

                for py in 0..<N {
                    let row = (y0 + py) * width + x0
                    for px in 0..<N {
                        let v = Double(ref[row + px])
                        meanTile += v
                        refR[py * N + px] = v * win[py * N + px]
                    }
                }
                meanTile /= Double(N * N)
                let sigma2 = noiseModel.variance(at: meanTile)
                // Parseval scaling for windowed 2D FFT power spectrum.
                let fftNoisePower = noiseModel.shrinkageFactorC * sigma2 * Double(N * N)

                fft2D(&refR, &refI, size: N, inverse: false)

                var sumR = refR
                var sumI = refI

                for k in 0..<count where k != safeRef {
                    let alt = frames[k]
                    var shiftX: Float = 0
                    var shiftY: Float = 0
                    if let aligns = perFrameAlignments, k < aligns.count {
                        let al = aligns[k]
                        let clampedTX = min(txIdx, al.tilesX - 1)
                        let clampedTY = min(tyIdx, al.tilesY - 1)
                        let idx = clampedTY * al.tilesX + clampedTX
                        if idx >= 0 && idx < al.shifts.count {
                            shiftX = al.shifts[idx].dx
                            shiftY = al.shifts[idx].dy
                        }
                    }

                    var altR = [Double](repeating: 0, count: N * N)
                    var altI = [Double](repeating: 0, count: N * N)
                    for py in 0..<N {
                        for px in 0..<N {
                            let sx = Float(x0 + px) + shiftX
                            let sy = Float(y0 + py) + shiftY
                            let sampled = FrameAlignmentMath.sampleBilinear(alt, width: width, height: height, x: sx, y: sy)
                            altR[py * N + px] = Double(sampled) * win[py * N + px]
                        }
                    }

                    fft2D(&altR, &altI, size: N, inverse: false)

                    for i in 0..<(N * N) {
                        let dR = altR[i] - refR[i]
                        let dI = altI[i] - refI[i]
                        let dMag2 = dR * dR + dI * dI
                        let aK = dMag2 / (dMag2 + fftNoisePower) // 0 = merge fully, 1 = reject ghost
                        let keepAlt = 1.0 - aK
                        sumR[i] += refR[i] + keepAlt * dR
                        sumI[i] += refI[i] + keepAlt * dI
                        totalRejection += aK
                        totalFreqBins += 1
                    }
                }

                let invCount = 1.0 / Double(count)
                for i in 0..<(N * N) {
                    sumR[i] *= invCount
                    sumI[i] *= invCount
                }

                fft2D(&sumR, &sumI, size: N, inverse: true)

                for py in 0..<N {
                    let row = (y0 + py) * width + x0
                    for px in 0..<N {
                        let idx = py * N + px
                        let wVal = win[idx]
                        outAcc[row + px] += sumR[idx] * wVal
                        wAcc[row + px] += wVal * wVal
                    }
                }
            }
        }

        var merged = [Float](repeating: 0, count: width * height)
        for i in 0..<(width * height) {
            merged[i] = wAcc[i] > 1e-8 ? Float(outAcc[i] / wAcc[i]) : ref[i]
        }

        let avgReject = totalFreqBins > 0 ? totalRejection / Double(totalFreqBins) : 0
        return WienerMergeOutput(
            merged: merged,
            averageGhostRejectionWeight: avgReject,
            mergedFrameCount: count
        )
    }
}
