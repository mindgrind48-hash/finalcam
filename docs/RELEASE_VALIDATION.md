# FinalCam Release Validation Report (Real-Device Fixes — Build #29)

> **Date (UTC):** 2026-12-30T07:06Z  
> **Branch:** `audit/finalcam-run26-final-fixes` (branched from Run #26 commit `9226640038d4b2ca2f6e3e17d79efe4d68174996`; `dev/initial-implementation` and `main` left untouched)  
> **Status:** CI Green — **0 Errors, 0 FinalCam/StylePortCore Swift Warnings, 0 Metal `-Wall` Warnings, `FinalCamCoreVerify` 19/19 Passed**, Unsigned IPA Verified; **Physical iPhone 17 Pro Max Runtime Verification Pending (`NOT VERIFIED`)**

---

## 1. Build & Artifact Metadata

| Field | Verified Value |
|---|---|
| Repository URL | `https://github.com/mindgrind48-hash/finalcam` (private) |
| Application Display Name | `FinalCam` |
| Bundle Identifier | `com.mindgrind.freshcam` |
| Branch | `audit/finalcam-run26-final-fixes` |
| Base Commit (Run #26) | `9226640038d4b2ca2f6e3e17d79efe4d68174996` |
| Previous Verified Build Commit (Build #28) | `378166076eff78a5f4ca1af5e20d19176c06f86c` |
| Verified Build Commit SHA | `6bb3214bb07a0c6b8c5bbc175f467b55e678073f` |
| GitHub Actions Run URL | `https://github.com/mindgrind48-hash/finalcam/actions/runs/52698784308` |
| Build Number | `29` |
| Build Duration | `7m17s` (all 12 build/verify/package steps green) |
| Runner / Toolchain | `ubuntu-24.04-arm` (`aarch64`), `owngoal-dev/xcodebuild-linux-action-arm64@v1.3.0`, `Xcode 27.3` (`27C47`), `iOS 27.3 -sdk iphoneos27.3`, XcodeGen `2.48.0` |
| Target Architecture | `arm64` (`Mach-O`, `magic=0xfeedfacf`, `cputype=0x0100000c`, `4,981,128` B) |
| Minimum iOS Version | `17.0` (`UIRequiredDeviceCapabilities`: `arm64`, `metal`) |
| IPA Filename / Size | `FinalCam.ipa` — `90,644,600` bytes (~86.4 MiB, `testzip(): None`, 137 entries) |
| IPA SHA-256 | `a62f169a305d892f1acf46e86265facdd8627e001d1bd05ff8b8df0d0d0d9b03` (matches `FinalCam.ipa.sha256`) |
| Signing Status | **UNSIGNED** — requires signing via AltStore, SideStore, Sideloadly, or Xcode before installing |

---

## 2. Recent Audit Build History (`audit/finalcam-run26-final-fixes`)

| Build | Commit | Run ID | Result | Summary |
|---|---|---|---|---|
| **#26** | `9226640` | `52683844305` | **SUCCESS** (`8m38s`) | Base Run #26 commit (`17/17`, `90,612,349` B). |
| **#27** | `eb4360f` | `52688989988` | FAILED (exit 1) | `DeviceLockHelper.withLock` marked `rethrows` caused Swift to require `try` at `FinalCamCoreVerify/main.swift:517`. |
| **#28** | `3781660` | `52690037185` | **SUCCESS** (`8m38s`) | All 21 Run #26 audit fixes + 3 extra Pass 3/4 catches (`18/18`, **0** Swift/Metal warnings, `90,636,927` B). |
| **#29** | `6bb3214` | `52698784308` | **SUCCESS** (`7m17s`) | Real-device fixes for shape-shifting warp, LED white crush, independent skin controls, ZEISS display names & 2 cleanups (`19/19`, **0** Swift/Metal warnings, `90,644,600` B). |

---

## 3. Verified Fixes Applied in Build #29 (`475e374` → `6bb3214`)

- **Fix 1 — Eliminated Shape-Shifting / Compress-and-Stretch Warping:**
  - `FrameAlignmentMath.swift`: Added `shiftRGBBilinearRigid(image:dx:dy:)` (pure constant global 2D translation — mathematically impossible to stretch or compress any region) and hardened `alignTiles` with reference tile variance locking (`tVar < 0.0004` → global shift), `>= 12%` MSE improvement gate, `[-1.5, +1.5]` proxy-pixel deviation clamp, and `3×3` spatial median filtering.
  - `HDRMergeEngine.swift`: Replaced non-rigid `alignTiles` + `warpRGBBilinearTiled` anchor alignment in BOTH `mergeStreamingSources` and `mergeLinear16FAndCompress` with rigid `estimateGlobalShift` + `shiftRGBBilinearRigid` (guarded by `residual <= 0.25`, `hypot(dx, dy) > 0.15`, and `<= 2.5%` frame dimensions). Removed `warpRGBBilinearTiled`.
  - `HybridHDREngine.swift`: Added rigid `estimateGlobalShift` fallback in `fuseDualRescue` when `rejectedTileFraction > 0.35 || meanResidual > 0.35`.
- **Fix 2 — Fixed Grayed Whites, Crushed LED Bulbs & Washed-Out HDR/Night:**
  - `HDRMergeEngine.swift`: Passed `linear: false` in `mergeCalibratedDNGFrames`'s `decodeFrame` closure (keeping Apple's natural `CIRAWFilter` tone mapping on 8-bit fallback/Mertens/Wiener decodes while `decodeLinearHDR` stays true 16-bit extended linear); removed fake darkened grey synthesis (`srgbToLinear(refL) / expComp`) from `warpAndDeghostPerceptualTiled` (falling back to untouched reference pixels and guarding `refL > 0.78` against darkening ghosts); added `restoreWhitePointAndContrast(fused:reference:)` (dark-scene-safe `refP995 > 0.80`, peak-capped hue-preserving lift with blacks `<= 0.20` strictly untouched).
  - `ExposureFusionMath.swift`: Widened `exposednessSigma` (`0.22 → 0.28`), centered at `0.54`, and added **C1-smooth bright-emitter preservation** (ramping `minPeak` across `0.50...0.65`, `maxPeak` across `0.90...0.96`, and `peak` across `0.82...0.94` toward `desiredE = 0.25 + 0.70 * sPeak` so genuine LED bulbs stay luminous white instead of letting the `eR*eG*eB` cube penalty hand 81% weight to a `0.65` underexposed frame).
  - `MotionMeterMath.swift`: Default Night Sight brackets stay uniform `0.0 EV` (routing into clean 2D FFT Wiener linear merging) unless `scene.clippedHighlightFraction > 0.08 && desiredFrames >= 2` (adds a single `-1.0 EV` highlight frame at index `1`).
  - `ToneMappingMath.swift`: Raised `highlightShoulder` knee to `0.94` when `whitePoint >= 4.0` (`0.88` otherwise; `f(1.0) = 0.9857`, C1-continuous).
  - `HybridHDREngine.swift` & `LaplacianExposureFusion.metal`: Raised `clipLow = 0.88, clipHigh = 0.99`; changed `spliceLinearHighlights` to `(rLuma >= pLuma) ? mixed : max(pRGB, mixed)` (preserves blue-sky chromaticity when rescue recovered higher luminance while preventing darkened bulb rings); gentler synthetic EVs (`-0.80 / -0.60`, `+1.35 / +1.60`, `sigma = 0.30`, center `0.56`), `wNeg` scaled by `0.20 + 0.80 * smoothstep(0.95, 2.0, baseL)`, emitter bias above `baseL > 1.2`, SDR white-point anchor (`origL <= 1.05 && midP > 0.78`), strictly monotonic S-curve (`-0.045 * sin(2πp)`), `highlightKnee = 0.90`, `saturationKeep = 0.98`, desaturation only above `0.93`.
- **Fix 3 — Independent `Fine Detail Preserve`, `Skin Detail Recovery` & `Natural Skin Tone`:**
  - `EditRecipe.swift` & `ProcessingPipeline.swift`: Added `naturalSkinTone > 0.001 || skinDetailRecovery > 0.001` to `hasVisualEdits` and `needsSkinOrTexture` (intentionally omitting `fineDetailPreservation` when `smoothing == 0` so default `0.85` never falsely marks untouched photos edited); defaulted `EditRecipe.original()` `skinDetailRecovery = 0.0, naturalSkinTone = 0.0` (`naturalPortrait()` uses `0.55, 0.45`).
  - `SkinTextureMath.swift` & `SkinTexture.metal`: Eliminated `max(fineDetailPreservation, skinDetailRecovery)` cancellation; separated `highAtten` (governed by `fineDetailPreservation`), additive `poreRec` micro-texture recovery (`skinDetailRecovery`), and Fitzpatrick-safe perceptual redness calming `(pRGB.r - pRGB.g) / max(0.08, pL) - 0.18` (plus subtle `0.12` warm-neutral evenness in `SkinTexture.metal`), all working even when `skinSmoothing == 0`.
- **Fix 4 — Original ZEISS Bokeh Display Names:**
  - `EditRecipe.swift` & `PhotoEditorView.swift`: Renamed `displayName`, `subtitle`, `plainEnglishHelp`, and flare slider label to `ZEISS Planar`, `ZEISS Sonnar`, `ZEISS Biotar`, `ZEISS Distagon`, `ZEISS B-Speed`, `ZEISS Cinematic`, `ZEISS Cine-flare`, and `ZEISS Mirotar`. Internal enum case names and `rawValue`s stay unchanged for full Vault recipe compatibility. *(Trademark note: ZEISS is a registered trademark; these labels are included for personal sideloaded builds only and should be replaced before any public App Store submission.)*
- **Cleanups (from Run #28 review):**
  - `CameraCaptureEngine.swift`: Added `defer { device.unlockForConfiguration() }` immediately after `try device.lockForConfiguration()` in `setTorch`.
  - `PhotoAssetManager.swift`: Downscaled `writeThumbnailJPEG` to `maxLongEdge = 480`.

### Extra Audit Catches Before Shipping Build #29
1. Omitted `fineDetailPreservation < 0.999` from `hasVisualEdits` when `smoothing == 0` (prevents false edits on default `0.85`).
2. `spliceLinearHighlights` uses `(rLuma >= pLuma) ? mixed : max(pRGB, mixed)` rather than unconditional `max(pRGB, mixed)` (prevents white-sky desaturation).
3. Added `wNeg` SDR ramp + white-point anchor in `LaplacianExposureFusion.metal` so white walls (`baseL = 0.85`) stay crisp (`~0.927` perceptual) instead of dropping grey (`0.835`).
4. Replaced `wE *= 3.5` in `ExposureFusionMath.swift` with C1-smooth emitter weighting after math check showed `0.65` still received `81.4%` normalized weight against `0.96`.
5. Used Fitzpatrick-safe normalized perceptual redness `(r - g) / pL - 0.18` instead of linear `r - g - 0.14`.
6. Updated existing `v3` Night Sight EV assertion in `FinalCamCoreVerify/main.swift` to match the Wiener-default uniform `0.0 EV` planner (plus added a clipped-light `-1.0 EV` test).

---

## 4. Automated Verification Results (Build #29, Run `52698784308`)

- **Executed Tests (`FinalCamCoreVerify`):** **19 passed, 0 failed** (including `Run #29 real-device fixes: rigid shift, flat-tile lock, independent skin controls, ZEISS names & bright whites` — `77.32 ms`, and `Calibrated CoC @ 1200px (S=1.5m, z=8.0m): 50mm f/2.4 = 7.59 px | 85mm f/2.2 = 26.40 px`).
- **Compiled-Only XCTest Targets:** `FinalCamCoreTests` (`swift build --build-tests`: **Build complete! (7.47 sec)**); XCTest execution is not run on Linux ARM64 iDroid.
- **Metal Shaders (`-Wall`, `iphoneos` & `iphonesimulator`):** All **6** shaders (`Demosaic`, `HDRPlus`, `LaplacianExposureFusion`, `OpticalBokeh`, `SkinTexture`, `ToneMapping`) — **0 errors, 0 warnings** (all **12** `.log` files are `0` B).
- **`default.metallib`:** `174,732` B — all **13** checked kernels verified present (`downsampleHalfLinear`, `compositeBokehFullRes`, `jointBilateralDepthRefine`, `applyOpticalBokeh`, `spliceLinearHighlights`, `buildSyntheticExposuresAndWeights`, `downsampleGaussianR16F`, `buildLaplacianLevelR16F`, `blendLaplacianLevelR16F`, `blendPyramidLevelR16F`, `reconstructPyramidLevelR16F`, `applyFusedLuminanceToSDR`, `applyThreeBandSkinAndGrain`).
- **Swift Compiler Warnings:** **0** FinalCam/StylePortCore warnings (`build.log`: only 1 benign iDroid `Metal.xctoolchain` already-registered warning + 3 `appintentsmetadataprocessor` informational lines).
- **Static Audit (`audit_v4.py`):** **72 Swift + 6 Metal files — 0 issues**.
- **License, Binary Symbols & Model Checksums (verified inside `FinalCam.ipa`):**
  - `StylePortCore.framework/LICENSE` (`5,163` B, `MITNC-1.0` & `NO CLAUDE EXCLUSION` intact)
  - `StylePortCore` symbols: `MPPFaceLandmarker`, `MPPImageSegmenter`, `semanticskinmattev2`, `disabled:hdrgainmap`, `neutralizeTmapItems` — all present
  - `FinalCam` & `FinalCamCore.framework` binaries both contain `"ZEISS Cine-flare"` (16 B string in `__cstring`; the other 7 names are ≤ 15 B Swift small-string literals verified by `FinalCamCoreVerify` & `SkinAndBokehTests`)
  - `face_landmarker.task` (`3,758,596` B), `selfie_multiclass_256x256.tflite` (`16,371,837` B), `Manifest.json` (`617` B), `model.mlmodel` (`399,433` B), `weight.bin` (`49,419,072` B) — all SHA-256 matched `ios-build.yml`.

---

## 5. Items Still `NOT VERIFIED` (Requires Physical iPhone 17 Pro Max)

1. Real-photo inspection of HDR+, Night Sight, and HDR Enhanced (confirm zero mid-frame stretching/compression, crisp white walls/skies, and zero crushed grey halos on/around LED bulbs).
2. Interactive Photo Editor test of `Fine Detail Preserve`, `Skin Detail Recovery`, and `Natural Skin Tone` sliders independently with `Skin Smoothing = 0` across Fitzpatrick skin tones I–VI.
3. Visual confirmation of all 8 `ZEISS ...` bokeh profile labels in Photo Editor and Vault compatibility with previously saved recipes.
4. `AVCaptureDevice.lockForConfiguration` (including `setTorch`), `setExposureModeCustom` `CMTime` clamping, `AVCaptureSession` interruption/runtime error recovery, and `setZoom` pinch-out depth re-enable on real hardware.
5. Dual-ProRAW `.balanced` timing, timeout fallback behavior, and `BaselineExposure` scaling; runtime `supportedVideoZoomRangesForDepthDataDelivery` values for `0.5×`, `1×`, and `4×` and `8×` AI Depth fallback latency/orientation.
6. ISO 21496-1 `tmap` neutralization, `TileSwap` `ipco` cache reuse, and end-to-end iOS 27 Photos Soft Skin + Glow + Grain + Blur (upstream `Texture.swift` still skips Find Faces on mirrored selfies carrying `imir`).
7. Real semantic mask orientation (`ori == 6` portrait & `ori == 1` landscape) inside `HybridHDREngine` and peak VRAM/thermal behavior of the 7-pyramid fused Laplacian; `writeThumbnailJPEG` 480 px Gallery scrolling speed/sharpness.
8. XCTest execution on macOS/iOS simulator (`FinalCamCoreTests` / `FinalCamAppTests` are compile-verified only on Linux ARM64 iDroid).
9. Fixed physical apertures (all f-stop controls are computational); **Claude #7** (48 MP overlapping-tile HDR+/Night merge & skin/tone rendering) remains proposal-only.
