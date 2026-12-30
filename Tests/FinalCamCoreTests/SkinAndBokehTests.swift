import XCTest
@testable import FinalCamCore

final class SkinAndBokehTests: XCTestCase {
    func testSkinSmoothingReducesMidBandBlemishWhileExcludingProtectedRegions() {
        let w = 48, h = 48
        var pixels = [Float](repeating: 0.55, count: w * h * 3)
        // Add synthetic mid-band blotchiness on left side (skin mask = 1) and eye detail on right side (skin mask = 0).
        for y in 0..<h {
            for x in 0..<w {
                let idx = (y * w + x) * 3
                let blotch: Float = (x < 24) ? Float(sin(Double(x) * 0.7) * cos(Double(y) * 0.7) * 0.10) : 0
                let eyeDetail: Float = (x >= 30 && x < 42 && y >= 18 && y < 30) ? ((x + y) % 2 == 0 ? 0.28 : -0.28) : 0
                pixels[idx] = min(1, max(0, 0.62 + blotch + eyeDetail))
                pixels[idx + 1] = min(1, max(0, 0.48 + blotch * 0.8 + eyeDetail))
                pixels[idx + 2] = min(1, max(0, 0.39 + blotch * 0.6 + eyeDetail))
            }
        }
        var skinMask = [Float](repeating: 0, count: w * h)
        for y in 4..<(h - 4) {
            for x in 4..<22 {
                skinMask[y * w + x] = 1.0
            }
        }
        let img = LinearRGBImage(width: w, height: h, pixels: pixels)
        let smoothed = SkinTextureMath.applySkinAndTexture(
            image: img, skinMask: skinMask,
            smoothing: 0.85, textureAdjust: 0.0, fineDetailPreservation: 0.9, detailRecovery: 0.8,
            grainIntensity: 0.0, grainSeed: 42
        )

        func variance(_ buf: [Float], x0: Int, x1: Int, y0: Int, y1: Int) -> Double {
            var vals: [Double] = []
            for y in y0..<y1 {
                for x in x0..<x1 {
                    let b = (y * w + x) * 3
                    vals.append(Double(buf[b]))
                }
            }
            let mean = vals.reduce(0, +) / Double(vals.count)
            return vals.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(vals.count)
        }

        let beforeSkinVar = variance(img.pixels, x0: 6, x1: 20, y0: 6, y1: 42)
        let afterSkinVar = variance(smoothed.pixels, x0: 6, x1: 20, y0: 6, y1: 42)
        XCTAssertLessThan(afterSkinVar, beforeSkinVar, "Smoothing must reduce blotch variance inside skin mask.")

        // Protected eye region (mask == 0) must stay pixel-exact when textureAdjust == 0 and grain == 0.
        for y in 18..<30 {
            for x in 30..<42 {
                let idx = (y * w + x) * 3
                XCTAssertEqual(smoothed.pixels[idx], img.pixels[idx], accuracy: 1e-4)
            }
        }
    }

    func testDeterministicFilmGrainAndAdaptiveSkinMask() {
        let w = 24, h = 24
        let flat = LinearRGBImage(width: w, height: h, pixels: [Float](repeating: 0.5, count: w * h * 3))
        let zeroMask = [Float](repeating: 0, count: w * h)

        let g1 = SkinTextureMath.applySkinAndTexture(image: flat, skinMask: zeroMask, smoothing: 0, textureAdjust: 0, fineDetailPreservation: 1, detailRecovery: 1, grainIntensity: 0.6, grainSeed: 1234)
        let g2 = SkinTextureMath.applySkinAndTexture(image: flat, skinMask: zeroMask, smoothing: 0, textureAdjust: 0, fineDetailPreservation: 1, detailRecovery: 1, grainIntensity: 0.6, grainSeed: 1234)
        let g3 = SkinTextureMath.applySkinAndTexture(image: flat, skinMask: zeroMask, smoothing: 0, textureAdjust: 0, fineDetailPreservation: 1, detailRecovery: 1, grainIntensity: 0.6, grainSeed: 9999)

        XCTAssertEqual(g1.pixels, g2.pixels, "Same seed must yield identical deterministic film grain.")
        XCTAssertNotEqual(g1.pixels, g3.pixels, "Different seeds must yield distinct grain patterns.")

        // Adaptive skin model should recognize both deep and fair skin tones when calibrated from face center.
        for rgbTone: (Float, Float, Float) in [(0.78, 0.58, 0.45), (0.34, 0.22, 0.16)] {
            var px = [Float](repeating: 0.1, count: w * h * 3)
            for y in 4..<20 {
                for x in 4..<20 {
                    let b = (y * w + x) * 3
                    px[b] = rgbTone.0; px[b + 1] = rgbTone.1; px[b + 2] = rgbTone.2
                }
            }
            let mask = SkinTextureMath.estimateSkinMask(
                image: LinearRGBImage(width: w, height: h, pixels: px),
                faceBoxes: [NormalizedRect(x: 4.0/24.0, y: 4.0/24.0, width: 16.0/24.0, height: 16.0/24.0)]
            )
            XCTAssertGreaterThan(mask[12 * w + 12], 0.7, "Expected high skin probability for tone \(rgbTone)")
            XCTAssertLessThan(mask[0], 0.2, "Background blue-black/gray pixel should stay excluded.")
        }
    }

    func testOpticalBokehCoCAndAllFivePSFKernelsNormalize() {
        let nearFocus = OpticalBokehMath.circleOfConfusionPixels(depthMeters: 1.52, focusMeters: 1.5, focalLengthMM: 24, simulatedApertureFStop: 1.4)
        let farBG = OpticalBokehMath.circleOfConfusionPixels(depthMeters: 8.0, focusMeters: 1.5, focalLengthMM: 24, simulatedApertureFStop: 1.4)
        let stoppedDown = OpticalBokehMath.circleOfConfusionPixels(depthMeters: 8.0, focusMeters: 1.5, focalLengthMM: 24, simulatedApertureFStop: 16.0)

        XCTAssertGreaterThan(farBG, nearFocus)
        XCTAssertGreaterThan(farBG, stoppedDown)

        for profile in OpticalBokehProfile.allCases {
            let kernel = OpticalBokehMath.generatePSFKernel(profile: profile, radius: 6, normalizedScreenX: 0.9, normalizedScreenY: 0.15)
            let sum = kernel.reduce(0, +)
            XCTAssertEqual(sum, 1.0, accuracy: 1e-4, "PSF kernel \(profile.rawValue) must conserve energy.")
        }
    }

    func testJointBilateralDepthRefinementPreservesStrongRGBEdge() {
        let w = 16, h = 16
        var depth = [Float](repeating: 1.2, count: w * h)
        var guide = [Float](repeating: 0.2, count: w * h)
        for y in 0..<h {
            for x in 8..<w {
                depth[y * w + x] = 6.0
                guide[y * w + x] = 0.95
            }
        }
        let refined = OpticalBokehMath.refineDepthJointBilateral(depth: depth, guideLuma: guide, width: w, height: h, spatialRadius: 2, rangeSigma: 0.05)
        XCTAssertLessThan(refined[8 * w + 7], 1.6)
        XCTAssertGreaterThan(refined[8 * w + 8], 5.6)
    }

    func testCalibratedMultifocalPresetsAndEightXGuard() throws {
        XCTAssertEqual(OpticalBokehProfile.allCases.count, 8)
        for profile in OpticalBokehProfile.allCases {
            let p = profile.defaultOpticalPreset
            XCTAssertGreaterThanOrEqual(p.simulatedApertureFStop, 2.0)
            XCTAssertLessThanOrEqual(p.simulatedApertureFStop, 2.8)
            XCTAssertGreaterThanOrEqual(p.bokehIntensity, 0.60)
            XCTAssertLessThanOrEqual(p.bokehIntensity, 0.75)
            XCTAssertGreaterThanOrEqual(p.focusRange, 0.15)
        }
        XCTAssertEqual(OpticalBokehProfile.neutralRound.defaultOpticalPreset.bokehSwirl, 0.0)
        XCTAssertEqual(OpticalBokehProfile.creamyClassic.defaultOpticalPreset.flareStrength, 0.0)
        XCTAssertGreaterThan(OpticalBokehProfile.swirlyVintage.defaultOpticalPreset.bokehSwirl, 0.0)
        XCTAssertGreaterThan(OpticalBokehProfile.anamorphicFlare.defaultOpticalPreset.flareStrength, 0.0)
        var rec = EditRecipe.original()
        rec.focusPoint = NormalizedPoint(x: 0.3, y: 0.4)
        rec.hasCustomFocusPoint = true
        rec.toneEnabled = true
        rec.applyBokehStylePreset(.cineOval)
        XCTAssertEqual(rec.focusPoint, NormalizedPoint(x: 0.3, y: 0.4))
        XCTAssertTrue(rec.toneEnabled)
        let decoded = try JSONDecoder().decode(EditRecipe.self, from: "{\"bokehEnabled\":true}".data(using: .utf8)!)
        XCTAssertFalse(decoded.hasCustomFocusPoint)
        XCTAssertEqual(RearZoomPreset.x8.equivalentFocalLength35mm, 200.0)
        XCTAssertFalse(RearZoomPreset.isZoomFactor(8.0, withinDepthRanges: [(min: 1.0, max: 4.5)]))
    }

    func testIndependentSkinControlsAndZEISSDisplayNames() {
        var r = EditRecipe.original(seed: 12)
        r.skinTextureEnabled = true
        XCTAssertFalse(r.hasVisualEdits)
        r.skinDetailRecovery = 0.6
        XCTAssertTrue(r.hasVisualEdits)
        r.skinDetailRecovery = 0.0
        r.naturalSkinTone = 0.5
        XCTAssertTrue(r.hasVisualEdits)

        let w = 24, h = 24
        var px = [Float](repeating: 0, count: w * h * 3)
        for y in 0..<h {
            for x in 0..<w {
                let tex: Float = ((x + y) % 2 == 0) ? 0.06 : -0.06
                let b = (y * w + x) * 3
                px[b] = min(1, max(0, 0.76 + tex))
                px[b + 1] = min(1, max(0, 0.44 + tex * 0.6))
                px[b + 2] = min(1, max(0, 0.36 + tex * 0.5))
            }
        }
        let img = LinearRGBImage(width: w, height: h, pixels: px)
        let mask = [Float](repeating: 1.0, count: w * h)
        let r0 = SkinTextureMath.applySkinAndTexture(image: img, skinMask: mask, smoothing: 0, textureAdjust: 0, fineDetailPreservation: 0.85, detailRecovery: 0, naturalSkinTone: 0, grainIntensity: 0, grainSeed: 1)
        let r8 = SkinTextureMath.applySkinAndTexture(image: img, skinMask: mask, smoothing: 0, textureAdjust: 0, fineDetailPreservation: 0.85, detailRecovery: 0.8, naturalSkinTone: 0, grainIntensity: 0, grainSeed: 1)
        XCTAssertGreaterThan(zip(r0.pixels, r8.pixels).map { abs($0 - $1) }.max() ?? 0, 0.01)

        let t8 = SkinTextureMath.applySkinAndTexture(image: img, skinMask: mask, smoothing: 0, textureAdjust: 0, fineDetailPreservation: 0.85, detailRecovery: 0, naturalSkinTone: 0.8, grainIntensity: 0, grainSeed: 1)
        let idx = (12 * w + 12) * 3
        XCTAssertLessThan(t8.pixels[idx] - t8.pixels[idx + 1], r0.pixels[idx] - r0.pixels[idx + 1] - 0.01)

        XCTAssertEqual(OpticalBokehProfile.allCases.map(\.displayName), [
            "ZEISS Planar", "ZEISS Sonnar", "ZEISS Biotar", "ZEISS Distagon",
            "ZEISS B-Speed", "ZEISS Cinematic", "ZEISS Cine-flare", "ZEISS Mirotar"
        ])
    }
}
