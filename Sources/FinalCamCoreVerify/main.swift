import Foundation
import FinalCamCore

private var passed = 0
private var failed = 0

private func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("  FAIL: \(message)\n", stderr)
        fflush(stderr)
        failed += 1
    }
}

private func runTest(_ name: String, _ block: () throws -> Void) {
    let start = Date()
    let prevFailed = failed
    print("[RUN ] \(name)")
    fflush(stdout)
    do {
        try block()
    } catch {
        fputs("  FAIL: threw \(error)\n", stderr)
        fflush(stderr)
        failed += 1
    }
    let ms = Date().timeIntervalSince(start) * 1000.0
    if failed == prevFailed {
        passed += 1
        print(String(format: "[PASS] %@ (%.2f ms)", name, ms))
    } else {
        print(String(format: "[FAIL] %@ (%.2f ms)", name, ms))
    }
    fflush(stdout)
}

runTest("SceneAnalyzer backlit portrait & HDR strategy") {
    let w = 64, h = 64
    var luma = [Float](repeating: 0.99, count: w * h)
    for y in 20..<44 { for x in 20..<44 { luma[y * w + x] = 0.16 } }
    let face = NormalizedRect(x: 20.0 / 64.0, y: 20.0 / 64.0, width: 24.0 / 64.0, height: 24.0 / 64.0)
    let scene = SceneAnalyzer.analyzeLuma(luma: luma, width: w, height: h, faceBoxes: [face])
    check(scene.isBacklitPortrait, "expected backlit portrait")
    check(scene.clippedHighlightFraction > 0.5, "expected high clip fraction")
    let staticPlan = SceneAnalyzer.planHDRCapture(scene: scene, motionMagnitudePX: 0.5, supportsBayerRAW: true, maxBracketCount: 4, thermalConstrained: false)
    check(staticPlan.strategy == .hybridExposureBracket && staticPlan.frameCount == 4, "static backlit should pick 4-frame hybrid bracket")
    let movingPlan = SceneAnalyzer.planHDRCapture(scene: scene, motionMagnitudePX: 2.8, supportsBayerRAW: true, maxBracketCount: 4, thermalConstrained: false)
    check(movingPlan.strategy == .hybridExposureBracket && ((movingPlan.evBiases.max() ?? 0) - (movingPlan.evBiases.min() ?? 0)) > 1.0, "moving HDR should keep multi-EV bracket")
    let fastPlan = SceneAnalyzer.planHDRCapture(scene: scene, motionMagnitudePX: 4.5, supportsBayerRAW: true, maxBracketCount: 4, thermalConstrained: false)
    check(fastPlan.strategy == .constantUnderexposedBurst, "fast action should pick constant underexposed burst")
}

runTest("MotionMeter & NightSight thermal caps") {
    let w = 64, h = 48
    var prev = [Float](repeating: 0, count: w * h)
    for y in 0..<h { for x in 0..<w { prev[y * w + x] = Float((x * 7 + y * 13) % 29) / 28.0 } }
    let staticEst = MotionMeterMath.estimateMotion(previous: prev, current: prev, width: w, height: h)
    check(staticEst.classification == .staticTripod, "expected staticTripod")
    var shifted = [Float](repeating: 0, count: w * h)
    for y in 0..<h { for x in 0..<w { shifted[y * w + x] = prev[y * w + min(w - 1, max(0, x + 2))] } }
    let movedEst = MotionMeterMath.estimateMotion(previous: prev, current: shifted, width: w, height: h)
    check(movedEst.globalHandshakePX > 1.5, "expected shift > 1.5 px")
    let darkScene = SceneAnalyzer.analyzeLuma(luma: [Float](repeating: 0.04, count: w * h), width: w, height: h)
    let nominal = MotionMeterMath.planNightBurst(scene: darkScene, motion: staticEst, behavior: .auto, minExposureSeconds: 0.0001, maxExposureSeconds: 1.0, minISO: 32, maxISO: 6400, maxSingleBracketCount: 4, thermal: .nominal)
    check(nominal.frameCount == 12 && nominal.chunkSizes == [4, 4, 4], "expected 12f [4,4,4] nominal")
    let critical = MotionMeterMath.planNightBurst(scene: darkScene, motion: staticEst, behavior: .auto, minExposureSeconds: 0.0001, maxExposureSeconds: 1.0, minISO: 32, maxISO: 6400, maxSingleBracketCount: 4, thermal: .critical)
    check(critical.frameCount <= 2, "expected <= 2f critical")
}

runTest("FrameAlignment shift recovery & sharpest reference") {
    let w = 64, h = 64
    var ref = [Float](repeating: 0, count: w * h)
    for y in 0..<h {
        for x in 0..<w {
            let fx = Double(x) / 6.0, fy = Double(y) / 6.0
            ref[y * w + x] = Float(0.5 + 0.35 * sin(fx) * cos(fy) + 0.1 * sin(fx * 2.1 + fy * 1.4))
        }
    }
    var tgt = [Float](repeating: 0, count: w * h)
    for y in 0..<h {
        for x in 0..<w {
            tgt[y * w + x] = FrameAlignmentMath.sampleBilinear(ref, width: w, height: h, x: Float(x) - 2.0, y: Float(y) + 1.0)
        }
    }
    let sh = FrameAlignmentMath.estimateGlobalShift(reference: ref, target: tgt, width: w, height: h)
    check(abs(sh.dx - 2.0) < 0.4 && abs(sh.dy + 1.0) < 0.4, "shift mismatch: (\(sh.dx), \(sh.dy))")
    let blurred = SkinTextureMath.boxFilter(ref, width: w, height: h, radius: 2)
    let best = FrameAlignmentMath.selectReferenceFrame(sharpnessScores: [
        FrameAlignmentMath.sharpnessScore(blurred, width: w, height: h),
        FrameAlignmentMath.sharpnessScore(ref, width: w, height: h)
    ])
    check(best == 1, "expected sharpest frame index 1")
}

runTest("WienerMerge 2D FFT SNR boost & ghost rejection") {
    let w = 32, h = 32
    var clean = [Float](repeating: 0.45, count: w * h)
    for y in 8..<24 { for x in 8..<24 { clean[y * w + x] = (x % 4 < 2) ? 0.55 : 0.35 } }
    func addNoise(_ base: [Float], seed: UInt64, amp: Float) -> [Float] {
        var s = seed
        return base.map { v in
            s = s &* 6364136223846793005 &+ 1442695040888963407
            return min(1.0, max(0.0, v + (Float(Double(s >> 33) / Double(1 << 31)) - 0.5) * amp))
        }
    }
    let frames = (0..<4).map { addNoise(clean, seed: UInt64(100 + $0 * 77), amp: 0.08) }
    let model = WienerNoiseModel(shotNoiseAlpha: 0.002, readNoiseBeta: 0.0005, blackLevel: 0, shrinkageFactorC: 10.0)
    let merged = WienerMergeMath.mergeBurst(frames: frames, width: w, height: h, referenceIndex: 0, noiseModel: model, tileSize: 16)
    func mse(_ a: [Float], _ b: [Float]) -> Double { zip(a, b).reduce(0.0) { $0 + Double(($1.0 - $1.1) * ($1.0 - $1.1)) } / Double(a.count) }
    let snrDB = 10.0 * log10(mse(frames[0], clean) / max(1e-9, mse(merged.merged, clean)))
    check(snrDB > 2.5, "expected SNR gain > 2.5 dB, got \(snrDB)")
    var ghosted = Array(repeating: clean, count: 4)
    for k in 1..<4 { for y in 4..<12 { for x in 4..<12 { ghosted[k][y * w + x] = 0.98 } } }
    let gOut = WienerMergeMath.mergeBurst(frames: ghosted, width: w, height: h, referenceIndex: 0, noiseModel: model, tileSize: 16)
    check(abs(gOut.merged[6 * w + 6] - clean[6 * w + 6]) < 0.12, "ghost leaked into reference frame")
}

runTest("Demosaic all 4 Bayer patterns & ToneMapping") {
    let w = 16, h = 16
    let flat = [Float](repeating: 0.5, count: w * h)
    for pat in BayerPattern.allCases {
        let rgb = DemosaicMath.demosaic(bayer: flat, width: w, height: h, pattern: pat)
        let mid = (8 * w + 8) * 3
        check(abs(rgb.pixels[mid] - 0.5) < 0.02 && abs(rgb.pixels[mid + 1] - 0.5) < 0.02 && abs(rgb.pixels[mid + 2] - 0.5) < 0.02, "demosaic mismatch on \(pat)")
    }
    var prevY = -1.0
    for step in 0...50 {
        let y = ToneMappingMath.highlightShoulder(Double(step) * 0.2, whitePoint: 4.0)
        check(y >= prevY && y <= 1.0, "highlightShoulder monotonicity failed")
        prevY = y
    }
    check(ToneMappingMath.targetMedianLuma(isNightMode: true, sceneP50: 0.12) < ToneMappingMath.targetMedianLuma(isNightMode: false, sceneP50: 0.12), "night target must be darker than HDR")
}

runTest("ExposureFusion 4-level Laplacian pyramid") {
    let w = 32, h = 32
    var hdr = [Float](repeating: 0, count: w * h * 3)
    for y in 0..<h { for x in 0..<w { let v: Float = x < 16 ? 0.08 : 2.8; let b = (y * w + x) * 3; hdr[b] = v; hdr[b + 1] = v; hdr[b + 2] = v } }
    let bracket = ExposureFusionMath.makeSyntheticBracket(from: LinearRGBImage(width: w, height: h, pixels: hdr), evSpread: 1.6)
    let fused = ExposureFusionMath.fuse(frames: bracket, levels: 4)
    let shadowVal = fused.pixels[(16 * w + 8) * 3]
    let brightVal = fused.pixels[(16 * w + 24) * 3]
    check(shadowVal > 0.12 && brightVal < 0.99 && brightVal > shadowVal, "fusion range invalid: shadow=\(shadowVal) bright=\(brightVal)")
}

runTest("DNGCalibration & Night low-light AWB") {
    let cal = DNGCalibrationMetadata.fromISO(800, cfa: .bggr)
    check(cal.cfaPattern == .bggr && cal.whiteLevel > cal.blackLevel && cal.noiseShotAlpha > 0, "invalid DNG calibration")
    let w = 16, h = 16
    var px = [Float](repeating: 0, count: w * h * 3)
    for i in 0..<(w * h) { px[i * 3] = 0.50; px[i * 3 + 1] = 0.30; px[i * 3 + 2] = 0.15 }
    let wb = ToneMappingMath.estimateLowLightWhiteBalance(image: LinearRGBImage(width: w, height: h, pixels: px), blendWithNeutral: 0.7)
    check(wb.b > wb.r, "expected blue lift for warm sodium tint")
}

runTest("SkinTexture frequency separation & exclusions") {
    let w = 48, h = 48
    var pixels = [Float](repeating: 0.55, count: w * h * 3)
    for y in 0..<h {
        for x in 0..<w {
            let idx = (y * w + x) * 3
            let blotch: Float = x < 24 ? Float(sin(Double(x) * 0.7) * cos(Double(y) * 0.7) * 0.10) : 0
            let eye: Float = (x >= 30 && x < 42 && y >= 18 && y < 30) ? ((x + y) % 2 == 0 ? 0.28 : -0.28) : 0
            pixels[idx] = min(1, max(0, 0.62 + blotch + eye))
            pixels[idx + 1] = min(1, max(0, 0.48 + blotch * 0.8 + eye))
            pixels[idx + 2] = min(1, max(0, 0.39 + blotch * 0.6 + eye))
        }
    }
    var mask = [Float](repeating: 0, count: w * h)
    for y in 4..<(h - 4) { for x in 4..<22 { mask[y * w + x] = 1.0 } }
    let img = LinearRGBImage(width: w, height: h, pixels: pixels)
    let out = SkinTextureMath.applySkinAndTexture(image: img, skinMask: mask, smoothing: 0.85, textureAdjust: 0.0, fineDetailPreservation: 0.9, detailRecovery: 0.8, grainIntensity: 0.0, grainSeed: 42)
    func variance(_ buf: [Float]) -> Double {
        var vals: [Double] = []
        for y in 6..<42 { for x in 6..<20 { vals.append(Double(buf[(y * w + x) * 3])) } }
        let m = vals.reduce(0, +) / Double(vals.count)
        return vals.reduce(0) { $0 + ($1 - m) * ($1 - m) } / Double(vals.count)
    }
    check(variance(out.pixels) < variance(img.pixels), "smoothing did not lower skin variance")
    for y in 18..<30 { for x in 30..<42 { check(abs(out.pixels[(y * w + x) * 3] - img.pixels[(y * w + x) * 3]) < 1e-4, "eye pixel altered!") } }
}

runTest("Deterministic film grain & adaptive skin mask") {
    let w = 24, h = 24
    let flat = LinearRGBImage(width: w, height: h, pixels: [Float](repeating: 0.5, count: w * h * 3))
    let z = [Float](repeating: 0, count: w * h)
    let g1 = SkinTextureMath.applySkinAndTexture(image: flat, skinMask: z, smoothing: 0, textureAdjust: 0, fineDetailPreservation: 1, detailRecovery: 1, grainIntensity: 0.6, grainSeed: 1234)
    let g2 = SkinTextureMath.applySkinAndTexture(image: flat, skinMask: z, smoothing: 0, textureAdjust: 0, fineDetailPreservation: 1, detailRecovery: 1, grainIntensity: 0.6, grainSeed: 1234)
    let g3 = SkinTextureMath.applySkinAndTexture(image: flat, skinMask: z, smoothing: 0, textureAdjust: 0, fineDetailPreservation: 1, detailRecovery: 1, grainIntensity: 0.6, grainSeed: 9999)
    check(g1.pixels == g2.pixels && g1.pixels != g3.pixels, "grain seed determinism failed")
    for tone: (Float, Float, Float) in [(0.78, 0.58, 0.45), (0.34, 0.22, 0.16)] {
        var px = [Float](repeating: 0.1, count: w * h * 3)
        for y in 4..<20 { for x in 4..<20 { let b = (y * w + x) * 3; px[b] = tone.0; px[b + 1] = tone.1; px[b + 2] = tone.2 } }
        let m = SkinTextureMath.estimateSkinMask(image: LinearRGBImage(width: w, height: h, pixels: px), faceBoxes: [NormalizedRect(x: 4.0/24.0, y: 4.0/24.0, width: 16.0/24.0, height: 16.0/24.0)])
        check(m[12 * w + 12] > 0.7 && m[0] < 0.2, "adaptive skin mask failed for \(tone)")
    }
}

runTest("OpticalBokeh CoC, 5 PSF kernels & joint bilateral edge") {
    let near = OpticalBokehMath.circleOfConfusionPixels(depthMeters: 1.52, focusMeters: 1.5, focalLengthMM: 24, simulatedApertureFStop: 1.4)
    let far = OpticalBokehMath.circleOfConfusionPixels(depthMeters: 8.0, focusMeters: 1.5, focalLengthMM: 24, simulatedApertureFStop: 1.4)
    let stopped = OpticalBokehMath.circleOfConfusionPixels(depthMeters: 8.0, focusMeters: 1.5, focalLengthMM: 24, simulatedApertureFStop: 16.0)
    check(far > near && far > stopped, "CoC ordering failed")
    for prof in OpticalBokehProfile.allCases {
        let sum = OpticalBokehMath.generatePSFKernel(profile: prof, radius: 6, normalizedScreenX: 0.9, normalizedScreenY: 0.15).reduce(0, +)
        check(abs(sum - 1.0) < 1e-4, "PSF \(prof.rawValue) sum=\(sum)")
    }
    var styleRec = EditRecipe.original()
    styleRec.applyBokehStyle(.anamorphicFlare)
    check(styleRec.flareStrength == 0.45 && styleRec.highlightBoost == 2.2, "applyBokehStyle ZEISS Cine-flare failed")
    styleRec.applyBokehStyle(.mirrorRing)
    check(styleRec.bokehRim == 0.45, "applyBokehStyle ZEISS Mirotar failed")
    let legacyRecipe = try JSONDecoder().decode(EditRecipe.self, from: "{\"bokehProfile\":\"swirlyVintage\",\"bokehEnabled\":true}".data(using: .utf8)!)
    check(legacyRecipe.bokehSwirl == 0.8 && legacyRecipe.virtualFocalLengthMM == 35.0, "legacy EditRecipe bokeh migration failed")
    check(OpticalBokehProfile.allCases.count == 8, "expected 8 optical bokeh profiles")
    let w = 16, h = 16
    var depth = [Float](repeating: 1.2, count: w * h)
    var guide = [Float](repeating: 0.2, count: w * h)
    for y in 0..<h { for x in 8..<w { depth[y * w + x] = 6.0; guide[y * w + x] = 0.95 } }
    let ref = OpticalBokehMath.refineDepthJointBilateral(depth: depth, guideLuma: guide, width: w, height: h, spatialRadius: 2, rangeSigma: 0.05)
    check(ref[8 * w + 7] < 1.6 && ref[8 * w + 8] > 5.6, "joint bilateral smeared across strong RGB edge")
}

runTest("Capability rules, EditHistory, Settings & Privacy report") {
    check(!HardwareCapabilityMatrix.canBracketCapture(rawKind: .appleProRAW, maxBracketedCount: 4), "ProRAW bracket must be blocked")
    check(HardwareCapabilityMatrix.canBracketCapture(rawKind: .bayer, maxBracketedCount: 4), "Bayer bracket should be allowed")
    let dims = [PhotoDimension(width: 4032, height: 3024), PhotoDimension(width: 5712, height: 4284), PhotoDimension(width: 8064, height: 6048)]
    check(HardwareCapabilityMatrix.resolveDimension(preset: .mp48, supported: dims, requireBayerSafeCap: false)?.width == 8064, "mp48 resolve mismatch")
    check(HardwareCapabilityMatrix.resolveDimension(preset: .mp48, supported: dims, requireBayerSafeCap: true)?.width == 4032, "bayer safe cap mismatch")
    var stack = EditHistoryStack(originalRecipe: .original(seed: 77))
    var s1 = stack.currentRecipe; s1.skinSmoothing = 0.45; stack.commit(label: "Skin", recipe: s1)
    var s2 = s1; s2.bokehEnabled = true; stack.commit(label: "Bokeh", recipe: s2)
    _ = stack.undo(); check(!stack.currentRecipe.bokehEnabled && stack.canRedo, "undo failed")
    _ = stack.redo(); check(stack.currentRecipe.bokehEnabled, "redo failed")
    let r = stack.resetToOriginal(); check(!r.hasVisualEdits && r.filmGrainSeed == 77, "reset failed")
    let encoded = try JSONEncoder().encode(stack)
    let decoded = try JSONDecoder().decode(EditHistoryStack.self, from: encoded)
    check(decoded == stack, "history round-trip failed")
    let ev = DiagnosticEvent(category: .imageSave, severity: .info, message: "Saved", details: ["dimensions": "4032x3024", "latitude": "28.6", "gps": "x"])
    let rep = DiagnosticReport(deviceModel: "iPhone18,2", osVersion: "27.0", thermalStateLabel: "nominal", capabilityMatrix: nil, events: [ev], stripLocationAndMedia: true)
    let ks = Set(rep.events[0].details.keys)
    check(ks.contains("dimensions") && !ks.contains("latitude") && !ks.contains("gps"), "privacy strip failed")
}

runTest("v3 Real multi-EV HDR brackets, Night EV offsets & v1->v2 settings migration") {
    let w = 32, h = 32
    let normal = SceneAnalyzer.analyzeLuma(luma: [Float](repeating: 0.45, count: w * h), width: w, height: h)
    let hdrAuto = SceneAnalyzer.planHDRCapture(scene: normal, motionMagnitudePX: 0.5, supportsBayerRAW: true, maxBracketCount: 4, thermalConstrained: false, desiredFrameCount: 4, strategyPref: .auto)
    let evSpan = (hdrAuto.evBiases.max() ?? 0) - (hdrAuto.evBiases.min() ?? 0)
    check(hdrAuto.strategy == .hybridExposureBracket && evSpan >= 1.5, "auto HDR must bracket distinct EVs, got \(hdrAuto.evBiases)")
    let burstOnly = SceneAnalyzer.planHDRCapture(scene: normal, motionMagnitudePX: 0.5, supportsBayerRAW: true, maxBracketCount: 4, thermalConstrained: false, desiredFrameCount: 4, strategyPref: .burstSameEV)
    check(burstOnly.strategy == .constantUnderexposedBurst, "explicit burstSameEV failed")
    let dark = SceneAnalyzer.analyzeLuma(luma: [Float](repeating: 0.04, count: w * h), width: w, height: h)
    let nightPlan = MotionMeterMath.planNightBurst(scene: dark, motion: .steady, behavior: .auto, minExposureSeconds: 0.0001, maxExposureSeconds: 1.0, minISO: 32, maxISO: 6400, maxSingleBracketCount: 4, thermal: .nominal, desiredFrameCount: 6, strategyPref: .auto)
    check(nightPlan.frameCount == 6 && nightPlan.chunkSizes == [3, 3] && nightPlan.evOffsets.contains(-1.5), "night plan ev offsets invalid: \(nightPlan)")
    // Legacy v1 JSON (missing v2/v3 fields) must decode cleanly with safe defaults!
    let v1JSON = "{\"version\":1,\"defaultMode\":\"photo\",\"defaultLens\":\"main\"}".data(using: .utf8)!
    let migrated = try JSONDecoder().decode(CameraSettingsProfile.self, from: v1JSON)
    check(migrated.photosExportMode == .styles3Native && migrated.enableShalielieCompatibilityExport && migrated.hdrToggle == .off && migrated.nightToggle == .off && !migrated.liveViewfinderFX, "v1->v3 settings migration failed")
    check(FrontAspectRatioChoice.ratio16x9.portraitWidthOverHeight != nil && FrontAspectRatioChoice.ratio1x1.portraitWidthOverHeight == 1.0, "aspect ratios invalid")
}

runTest("v4 Unit-preserving shoulder, Night AE anchor, non-RAW burstSameEV, manual EV & BurstManifest") {
    // 1. Unit-preserving soft-knee shoulder must NEVER grey out SDR white or darken midtones!
    check(abs(ToneMappingMath.highlightShoulder(0.40, whitePoint: 5.0) - 0.40) < 1e-6, "midtone 0.40 altered!")
    check(abs(ToneMappingMath.highlightShoulder(0.85, whitePoint: 5.0) - 0.85) < 1e-6, "knee 0.85 altered!")
    check(ToneMappingMath.highlightShoulder(1.0, whitePoint: 5.0) >= 0.94, "SDR white greyed out: \(ToneMappingMath.highlightShoulder(1.0, whitePoint: 5.0))")
    check(abs(ToneMappingMath.highlightShoulder(1.0, whitePoint: 1.0) - 1.0) < 1e-6, "wp=1.0 must preserve 1.0 exactly")

    // 2. HDR .burstSameEV must be honored even for non-RAW (`supportsBayerRAW: false`)!
    let w = 16, h = 16
    let norm = SceneAnalyzer.analyzeLuma(luma: [Float](repeating: 0.45, count: w * h), width: w, height: h)
    let nonRawBurst = SceneAnalyzer.planHDRCapture(scene: norm, motionMagnitudePX: 0.5, supportsBayerRAW: false, maxBracketCount: 4, thermalConstrained: false, desiredFrameCount: 4, strategyPref: .burstSameEV)
    check(nonRawBurst.strategy == .constantUnderexposedBurst && nonRawBurst.frameCount == 4, "non-RAW burstSameEV ignored")

    // 3. Manual per-frame EV offsets respected in both HDR & Night planners.
    let manualEVs: [Float] = [-2.2, -0.5, 0.0, 1.0]
    let hdrManual = SceneAnalyzer.planHDRCapture(scene: norm, motionMagnitudePX: 0.5, supportsBayerRAW: true, maxBracketCount: 4, thermalConstrained: false, manualEVOffsets: manualEVs)
    check(hdrManual.evBiases == manualEVs, "HDR manual EV offsets mismatch")
    let bright = SceneAnalyzer.analyzeLuma(luma: [Float](repeating: 0.55, count: w * h), width: w, height: h)
    let nightBright = MotionMeterMath.planNightBurst(scene: bright, motion: .steady, behavior: .alwaysOn, minExposureSeconds: 0.0001, maxExposureSeconds: 1.0, minISO: 32, maxISO: 6400, maxSingleBracketCount: 4, thermal: .nominal, measuredExposureSeconds: 0.004, measuredISO: 64)
    let brightEnergy = nightBright.exposureDurationSeconds * Double(nightBright.targetISO)
    check(brightEnergy < 0.004 * 64.0 * 1.25, "Night On in bright light blew out exposure: \(brightEnergy)")
    let nightManual = MotionMeterMath.planNightBurst(scene: bright, motion: .steady, behavior: .alwaysOn, minExposureSeconds: 0.0001, maxExposureSeconds: 1.0, minISO: 32, maxISO: 6400, maxSingleBracketCount: 4, thermal: .nominal, manualEVOffsets: manualEVs)
    check(nightManual.evOffsets == manualEVs, "Night manual EV offsets mismatch")

    // 4. v2 PhotosExportMode rawValue migration (`styles3WithBlur` -> `.styles3Native`, `standardHEIC` -> `.mergedHDR`).
    let v2JSON = "{\"version\":2,\"photosExportMode\":\"styles3WithBlur\"}".data(using: .utf8)!
    let v2Decoded = try JSONDecoder().decode(CameraSettingsProfile.self, from: v2JSON)
    check(v2Decoded.photosExportMode == .styles3Native && !v2Decoded.applyViewfinderPresetToGallery && v2Decoded.mirrorFrontCamera && v2Decoded.autoMergeAfterCapture, "v2->v3 migration failed")

    // 5. BurstManifest round-trip Codable check (including faceBoxes for backlit face lift).
    let bm = BurstManifest(
        frames: [BurstManifest.FrameEntry(filename: "frame_00.dng", evBias: -1.5, isDNG: true), BurstManifest.FrameEntry(filename: "frame_01.dng", evBias: 0.0, isDNG: true)],
        isNightMode: true, isoEstimate: 800, hdrStrength: 0.8, pinnedReferenceIndex: 1, targetPortraitAspectRatio: 0.75,
        faceBoxes: [NormalizedRect(x: 0.3, y: 0.25, width: 0.2, height: 0.25)], isMerged: false
    )
    let bmRound = try JSONDecoder().decode(BurstManifest.self, from: JSONEncoder().encode(bm))
    check(bmRound == bm && bmRound.faceBoxes?.count == 1, "BurstManifest round-trip failed")

    // 6. Pro mode requires physical lens topology and Night Sight exposes higher ISO ceiling.
    check(CaptureMode.pro.requiresPhysicalDeviceTopology && !CaptureMode.pro.prefersVirtualDepthTopology, "Pro mode topology mismatch")
    let nightHiISO = MotionMeterMath.planNightBurst(scene: SceneAnalyzer.analyzeLuma(luma: [Float](repeating: 0.03, count: w * h), width: w, height: h), motion: .steady, behavior: .auto, minExposureSeconds: 0.0001, maxExposureSeconds: 1.0, minISO: 32, maxISO: 20000, maxSingleBracketCount: 4, thermal: .nominal)
    check(nightHiISO.targetISO >= 3200, "Night Sight should leverage hardware ISO headroom, got \(nightHiISO.targetISO)")

    // 7. Master Tone & Skin/Texture toggles default OFF (zero effects on newly captured gallery photos!).
    var blank = EditRecipe.original(seed: 9)
    check(!blank.toneEnabled && !blank.skinTextureEnabled && !blank.bokehEnabled && !blank.hasVisualEdits, "original recipe must have all 3 effect toggles OFF")
    blank.skinSmoothing = 0.8
    check(!blank.hasVisualEdits, "disabled skinTextureEnabled must keep hasVisualEdits == false")
    blank.skinTextureEnabled = true
    check(blank.hasVisualEdits, "enabled skinTextureEnabled with smoothing must flip hasVisualEdits == true")

    // 8. Process Zero stays available on front camera (falls back cleanly to min-processing HEIC when Bayer RAW absent).
    let frontCap = LensCapability(
        lens: .front, deviceName: "TrueDepth", deviceUniqueID: "f", isVirtualDevice: false,
        maxPhotoDimension: PhotoDimension(width: 4032, height: 3024), supportedDimensions: [PhotoDimension(width: 4032, height: 3024)],
        supportsBayerRAW: false, bayerPixelFormats: [], supportsAppleProRAW: false, proRAWPixelFormats: [],
        supportsDepth: true, supportsPortraitEffectsMatte: true, supportedSemanticMattes: [],
        maxBracketedPhotoCount: 4, supportsManualExposure: true, minISO: 32, maxISO: 6400,
        minExposureSeconds: 0.0001, maxExposureSeconds: 1.0
    )
    let mat = HardwareCapabilityMatrix(deviceModelIdentifier: "iPhone18,2", osVersion: "27.0", physicalCapabilities: [.front: frontCap], virtualBackDepthCapability: nil, hasLiDARSupport: false)
    check(mat.modeAvailability(mode: .processZero, lens: .front).available, "Zero mode must be available on front camera as min-processing HEIC")
    check(!mat.modeAvailability(mode: .bayerRAW, lens: .front).available, "RAW mode must remain honestly unavailable on front camera")
}

runTest("v8 AI HDR subject-priority exposure (sun vs dark BG vs object mask) & natural bokeh defaults") {
    let w = 32, h = 32
    // 1. Face standing in front of bright sun -> anchor lifts face, negative EVs preserve sun!
    var sunScene = [Float](repeating: 0.99, count: w * h)
    for y in 10..<22 { for x in 10..<22 { sunScene[y * w + x] = 0.22 } }
    let face = NormalizedRect(x: 10.0 / 32.0, y: 10.0 / 32.0, width: 12.0 / 32.0, height: 12.0 / 32.0)
    let sunPlan = SceneAnalyzer.planAIHDR(luma: sunScene, width: w, height: h, faceBoxes: [face])
    check(sunPlan.targetKind == .face && sunPlan.anchorExposureBiasEV > 0.2, "expected face lift anchor > +0.2 EV, got \(sunPlan.anchorExposureBiasEV)")
    check((sunPlan.evBiases.min() ?? 0) <= -1.5, "expected negative sun-protecting EV bracket, got \(sunPlan.evBiases)")

    // 2. Object on pitch-black background -> positive EVs lift dark background!
    var darkScene = [Float](repeating: 0.04, count: w * h)
    var fgMask = [Float](repeating: 0.0, count: w * h)
    for y in 10..<22 { for x in 10..<22 { darkScene[y * w + x] = 0.45; fgMask[y * w + x] = 1.0 } }
    let darkPlan = SceneAnalyzer.planAIHDR(luma: darkScene, width: w, height: h, faceBoxes: [], foregroundMask: fgMask)
    check(darkPlan.targetKind == .foregroundObject && (darkPlan.evBiases.max() ?? 0) >= 1.5, "expected dark-BG lift >= +1.5 EV, got \(darkPlan)")

    // 3. Natural bokeh defaults + v8 settings defaults (AI HDR ON, auto-delete OFF, remember bokeh ON).
    let d = CameraSettingsProfile.factoryDefault
    check(d.aiHDREnabled && !d.autoDeleteAfterExport && d.rememberLastBokehSettings && d.exportEditedWithMetadata, "v8/v9 settings defaults mismatch")
    var natural = EditRecipe.naturalBokehDefault(profile: .swirlyVintage)
    check(natural.bokehEnabled && natural.bokehIntensity == 0.72 && natural.bokehSwirl == 0.65, "natural ZEISS Biotar default mismatch")
    natural.applyBokehStyle(.creamyClassic)
    check(natural.bokehRim == 0.0 && natural.bokehIntensity == 0.70 && natural.simulatedApertureFStop == 2.2, "natural ZEISS Sonnar default mismatch")
    // Verify legacy v3 JSON without `exportEditedWithMetadata` migrates cleanly to true.
    let v3NoEdited = try JSONDecoder().decode(CameraSettingsProfile.self, from: "{\"version\":3}".data(using: .utf8)!)
    check(v3NoEdited.exportEditedWithMetadata && !v3NoEdited.hdrEnhancedEnabled, "v3 migration mismatch")
}

runTest("v13 TrueRadiance HDR (photon SNR, rigid Sobel shift, AgX filmic curve, ranked HDR methods)") {
    // 1. Clipped 0 EV frame (0.98) MUST get 0 weight so unclipped -3 EV frame (0.125) owns bright sun/LED!
    let wClip = TrueRadianceMath.sensorWellWeight(rawMax: 0.98, exposureRatio: 1.0)
    let wShort = TrueRadianceMath.sensorWellWeight(rawMax: 0.125, exposureRatio: 0.125)
    check(wClip == 0.0 && wShort > 0.0, "clipped frame must drop to 0 weight")

    let sunMerged = TrueRadianceMath.mergeRadiancePixel(samples: [
        (r: 1.0, g: 1.0, b: 1.0, exposureRatio: 1.0, isReference: true),
        (r: 0.5, g: 0.45, b: 0.35, exposureRatio: 0.125, isReference: false)
    ])
    check(sunMerged.r > 3.5 && sunMerged.r > sunMerged.b, "unclipped -3 EV sun must survive with warm hue: \(sunMerged)")

    // 2. Deep noisy -3 EV shadow (< 0.015) drops below clean +1 EV shadow weight.
    let wNoise = TrueRadianceMath.sensorWellWeight(rawMax: 0.005, exposureRatio: 0.125)
    let wClean = TrueRadianceMath.sensorWellWeight(rawMax: 0.25, exposureRatio: 2.0)
    check(wClean > wNoise * 100.0, "clean longer shadow must dominate noisy -3 EV shadow")

    // 3. AgX crisp filmic curve: deep black, punchy mid, monotonic bright separation up to 16.0, warm sunset!
    let blk = TrueRadianceMath.agxFilmicMap(r: 0.004, g: 0.004, b: 0.004)
    let mid = TrueRadianceMath.agxFilmicMap(r: 0.18, g: 0.18, b: 0.18)
    let w85 = TrueRadianceMath.agxFilmicMap(r: 0.85, g: 0.85, b: 0.85)
    let l2 = TrueRadianceMath.agxFilmicMap(r: 2.0, g: 2.0, b: 2.0)
    let l8 = TrueRadianceMath.agxFilmicMap(r: 8.0, g: 8.0, b: 8.0)
    let l16 = TrueRadianceMath.agxFilmicMap(r: 16.0, g: 16.0, b: 16.0)
    let sunset = TrueRadianceMath.agxFilmicMap(r: 2.8, g: 1.1, b: 0.22)
    check(blk.r < 0.01, "black must stay deep (zero haze): \(blk)")
    check(mid.r > 0.18 && mid.r < 0.30, "midtone should sit crisp: \(mid)")
    check(w85.r < l2.r && l2.r < l8.r && l8.r <= l16.r, "highlights must stay strictly monotonic")
    check(sunset.r > sunset.g && sunset.g > sunset.b, "sunset orange hue must stay vivid: \(sunset)")

    // 4. Ranked HDR methods cover 1..4 cleanly.
    let ranks = HDRMethod.rankedAll.map(\.rank)
    check(ranks == [1, 2, 3, 4], "HDRMethod ranks must be 1..4")

    // 5. Rigid Sobel shift recovers exact translation even across 3-stop brightness shift!
    let sz = 64
    var refG = [Float](repeating: 0.05, count: sz * sz)
    var tgtG = [Float](repeating: 0.01, count: sz * sz)
    for y in 20..<44 {
        for x in 20..<44 {
            refG[y * sz + x] = 0.80
        }
    }
    for y in 20..<44 {
        for x in 20..<44 {
            let ty = y + 2, tx = x - 1
            if ty >= 0 && ty < sz && tx >= 0 && tx < sz { tgtG[ty * sz + tx] = 0.20 }
        }
    }
    let sh = TrueRadianceMath.estimateRigidShift(referenceGray: refG, targetGray: tgtG, width: sz, height: sz)
    check(sh.accepted && abs(sh.dx + 1.0) < 0.6 && abs(sh.dy - 2.0) < 0.6, "rigid Sobel shift failed: \(sh)")
}

runTest("v13 independent skin controls, ZEISS display names & rawValues") {
    var rec = EditRecipe.original()
    rec.skinTextureEnabled = true
    rec.naturalSkinTone = 0.5
    check(rec.hasVisualEdits, "naturalSkinTone alone must trigger hasVisualEdits")
    rec.naturalSkinTone = 0.0
    rec.skinDetailRecovery = 0.4
    check(rec.hasVisualEdits, "skinDetailRecovery alone must trigger hasVisualEdits")
    rec.skinDetailRecovery = 0.0
    rec.fineDetailPreservation = 0.2
    check(rec.hasVisualEdits, "fineDetailPreservation alone must trigger hasVisualEdits")
    check(OpticalBokehProfile.allCases.allSatisfy { $0.displayName.hasPrefix("ZEISS ") }, "all 8 bokeh names must use ZEISS display names")
}

runTest("v15 HDR Engine Lab (12 engines, Wronski MFSR 1.5x, Indigo 16f, AuraHDR 5f, ProRAW Rescue)") {
    check(HDREngineProfile.allCases.count == 12, "expected 12 HDR Lab engines")
    check(HDREngineProfile.allCases.allSatisfy { (80...100).contains($0.scoreOutOf100) }, "ratings must be 80..100")
    check(HDREngineProfile.rankedAll.first == .mfsrSuperRes15, "Wronski MFSR 1.5x should rank first overall")
    check(HDREngineProfile.mfsrSuperRes15.streamsToDiskDuringCapture, "MFSR 1.5x must stream to disk")
    let mfsr = HDREngineProfile.mfsrSuperRes15.plannedEVBiases(isLowLight: false, hasBrightEmitter: true, maxBracket: 4)
    check(mfsr.count == 12 && Set(mfsr).count == 1, "MFSR 1.5x must plan 12 same-EV underexposed frames: \(mfsr)")
    // Anisotropic structure tensor: flat area is isotropic, strong vertical gradient compresses Y (across) vs X (tangent)!
    let flatCov = HDRLabMath.anisotropicInverseCovariance(jxx: 0.0, jxy: 0.0, jyy: 0.0)
    check(abs(flatCov.inv00 - flatCov.inv11) < 1e-4 && flatCov.anisotropy < 0.01, "flat region must be isotropic: \(flatCov)")
    let edgeCov = HDRLabMath.anisotropicInverseCovariance(jxx: 0.04, jxy: 0.0, jyy: 0.0001)
    check(edgeCov.inv00 > edgeCov.inv11 * 2.5 && edgeCov.anisotropy > 0.9, "edge kernel must narrow across gradient (X) & elongate along tangent (Y): \(edgeCov)")
    // Damped RL ratio must stay bounded [0.65, 1.55] preventing white ringing halos.
    check(abs(HDRLabMath.dampedRLRatio(observed: 0.5, blurredEstimate: 0.5) - 1.0) < 1e-6, "RL flat invariant failed")
    check(HDRLabMath.dampedRLRatio(observed: 1.0, blurredEstimate: 0.05) <= 1.55, "RL high clamp failed")
    check(HDRLabMath.dampedRLRatio(observed: 0.05, blurredEstimate: 1.0) >= 0.65, "RL low clamp failed")
    check(!HDREngineProfile.appleSmartHDR.requires12MP && !HDREngineProfile.appleProRAWPure.requires12MP, "Apple native engines must allow 48MP")
    check(HDREngineProfile.proRAWRescue.requires12MP && HDREngineProfile.proRAWRescue.usesSequentialProRAWRescue, "ProRAW Rescue must lock 12MP & use sequential shots")
    check(HDREngineProfile.indigoUltraStack.streamsToDiskDuringCapture, "Indigo 16f stack must stream to disk")
    let indigo = HDREngineProfile.indigoUltraStack.plannedEVBiases(isLowLight: false, hasBrightEmitter: true, maxBracket: 4)
    check(indigo.count == 16 && Set(indigo).count == 1, "Indigo must plan 16 same-EV underexposed frames: \(indigo)")
    let aura = HDREngineProfile.auraHDRBracket.plannedEVBiases(isLowLight: false, hasBrightEmitter: true, maxBracket: 4)
    let auraChunks = HDRLabMath.chunkBalanced(aura, maxChunk: 4)
    check(aura.count == 5 && auraChunks.map(\.count) == [3, 2], "AuraHDR 5f must chunk evenly [3,2]: \(auraChunks)")
    let ntireChunks = HDRLabMath.chunkBalanced(HDREngineProfile.ntireTierFusion.plannedEVBiases(isLowLight: false, hasBrightEmitter: true, maxBracket: 4), maxChunk: 4)
    check(ntireChunks.map(\.count) == [3, 3], "NTIRE 6f must chunk evenly [3,3]: \(ntireChunks)")
    let gPlus = HDREngineProfile.googleHDRPlus.plannedEVBiases(isLowLight: false, hasBrightEmitter: true, maxBracket: 4)
    check(gPlus.count == 6 && Set(gPlus).count == 1, "Google HDR+ must shoot 6 same-EV underexposed frames: \(gPlus)")

    // ProRAW clipped-pixel-gated max(primary, rescue/expRatio): untouched shadows + rescued highlights!
    let shOut = HDRLabMath.proRAWHighlightRescuePixel(primary: (0.12, 0.10, 0.08), rescue: (0.40, 0.40, 0.40), rescueExposureRatio: 0.177)
    check(abs(shOut.r - 0.12) < 1e-6, "shadow must stay untouched from 0 EV ProRAW: \(shOut)")
    let hiOut = HDRLabMath.proRAWHighlightRescuePixel(primary: (0.98, 0.96, 0.95), rescue: (0.62, 0.50, 0.30), rescueExposureRatio: 0.177)
    check(hiOut.r > 3.2 && hiOut.r > hiOut.g && hiOut.g > hiOut.b, "clipped sun must be rescued cleanly with max(): \(hiOut)")
    let noGray = HDRLabMath.proRAWHighlightRescuePixel(primary: (0.97, 0.97, 0.97), rescue: (0.12, 0.12, 0.12), rescueExposureRatio: 0.177)
    check(noGray.r >= 0.97, "rescue max() must never darken clipped halo into gray: \(noGray)")

    // 1. darktable Log-Logistic Sigmoid: pinned 0.18 middle grey, deep black, uncrushed shadow, crisp white
    let sMid = HDRLabMath.logLogisticSigmoid(0.18)
    let sBlk = HDRLabMath.logLogisticSigmoid(0.004)
    let sShd = HDRLabMath.logLogisticSigmoid(0.05)
    let s85 = HDRLabMath.logLogisticSigmoid(0.85)
    let s1 = HDRLabMath.logLogisticSigmoid(1.0)
    let s2 = HDRLabMath.logLogisticSigmoid(2.0)
    let s8 = HDRLabMath.logLogisticSigmoid(8.0)
    let s16 = HDRLabMath.logLogisticSigmoid(16.0)
    check(abs(sMid - 0.18) < 0.015, "sigmoid must pin 0.18 middle grey, got \(sMid)")
    check(sBlk < 0.01, "sigmoid black must stay deep: \(sBlk)")
    check(sShd > 0.032, "sigmoid 0.05 shadow crushed: \(sShd)")
    check(s85 > 0.80 && s1 > 0.87 && s85 < s2 && s2 < s8 && s8 < s16, "sigmoid highlights invalid: \(s85),\(s1),\(s2),\(s8),\(s16)")

    // 2. AgX HDR 60% hue restoration: deep black, crisp white, vivid sunset, monotonic bright core
    let aBlk = HDRLabMath.agxHDRHueRestored(r: 0.004, g: 0.004, b: 0.004)
    let a85 = HDRLabMath.agxHDRHueRestored(r: 0.85, g: 0.85, b: 0.85)
    let a1 = HDRLabMath.agxHDRHueRestored(r: 1.0, g: 1.0, b: 1.0)
    let a8 = HDRLabMath.agxHDRHueRestored(r: 8.0, g: 8.0, b: 8.0)
    let aSun = HDRLabMath.agxHDRHueRestored(r: 3.0, g: 1.1, b: 0.20)
    check(aBlk.r < 0.01, "AgX 60% black hazy: \(aBlk)")
    check(a1.r > 0.88 && a85.r < a1.r && a1.r < a8.r, "AgX 60% highlights invalid: \(a85) vs \(a1) vs \(a8)")
    check(aSun.r > aSun.g && aSun.g > aSun.b, "AgX 60% sunset hue broken: \(aSun)")

    // 3. Poisson least-noisy unclipped radiance selector rejects >= 0.94 clipped samples strictly
    let pSun = HDRLabMath.poissonLeastNoisyMerge(samples: [
        (rawValue: 0.99, exposureTime: 1.0),
        (rawValue: 0.55, exposureTime: 0.125)
    ])
    check(pSun > 4.2 && pSun < 4.6, "Poisson must pick unclipped -3EV sun radiance (~4.4), got \(pSun)")

    // 4. NTIRE 2026 two-stage tier grouping & merge
    let groups = HDRLabMath.groupExposureTiers(exposureProducts: [0.1, 0.105, 0.5, 0.51, 2.0, 2.05], toleranceEV: 0.35)
    check(groups.count == 3 && groups.allSatisfy { $0.count == 2 }, "NTIRE grouping failed: \(groups)")
    let nSun = HDRLabMath.ntireTwoStageTierMerge(samples: [
        (0.50, 0.125), (0.54, 0.125), (0.98, 1.0), (0.99, 1.0)
    ])
    check(nSun > 4.0 && nSun < 4.4, "NTIRE two-stage merge invalid: \(nSun)")

    // 5. Hot-pixel clamp suppresses isolated spike while preserving flat area
    check(HDRLabMath.clampHotPixel(center: 0.95, neighbors: [0.10, 0.11, 0.10, 0.12, 0.11]) <= 0.31, "hot pixel not clamped")
    check(abs(HDRLabMath.clampHotPixel(center: 0.20, neighbors: [0.18, 0.20, 0.22, 0.19, 0.21]) - 0.20) < 1e-6, "clean pixel altered")

    // 6. Legacy JSON migration defaults hdrLabEnabled == false & enableNightInPortrait == false
    let def = CameraSettingsProfile.factoryDefault
    check(!def.hdrLabEnabled && def.hdrLabEngine == .googleHDRPlus && !def.enableNightInPortrait, "v14 factory defaults mismatch")
    let legacy = try JSONDecoder().decode(CameraSettingsProfile.self, from: "{\"version\":3}".data(using: .utf8)!)
    check(!legacy.hdrLabEnabled && !legacy.hdrLabAIRouterEnabled && legacy.hdrLabAIFinishingEnabled && legacy.proRAWLocalToneMap == 0.55 && !legacy.enableNightInPortrait, "v14 legacy migration mismatch")
}

runTest("v14.3 AI Scene Router & sky likelihood masks") {
    let w = 32, h = 32
    let dark = SceneAnalyzer.analyzeLuma(luma: [Float](repeating: 0.04, count: w * h), width: w, height: h)
    var bright = [Float](repeating: 0.99, count: w * h)
    for y in 12..<24 { for x in 10..<22 { bright[y * w + x] = 0.08 } }
    let extreme = SceneAnalyzer.analyzeLuma(luma: bright, width: w, height: h)
    let staticM = MotionEstimate(globalHandshakePX: 0.2, localSubjectMotionPX: 0.0, classification: .staticTripod)
    let fastM = MotionEstimate(globalHandshakePX: 1.0, localSubjectMotionPX: 5.0, classification: .fastAction)

    let hot = AISceneRouter.route(mode: .photo, lens: .main, isZoomAtOne: true, isVirtualDevice: false, isProRAWActive: false, hasBayerRAW: true, supportsProRAW: true, scene: extreme, motion: staticM, thermal: .serious)
    check(hot.engine == .appleSmartHDR && hot.reasonTag == "thermal_safe", "thermal hot must pick SmartHDR: \(hot)")

    let act = AISceneRouter.route(mode: .photo, lens: .main, isZoomAtOne: true, isVirtualDevice: false, isProRAWActive: false, hasBayerRAW: true, supportsProRAW: true, scene: extreme, motion: fastM, thermal: .nominal)
    check(act.engine == .appleSmartHDR && act.reasonTag == "action_smart", "fast action must avoid ghosting: \(act)")

    let aura = AISceneRouter.route(mode: .photo, lens: .main, isZoomAtOne: true, isVirtualDevice: false, isProRAWActive: false, hasBayerRAW: true, supportsProRAW: true, scene: extreme, motion: staticM, thermal: .nominal)
    check(aura.engine == .auraHDRBracket, "stationary extreme DR must pick AuraHDR: \(aura)")

    let indigo = AISceneRouter.route(mode: .photo, lens: .main, isZoomAtOne: true, isVirtualDevice: false, isProRAWActive: false, hasBayerRAW: true, supportsProRAW: true, scene: dark, motion: staticM, thermal: .nominal)
    check(indigo.engine == .indigoUltraStack, "dark clean shadows must pick Indigo 16f: \(indigo)")

    let proR = AISceneRouter.route(mode: .proRAW, lens: .main, isZoomAtOne: true, isVirtualDevice: false, isProRAWActive: true, hasBayerRAW: true, supportsProRAW: true, scene: extreme, motion: staticM, thermal: .nominal, allowTopologySwitch: false)
    check(proR.engine == .proRAWRescue && !proR.requiresTopologySwitch, "ProRAW session high DR must pick ProRAW Rescue: \(proR)")

    check(AISceneRouter.skyLikelihood(r: 0.3, g: 0.55, b: 0.95, normalizedY: 0.1) > 0.7, "upper blue sky missed")
    check(AISceneRouter.skyLikelihood(r: 0.3, g: 0.55, b: 0.95, normalizedY: 0.9) == 0.0, "lower frame must never classify as sky")

    // Verify v14.4 Bradford XYZ D50 -> Display P3 white-point preservation & Indigo/Night exposure gain math!
    let d50: [Float] = [0.96422, 1.0, 0.82521]
    let m = HDRLabMath.xyzD50ToDisplayP3
    let wr = m[0] * d50[0] + m[1] * d50[1] + m[2] * d50[2]
    let wg = m[3] * d50[0] + m[4] * d50[1] + m[5] * d50[2]
    let wb = m[6] * d50[0] + m[7] * d50[1] + m[8] * d50[2]
    check(abs(wr - 1.0) < 0.002 && abs(wg - 1.0) < 0.002 && abs(wb - 1.0) < 0.002, "Bradford D50->P3 white mismatch: \(wr),\(wg),\(wb)")

    let fmTest: [Float] = [0.65, 0.20, 0.11422, 0.25, 0.68, 0.07, 0.05, 0.02, 0.75521]
    let camP3 = HDRLabMath.dngCamWBToDisplayP3(forwardMatrix1: fmTest, forwardMatrix2: nil, colorMatrix1: nil, colorMatrix2: nil, asShotNeutral: [0.55, 1.0, 0.65])
    let rSum = camP3[0] + camP3[1] + camP3[2]
    let gSum = camP3[3] + camP3[4] + camP3[5]
    let bSum = camP3[6] + camP3[7] + camP3[8]
    check(abs(rSum - 1.0) < 1e-4 && abs(gSum - 1.0) < 1e-4 && abs(bSum - 1.0) < 1e-4, "ForwardMatrix camToP3 row sums must equal 1")

    let singular = HDRLabMath.dngCamWBToDisplayP3(forwardMatrix1: nil, forwardMatrix2: nil, colorMatrix1: [1, 2, 3, 2, 4, 6, 3, 6, 9], colorMatrix2: nil, asShotNeutral: nil)
    check(singular == [1, 0, 0, 0, 1, 0, 0, 0, 1], "singular ColorMatrix must fall back to identity")

    // Indigo -1.7 EV (p50 = 0.055) MUST restore full +1.7 EV (~3.25x -> 0.18), never clipped at 2.2x!
    let indigoGain = HDRLabMath.computeLabExposureGain(p50: 0.055, refFrameEVBias: -1.7, dngBaselineEV: 0.0, isAppleBoosted: false, isNightMode: false)
    check(indigoGain >= 3.1 && indigoGain <= 3.4, "Indigo -1.7EV exposure gain underexposed: \(indigoGain)")

    // Pitch-black night sky (p50 = 0.0015 at 0 EV) must stay moody (gain == 1.0), never blown out gray!
    let nightSkyGain = HDRLabMath.computeLabExposureGain(p50: 0.0015, refFrameEVBias: 0.0, dngBaselineEV: 0.0, isAppleBoosted: false, isNightMode: true)
    check(abs(nightSkyGain - 1.0) < 0.01, "pitch-black night sky must not lift hazy: \(nightSkyGain)")

    // High-key bright white wall (p50 = 0.55 at 0 EV) gently pulls back to avoid clipping!
    let highKeyGain = HDRLabMath.computeLabExposureGain(p50: 0.55, refFrameEVBias: 0.0, dngBaselineEV: 0.0, isAppleBoosted: false, isNightMode: false)
    check(highKeyGain < 0.80 && highKeyGain >= 0.65, "high-key white wall gain mismatch: \(highKeyGain)")

    // Hardware-clamped Indigo -1.7 EV (scene stayed 0 EV, p50 = 0.18) must NOT overexpose to 0.40+!
    let clampedIndigoGain = HDRLabMath.computeLabExposureGain(p50: 0.18, refFrameEVBias: -1.7, dngBaselineEV: 0.0, isAppleBoosted: false, isNightMode: false)
    check(clampedIndigoGain * 0.18 <= 0.24, "clamped Indigo overexposed: \(clampedIndigoGain * 0.18)")

    // Night Sight mode on moderate light still routes to Indigo/NTIRE (not daylight GCam+).
    let midScene = SceneAnalyzer.analyzeLuma(luma: [Float](repeating: 0.30, count: w * h), width: w, height: h)
    let nightModeRoute = AISceneRouter.route(mode: .nightSight, lens: .main, isZoomAtOne: true, isVirtualDevice: false, isProRAWActive: false, hasBayerRAW: true, supportsProRAW: true, scene: midScene, motion: staticM, thermal: .nominal)
    check(nightModeRoute.engine == .indigoUltraStack, "Night Sight mode should pick Indigo 16f: \(nightModeRoute)")
}

runTest("v16.2 verified repairs (topology, Tv/Sv meter, rect rotation, gain map guard)") {
    // 1. HardwareCapabilityMatrix.shouldForcePhysicalTopology keeps Portrait depth intact unless Night-in-Portrait low light.
    check(HardwareCapabilityMatrix.shouldForcePhysicalTopology(
        effectiveMode: .photo, lens: .main, hdrLabEnabled: false, hdrLabAIRouterEnabled: false,
        hdrLabEngine: .googleHDRPlus, hdrEnhancedEnabled: false, hdrEnhancedMethod: .adaptiveTrueHDR,
        hdrToggle: .on, nightToggle: .off, nightInPortraitEnabled: false, isLowLight: false
    ), "Photo HDR+ On must force physical rear topology")
    check(!HardwareCapabilityMatrix.shouldForcePhysicalTopology(
        effectiveMode: .photo, lens: .front, hdrLabEnabled: false, hdrLabAIRouterEnabled: false,
        hdrLabEngine: .googleHDRPlus, hdrEnhancedEnabled: false, hdrEnhancedMethod: .adaptiveTrueHDR,
        hdrToggle: .on, nightToggle: .off, nightInPortraitEnabled: false, isLowLight: false
    ), "Front camera must stay on TrueDepth when not forced by Pro/Night/RAW")
    check(!HardwareCapabilityMatrix.shouldForcePhysicalTopology(
        effectiveMode: .portrait, lens: .main, hdrLabEnabled: true, hdrLabAIRouterEnabled: true,
        hdrLabEngine: .indigoUltraStack, hdrEnhancedEnabled: true, hdrEnhancedMethod: .multiEVBayerStack,
        hdrToggle: .on, nightToggle: .on, nightInPortraitEnabled: false, isLowLight: true
    ), "Portrait must keep virtual stereo depth unless Night-in-Portrait is enabled")
    check(HardwareCapabilityMatrix.shouldForcePhysicalTopology(
        effectiveMode: .portrait, lens: .main, hdrLabEnabled: false, hdrLabAIRouterEnabled: false,
        hdrLabEngine: .googleHDRPlus, hdrEnhancedEnabled: false, hdrEnhancedMethod: .adaptiveTrueHDR,
        hdrToggle: .off, nightToggle: .off, nightInPortraitEnabled: true, isLowLight: true
    ), "Night-in-Portrait low light must switch to physical lens")

    // 2. Tv/Sv closed-loop exposure stepping responds to live exposureTargetOffsetEV.
    check(MotionMeterMath.stepPriorityExposure(
        priority: .shutterPriority, exposureTargetOffsetEV: 0.05,
        currentDurationSeconds: 1.0 / 60.0, currentISO: 400,
        minDurationSeconds: 1.0 / 12000.0, maxDurationSeconds: 1.0, minISO: 32, maxISO: 6400
    ) == nil, "deadband must ignore tiny offset")
    let tvDown = MotionMeterMath.stepPriorityExposure(
        priority: .shutterPriority, exposureTargetOffsetEV: 1.0,
        currentDurationSeconds: 1.0 / 60.0, currentISO: 400,
        minDurationSeconds: 1.0 / 12000.0, maxDurationSeconds: 1.0, minISO: 32, maxISO: 6400
    )
    check(tvDown != nil && tvDown!.iso < 400 && tvDown!.durationSeconds == 1.0 / 60.0, "Tv overexposed must drop ISO only: \(String(describing: tvDown))")
    let svUp = MotionMeterMath.stepPriorityExposure(
        priority: .isoPriority, exposureTargetOffsetEV: -1.0,
        currentDurationSeconds: 1.0 / 120.0, currentISO: 200,
        minDurationSeconds: 1.0 / 12000.0, maxDurationSeconds: 1.0, minISO: 32, maxISO: 6400
    )
    check(svUp != nil && svUp!.durationSeconds > 1.0 / 120.0 && svUp!.iso == 200, "Sv underexposed must lengthen shutter only: \(String(describing: svUp))")

    // 3. Normalized face rect rotation from preview videoRotationAngle to capture videoRotationAngle.
    let faceLeft = NormalizedRect(x: 0.05, y: 0.4, width: 0.2, height: 0.2)
    let rCW = MotionMeterMath.rotateNormalizedRect(faceLeft, fromAngleDegrees: 90, toAngleDegrees: 180)
    check(abs(rCW.x - 0.4) < 1e-6 && abs(rCW.y - 0.05) < 1e-6, "90->180 CW rotation mismatch: \(rCW)")
    let faceRight = NormalizedRect(x: 0.75, y: 0.4, width: 0.2, height: 0.2)
    let rCCW = MotionMeterMath.rotateNormalizedRect(faceRight, fromAngleDegrees: 90, toAngleDegrees: 0)
    check(abs(rCCW.x - 0.4) < 1e-6 && abs(rCCW.y - 0.05) < 1e-6, "90->0 CCW rotation mismatch: \(rCCW)")
    let r180 = MotionMeterMath.rotateNormalizedRect(faceLeft, fromAngleDegrees: 90, toAngleDegrees: 270)
    check(abs(r180.x - 0.75) < 1e-6 && abs(r180.y - 0.4) < 1e-6, "90->270 180° rotation mismatch: \(r180)")

    // 4. EditRecipe.invalidatesSourceHDRGainMap preserves gain map for pure Exposure/WB/Crop and invalidates on spatial/tone curve edits.
    var rec = EditRecipe.original()
    check(!rec.invalidatesSourceHDRGainMap, "original recipe must preserve gain map")
    rec.toneEnabled = true; rec.exposureEV = 0.5; rec.whiteBalanceShiftK = 350; rec.cropAspectPreset = "16:9"
    check(!rec.invalidatesSourceHDRGainMap, "exposure/WB/crop must preserve gain map")
    rec.shadowLift = 0.4
    check(rec.invalidatesSourceHDRGainMap, "shadowLift must invalidate gain map")
    rec.shadowLift = 0.0; rec.skinTextureEnabled = true; rec.skinSmoothing = 0.5
    check(rec.invalidatesSourceHDRGainMap, "skinSmoothing must invalidate gain map")
    rec.skinTextureEnabled = false; rec.bokehEnabled = true
    check(rec.invalidatesSourceHDRGainMap, "bokehEnabled must invalidate gain map")
}

runTest("v16.3 audit repairs (#32,#33,#46,#47,#66,#72,#97)") {
    // #32 default frontAspectRatio is .auto (uncropped full sensor)
    check(CameraSettingsProfile.factoryDefault.frontAspectRatio == .auto, "default frontAspectRatio must be .auto")

    // #33 horizontal & diagonal eigenvectors in anisotropicInverseCovariance never collapse to (0,0)
    let hCov = HDRLabMath.anisotropicInverseCovariance(jxx: 0.0, jxy: 0.0, jyy: 0.04)
    check(hCov.inv11.isFinite && hCov.inv00.isFinite && hCov.inv11 > hCov.inv00 * 2.5 && hCov.anisotropy > 0.9, "horizontal edge covariance collapsed: \(hCov)")
    let dCov = HDRLabMath.anisotropicInverseCovariance(jxx: 0.02, jxy: -0.02, jyy: 0.02)
    check(dCov.inv00.isFinite && dCov.inv01.isFinite && dCov.inv11.isFinite && dCov.inv01 < 0 && dCov.anisotropy > 0.9, "negative diagonal eigenvector invalid: \(dCov)")

    // #46 night ISO target uses min(mISO, targetISO) & balanced chunking avoids 1-frame trailing chunks
    let w = 32, h = 32
    let dark = SceneAnalyzer.analyzeLuma(luma: [Float](repeating: 0.04, count: w * h), width: w, height: h)
    let staticM = MotionEstimate(globalHandshakePX: 0.1, localSubjectMotionPX: 0.0, classification: .staticTripod)
    let nightDrop = MotionMeterMath.planNightBurst(
        scene: dark, motion: staticM, behavior: .auto,
        minExposureSeconds: 0.0001, maxExposureSeconds: 1.0, minISO: 32, maxISO: 6400,
        maxSingleBracketCount: 4, thermal: .nominal, desiredFrameCount: 5,
        measuredExposureSeconds: 0.1, measuredISO: 6400
    )
    check(nightDrop.targetISO < 4000 && nightDrop.exposureDurationSeconds > 0.2, "night plan should lower ISO & lengthen shutter on tripod: \(nightDrop)")
    check(nightDrop.chunkSizes == [3, 2], "5f night burst must chunk evenly [3,2], got \(nightDrop.chunkSizes)")
    let night9 = MotionMeterMath.planNightBurst(
        scene: dark, motion: staticM, behavior: .auto,
        minExposureSeconds: 0.0001, maxExposureSeconds: 1.0, minISO: 32, maxISO: 6400,
        maxSingleBracketCount: 4, thermal: .nominal, desiredFrameCount: 9
    )
    check(night9.chunkSizes == [3, 3, 3], "9f night burst must chunk evenly [3,3,3], got \(night9.chunkSizes)")

    // #47 pyramid coarseRadius scaled by downscale recovers exact shift on 128x128
    let aw = 128, ah = 128
    var ref = [Float](repeating: 0, count: aw * ah)
    for y in 0..<ah {
        for x in 0..<aw {
            ref[y * aw + x] = Float(0.5 + 0.35 * sin(Double(x) / 7.0) * cos(Double(y) / 7.0))
        }
    }
    var tgt = [Float](repeating: 0, count: aw * ah)
    for y in 0..<ah {
        for x in 0..<aw {
            tgt[y * aw + x] = FrameAlignmentMath.sampleBilinear(ref, width: aw, height: ah, x: Float(x) - 4.0, y: Float(y) + 3.0)
        }
    }
    let sh = FrameAlignmentMath.estimateGlobalShift(reference: ref, target: tgt, width: aw, height: ah, levels: 3, coarseRadius: 8)
    check(abs(sh.dx - 4.0) < 0.6 && abs(sh.dy + 3.0) < 0.6, "128px pyramid shift mismatch: \(sh)")

    // #66 EditHistoryStack defensive decoding clamps out-of-range index and empty entries
    let origJSON = String(data: try JSONEncoder().encode(EditRecipe.original(seed: 5)), encoding: .utf8)!
    let emptyStackJSON = "{\"originalRecipe\":\(origJSON),\"entries\":[],\"currentIndex\":9}".data(using: .utf8)!
    let safeStack = try JSONDecoder().decode(EditHistoryStack.self, from: emptyStackJSON)
    check(safeStack.entries.count == 1 && safeStack.currentIndex == 0 && safeStack.currentRecipe.filmGrainSeed == 5, "empty EditHistoryStack decode failed")
    let oobJSON = "{\"originalRecipe\":\(origJSON),\"entries\":[{\"id\":\"00000000-0000-0000-0000-000000000001\",\"timestamp\":0,\"label\":\"Original\",\"recipe\":\(origJSON)}],\"currentIndex\":42}".data(using: .utf8)!
    let oobStack = try JSONDecoder().decode(EditHistoryStack.self, from: oobJSON)
    check(oobStack.currentIndex == 0 && !oobStack.canUndo && !oobStack.canRedo, "oob EditHistoryStack index clamp failed")

    // #72 mixed dark+bright background reaches HDR branch and analyzeLuma computes linear DR stops
    var mixed = [Float](repeating: 0.08, count: w * h)
    for y in 0..<8 { for x in 0..<w { mixed[y * w + x] = 0.99 } } // 25% bright neon/sky, 75% dark street!
    for y in 12..<20 { for x in 12..<20 { mixed[y * w + x] = 0.35 } }
    let face = NormalizedRect(x: 12.0/32.0, y: 12.0/32.0, width: 8.0/32.0, height: 8.0/32.0)
    let mixPlan = SceneAnalyzer.planAIHDR(luma: mixed, width: w, height: h, faceBoxes: [face])
    check((mixPlan.evBiases.min() ?? 0) <= -1.5 && (mixPlan.evBiases.max() ?? 0) >= 1.0, "mixed dark+bright AI HDR failed: \(mixPlan)")
    let mixMetrics = SceneAnalyzer.analyzeLuma(luma: mixed, width: w, height: h)
    check(mixMetrics.dynamicRangeStops > 6.5, "linear DR stops expected > 6.5, got \(mixMetrics.dynamicRangeStops)")

    // #97 neutral EditRecipe skin defaults, legacy WB/Tint toneEnabled migration & naturalPortrait Sonnar alignment
    var neutral = EditRecipe.original()
    check(neutral.skinDetailRecovery == 0.0 && neutral.naturalSkinTone == 0.0, "original() skin defaults must be 0")
    neutral.skinTextureEnabled = true
    check(!neutral.hasVisualEdits && !neutral.invalidatesSourceHDRGainMap, "toggling neutral skin must remain neutral")
    let legacyWB = try JSONDecoder().decode(EditRecipe.self, from: "{\"whiteBalanceShiftK\":400}".data(using: .utf8)!)
    check(legacyWB.toneEnabled, "legacy WB shift must set toneEnabled=true")
    let natPort = EditRecipe.naturalPortrait()
    check(natPort.skinDetailRecovery == 0.72 && natPort.naturalSkinTone == 0.45 && natPort.virtualFocalLengthMM == 85 && natPort.bokehProfile == .creamyClassic, "naturalPortrait mismatch: \(natPort)")
}

runTest("v16.4 Candidate #101 exposure calibration & crisp-white tone curves") {
    func oetf(_ x: Float) -> Float {
        let v = min(1.0, max(0.0, x))
        return v <= 0.0031308 ? (v * 12.92) : (1.055 * pow(v, 1.0 / 2.4) - 0.055)
    }
    // 1. Indoor linear ProRAW (p50 = 0.04, dngBaselineEV = 0.0) lifts with 3.2x headroom instead of stalling at 1.65x.
    let indoor = HDRLabMath.computeLabExposureGain(p50: 0.04, refFrameEVBias: 0.0, dngBaselineEV: 0.0, isNightMode: false)
    check(indoor >= 3.19 && indoor <= 3.21, "indoor linear gain expected ~3.2x, got \(indoor)")
    let dimIndoor = HDRLabMath.computeLabExposureGain(p50: 0.02, refFrameEVBias: 0.0, dngBaselineEV: 0.0, isNightMode: false)
    check(dimIndoor >= 3.19 && dimIndoor <= 3.21, "dim indoor gain must not stall in dead zone: \(dimIndoor)")

    // 2. Real iPhone Bayer DNG BaselineExposure (+2.0 EV) with -1.7 EV Indigo burst isn't clipped at +1.0 EV or 8.0x.
    let bayerBase = HDRLabMath.computeLabExposureGain(p50: 0.015, refFrameEVBias: -1.7, dngBaselineEV: 2.0, isNightMode: false)
    check(bayerBase > 12.0 && bayerBase < 14.0, "Bayer +2.0EV baseline mismatch: \(bayerBase)")

    // 3. Night street (0.006) lifts gently while pitch-black night sky (0.0015) stays moody 1.0x.
    let nightStreet = HDRLabMath.computeLabExposureGain(p50: 0.006, refFrameEVBias: 0.0, isNightMode: true)
    let nightRoom = HDRLabMath.computeLabExposureGain(p50: 0.015, refFrameEVBias: 0.0, isNightMode: true)
    let pitchBlack = HDRLabMath.computeLabExposureGain(p50: 0.0015, refFrameEVBias: 0.0, isNightMode: true)
    check(nightStreet > 1.4 && nightStreet < 2.2, "night street gain invalid: \(nightStreet)")
    check(nightRoom >= 3.9 && nightRoom <= 4.05, "night room gain invalid: \(nightRoom)")
    check(abs(pitchBlack - 1.0) < 0.01, "pitch-black sky must stay 1.0x: \(pitchBlack)")

    // 4. Display-P3 8-bit checkpoints: crisp SDR white (241..246), natural mid-grey (117..130), uncrushed 0.05 shadow.
    let a60W = oetf(HDRLabMath.agxHDRHueRestored(r: 1.0, g: 1.0, b: 1.0).r) * 255.0
    let a60M = oetf(HDRLabMath.agxHDRHueRestored(r: 0.18, g: 0.18, b: 0.18).r) * 255.0
    let a60S = oetf(HDRLabMath.agxHDRHueRestored(r: 0.05, g: 0.05, b: 0.05).r) * 255.0
    check(a60W >= 241.0 && a60W <= 246.0 && a60M >= 120.0 && a60M <= 130.0 && a60S >= 60.0 && a60S <= 68.0, "AgX60 curve out of spec: w=\(a60W) m=\(a60M) s=\(a60S)")

    let trW = oetf(TrueRadianceMath.agxFilmicMap(r: 1.0, g: 1.0, b: 1.0).r) * 255.0
    let trM = oetf(TrueRadianceMath.agxFilmicMap(r: 0.18, g: 0.18, b: 0.18).r) * 255.0
    check(trW >= 240.0 && trW <= 246.0 && trM >= 118.0 && trM <= 130.0, "AgXTR curve out of spec: w=\(trW) m=\(trM)")

    let sigW = oetf(HDRLabMath.logLogisticSigmoid(1.0)) * 255.0
    let sigS = oetf(HDRLabMath.logLogisticSigmoid(0.05)) * 255.0
    check(sigW >= 240.0 && sigW <= 246.0 && sigS >= 52.0 && sigS <= 65.0, "Sigmoid curve out of spec: w=\(sigW) s=\(sigS)")
}

runTest("Build #50 verified repairs (ratio lift, EV clamp, routes, privacy, mp18, mirrored rect)") {
    // 1. FC-BUG-0001: Luminance-proportional rational white lift preserves skin/sunset RGB ratios.
    let aSkin = HDRLabMath.agxHDRHueRestored(r: 0.55, g: 0.36, b: 0.25)
    let aSun = HDRLabMath.agxHDRHueRestored(r: 3.0, g: 1.1, b: 0.20)
    check(aSkin.r > aSkin.g && aSkin.g > aSkin.b && aSkin.b > 0.05, "AgX60 skin ratio broken: \(aSkin)")
    check(aSun.r > aSun.g && aSun.g > aSun.b && aSun.r > 0.65, "AgX60 sunset ratio broken: \(aSun)")
    let tSkin = TrueRadianceMath.agxFilmicMap(r: 0.55, g: 0.36, b: 0.25)
    let tSun = TrueRadianceMath.agxFilmicMap(r: 3.0, g: 1.1, b: 0.20)
    check(tSkin.r > tSkin.g && tSkin.g > tSkin.b && tSkin.b > 0.05, "AgXTR skin ratio broken: \(tSkin)")
    check(tSun.r > tSun.g && tSun.g > tSun.b && tSun.r > 0.65, "AgXTR sunset ratio broken: \(tSun)")

    // 2. FC-BUG-0002: Bright daylight scene (p50 = 0.30) pulls back cleanly to <= 0.24 instead of lifting.
    let brightGain = HDRLabMath.computeLabExposureGain(p50: 0.30, refFrameEVBias: 0.0, dngBaselineEV: 0.0, isNightMode: false)
    check(brightGain * 0.30 <= 0.245, "bright daylight p50=0.30 not trimmed: \(brightGain * 0.30)")
    let nightBrightGain = HDRLabMath.computeLabExposureGain(p50: 0.28, refFrameEVBias: 0.0, dngBaselineEV: 0.0, isNightMode: true)
    check(nightBrightGain * 0.28 <= 0.205, "bright night p50=0.28 not trimmed: \(nightBrightGain * 0.28)")

    // 3. FC-BUG-0017: Illuminant tag order (D65=21 first, StdA=17 second) flips tDay properly.
    let fmA: [Float] = [0.70, 0.16, 0.10422, 0.24, 0.70, 0.06, 0.04, 0.03, 0.75521]
    let fmD: [Float] = [0.60, 0.24, 0.12422, 0.26, 0.66, 0.08, 0.06, 0.01, 0.75521]
    let mOrder1 = HDRLabMath.dngCamWBToDisplayP3(forwardMatrix1: fmA, forwardMatrix2: fmD, colorMatrix1: nil, colorMatrix2: nil, asShotNeutral: [0.50, 1.0, 0.65], calibrationIlluminant1: 17, calibrationIlluminant2: 21)
    let mOrder2 = HDRLabMath.dngCamWBToDisplayP3(forwardMatrix1: fmD, forwardMatrix2: fmA, colorMatrix1: nil, colorMatrix2: nil, asShotNeutral: [0.50, 1.0, 0.65], calibrationIlluminant1: 21, calibrationIlluminant2: 17)
    check(zip(mOrder1, mOrder2).allSatisfy { abs($0 - $1) < 1e-4 }, "illuminant tag swap must yield identical P3 matrix")

    // 4. FC-BUG-0025 + 0162: Calibrated DR thresholds & non-Bayer Night Sight multi-frame route.
    let w = 32, h = 32
    var indoorRoom = [Float](repeating: 0.09, count: w * h)
    for y in 0..<4 { for x in 0..<w { indoorRoom[y * w + x] = 0.70 } }
    let indoorScene = SceneAnalyzer.analyzeLuma(luma: indoorRoom, width: w, height: h)
    let staticM = MotionEstimate(globalHandshakePX: 0.1, localSubjectMotionPX: 0.0, classification: .staticTripod)
    let nonBayerNight = AISceneRouter.route(mode: .nightSight, lens: .telephoto, isZoomAtOne: false, isVirtualDevice: false, isProRAWActive: false, hasBayerRAW: false, supportsProRAW: true, scene: indoorScene, motion: staticM, thermal: .nominal)
    check(nonBayerNight.engine == .hdrMergePoisson, "non-Bayer Night Sight must pick hdrMergePoisson, got \(nonBayerNight)")
    // Verify safeMax=2 on darkBG keeps [0.0, lift] instead of [0.0, 0.0].
    var darkBG = [Float](repeating: 0.04, count: w * h)
    for y in 12..<20 { for x in 12..<20 { darkBG[y * w + x] = 0.45 } }
    let darkPlan2 = SceneAnalyzer.planAIHDR(luma: darkBG, width: w, height: h, faceBoxes: [NormalizedRect(x: 12.0/32.0, y: 12.0/32.0, width: 8.0/32.0, height: 8.0/32.0)], maxFrames: 2)
    check(darkPlan2.evBiases.count == 2 && (darkPlan2.evBiases[1] - darkPlan2.evBiases[0]) > 1.0, "darkBG maxFrames=2 duplicated 0.0 EV: \(darkPlan2.evBiases)")

    // 5. FC-BUG-0046..0049: OpticalBokeh swirl axis, Wiener pow2 tile, ExposureFusion small guard, Night off bypass.
    let psf = OpticalBokehMath.generatePSFKernel(profile: .swirlyVintage, radius: 7, normalizedScreenX: 0.95, normalizedScreenY: 0.5)
    let side = 15
    var varX = 0.0, varY = 0.0
    for y in 0..<side { for x in 0..<side { let wgt = Double(psf[y * side + x]); varX += wgt * Double((x - 7) * (x - 7)); varY += wgt * Double((y - 7) * (y - 7)) } }
    check(varY > varX * 1.4, "swirlyVintage at right edge must elongate tangentially (Y > X): varX=\(varX) varY=\(varY)")
    let tiny = ExposureFusionMath.fuse(frames: [LinearRGBImage(width: 2, height: 2, pixels: [Float](repeating: 0.5, count: 12)), LinearRGBImage(width: 2, height: 2, pixels: [Float](repeating: 0.2, count: 12))], levels: 5)
    check(tiny.width == 2 && tiny.height == 2, "tiny ExposureFusion failed")
    let nightOff = MotionMeterMath.planNightBurst(scene: indoorScene, motion: staticM, behavior: .off, minExposureSeconds: 0.0001, maxExposureSeconds: 1.0, minISO: 32, maxISO: 6400, maxSingleBracketCount: 4, thermal: .nominal, desiredFrameCount: 8, manualEVOffsets: [-2, 0, 1])
    check(nightOff.frameCount == 1, "behavior == .off must never override to multi-frame: \(nightOff)")

    // 6. FC-BUG-0075: Mirrored normalized rect rotation (front camera 90->180).
    let fRect = NormalizedRect(x: 0.1, y: 0.2, width: 0.2, height: 0.2)
    let mSame = MotionMeterMath.rotateNormalizedRect(fRect, fromAngleDegrees: 90, toAngleDegrees: 90, mirrored: true)
    check(abs(mSame.x - fRect.x) < 1e-6 && abs(mSame.y - fRect.y) < 1e-6, "mirrored identity mismatch: \(mSame)")
    let mRot = MotionMeterMath.rotateNormalizedRect(fRect, fromAngleDegrees: 90, toAngleDegrees: 180, mirrored: true)
    check(abs(mRot.x - 0.2) < 1e-6 && abs(mRot.y - 0.7) < 1e-6, "mirrored 90->180 mismatch: \(mRot)")

    // 7. FC-BUG-0096 + 0160 + 0156 + mp18: Legacy skin flags, compound privacy stripping (keeping benign keys!), grain auto default, .mp18.
    let legacySkin = try JSONDecoder().decode(EditRecipe.self, from: "{\"naturalSkinTone\":0.4}".data(using: .utf8)!)
    check(legacySkin.skinTextureEnabled && legacySkin.hasVisualEdits, "legacy naturalSkinTone must enable skinTextureEnabled")
    let diagEv = DiagnosticEvent(category: .imageSave, severity: .info, message: "ok", details: ["gps_lat": "1", "userFilePath": "/tmp/a", "bundleURL": "file:///x", "relativeExposure": "0.5", "platform": "iOS"])
    let diagRep = DiagnosticReport(deviceModel: "iPhone18,2", osVersion: "27.0", thermalStateLabel: "nominal", capabilityMatrix: nil, events: [diagEv], stripLocationAndMedia: true)
    let dKeys = Set(diagRep.events[0].details.keys)
    check(!dKeys.contains("gps_lat") && !dKeys.contains("userFilePath") && !dKeys.contains("bundleURL") && dKeys.contains("relativeExposure") && dKeys.contains("platform"), "privacy filter mismatch: \(dKeys)")
    if case .auto(fallback: let fb) = CameraSettingsProfile.factoryDefault.grainIntensity {
        check(fb == 0.0, "grainIntensity auto fallback must be 0.0")
    } else {
        check(false, "grainIntensity factory default must be .auto(fallback: 0.0)")
    }
    let mp18Dims = [PhotoDimension(width: 4032, height: 3024), PhotoDimension(width: 4928, height: 3696)]
    check(HardwareCapabilityMatrix.resolveDimension(preset: .mp18, supported: mp18Dims, requireBayerSafeCap: false)?.width == 4928, ".mp18 resolution mismatch")
    check(HardwareCapabilityMatrix.resolveDimension(preset: .mp18, supported: mp18Dims, requireBayerSafeCap: true)?.width == 4032, ".mp18 Bayer safe cap mismatch")
}

print("SUMMARY: \(passed) passed, \(failed) failed")
fflush(stdout)
exit(failed == 0 ? 0 : 1)
