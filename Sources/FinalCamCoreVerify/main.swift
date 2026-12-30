import Foundation
import FinalCamCore

private var passed = 0
private var failed = 0

private final class FailingRemoveFM: FileManager {
    override func fileExists(atPath path: String) -> Bool { true }
    override func removeItem(at url: URL) throws {
        throw NSError(domain: "TestFS", code: 13, userInfo: [NSLocalizedDescriptionKey: "permission denied"])
    }
}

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
    styleRec.applyBokehStylePreset(.anamorphicFlare)
    check(styleRec.flareStrength == 0.45 && styleRec.highlightBoost == 2.2, "applyBokehStylePreset flare failed")
    styleRec.applyBokehStylePreset(.mirrorRing)
    check(styleRec.bokehRim == 0.45, "applyBokehStylePreset mirrorRing failed")
    let legacyRecipe = try JSONDecoder().decode(EditRecipe.self, from: "{\"bokehProfile\":\"swirlyVintage\",\"bokehEnabled\":true}".data(using: .utf8)!)
    check(legacyRecipe.bokehSwirl == 0.65 && legacyRecipe.virtualFocalLengthMM == 75.0 && !legacyRecipe.hasCustomFocusPoint, "legacy EditRecipe bokeh migration failed")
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
    check(nightPlan.frameCount == 6 && nightPlan.chunkSizes == [4, 2] && nightPlan.evOffsets.allSatisfy { abs($0) < 1e-4 }, "uniform dark night plan should stay 0.0 EV for Wiener merge: \(nightPlan)")
    var darkBulbLuma = [Float](repeating: 0.04, count: w * h)
    for y in 0..<10 { for x in 0..<w { darkBulbLuma[y * w + x] = 0.99 } }
    let darkWithBulb = SceneAnalyzer.analyzeLuma(luma: darkBulbLuma, width: w, height: h)
    let nightBulbPlan = MotionMeterMath.planNightBurst(scene: darkWithBulb, motion: .steady, behavior: .auto, minExposureSeconds: 0.0001, maxExposureSeconds: 1.0, minISO: 32, maxISO: 6400, maxSingleBracketCount: 4, thermal: .nominal, desiredFrameCount: 6, strategyPref: .auto)
    check(nightBulbPlan.frameCount == 6 && nightBulbPlan.chunkSizes == [4, 2] && nightBulbPlan.evOffsets.contains(-2.0) && nightBulbPlan.evOffsets.contains(-1.0), "night plan with bright clipped lights should include -2.0 & -1.0 EV: \(nightBulbPlan)")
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
    check(natural.bokehEnabled && natural.bokehIntensity >= 0.60 && natural.bokehIntensity <= 0.75 && natural.bokehSwirl == 0.65, "natural swirl preset mismatch")
    natural.applyBokehStylePreset(.creamyClassic)
    check(natural.bokehRim == 0.0 && natural.bokehIntensity == 0.70 && natural.simulatedApertureFStop == 2.2, "natural creamy preset mismatch")
    // Verify legacy v3 JSON without `exportEditedWithMetadata` migrates cleanly to true.
    let v3NoEdited = try JSONDecoder().decode(CameraSettingsProfile.self, from: "{\"version\":3}".data(using: .utf8)!)
    check(v3NoEdited.exportEditedWithMetadata, "exportEditedWithMetadata migration failed")
}

runTest("v10 HDR Enhanced models, ranking, migration, BurstManifest & Sobel edge proxy") {
    // 1. All 5 HDRMethod cases ranked cleanly #1 -> #5 with honest topology flags.
    check(HDRMethod.allCases.count == 5, "expected 5 HDRMethod cases")
    check(HDRMethod.rankedCases.map(\.capabilityRank) == [1, 2, 3, 4, 5], "rankedCases must be ordered 1..5")
    check(HDRMethod.maxHybrid.capabilityRank == 1 && HDRMethod.maxHybrid.prefersProRAWTopology, "maxHybrid should be rank #1")
    check(HDRMethod.dualRAWRescue.capabilityRank == 2 && HDRMethod.dualRAWRescue.prefersProRAWTopology, "dualRAWRescue should be rank #2")
    check(HDRMethod.bayerHDRPlus.capabilityRank == 3 && !HDRMethod.bayerHDRPlus.prefersProRAWTopology, "bayerHDRPlus should use Bayer topology")
    check(HDRMethod.proRAWFusion.capabilityRank == 4 && HDRMethod.proRAWFusion.prefersProRAWTopology, "proRAWFusion should use ProRAW topology")
    check(HDRMethod.legacyMertens.capabilityRank == 5 && !HDRMethod.legacyMertens.prefersProRAWTopology, "legacyMertens should be rank #5")

    // 2. Default settings keep HDR Enhanced OFF (safe non-breaking default) and migrate legacy JSON cleanly.
    let d = CameraSettingsProfile.factoryDefault
    check(!d.hdrEnhancedEnabled && d.defaultHDRMethod == .maxHybrid, "HDR Enhanced default mismatch")
    let legacy = try JSONDecoder().decode(CameraSettingsProfile.self, from: "{\"version\":3}".data(using: .utf8)!)
    check(!legacy.hdrEnhancedEnabled && legacy.defaultHDRMethod == .maxHybrid, "legacy HDR Enhanced migration failed")

    // 3. BurstManifest keeps optional hdrMethodRaw backward-compatible.
    let legacyManifestJSON = "{\"frames\":[],\"isNightMode\":false,\"isoEstimate\":100,\"hdrStrength\":0.8,\"isMerged\":false}".data(using: .utf8)!
    let lm = try JSONDecoder().decode(BurstManifest.self, from: legacyManifestJSON)
    check(lm.hdrMethodRaw == nil, "legacy BurstManifest must decode nil hdrMethodRaw")
    let bm = BurstManifest(frames: [], isNightMode: false, isoEstimate: 100, hdrStrength: 0.8, hdrMethodRaw: HDRMethod.bayerHDRPlus.rawValue)
    let bmDec = try JSONDecoder().decode(BurstManifest.self, from: JSONEncoder().encode(bm))
    check(bmDec.hdrMethodRaw == HDRMethod.bayerHDRPlus.rawValue, "BurstManifest hdrMethodRaw round-trip failed")

    // 4. Sobel edge-magnitude proxy is invariant to global gain/brightness differences & NaN-free.
    let w = 32, h = 32
    var imgA = [Float](repeating: 0.1, count: w * h)
    var imgB = [Float](repeating: 0.25, count: w * h)
    for y in 0..<h {
        for x in 16..<w {
            imgA[y * w + x] = 0.6
            imgB[y * w + x] = 0.95
        }
    }
    let eA = FrameAlignmentMath.edgeMagnitudeProxy(imgA, width: w, height: h)
    let eB = FrameAlignmentMath.edgeMagnitudeProxy(imgB, width: w, height: h)
    check(eA.allSatisfy { $0.isFinite && $0 >= 0 && $0 <= 1 }, "edgeMagnitudeProxy produced invalid value")
    check(eA[16 * w + 16] > 0.8 && eB[16 * w + 16] > 0.8 && eA[16 * w + 4] < 0.05, "edgeMagnitudeProxy failed to localize edge")

    // 5. 6-level Luminance-inspired exposure fusion bounds & monotonicity (zero NaN).
    var hdr = [Float](repeating: 0, count: w * h * 3)
    for y in 0..<h { for x in 0..<w { let v: Float = x < 16 ? 0.04 : 3.2; let b = (y * w + x) * 3; hdr[b] = v; hdr[b + 1] = v; hdr[b + 2] = v } }
    let bracket = ExposureFusionMath.makeSyntheticBracket(from: LinearRGBImage(width: w, height: h, pixels: hdr), evSpread: 1.8)
    let fused = ExposureFusionMath.fuse(frames: bracket, levels: 6)
    check(fused.pixels.allSatisfy { $0.isFinite && $0 >= 0 && $0 <= 1 }, "6-level fusion produced NaN or out-of-range pixel")
    check(fused.pixels[(16 * w + 24) * 3] > fused.pixels[(16 * w + 8) * 3], "6-level fusion inverted brightness")
}

runTest("v11 Calibrated multifocal bokeh presets, CoC math, 8x zoom guard & hasCustomFocusPoint") {
    for prof in OpticalBokehProfile.allCases {
        let p = prof.defaultOpticalPreset
        check(p.simulatedApertureFStop >= 2.0 && p.simulatedApertureFStop <= 2.8, "\(prof) f-stop out of 2.0..2.8: \(p.simulatedApertureFStop)")
        check(p.bokehIntensity >= 0.60 && p.bokehIntensity <= 0.75, "\(prof) intensity out of 0.60..0.75: \(p.bokehIntensity)")
        check(p.focusRange >= 0.15, "\(prof) focusRange < 0.15: \(p.focusRange)")
    }
    check(OpticalBokehProfile.neutralRound.defaultOpticalPreset.bokehSwirl == 0 && OpticalBokehProfile.neutralRound.defaultOpticalPreset.flareStrength == 0, "neutralRound must have zero swirl/flare")
    check(OpticalBokehProfile.creamyClassic.defaultOpticalPreset.bokehSwirl == 0 && OpticalBokehProfile.creamyClassic.defaultOpticalPreset.flareStrength == 0, "creamyClassic must have zero swirl/flare")
    check(OpticalBokehProfile.swirlyVintage.defaultOpticalPreset.bokehSwirl > 0, "swirlyVintage must have swirl > 0")
    check(OpticalBokehProfile.anamorphicFlare.defaultOpticalPreset.flareStrength > 0, "anamorphicFlare must have flare > 0")

    // applyBokehStylePreset must preserve focusPoint, Tone, and Skin flags.
    var rec = EditRecipe.original(seed: 55)
    rec.toneEnabled = true
    rec.exposureEV = 0.4
    rec.skinTextureEnabled = true
    rec.skinSmoothing = 0.35
    rec.focusPoint = NormalizedPoint(x: 0.28, y: 0.32)
    rec.hasCustomFocusPoint = true
    rec.bokehEnabled = true
    rec.applyBokehStylePreset(.mirrorRing)
    check(rec.focusPoint == NormalizedPoint(x: 0.28, y: 0.32) && rec.hasCustomFocusPoint, "preset overwrote focusPoint")
    check(rec.toneEnabled && rec.exposureEV == 0.4 && rec.skinTextureEnabled && rec.skinSmoothing == 0.35, "preset overwrote Tone/Skin")
    check(rec.virtualFocalLengthMM == 100.0 && rec.simulatedApertureFStop == 2.8, "mirrorRing preset mismatch")
    rec.virtualFocalLengthMM = 200.0
    rec.clamp()
    check(rec.virtualFocalLengthMM == 200.0, "clamp() must allow up to 200mm")

    // Calibrated CoC pixel radius check at 1200px width (S=1.5m, z=8.0m)
    let coc50 = OpticalBokehMath.circleOfConfusionPixels(depthMeters: 8.0, focusMeters: 1.5, focalLengthMM: 50, simulatedApertureFStop: 2.4, intensity: 0.65, maxRadiusPixels: 36.0)
    let coc85 = OpticalBokehMath.circleOfConfusionPixels(depthMeters: 8.0, focusMeters: 1.5, focalLengthMM: 85, simulatedApertureFStop: 2.2, intensity: 0.70, maxRadiusPixels: 36.0)
    check(coc50 > 4.0 && coc50 < 15.0, "50mm f/2.4 CoC should be gradual, got \(coc50)")
    check(coc85 > coc50 && coc85 < 34.0, "85mm f/2.2 CoC should exceed 50mm cleanly, got \(coc85)")
    print(String(format: "  Calibrated CoC @ 1200px (S=1.5m, z=8.0m): 50mm f/2.4 = %.2f px | 85mm f/2.2 = %.2f px", coc50, coc85))

    // 8× Optical-Quality Portrait metadata & Apple depth zoom-range guard.
    check(RearZoomPreset.x8.equivalentFocalLength35mm == 200.0 && RearZoomPreset.x8.backingLens == .telephoto, "8x preset metadata mismatch")
    check(RearZoomPreset.isZoomFactor(4.0, withinDepthRanges: [(min: 1.0, max: 5.0)]), "4.0 inside 1..5")
    check(!RearZoomPreset.isZoomFactor(8.0, withinDepthRanges: [(min: 1.0, max: 5.0)]), "8.0 outside 1..5")
    check(RearZoomPreset.isZoomFactor(8.0, withinDepthRanges: [(min: 2.0, max: 2.0), (min: 8.0, max: 8.0)]), "8.0 inside discrete [8..8]")
}

runTest("v12 Auto depth preservation, HDR-E Classic guard & topology routing") {
    let rNightAuto = CaptureMode.resolveEffectiveTopology(mode: .photo, rawPref: .off, hdrToggle: .off, nightToggle: .auto, hdrEnhancedEnabled: false, hdrMethod: .maxHybrid)
    check(rNightAuto.effectiveMode == .photo && !rNightAuto.hdrEnhancedActive, "Photo + Night Auto must stay .photo")
    let rHDRAuto = CaptureMode.resolveEffectiveTopology(mode: .photo, rawPref: .off, hdrToggle: .auto, nightToggle: .off, hdrEnhancedEnabled: false, hdrMethod: .maxHybrid)
    check(rHDRAuto.effectiveMode == .photo && !rHDRAuto.hdrEnhancedActive, "Photo + HDR+ Auto must stay .photo")
    let rNightOn = CaptureMode.resolveEffectiveTopology(mode: .photo, rawPref: .off, hdrToggle: .off, nightToggle: .on, hdrEnhancedEnabled: false, hdrMethod: .maxHybrid)
    check(rNightOn.effectiveMode == .nightSight, "Photo + Night On must use .nightSight")
    let rHDROn = CaptureMode.resolveEffectiveTopology(mode: .photo, rawPref: .off, hdrToggle: .on, nightToggle: .off, hdrEnhancedEnabled: false, hdrMethod: .maxHybrid)
    check(rHDROn.effectiveMode == .hdrPlus, "Photo + HDR+ On must use .hdrPlus")
    let rClassic = CaptureMode.resolveEffectiveTopology(mode: .photo, rawPref: .off, hdrToggle: .off, nightToggle: .off, hdrEnhancedEnabled: true, hdrMethod: .legacyMertens)
    check(rClassic.effectiveMode == .photo && !rClassic.hdrEnhancedActive, "HDR Enhanced + Classic must keep hdrEnhancedActive == false")
    let rProPlus = CaptureMode.resolveEffectiveTopology(mode: .photo, rawPref: .off, hdrToggle: .off, nightToggle: .off, hdrEnhancedEnabled: true, hdrMethod: .proRAWFusion)
    check(rProPlus.effectiveMode == .proRAW && rProPlus.hdrEnhancedActive, "HDR Enhanced ProRAW+ must route to (.proRAW, true)")
    let rBayer = CaptureMode.resolveEffectiveTopology(mode: .photo, rawPref: .off, hdrToggle: .off, nightToggle: .off, hdrEnhancedEnabled: true, hdrMethod: .bayerHDRPlus)
    check(rBayer.effectiveMode == .hdrPlus && rBayer.hdrEnhancedActive, "HDR Enhanced Bayer+ must route to (.hdrPlus, true)")
    let rPortrait = CaptureMode.resolveEffectiveTopology(mode: .portrait, rawPref: .off, hdrToggle: .auto, nightToggle: .auto, hdrEnhancedEnabled: true, hdrMethod: .maxHybrid)
    check(rPortrait.effectiveMode == .portrait && !rPortrait.hdrEnhancedActive, "Portrait must keep virtual depth topology even with HDR Enhanced ON")
}

runTest("Run #26 final audit: depth sidecar bounds, path traversal, delete helper, device lock & Classic HDR-E") {
    // 1. Depth sidecar validation: negative, zero, overflow, >64M cap, truncated, oversized, valid.
    func hdr(_ w: Int, _ h: Int) -> DepthSidecarHeader {
        DepthSidecarHeader(width: w, height: h, isDisparity: false, source: .capturedStereoDisparity, minValue: 0.5, maxValue: 5.0)
    }
    check(hdr(-4, 4).validatedByteCount(availableBytes: 1024) == nil, "negative width must fail")
    check(hdr(4, -4).validatedByteCount(availableBytes: 1024) == nil, "negative height must fail")
    check(hdr(0, 10).validatedByteCount(availableBytes: 1024) == nil, "zero width must fail")
    check(hdr(Int.max, 2).validatedByteCount(availableBytes: 1024) == nil, "overflow dims must fail")
    check(hdr(10_000, 10_000).validatedByteCount(availableBytes: 400_000_000) == nil, ">64M cap must fail")
    check(hdr(4, 4).validatedByteCount(availableBytes: 63) == nil, "truncated payload must fail")
    check(hdr(4, 4).validatedByteCount(availableBytes: 1_000_000) == nil, "oversized corrupt payload must fail")
    check(hdr(4, 4).validatedByteCount(availableBytes: 64) == 64, "valid 4x4 float32 payload must return 64 bytes")
    check(hdr(4032, 3024).validatedByteCount(availableBytes: 4032 * 3024 * 4) == 4032 * 3024 * 4, "valid 12MP payload must pass")

    // 2. BurstManifest filename path-traversal rejection.
    for bad in ["", ".", "..", "../original.heic", "sub/frame_00.dng", "sub\\frame_00.dng", "a:b.dng", "foo..bar.dng", "bad\0name.dng"] {
        check(!BurstManifest.isSafeFrameFilename(bad), "unsafe filename accepted: \(bad)")
    }
    check(BurstManifest.isSafeFrameFilename("frame_00.dng") && BurstManifest.isSafeFrameFilename("frame_01.heic"), "valid burst filenames rejected")

    // 3. AssetVaultFileOps deletion success, absent, and failure path (works even as root on Linux CI!).
    let tmpRoot = FileManager.default.temporaryDirectory.appendingPathComponent("FinalCamAuditDel_\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    let delOK = AssetVaultFileOps.removeDirectoryIfPresent(at: tmpRoot)
    if case .success = delOK {
        check(!FileManager.default.fileExists(atPath: tmpRoot.path), "directory still exists after success")
    } else {
        check(false, "expected delete success on existing temp dir")
    }
    let delAbsent = AssetVaultFileOps.removeDirectoryIfPresent(at: tmpRoot)
    if case .failure = delAbsent { check(false, "expected success when dir already absent") }
    let delFail = AssetVaultFileOps.removeDirectoryIfPresent(at: tmpRoot, fileManager: FailingRemoveFM())
    if case .failure = delFail {
        // Expected failure preserved!
    } else {
        check(false, "expected failure when removeItem throws")
    }

    // 4. DeviceLockHelper contract: lock failure skips body & unlock; lock success pairs unlock.
    var bodyRan = false
    var unlockRan = false
    var caughtFail = false
    let resFail: Int? = DeviceLockHelper.withLock(
        lock: { throw NSError(domain: "CamLock", code: -1) },
        unlock: { unlockRan = true },
        onLockFailure: { _ in caughtFail = true }
    ) {
        bodyRan = true
        return 42
    }
    check(resFail == nil && !bodyRan && !unlockRan && caughtFail, "lock failure must skip body and unlock")
    var unlockCount = 0
    let resOK = DeviceLockHelper.withLock(
        lock: {},
        unlock: { unlockCount += 1 }
    ) { 99 }
    check(resOK == 99 && unlockCount == 1, "lock success must run body and unlock once")

    // 5. HDR Enhanced #5 Classic Merge triggers merge in Photo/HDR+ (and respects RAW override).
    check(CaptureMode.wantsClassicHDREnhanced(mode: .photo, rawPref: .off, hdrEnhancedEnabled: true, hdrMethod: .legacyMertens), "Classic HDR-E must enable merge in Photo")
    check(CaptureMode.wantsClassicHDREnhanced(mode: .hdrPlus, rawPref: .off, hdrEnhancedEnabled: true, hdrMethod: .legacyMertens), "Classic HDR-E must enable merge in HDR+")
    check(!CaptureMode.wantsClassicHDREnhanced(mode: .photo, rawPref: .appleProRAW, hdrEnhancedEnabled: true, hdrMethod: .legacyMertens), "ProRAW override must disable Classic HDR-E")
    check(!CaptureMode.wantsClassicHDREnhanced(mode: .photo, rawPref: .off, hdrEnhancedEnabled: false, hdrMethod: .legacyMertens), "disabled HDR-E must return false")
    check(!CaptureMode.wantsClassicHDREnhanced(mode: .photo, rawPref: .off, hdrEnhancedEnabled: true, hdrMethod: .maxHybrid), "non-Classic method must return false")
}

runTest("Run #29 real-device fixes: rigid shift, flat-tile lock, independent skin controls, ZEISS names & bright whites") {
    // 1. Rigid global shift preserves exact edge spacing (zero non-rigid stretch/compression).
    let rw = 32, rh = 32
    var bars = [Float](repeating: 0, count: rw * rh * 3)
    for y in 0..<rh {
        for x in 0..<rw {
            let v: Float = (x >= 12 && x < 22) ? 0.9 : 0.1
            let b = (y * rw + x) * 3
            bars[b] = v; bars[b + 1] = v; bars[b + 2] = v
        }
    }
    let shifted = FrameAlignmentMath.shiftRGBBilinearRigid(image: LinearRGBImage(width: rw, height: rh, pixels: bars), dx: 3.0, dy: 0.0)
    var brightXs: [Int] = []
    for x in 0..<rw { if shifted.pixels[(16 * rw + x) * 3] > 0.5 { brightXs.append(x) } }
    check(brightXs.first == 9 && brightXs.last == 18 && brightXs.count == 10, "rigid shift distorted spacing: \(brightXs.first ?? -1)...\(brightXs.last ?? -1) count=\(brightXs.count)")
    let zeroShifted = FrameAlignmentMath.shiftRGBBilinearRigid(image: LinearRGBImage(width: rw, height: rh, pixels: bars), dx: 0.0, dy: 0.0)
    check(zeroShifted.pixels == bars, "zero rigid shift must preserve pixels identically")

    // 2. Hardened alignTiles locks flat low-variance center tiles strictly to the global shift.
    let fw = 64, fh = 64
    var ref = [Float](repeating: 0.5, count: fw * fh)
    for y in 0..<fh {
        for x in 0..<fw {
            if x < 16 || x >= 48 || y < 16 || y >= 48 {
                let fx = Double(x) / 4.0, fy = Double(y) / 4.0
                ref[y * fw + x] = Float(0.5 + 0.35 * sin(fx) * cos(fy))
            }
        }
    }
    var tgt = [Float](repeating: 0.5, count: fw * fh)
    for y in 0..<fh {
        for x in 0..<fw {
            tgt[y * fw + x] = FrameAlignmentMath.sampleBilinear(ref, width: fw, height: fh, x: Float(x) - 1.0, y: Float(y))
        }
    }
    // Add tiny noise inside the flat center of target; unguarded tiles would drift randomly.
    var rng: UInt64 = 1337
    for y in 18..<46 {
        for x in 18..<46 {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            tgt[y * fw + x] += (Float(Double(rng >> 33) / Double(1 << 31)) - 0.5) * 0.008
        }
    }
    let tileRes = FrameAlignmentMath.alignTiles(reference: ref, target: tgt, width: fw, height: fh, tileSize: 16, searchRadius: 2, rejectResidualThreshold: 0.35)
    let centerTile = tileRes.shifts.first { $0.tileX == tileRes.tilesX / 2 && $0.tileY == tileRes.tilesY / 2 }
    check(centerTile != nil && abs(centerTile!.dx - 1.0) <= 0.01 && abs(centerTile!.dy) <= 0.01, "flat center tile drifted: \(String(describing: centerTile))")

    // 3. EditRecipe.hasVisualEdits responds independently to naturalSkinTone & skinDetailRecovery (not default fineDetailPreservation).
    var r = EditRecipe.original(seed: 12)
    r.skinTextureEnabled = true
    check(!r.hasVisualEdits, "default fineDetailPreservation=0.85 alone with smoothing=0 must NOT flip hasVisualEdits")
    r.skinDetailRecovery = 0.6
    check(r.hasVisualEdits, "skinDetailRecovery alone must trigger hasVisualEdits")
    r.skinDetailRecovery = 0.0
    r.naturalSkinTone = 0.5
    check(r.hasVisualEdits, "naturalSkinTone alone must trigger hasVisualEdits")
    r.skinTextureEnabled = false
    r.skinDetailRecovery = 0.9
    r.naturalSkinTone = 0.9
    check(!r.hasVisualEdits, "disabled skinTextureEnabled must keep hasVisualEdits false")

    // 4. SkinTextureMath controls act independently (zero cancellation by fineDetailPreservation or smoothing=0).
    let sw = 32, sh = 32
    var skinPx = [Float](repeating: 0, count: sw * sh * 3)
    for y in 0..<sh {
        for x in 0..<sw {
            let tex: Float = ((x + y) % 2 == 0) ? 0.06 : -0.06
            let b = (y * sw + x) * 3
            skinPx[b] = min(1, max(0, 0.76 + tex))
            skinPx[b + 1] = min(1, max(0, 0.44 + tex * 0.6))
            skinPx[b + 2] = min(1, max(0, 0.36 + tex * 0.5))
        }
    }
    let skinImg = LinearRGBImage(width: sw, height: sh, pixels: skinPx)
    let fullMask = [Float](repeating: 1.0, count: sw * sh)
    let rec0 = SkinTextureMath.applySkinAndTexture(image: skinImg, skinMask: fullMask, smoothing: 0.0, textureAdjust: 0.0, fineDetailPreservation: 0.85, detailRecovery: 0.0, naturalSkinTone: 0.0, grainIntensity: 0.0, grainSeed: 1)
    let rec8 = SkinTextureMath.applySkinAndTexture(image: skinImg, skinMask: fullMask, smoothing: 0.0, textureAdjust: 0.0, fineDetailPreservation: 0.85, detailRecovery: 0.8, naturalSkinTone: 0.0, grainIntensity: 0.0, grainSeed: 1)
    let maxRecDiff = zip(rec0.pixels, rec8.pixels).map { abs($0 - $1) }.max() ?? 0
    check(maxRecDiff > 0.01, "skinDetailRecovery was canceled by fineDetailPreservation=0.85 (diff=\(maxRecDiff))")

    let tone0 = SkinTextureMath.applySkinAndTexture(image: skinImg, skinMask: fullMask, smoothing: 0.0, textureAdjust: 0.0, fineDetailPreservation: 0.85, detailRecovery: 0.0, naturalSkinTone: 0.0, grainIntensity: 0.0, grainSeed: 1)
    let tone8 = SkinTextureMath.applySkinAndTexture(image: skinImg, skinMask: fullMask, smoothing: 0.0, textureAdjust: 0.0, fineDetailPreservation: 0.85, detailRecovery: 0.0, naturalSkinTone: 0.8, grainIntensity: 0.0, grainSeed: 1)
    let cIdx = (16 * sw + 16) * 3
    let rgBefore = tone0.pixels[cIdx] - tone0.pixels[cIdx + 1]
    let rgAfter = tone8.pixels[cIdx] - tone8.pixels[cIdx + 1]
    check(rgAfter < rgBefore - 0.01, "naturalSkinTone failed to calm redness when smoothing=0: before=\(rgBefore) after=\(rgAfter)")

    // 5. Original ZEISS display names with unchanged Vault rawValues.
    let expectedNames = ["ZEISS Planar", "ZEISS Sonnar", "ZEISS Biotar", "ZEISS Distagon", "ZEISS B-Speed", "ZEISS Cinematic", "ZEISS Cine-flare", "ZEISS Mirotar"]
    let expectedRaws = ["neutralRound", "creamyClassic", "swirlyVintage", "hexSpatial", "cineTriangle", "cineOval", "anamorphicFlare", "mirrorRing"]
    check(OpticalBokehProfile.allCases.map(\.displayName) == expectedNames, "ZEISS display names mismatch")
    check(OpticalBokehProfile.allCases.map(\.rawValue) == expectedRaws, "OpticalBokehProfile rawValues must stay unchanged")

    // 6. Highlight shoulder & bright-emitter preservation keep whites luminous instead of grey.
    check(ToneMappingMath.highlightShoulder(1.0, whitePoint: 4.0) >= 0.985, "white shoulder greyed: \(ToneMappingMath.highlightShoulder(1.0, whitePoint: 4.0))")
    let bulbFrames: [LinearRGBImage] = [0.65, 0.96, 1.0].map { v in
        LinearRGBImage(width: 8, height: 8, pixels: [Float](repeating: v, count: 8 * 8 * 3))
    }
    let bWeights = ExposureFusionMath.computeWeights(frames: bulbFrames)
    let bIdx = 4 * 8 + 4
    check(bWeights[0][bIdx] > bWeights[2][bIdx], "LED emitter should preserve detailed unclipped frame over clipped 1.0 white: \(bWeights.map { $0[bIdx] })")
    let bFused = ExposureFusionMath.fuse(frames: bulbFrames, levels: 3)
    check(bFused.pixels[bIdx * 3] >= 0.74 && bFused.pixels[bIdx * 3] <= 0.94, "fused LED emitter must be luminous AND unclipped: \(bFused.pixels[bIdx * 3])")
}

runTest("Build #31 Crisp Filmic HDR (deep blacks, zero haze, vivid sunset, unclipped LED detail)") {
    // 1. ZERO shadow haze: pitch black (0.004) & dark room (0.04) stay deep & crisp (NOT lifted like Build #30!).
    let blackOut = ToneMappingMath.compressHDRBase(linearLuma: 0.004, whiteRef: 14.0)
    let darkOut = ToneMappingMath.compressHDRBase(linearLuma: 0.04, whiteRef: 14.0)
    check(blackOut <= 0.005, "pitch black lifted hazy: \(blackOut)")
    check(darkOut <= 0.042, "dark room lifted hazy: \(darkOut)")

    // 2. Normal SDR scene (whiteRef=0.92) keeps white wall (0.85) crisp untouched (>= 0.84 linear).
    let sdrWhite = ToneMappingMath.compressHDRBase(linearLuma: 0.85, whiteRef: 0.92)
    check(sdrWhite >= 0.84, "SDR white wall dimmed unexpectedly: \(sdrWhite)")

    // 3. Extreme LED bulb scene (whiteRef=14.0): strict monotonicity + clear separation between wall, glare, rim & core!
    let w072 = ToneMappingMath.compressHDRBase(linearLuma: 0.72, whiteRef: 14.0)
    let w180 = ToneMappingMath.compressHDRBase(linearLuma: 1.80, whiteRef: 14.0)
    let w350 = ToneMappingMath.compressHDRBase(linearLuma: 3.50, whiteRef: 14.0)
    let w500 = ToneMappingMath.compressHDRBase(linearLuma: 5.00, whiteRef: 14.0)
    let w140 = ToneMappingMath.compressHDRBase(linearLuma: 14.0, whiteRef: 14.0)
    check(w072 < w180 && w180 < w350 && w350 < w500 && w500 < w140, "LED highlight curve not strictly monotonic: \(w072), \(w180), \(w350), \(w500), \(w140)")
    check((w140 - w180) >= 0.06 && w140 <= 0.996, "LED bulb & surrounding lit wall lacked separation or hard-clipped: lit=\(w180) core=\(w140)")
    // Flare-veil subtraction clamps pure haze floor cleanly to 0 (no negative/NaN).
    check(ToneMappingMath.compressHDRBase(linearLuma: 0.002, whiteRef: 14.0, blackFloor: 0.004) == 0.0, "flare veil floor must clamp cleanly to 0")

    // 4. Night Sight with a realistic ~2% indoor LED bulb triggers -2.0 EV highlight protection.
    let nw = 32, nh = 32
    var smallBulb = [Float](repeating: 0.04, count: nw * nh)
    for i in 0..<22 { smallBulb[i] = 0.99 } // 2.15% clipped bulb
    let bulbScene = SceneAnalyzer.analyzeLuma(luma: smallBulb, width: nw, height: nh)
    let plan = MotionMeterMath.planNightBurst(
        scene: bulbScene, motion: .steady, behavior: .auto,
        minExposureSeconds: 0.0001, maxExposureSeconds: 1.0, minISO: 32, maxISO: 6400,
        maxSingleBracketCount: 4, thermal: .nominal, desiredFrameCount: 4, strategyPref: .auto
    )
    check(plan.evOffsets.contains(-2.0) && plan.evOffsets.contains(-1.0), "2% LED bulb in Night Sight must trigger -2.0 & -1.0 EV: \(plan)")
}

print("SUMMARY: \(passed) passed, \(failed) failed")
fflush(stdout)
exit(failed == 0 ? 0 : 1)
