import Foundation

public enum BayerPattern: String, Codable, CaseIterable, Sendable {
    case rggb
    case bggr
    case grbg
    case gbrg

    /// Returns channel index: 0 = R, 1 = G, 2 = B.
    public func channel(atX x: Int, y: Int) -> Int {
        let evenX = (x & 1) == 0
        let evenY = (y & 1) == 0
        switch self {
        case .rggb:
            if evenY { return evenX ? 0 : 1 } else { return evenX ? 1 : 2 }
        case .bggr:
            if evenY { return evenX ? 2 : 1 } else { return evenX ? 1 : 0 }
        case .grbg:
            if evenY { return evenX ? 1 : 0 } else { return evenX ? 2 : 1 }
        case .gbrg:
            if evenY { return evenX ? 1 : 2 } else { return evenX ? 0 : 1 }
        }
    }
}

public struct LinearRGBImage: Sendable {
    public let width: Int
    public let height: Int
    /// Interleaved RGB floats `[r, g, b, r, g, b, ...]`.
    public var pixels: [Float]

    public init(width: Int, height: Int, pixels: [Float]) {
        self.width = width
        self.height = height
        self.pixels = pixels
    }
}

/// Normalizes single-channel Bayer sensor arrays (subtracting black level, normalizing to white level)
/// and applies gradient-directed RCD-inspired demosaicing with color-difference interpolation.
public enum DemosaicMath {
    public static func normalizeBayer(
        raw: [Float],
        blackLevel: Float,
        whiteLevel: Float
    ) -> [Float] {
        let range = max(1e-5, whiteLevel - blackLevel)
        return raw.map { min(max(($0 - blackLevel) / range, 0.0), 1.0) }
    }

    public static func demosaic(
        bayer: [Float],
        width: Int,
        height: Int,
        pattern: BayerPattern,
        wbGains: (r: Float, g: Float, b: Float) = (1.0, 1.0, 1.0)
    ) -> LinearRGBImage {
        var rgb = [Float](repeating: 0, count: width * height * 3)
        guard width >= 4, height >= 4, bayer.count >= width * height else {
            return LinearRGBImage(width: width, height: height, pixels: rgb)
        }

        func mirrorParity(_ i: Int, _ limit: Int) -> Int {
            var v = i
            if v < 0 { v = -v }
            if v >= limit { v = 2 * limit - 2 - v }
            return min(max(v, 0), limit - 1)
        }
        func at(_ x: Int, _ y: Int) -> Float {
            return bayer[mirrorParity(y, height) * width + mirrorParity(x, width)]
        }

        // Pass 1: Gradient-directed green interpolation (RCD-inspired directional weighting).
        var green = [Float](repeating: 0, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                let idx = y * width + x
                if pattern.channel(atX: x, y: y) == 1 {
                    green[idx] = bayer[idx]
                } else {
                    let gH = 0.5 * (at(x - 1, y) + at(x + 1, y))
                    let gV = 0.5 * (at(x, y - 1) + at(x, y + 1))
                    let c = at(x, y)
                    let lapH = 2.0 * c - at(x - 2, y) - at(x + 2, y)
                    let lapV = 2.0 * c - at(x, y - 2) - at(x, y + 2)
                    let gradH = abs(at(x - 1, y) - at(x + 1, y)) + abs(lapH)
                    let gradV = abs(at(x, y - 1) - at(x, y + 1)) + abs(lapV)
                    let eps: Float = 1e-5
                    let wH = 1.0 / (gradH * gradH + eps)
                    let wV = 1.0 / (gradV * gradV + eps)
                    let gEstH = gH + 0.25 * lapH
                    let gEstV = gV + 0.25 * lapV
                    let g = (wH * gEstH + wV * gEstV) / (wH + wV)
                    green[idx] = min(max(g, 0.0), 1.0)
                }
            }
        }

        // Pass 2: Color-difference (C - G) interpolation for Red & Blue to eliminate color fringing.
        for y in 0..<height {
            for x in 0..<width {
                let idx = y * width + x
                let ch = pattern.channel(atX: x, y: y)
                let g = green[idx]
                let r: Float
                let b: Float

                switch ch {
                case 0: // Red site
                    r = bayer[idx]
                    let bd = 0.25 * (
                        (at(x - 1, y - 1) - green[max(0, y - 1) * width + max(0, x - 1)]) +
                        (at(x + 1, y - 1) - green[max(0, y - 1) * width + min(width - 1, x + 1)]) +
                        (at(x - 1, y + 1) - green[min(height - 1, y + 1) * width + max(0, x - 1)]) +
                        (at(x + 1, y + 1) - green[min(height - 1, y + 1) * width + min(width - 1, x + 1)])
                    )
                    b = g + bd

                case 2: // Blue site
                    b = bayer[idx]
                    let rd = 0.25 * (
                        (at(x - 1, y - 1) - green[max(0, y - 1) * width + max(0, x - 1)]) +
                        (at(x + 1, y - 1) - green[max(0, y - 1) * width + min(width - 1, x + 1)]) +
                        (at(x - 1, y + 1) - green[min(height - 1, y + 1) * width + max(0, x - 1)]) +
                        (at(x + 1, y + 1) - green[min(height - 1, y + 1) * width + min(width - 1, x + 1)])
                    )
                    r = g + rd

                default: // Green site
                    let hIsRed = (pattern.channel(atX: max(0, x - 1), y: y) == 0 || pattern.channel(atX: min(width - 1, x + 1), y: y) == 0)
                    if hIsRed {
                        let rd = 0.5 * (
                            (at(x - 1, y) - green[y * width + max(0, x - 1)]) +
                            (at(x + 1, y) - green[y * width + min(width - 1, x + 1)])
                        )
                        let bd = 0.5 * (
                            (at(x, y - 1) - green[max(0, y - 1) * width + x]) +
                            (at(x, y + 1) - green[min(height - 1, y + 1) * width + x])
                        )
                        r = g + rd
                        b = g + bd
                    } else {
                        let bd = 0.5 * (
                            (at(x - 1, y) - green[y * width + max(0, x - 1)]) +
                            (at(x + 1, y) - green[y * width + min(width - 1, x + 1)])
                        )
                        let rd = 0.5 * (
                            (at(x, y - 1) - green[max(0, y - 1) * width + x]) +
                            (at(x, y + 1) - green[min(height - 1, y + 1) * width + x])
                        )
                        r = g + rd
                        b = g + bd
                    }
                }

                let base = idx * 3
                rgb[base] = min(max(r * wbGains.r, 0.0), 4.0)
                rgb[base + 1] = min(max(g * wbGains.g, 0.0), 4.0)
                rgb[base + 2] = min(max(b * wbGains.b, 0.0), 4.0)
            }
        }
        return LinearRGBImage(width: width, height: height, pixels: rgb)
    }
}
