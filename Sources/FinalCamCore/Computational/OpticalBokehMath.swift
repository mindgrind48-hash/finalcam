import Foundation

/// Physically inspired computational depth-of-field math (thin-lens Circle of Confusion),
/// joint-bilateral depth edge refinement, and 5 original optical PSF bokeh kernels.
/// NOTE: Simulated depth-of-field is explicitly computational and never alters physical aperture.
public enum OpticalBokehMath {
    /// Computes normalized Circle-of-Confusion radius in pixels using the thin-lens equation:
    /// CoC(z) = scale * (f^2 / (N * (S - f))) * |z - S| / z
    public static func circleOfConfusionPixels(
        depthMeters: Double,
        focusMeters: Double,
        focalLengthMM: Double,
        simulatedApertureFStop: Double,
        falloff: Double = 1.0,
        depthStrength: Double = 1.0,
        intensity: Double = 1.0,
        foregroundBlurScale: Double = 0.5,
        maxRadiusPixels: Double = 28.0
    ) -> Double {
        let z = max(0.15, depthMeters)
        let S = max(0.20, focusMeters)
        let f = max(0.004, focalLengthMM / 1000.0)
        let N = max(1.0, simulatedApertureFStop)

        let denom = max(0.02, N * max(0.05, S - f))
        let optical = (f * f / denom) * abs(z - S) / z
        // Map physical 35mm-equivalent sensor CoC (meters) to pixel radius at 1200 px baseline (Build #31).
        var radius = optical * 20_000.0 * depthStrength * intensity
        radius = pow(max(0.0, radius), max(0.2, min(2.0, falloff)))
        if z < S {
            radius *= foregroundBlurScale
        }
        return min(max(radius, 0.0), maxRadiusPixels)
    }

    /// Generates normalized 2D PSF weights for FinalCam's 5 original optical bokeh profiles.
    /// Normalized so sum(weights) == 1.0 (energy conservation).
    public static func generatePSFKernel(
        profile: OpticalBokehProfile,
        radius: Int,
        normalizedScreenX: Double = 0.5,
        normalizedScreenY: Double = 0.5
    ) -> [Float] {
        let r = max(1, radius)
        let size = r * 2 + 1
        var kernel = [Float](repeating: 0, count: size * size)

        let dxEdge = normalizedScreenX - 0.5
        let dyEdge = normalizedScreenY - 0.5
        let radialDist = min(1.0, hypot(dxEdge, dyEdge) * 2.0)
        let swirlAngle = atan2(dyEdge, dxEdge) + Double.pi * 0.5

        var sum: Double = 0
        for ky in -r...r {
            for kx in -r...r {
                let ux = Double(kx) / Double(r)
                let uy = Double(ky) / Double(r)
                var weight = 0.0

                switch profile {
                case .neutralRound:
                    let d = hypot(ux, uy)
                    weight = d <= 1.0 ? smoothstep(1.0, 0.85, d) : 0.0

                case .creamyClassic:
                    let d = hypot(ux, uy)
                    weight = d <= 1.0 ? exp(-2.2 * d * d) : 0.0

                case .swirlyVintage:
                    // Cat-eye radial squeeze elongates discs tangentially around frame center (matches OpticalBokeh.metal).
                    let ca = cos(-swirlAngle), sa = sin(-swirlAngle)
                    let rx = ux * ca - uy * sa
                    let ry = ux * sa + uy * ca
                    let squeeze = 1.0 + radialDist * 0.85
                    let d = hypot(rx, ry * squeeze)
                    weight = d <= 1.0 ? smoothstep(1.0, 0.78, d) : 0.0

                case .hexSpatial:
                    let d = polygonSDF(x: ux, y: uy, sides: 6)
                    weight = d <= 1.0 ? smoothstep(1.0, 0.82, d) : 0.0

                case .cineTriangle:
                    // Slightly rounded 3-blade cinema iris triangle.
                    let d = polygonSDF(x: ux, y: uy, sides: 3, rounding: 0.22)
                    weight = d <= 1.0 ? smoothstep(1.0, 0.78, d) : 0.0

                case .cineOval, .anamorphicFlare:
                    let d = hypot(ux * 1.6, uy)
                    weight = d <= 1.0 ? smoothstep(1.0, 0.82, d) : 0.0

                case .mirrorRing:
                    // Hollow annular catadioptric mirror-lens bokeh ring.
                    let d = hypot(ux, uy)
                    let outer = d <= 1.0 ? smoothstep(1.0, 0.84, d) : 0.0
                    let inner = smoothstep(0.45, 0.65, d)
                    weight = outer * (0.06 + 0.94 * inner)
                }

                kernel[(ky + r) * size + (kx + r)] = Float(weight)
                sum += weight
            }
        }

        if sum > 1e-8 {
            let inv = Float(1.0 / sum)
            for i in 0..<kernel.count { kernel[i] *= inv }
        } else {
            kernel[r * size + r] = 1.0
        }
        return kernel
    }

    /// Joint-bilateral depth refinement guided by RGB luminance so depth discontinuities
    /// snap accurately onto hair, glasses, shoulders, and ears without bleeding.
    public static func refineDepthJointBilateral(
        depth: [Float],
        guideLuma: [Float],
        width: Int,
        height: Int,
        spatialRadius: Int = 2,
        rangeSigma: Float = 0.08
    ) -> [Float] {
        let count = width * height
        guard count > 0, depth.count >= count, guideLuma.count >= count else { return depth }

        var out = [Float](repeating: 0, count: count)
        let twoSpatial = Float(2 * max(1, spatialRadius) * max(1, spatialRadius))
        let twoRange = max(1e-5, 2.0 * rangeSigma * rangeSigma)

        for y in 0..<height {
            for x in 0..<width {
                let cIdx = y * width + x
                let cLuma = guideLuma[cIdx]
                var acc: Float = 0
                var wSum: Float = 0

                let y0 = max(0, y - spatialRadius)
                let y1 = min(height - 1, y + spatialRadius)
                let x0 = max(0, x - spatialRadius)
                let x1 = min(width - 1, x + spatialRadius)

                for ny in y0...y1 {
                    let dy = Float(ny - y)
                    for nx in x0...x1 {
                        let dx = Float(nx - x)
                        let nIdx = ny * width + nx
                        let dl = guideLuma[nIdx] - cLuma
                        let w = exp(-(dx * dx + dy * dy) / twoSpatial - (dl * dl) / twoRange)
                        acc += depth[nIdx] * w
                        wSum += w
                    }
                }
                out[cIdx] = wSum > 1e-6 ? acc / wSum : depth[cIdx]
            }
        }
        return out
    }

    private static func smoothstep(_ edge0: Double, _ edge1: Double, _ x: Double) -> Double {
        let t = min(max((x - edge0) / (edge1 - edge0), 0.0), 1.0)
        return t * t * (3.0 - 2.0 * t)
    }

    private static func polygonSDF(x: Double, y: Double, sides: Int, rounding: Double = 0.0) -> Double {
        let n = Double(sides)
        let angle = atan2(y, x) + Double.pi / 2.0
        let sector = 2.0 * Double.pi / n
        let a = ((angle.truncatingRemainder(dividingBy: sector)) + sector).truncatingRemainder(dividingBy: sector) - sector * 0.5
        let polyR = hypot(x, y) * cos(a) / cos(sector * 0.5)
        let circleR = hypot(x, y)
        return polyR * (1.0 - rounding) + circleR * rounding
    }
}
