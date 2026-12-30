import XCTest
@testable import FinalCamCore

final class ComputationalTests: XCTestCase {
    func testSceneAnalyzerDetectsBacklitPortraitAndPlansHybridBracket() {
        let w = 64, h = 64
        var luma = [Float](repeating: 0.99, count: w * h) // bright sky / sun
        // Dark face region centered in frame
        for y in 20..<44 {
            for x in 20..<44 {
                luma[y * w + x] = 0.16
            }
        }
        let face = NormalizedRect(x: 20.0 / 64.0, y: 20.0 / 64.0, width: 24.0 / 64.0, height: 24.0 / 64.0)
        let scene = SceneAnalyzer.analyzeLuma(luma: luma, width: w, height: h, faceBoxes: [face])

        XCTAssertTrue(scene.isBacklitPortrait)
        XCTAssertGreaterThan(scene.clippedHighlightFraction, 0.5)
        XCTAssertNotNil(scene.primaryFaceMeanLuma)

        let staticPlan = SceneAnalyzer.planHDRCapture(
            scene: scene, motionMagnitudePX: 0.5, supportsBayerRAW: true, maxBracketCount: 4, thermalConstrained: false
        )
        XCTAssertEqual(staticPlan.strategy, .hybridExposureBracket)
        XCTAssertEqual(staticPlan.frameCount, 4)

        let movingPlan = SceneAnalyzer.planHDRCapture(
            scene: scene, motionMagnitudePX: 2.8, supportsBayerRAW: true, maxBracketCount: 4, thermalConstrained: false
        )
        XCTAssertEqual(movingPlan.strategy, .hybridExposureBracket)
        XCTAssertGreaterThan((movingPlan.evBiases.max() ?? 0) - (movingPlan.evBiases.min() ?? 0), 1.0)

        let fastBurstPlan = SceneAnalyzer.planHDRCapture(
            scene: scene, motionMagnitudePX: 4.5, supportsBayerRAW: true, maxBracketCount: 4, thermalConstrained: false
        )
        XCTAssertEqual(fastBurstPlan.strategy, .constantUnderexposedBurst)
    }

    func testMotionMeterAndNightSightThermalCap() {
        let w = 64, h = 48
        var prev = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                prev[y * w + x] = Float(((x * 7 + y * 13) % 29)) / 28.0
            }
        }
        let staticEst = MotionMeterMath.estimateMotion(previous: prev, current: prev, width: w, height: h)
        XCTAssertEqual(staticEst.classification, .staticTripod)

        var shifted = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let sx = min(w - 1, max(0, x + 2))
                shifted[y * w + x] = prev[y * w + sx]
            }
        }
        let movedEst = MotionMeterMath.estimateMotion(previous: prev, current: shifted, width: w, height: h)
        XCTAssertGreaterThan(movedEst.globalHandshakePX, 1.5)

        let darkScene = SceneAnalyzer.analyzeLuma(luma: [Float](repeating: 0.04, count: 64 * 48), width: 64, height: 48)
        let nominalPlan = MotionMeterMath.planNightBurst(
            scene: darkScene, motion: staticEst, behavior: .auto,
            minExposureSeconds: 1.0/10000, maxExposureSeconds: 1.0, minISO: 32, maxISO: 6400,
            maxSingleBracketCount: 4, thermal: .nominal
        )
        XCTAssertEqual(nominalPlan.frameCount, 12)
        XCTAssertEqual(nominalPlan.chunkSizes, [4, 4, 4])

        let criticalPlan = MotionMeterMath.planNightBurst(
            scene: darkScene, motion: staticEst, behavior: .auto,
            minExposureSeconds: 1.0/10000, maxExposureSeconds: 1.0, minISO: 32, maxISO: 6400,
            maxSingleBracketCount: 4, thermal: .critical
        )
        XCTAssertLessThanOrEqual(criticalPlan.frameCount, 2)
    }

    func testFrameAlignmentRecoversKnownShiftAndPicksSharpestReference() {
        let w = 64, h = 64
        var ref = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let fx = Double(x) / 6.0
                let fy = Double(y) / 6.0
                ref[y * w + x] = Float(0.5 + 0.35 * sin(fx) * cos(fy) + 0.1 * sin(fx * 2.1 + fy * 1.4))
            }
        }
        var tgt = [Float](repeating: 0, count: w * h)
        let trueDX: Float = 2.0
        let trueDY: Float = -1.0
        for y in 0..<h {
            for x in 0..<w {
                tgt[y * w + x] = FrameAlignmentMath.sampleBilinear(ref, width: w, height: h, x: Float(x) - trueDX, y: Float(y) - trueDY)
            }
        }

        let shift = FrameAlignmentMath.estimateGlobalShift(reference: ref, target: tgt, width: w, height: h)
        XCTAssertEqual(shift.dx, trueDX, accuracy: 0.4)
        XCTAssertEqual(shift.dy, trueDY, accuracy: 0.4)

        let blurred = SkinTextureMath.boxFilter(ref, width: w, height: h, radius: 2)
        let sharpIdx = FrameAlignmentMath.selectReferenceFrame(sharpnessScores: [
            FrameAlignmentMath.sharpnessScore(blurred, width: w, height: h),
            FrameAlignmentMath.sharpnessScore(ref, width: w, height: h)
        ])
        XCTAssertEqual(sharpIdx, 1)
    }

    func testWienerMergeBoostsSNRAndRejectsGhost() {
        let w = 32, h = 32
        var clean = [Float](repeating: 0.45, count: w * h)
        for y in 8..<24 {
            for x in 8..<24 {
                clean[y * w + x] = (x % 4 < 2) ? 0.55 : 0.35
            }
        }

        func addDeterministicNoise(_ base: [Float], seed: UInt64, amp: Float) -> [Float] {
            var s = seed
            return base.map { v in
                s = s &* 6364136223846793005 &+ 1442695040888963407
                let u = Float(Double(s >> 33) / Double(1 << 31)) - 0.5
                return min(1.0, max(0.0, v + u * amp))
            }
        }

        let noisyFrames = (0..<4).map { i in addDeterministicNoise(clean, seed: UInt64(100 + i * 77), amp: 0.08) }
        let model = WienerNoiseModel(shotNoiseAlpha: 0.002, readNoiseBeta: 0.0005, blackLevel: 0, shrinkageFactorC: 10.0)
        let merged = WienerMergeMath.mergeBurst(frames: noisyFrames, width: w, height: h, referenceIndex: 0, noiseModel: model, tileSize: 16)

        func mse(_ a: [Float], _ b: [Float]) -> Double {
            zip(a, b).reduce(0.0) { $0 + Double(($1.0 - $1.1) * ($1.0 - $1.1)) } / Double(a.count)
        }
        let singleMSE = mse(noisyFrames[0], clean)
        let mergedMSE = mse(merged.merged, clean)
        let snrGainDB = 10.0 * log10(singleMSE / max(1e-9, mergedMSE))
        XCTAssertGreaterThan(snrGainDB, 2.5, "Expected measurable SNR boost from 4-frame Wiener merge, got \(snrGainDB) dB")

        // Ghost test: add a bright moving object in alternate frames only; reference must dominate.
        var ghostedFrames = Array(repeating: clean, count: 4)
        for k in 1..<4 {
            for y in 4..<12 {
                for x in 4..<12 {
                    ghostedFrames[k][y * w + x] = 0.98
                }
            }
        }
        let ghostOut = WienerMergeMath.mergeBurst(frames: ghostedFrames, width: w, height: h, referenceIndex: 0, noiseModel: model, tileSize: 16)
        let refRegionAvg = clean[6 * w + 6]
        let mergedRegionAvg = ghostOut.merged[6 * w + 6]
        XCTAssertLessThan(abs(mergedRegionAvg - refRegionAvg), 0.12, "Moving ghost leaked heavily into reference frame!")
    }

    func testDemosaicAllBayerPatternsAndToneMapping() {
        let w = 16, h = 16
        let flatRaw = [Float](repeating: 0.5, count: w * h)
        for pattern in BayerPattern.allCases {
            let rgb = DemosaicMath.demosaic(bayer: flatRaw, width: w, height: h, pattern: pattern)
            let mid = (8 * w + 8) * 3
            XCTAssertEqual(rgb.pixels[mid], 0.5, accuracy: 0.02)
            XCTAssertEqual(rgb.pixels[mid + 1], 0.5, accuracy: 0.02)
            XCTAssertEqual(rgb.pixels[mid + 2], 0.5, accuracy: 0.02)
        }

        // Monotonic highlight shoulder roll-off
        var prevY = -1.0
        for step in 0...50 {
            let x = Double(step) * 0.2
            let y = ToneMappingMath.highlightShoulder(x, whitePoint: 4.0)
            XCTAssertGreaterThanOrEqual(y, prevY)
            XCTAssertLessThanOrEqual(y, 1.0)
            prevY = y
        }

        // Night target luminance stays darker than daytime HDR
        XCTAssertLessThan(
            ToneMappingMath.targetMedianLuma(isNightMode: true, sceneP50: 0.12),
            ToneMappingMath.targetMedianLuma(isNightMode: false, sceneP50: 0.12)
        )
    }

    func testExposureFusionBalancesHighlightsAndShadows() {
        let w = 32, h = 32
        var hdr = [Float](repeating: 0, count: w * h * 3)
        for y in 0..<h {
            for x in 0..<w {
                let val: Float = x < 16 ? 0.08 : 2.8 // dark left shadow, bright right sun/sky
                let b = (y * w + x) * 3
                hdr[b] = val; hdr[b + 1] = val; hdr[b + 2] = val
            }
        }
        let bracket = ExposureFusionMath.makeSyntheticBracket(from: LinearRGBImage(width: w, height: h, pixels: hdr), evSpread: 1.6)
        XCTAssertEqual(bracket.count, 3)

        let fused = ExposureFusionMath.fuse(frames: bracket, levels: 4)
        XCTAssertEqual(fused.width, w)
        XCTAssertEqual(fused.height, h)
        let shadowVal = fused.pixels[(16 * w + 8) * 3]
        let brightVal = fused.pixels[(16 * w + 24) * 3]
        XCTAssertGreaterThan(shadowVal, 0.12, "Shadow should retain readable lifted detail.")
        XCTAssertLessThan(brightVal, 0.99, "Bright sun/sky should stay unclipped after fusion.")
        XCTAssertGreaterThan(brightVal, shadowVal, "Contrast ordering between sun and shadow must be preserved.")
    }

    func testDNGCalibrationAndNightLowLightAWB() {
        let cal = DNGCalibrationMetadata.fromISO(800, cfa: .bggr)
        XCTAssertEqual(cal.cfaPattern, .bggr)
        XCTAssertGreaterThan(cal.whiteLevel, cal.blackLevel)
        XCTAssertGreaterThan(cal.noiseShotAlpha, 0)

        // Warm orange sodium streetlight tint -> AWB should lift blue gain relative to red.
        let w = 16, h = 16
        var px = [Float](repeating: 0, count: w * h * 3)
        for i in 0..<(w * h) {
            px[i * 3] = 0.50
            px[i * 3 + 1] = 0.30
            px[i * 3 + 2] = 0.15
        }
        let wb = ToneMappingMath.estimateLowLightWhiteBalance(image: LinearRGBImage(width: w, height: h, pixels: px), blendWithNeutral: 0.7)
        XCTAssertGreaterThan(wb.b, wb.r)
    }

    func testRigidShiftFlatTileLockAndBrightEmitterPreservation() {
        let w = 32, h = 32
        var bars = [Float](repeating: 0, count: w * h * 3)
        for y in 0..<h {
            for x in 0..<w {
                let v: Float = (x >= 12 && x < 22) ? 0.9 : 0.1
                let b = (y * w + x) * 3
                bars[b] = v; bars[b + 1] = v; bars[b + 2] = v
            }
        }
        let shifted = FrameAlignmentMath.shiftRGBBilinearRigid(image: LinearRGBImage(width: w, height: h, pixels: bars), dx: 3.0, dy: 0.0)
        let brightXs = (0..<w).filter { shifted.pixels[(16 * w + $0) * 3] > 0.5 }
        XCTAssertEqual(brightXs.first, 9)
        XCTAssertEqual(brightXs.last, 18)
        XCTAssertEqual(brightXs.count, 10)

        XCTAssertGreaterThanOrEqual(ToneMappingMath.highlightShoulder(1.0, whitePoint: 4.0), 0.985)
        let bulbFrames: [LinearRGBImage] = [0.65, 0.96, 1.0].map { v in
            LinearRGBImage(width: 8, height: 8, pixels: [Float](repeating: v, count: 8 * 8 * 3))
        }
        let bFused = ExposureFusionMath.fuse(frames: bulbFrames, levels: 3)
        XCTAssertGreaterThanOrEqual(bFused.pixels[(4 * 8 + 4) * 3], 0.74)
        XCTAssertLessThanOrEqual(bFused.pixels[(4 * 8 + 4) * 3], 0.94)

        XCTAssertLessThanOrEqual(ToneMappingMath.compressHDRBase(linearLuma: 0.004, whiteRef: 14.0), 0.005)
        XCTAssertLessThanOrEqual(ToneMappingMath.compressHDRBase(linearLuma: 0.04, whiteRef: 14.0), 0.042)
        XCTAssertGreaterThanOrEqual(ToneMappingMath.compressHDRBase(linearLuma: 0.85, whiteRef: 0.92), 0.84)
        let lit = ToneMappingMath.compressHDRBase(linearLuma: 1.80, whiteRef: 14.0)
        let core = ToneMappingMath.compressHDRBase(linearLuma: 14.0, whiteRef: 14.0)
        XCTAssertGreaterThanOrEqual(core - lit, 0.06)
        XCTAssertLessThanOrEqual(core, 0.996)
    }
}
