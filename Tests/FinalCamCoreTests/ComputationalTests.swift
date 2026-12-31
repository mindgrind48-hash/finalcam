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

    func testTrueRadianceHDRAndIndependentSkinControls() {
        XCTAssertEqual(TrueRadianceMath.sensorWellWeight(rawMax: 0.98, exposureRatio: 1.0), 0.0)
        let merged = TrueRadianceMath.mergeRadiancePixel(samples: [
            (r: 1.0, g: 1.0, b: 1.0, exposureRatio: 1.0, isReference: true),
            (r: 0.5, g: 0.45, b: 0.35, exposureRatio: 0.125, isReference: false)
        ])
        XCTAssertGreaterThan(merged.r, 3.5)
        let blk = TrueRadianceMath.agxFilmicMap(r: 0.004, g: 0.004, b: 0.004)
        let w1 = TrueRadianceMath.agxFilmicMap(r: 1.0, g: 1.0, b: 1.0)
        let l8 = TrueRadianceMath.agxFilmicMap(r: 8.0, g: 8.0, b: 8.0)
        let sunset = TrueRadianceMath.agxFilmicMap(r: 2.8, g: 1.1, b: 0.22)
        XCTAssertLessThan(blk.r, 0.01)
        XCTAssertGreaterThan(w1.r, 0.87)
        XCTAssertGreaterThan(l8.r, w1.r)
        XCTAssertGreaterThan(sunset.r, sunset.g)
        XCTAssertEqual(HDRMethod.rankedAll.map(\.rank), [1, 2, 3, 4])

        var rec = EditRecipe.original()
        rec.skinTextureEnabled = true
        rec.naturalSkinTone = 0.5
        XCTAssertTrue(rec.hasVisualEdits)
        XCTAssertTrue(OpticalBokehProfile.allCases.allSatisfy { $0.displayName.hasPrefix("ZEISS ") })
    }

    func testV14HDRLabEnginesAndMath() throws {
        XCTAssertEqual(HDREngineProfile.allCases.count, 12)
        XCTAssertEqual(HDREngineProfile.rankedAll.first, .mfsrSuperRes15)
        XCTAssertTrue(HDREngineProfile.mfsrSuperRes15.streamsToDiskDuringCapture)
        let edgeCov = HDRLabMath.anisotropicInverseCovariance(jxx: 0.04, jxy: 0.0, jyy: 0.0001)
        XCTAssertGreaterThan(edgeCov.inv00, edgeCov.inv11 * 2.5)
        XCTAssertLessThanOrEqual(HDRLabMath.dampedRLRatio(observed: 1.0, blurredEstimate: 0.05), 1.55)
        XCTAssertTrue(HDREngineProfile.indigoUltraStack.streamsToDiskDuringCapture)
        XCTAssertTrue(HDREngineProfile.proRAWRescue.usesSequentialProRAWRescue)
        XCTAssertEqual(HDRLabMath.chunkBalanced([-3, -1.5, 0, 1, 2], maxChunk: 4).map(\.count), [3, 2])
        XCTAssertFalse(HDREngineProfile.appleSmartHDR.requires12MP)
        XCTAssertTrue(HDREngineProfile.googleHDRPlus.requires12MP)
        let shOut = HDRLabMath.proRAWHighlightRescuePixel(primary: (0.12, 0.10, 0.08), rescue: (0.40, 0.40, 0.40), rescueExposureRatio: 0.177)
        XCTAssertEqual(shOut.r, 0.12, accuracy: 1e-6)
        let hiOut = HDRLabMath.proRAWHighlightRescuePixel(primary: (0.98, 0.96, 0.95), rescue: (0.62, 0.50, 0.30), rescueExposureRatio: 0.177)
        XCTAssertGreaterThan(hiOut.r, 3.2)
        let noGray = HDRLabMath.proRAWHighlightRescuePixel(primary: (0.97, 0.97, 0.97), rescue: (0.12, 0.12, 0.12), rescueExposureRatio: 0.177)
        XCTAssertGreaterThanOrEqual(noGray.r, 0.97)
        let gPlus = HDREngineProfile.googleHDRPlus.plannedEVBiases(isLowLight: false, hasBrightEmitter: true, maxBracket: 4)
        XCTAssertEqual(gPlus.count, 6)
        XCTAssertEqual(Set(gPlus).count, 1)

        XCTAssertEqual(HDRLabMath.logLogisticSigmoid(0.18), 0.18, accuracy: 0.015)
        XCTAssertLessThan(HDRLabMath.logLogisticSigmoid(0.004), 0.01)
        XCTAssertGreaterThan(HDRLabMath.logLogisticSigmoid(0.05), 0.032)
        XCTAssertGreaterThan(HDRLabMath.logLogisticSigmoid(1.0), 0.87)
        XCTAssertGreaterThan(HDRLabMath.logLogisticSigmoid(8.0), HDRLabMath.logLogisticSigmoid(1.0))

        let aSun = HDRLabMath.agxHDRHueRestored(r: 3.0, g: 1.1, b: 0.20)
        XCTAssertGreaterThan(aSun.r, aSun.g)
        XCTAssertGreaterThan(aSun.g, aSun.b)

        let pSun = HDRLabMath.poissonLeastNoisyMerge(samples: [(0.99, 1.0), (0.55, 0.125)])
        XCTAssertGreaterThan(pSun, 4.2)
        XCTAssertLessThan(pSun, 4.6)

        let tiers = HDRLabMath.groupExposureTiers(exposureProducts: [0.1, 0.105, 0.5, 0.51, 2.0, 2.05])
        XCTAssertEqual(tiers.count, 3)
        XCTAssertLessThanOrEqual(HDRLabMath.clampHotPixel(center: 0.95, neighbors: [0.10, 0.11, 0.10, 0.12]), 0.31)

        let legacy = try JSONDecoder().decode(CameraSettingsProfile.self, from: "{\"version\":3}".data(using: .utf8)!)
        XCTAssertFalse(legacy.hdrLabEnabled)
        XCTAssertFalse(legacy.hdrLabAIRouterEnabled)
        XCTAssertTrue(legacy.hdrLabAIFinishingEnabled)
        XCTAssertEqual(legacy.proRAWLocalToneMap, 0.55, accuracy: 1e-6)
        XCTAssertFalse(legacy.enableNightInPortrait)
    }

    func testV143AISceneRouter() {
        let dark = SceneAnalyzer.analyzeLuma(luma: [Float](repeating: 0.04, count: 32 * 32), width: 32, height: 32)
        let staticM = MotionEstimate(globalHandshakePX: 0.2, localSubjectMotionPX: 0.0, classification: .staticTripod)
        let hot = AISceneRouter.route(mode: .photo, lens: .main, isZoomAtOne: true, isVirtualDevice: false, isProRAWActive: false, hasBayerRAW: true, supportsProRAW: true, scene: dark, motion: staticM, thermal: .serious)
        XCTAssertEqual(hot.engine, .appleSmartHDR)
        let indigo = AISceneRouter.route(mode: .photo, lens: .main, isZoomAtOne: true, isVirtualDevice: false, isProRAWActive: false, hasBayerRAW: true, supportsProRAW: true, scene: dark, motion: staticM, thermal: .nominal)
        XCTAssertEqual(indigo.engine, .indigoUltraStack)
        XCTAssertGreaterThan(AISceneRouter.skyLikelihood(r: 0.3, g: 0.55, b: 0.95, normalizedY: 0.1), 0.7)
        XCTAssertEqual(AISceneRouter.skyLikelihood(r: 0.3, g: 0.55, b: 0.95, normalizedY: 0.9), 0.0)
        XCTAssertGreaterThanOrEqual(HDRLabMath.computeLabExposureGain(p50: 0.055, refFrameEVBias: -1.7), 3.1)
        XCTAssertEqual(HDRLabMath.computeLabExposureGain(p50: 0.0015, refFrameEVBias: 0.0, isNightMode: true), 1.0, accuracy: 0.01)
        XCTAssertEqual(HDRLabMath.computeLabExposureGain(p50: 0.04, refFrameEVBias: 0.0), 3.2, accuracy: 0.02)
        XCTAssertGreaterThan(HDRLabMath.computeLabExposureGain(p50: 0.015, refFrameEVBias: -1.7, dngBaselineEV: 2.0), 12.0)
        XCTAssertEqual(HDRLabMath.computeLabExposureGain(p50: 0.015, refFrameEVBias: 0.0, isNightMode: true), 4.0, accuracy: 0.05)
    }

    func testBuild50VerifiedRepairs() throws {
        // FC-BUG-0001: Luminance-proportional rational white lift preserves warm skin/sunset RGB order.
        let aSkin = HDRLabMath.agxHDRHueRestored(r: 0.55, g: 0.36, b: 0.25)
        XCTAssertGreaterThan(aSkin.r, aSkin.g)
        XCTAssertGreaterThan(aSkin.g, aSkin.b)
        let tSun = TrueRadianceMath.agxFilmicMap(r: 3.0, g: 1.1, b: 0.20)
        XCTAssertGreaterThan(tSun.r, tSun.g)
        XCTAssertGreaterThan(tSun.g, tSun.b)

        // FC-BUG-0002: Bright daylight p50 = 0.30 pulls down <= 0.245.
        let brightGain = HDRLabMath.computeLabExposureGain(p50: 0.30, refFrameEVBias: 0.0, isNightMode: false)
        XCTAssertLessThanOrEqual(brightGain * 0.30, 0.245)

        // FC-BUG-0162: Non-Bayer Night Sight chooses multi-frame Poisson merge instead of 1-frame Smart HDR.
        let indoor = SceneAnalyzer.analyzeLuma(luma: [Float](repeating: 0.09, count: 32 * 32), width: 32, height: 32)
        let staticM = MotionEstimate(globalHandshakePX: 0.1, localSubjectMotionPX: 0.0, classification: .staticTripod)
        let route = AISceneRouter.route(mode: .nightSight, lens: .telephoto, isZoomAtOne: false, isVirtualDevice: false, isProRAWActive: false, hasBayerRAW: false, supportsProRAW: true, scene: indoor, motion: staticM, thermal: .nominal)
        XCTAssertEqual(route.engine, .hdrMergePoisson)

        // FC-BUG-0075 + 0096 + 0160 + mp18
        let mRot = MotionMeterMath.rotateNormalizedRect(NormalizedRect(x: 0.1, y: 0.2, width: 0.2, height: 0.2), fromAngleDegrees: 90, toAngleDegrees: 180, mirrored: true)
        XCTAssertEqual(mRot.x, 0.2, accuracy: 1e-6)
        XCTAssertEqual(mRot.y, 0.7, accuracy: 1e-6)
        let legacySkin = try JSONDecoder().decode(EditRecipe.self, from: "{\"naturalSkinTone\":0.4}".data(using: .utf8)!)
        XCTAssertTrue(legacySkin.skinTextureEnabled && legacySkin.hasVisualEdits)
        let rep = DiagnosticReport(deviceModel: "iPhone18,2", osVersion: "27.0", thermalStateLabel: "nominal", capabilityMatrix: nil, events: [DiagnosticEvent(category: .imageSave, severity: .info, message: "ok", details: ["gps_lat": "1", "bundleURL": "x", "relativeExposure": "0.5"])], stripLocationAndMedia: true)
        XCTAssertFalse(rep.events[0].details.keys.contains("gps_lat"))
        XCTAssertFalse(rep.events[0].details.keys.contains("bundleURL"))
        XCTAssertTrue(rep.events[0].details.keys.contains("relativeExposure"))
        let mp18 = HardwareCapabilityMatrix.resolveDimension(preset: .mp18, supported: [PhotoDimension(width: 4032, height: 3024), PhotoDimension(width: 4928, height: 3696)], requireBayerSafeCap: false)
        XCTAssertEqual(mp18?.width, 4928)
    }
}
