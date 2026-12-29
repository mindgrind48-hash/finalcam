# FinalCam Release Validation Report

> **Date (UTC):** 2026-12-29T19:09Z  
> **Status:** CI Green — Unsigned IPA Built & Verified; **Physical iPhone 17 Pro Max Testing NOT VERIFIED**

---

## 1. Build & Artifact Metadata

| Field | Verified Value |
|---|---|
| Repository URL | `https://github.com/mindgrind48-hash/finalcam` (private) |
| Application Display Name | `FinalCam` |
| Bundle Identifier | `com.mindgrind.freshcam` (verified in `Payload/FinalCam.app/Info.plist`) |
| Branch | `dev/initial-implementation` (`main` intentionally left clean pending physical-device test sign-off) |
| Verified Build Commit SHA | `78bcb3d9b0311e8346706a391240b623867a3f7f` |
| GitHub Actions Run URL | `https://github.com/mindgrind48-hash/finalcam/actions/runs/52590365409` |
| Build Number | `8` |
| Runner Used | `ubuntu-24.04-arm` (Linux `aarch64`, verified via `uname -s` / `uname -m`) |
| Toolchain Used | `owngoal-dev/xcodebuild-linux-action-arm64@v1.3.0` (`tiann/iDroid`), `Xcode 27.3` (`Build version 27C47`), `iOS 27.3 -sdk iphoneos27.3`, XcodeGen `2.48.0` (SHA-256 verified) |
| Build Result | **SUCCESS** (all steps passed, exit code `0`, 15m 56s total) |
| Executable Architecture | `Mach-O 64-bit arm64 executable, flags:<NOUNDEFS|DYLDLINK|TWOLEVEL|PIE>` (`2,361,128` bytes) |
| Minimum iOS Version | `17.0` (`UIRequiredDeviceCapabilities`: `arm64`, `metal`) |
| IPA Artifact Name | `FinalCam-unsigned-ipa` (`FinalCam.ipa`, `FinalCam.ipa.sha256`, `BUILD_INFO.txt`) |
| IPA Size | `1,577,800` bytes (1.50 MiB) |
| SHA-256 Checksum | `3841ebe21f30be061d71d2a01686d4177903ee152cbc4e2bb1c99afdc57aef31` (independently recomputed on Windows and matched CI) |
| Signing Status | **UNSIGNED** — requires signing via AltStore, SideStore, Sideloadly, or Xcode before installing on an iPhone |

---

## 2. Test & Verification Results

### A. Automated Core Logic Suite (`FinalCamCoreVerify`, Run in iDroid Xcode 27.3)
- **Result:** **11 passed, 0 failed** (~251 ms total)
- `SceneAnalyzer backlit portrait & HDR strategy` — PASS (2.25 ms)
- `MotionMeter & NightSight thermal caps` — PASS (76.26 ms)
- `FrameAlignment shift recovery & sharpest reference` — PASS (26.68 ms)
- `WienerMerge 2D FFT SNR boost & ghost rejection` — PASS (80.53 ms)
- `Demosaic all 4 Bayer patterns & ToneMapping` — PASS (1.36 ms)
- `ExposureFusion 4-level Laplacian pyramid` — PASS (21.54 ms)
- `DNGCalibration & Night low-light AWB` — PASS (0.20 ms)
- `SkinTexture frequency separation & exclusions` — PASS (21.41 ms)
- `Deterministic film grain & adaptive skin mask` — PASS (17.73 ms)
- `OpticalBokeh CoC, 5 PSF kernels & joint bilateral edge` — PASS (2.44 ms)
- `Capability rules, EditHistory, Settings & Privacy report` — PASS (1.14 ms)
- **`FinalCamCoreTests` XCTest compile check:** PASS (`xctest-compile.log` clean). Note: `swift test` (`xctest` runner daemon) hangs inside headless iDroid `launchd` when executing tests, so CI runs the deterministic `FinalCamCoreVerify` executable directly while still compile-verifying `FinalCamCoreTests`.
- **`FinalCamAppTests`:** Not executed on Linux (no iOS Simulator / physical iPhone attached).

### B. Metal Shader Compilation (`-Wall`, Both `iphoneos` & `iphonesimulator`)
All **5 Metal shaders** (16 kernels, 0 dead kernels, 9 parameter structs verified byte-exact ABI against Swift) compiled with **0 errors and 0 warnings** (every `*.log` is 0 bytes):
- `HDRPlus.metal` (`normalizeBayer`, `buildBayerProxy`, `wienerTemporalAccumulate`, `wienerNormalizeOutput`)
- `Demosaic.metal` (`demosaicGreenPass`, `demosaicColorPass`)
- `ToneMapping.metal` (`applyMertensLocalFusion`, `applyBalancedToneMap`)
- `SkinTexture.metal` (`extractLumaAndSquare`, `boxFilterHorizontalR32`, `boxFilterVerticalR32`, `guidedFilterCoeffs`, `guidedFilterApply`, `applyThreeBandSkinAndGrain`)
- `OpticalBokeh.metal` (`jointBilateralDepthRefine`, `applyOpticalBokeh`)

### C. IPA Archive Structure Verification (Independent Local Check)
- Zip entries: `126` | `zipfile.testzip()`: `None` (no CRC corruption)
- `Payload/FinalCam.app/FinalCam` (`2,361,128` bytes, `arm64`)
- `Payload/FinalCam.app/Info.plist` (`1,775` bytes, `CFBundleIdentifier = com.mindgrind.freshcam`, `CFBundleDisplayName = FinalCam`)
- `Payload/FinalCam.app/default.metallib` (`98,264` bytes)
- `Payload/FinalCam.app/Assets.car` (`309,800` bytes)
- `Payload/FinalCam.app/Frameworks/FinalCamCore.framework/FinalCamCore` (`929,216` bytes)
- `Payload/FinalCam.app/Frameworks/StylePortCore.framework/StylePortCore` (`843,136` bytes)
- `Payload/FinalCam.app/Frameworks/StylePortCore.framework/LICENSE` (`5,171` bytes — verified `MITNC-1.0` & `NO CLAUDE EXCLUSION` intact)
- `Payload/FinalCam.app/Frameworks/StylePortCore.framework/Profiles/{48-12/manifest.json, 45-15/manifest.json, live-photo-video/template.mov}`
- Forbidden entries (`MediaPipe`, `FinalCamAppTests`): `[]` (none)

### D. Remaining Non-Fatal Compiler Warnings (Build `78bcb3d`)
Zero warnings in `FinalCamCore`, `StylePortCore`, all 5 Metal shaders, `Processing/*`, `Storage/*`, `Interop/*`, `Diagnostics/*`, and `UI/*`.
Only **3 benign Swift 6 migration warnings** remain in `Sources/FinalCamApp/Camera/CameraCaptureEngine.swift`:
1. Line 98: `[weak self]` inside `hudTimer` nested in `Task` (`#ImplicitStrongCapture`).
2. Line 343: `self` capture inside `setDynamicAspectRatio` callback (`#SendableClosureCaptures`).
3. Line 395: reading `capabilityMatrix` (written once during `start()` before shutter is enabled) inside `sessionQueue.async`.

---

## 3. Defects Caught & Fixed During Loop (`6fdcfc0` → `78bcb3d`)

1. **`OpticalBokehMath.swift`:** Fixed `Double`/`Int` type mismatch in `refineDepthJointBilateral`.
2. **`project.yml`:** Fixed duplicate `Info.plist` build command (`App/Info.plist` exclusion & path).
3. **`ios-build.yml`:** Added `set -eo pipefail`, fixed Python f-string quote escaping, replaced hanging `xctest` execution with direct `FinalCamCoreVerify`, resolved binary via `swift build --show-bin-path`.
4. **`ExposureFusionMath.swift` (real math bug caught by CI):** Replaced multiplicative floors (which collapsed flat-region weights to uniform `[0.33, 0.33, 0.33]`) with additive `+ 0.02` floors and per-level weight renormalization (`shadow: 0.0998 → 0.1692`, `bright: 0.7612 → 0.5532`).
5. **`OpticalBokeh.metal`:** Fixed illegal local `constant` address-space qualifier (`constant` → `const`).
6. **`FaceDetectionEngine.swift` (critical runtime bug caught by line-by-line audit):** Removed erroneous vertical flip that inverted the eye/eyebrow/lip exclusion mask onto the chin/neck.
7. **`HDRMergeEngine.swift` & `NightSightEngine.swift`:** Switched `BayerFrame.rawValues` from `[Float]` to `[UInt16]` (halving 12-frame 12 MP burst RAM from ~576 MB to ~288 MB), applied computed `(dx, dy)` alignment shifts in the `vDSP_fft2d_zip` fallback merge instead of discarding them, and linearized sRGB/P3 bytes before Minkowski `p=6` low-light AWB.
8. **`HDRPlus.metal`:** Preserved Bayer CFA phase parity when clamping shifts at image borders and guarded `tilesX/tilesY > 0`.
9. **`ProcessingPipeline.swift`:** Honored EXIF orientation on full-resolution image loading and required `personMask.contains { $0 > 0.25 }` before synthesizing 2-plane Vision bokeh.
10. **`CameraCaptureEngine.swift` & `CameraView.swift`:** Prevented stuck `.capturing` state when `activeDevice == nil`, reused `motionQueue`, enabled `isAppleProRAWEnabled` in Photo+ProRAW mode, mapped virtual triple-camera `switchOverZoomFactors` for Portrait lens selection (`1×` no longer defaults to `0.5×`), published live `isThermalConstrained`, and resolved actor isolation on `containerURL` and `session`/`photoOutput`.
11. **`PhotoEditorView.swift`:** Fixed aspect-fit tap and focus-ring coordinates for Bokeh refocusing, added cancellable `renderTask` to prevent stale preview races, and exported full-resolution unedited or 3072 px edited copies to Photos instead of the 2048 px gallery preview cache.
12. **`MetadataPreservationManager.swift`:** Reused shared `CIContext` in `saveMattePNG` and switched depth sidecar loading to aligned `copyBytes`.
13. **iOS 27.3 SDK & Swift 6 compatibility:** Fixed `CameraDiagnostics` `nonisolated` static helpers, qualified `FinalCamCore.NormalizedRect` against iOS 18+ `Vision.NormalizedRect`, removed nonexistent `AVSemanticSegmentationMatte.MatteType.sky`, and resolved warnings in `DiagnosticsView`, `NonDestructiveEditManager`, `ShalielieBridge`, and `PhotoEditorView`.

---

## 4. Features Genuinely Implemented (No Placeholders or Fake Sliders)

- Runtime hardware capability detector (`CameraCapabilityDetector`) querying physical (`0.5×`, `1×`, `4×`, `Front`), virtual (`builtInTripleCamera`, `builtInTrueDepthCamera`), Bayer RAW, ProRAW, Depth, Portrait/semantic mattes, LiDAR ARKit depth, and iOS 26+ Center Stage `dynamicAspectRatio`.
- HDR+ pipeline: backlit-portrait scene analyzer, constant underexposed bursts vs hybrid EV brackets, pyramid tile alignment, per-tile GPU Bayer Wiener merge (`HDRPlus.metal`), 2-pass RCD demosaic (`Demosaic.metal`), synthetic Mertens local fusion & balanced tone mapping (`ToneMapping.metal`), plus aligned `vDSP_fft2d_zip` fallback for non-Bayer frames.
- Night Sight pipeline: live optical-flow + `CMMotionManager` gyroscope motion metering, thermal-aware sequential bracket chaining (up to 12 frames), Minkowski `p=6` low-light AWB, and dark-sky-preserving night tone curve.
- Independent skin smoothing & texture engine: multi-pass separable Fast Guided Filter 3-band frequency separation (`SkinTexture.metal`), native semantic matte priority + adaptive YCbCr cheek-calibrated skin likelihood, landmark protection for eyes/brows/lashes/lips/hair/teeth/glasses, deterministic seeded film grain.
- Depth & optical bokeh engine: explicit depth source provenance tags, joint-bilateral depth refinement, thin-lens Circle-of-Confusion simulator (clearly labelled **Computational DoF**), 64-tap Golden-Angle Vogel Spiral shader (`OpticalBokeh.metal`) with 5 original PSF profiles (`Neutral Round`, `Creamy Classic`, `Swirly Vintage`, `Hex Spatial`, `Cine Triangle`).
- Immutable photo vault, non-destructive edit history (`EditHistoryStack` undo/redo/reset), gallery, settings persistence (`AutoOrManual`), Photos Library export (with paired DNG), optional `Shalielie`/`StylePortCore` `v0.7.5` (`MITNC-1.0`) Apple Photos compatibility export (never modifies original), and privacy-safe structured diagnostics export.

---

## 5. NOT VERIFIED (Requires Physical iPhone 17 Pro Max)

Because this session ran on Windows with ARM64 Linux CI and no physical iPhone 17 Pro Max attached, the following are **explicitly NOT VERIFIED**:

- Runtime `AVCaptureSession` behavior, lens switching, zoom factors, and `maxBracketedCapturePhotoCount` on physical iPhone 17 Pro Max hardware.
- Actual Bayer RAW (`14Bayer_*`) buffer extraction, DNG calibration tags (`BlackLevel`, `WhiteLevel`, `AsShotNeutral`, `NoiseProfile`), and ProRAW capture.
- Real HDR gain map, `AVDepthData`, `AVPortraitEffectsMatte`, and `AVSemanticSegmentationMatte` delivery and round-trip preservation on physical captures.
- Physical `StylePortCore` (`Shalielie`) Apple Photos recognition on iPhone 17 Pro Max HEICs (including Soft Skin vs Texture-only route and optional SDR container conversion).
- Peak memory, GPU execution latency, jetsam headroom, and thermal throttling behavior during 12-frame Night Sight bursts and 3072 px edited exports.
- Visual quality across all 15 real-world evaluation scenes listed in [`docs/IMPLEMENTATION_PLAN.md`](IMPLEMENTATION_PLAN.md).

---

## 6. Known Limitations

1. **Fixed Physical Aperture:** iPhone 17 Pro Max does **not** have the iPhone 18 Pro's variable physical aperture. All f-stop sliders (`f/1.4–f/16`) apply computational depth-of-field simulation.
2. **Unsigned IPA:** CI cannot sign the IPA without Apple Developer certificates/provisioning profiles. Users must sign with AltStore, SideStore, Sideloadly, or Xcode before installing.
3. **Shalielie Interoperability Scope:** Direct `StylePortCore` patching requires an embedded thumbnail and `"Apple iOS"` MakerNote header (present in untouched native `AVCapturePhotoOutput` HEICs, absent in `CGImageDestination` processed renders unless experimental SDR container conversion is enabled).
4. **Processed Export Resolution Cap:** Edited Photos Library exports are capped at `3072 px` on the long edge to limit transient Metal texture memory in `SkinTextureEngine` (unedited exports ship the full original file unchanged).
5. **Bayer Fallback Path Memory:** `HDRMergeEngine.extractBayerFrame` holds up to 12 `[UInt16]` frames during capture (~288 MB at 12 MP). Physical jetsam testing is still required before lifting the 12 MP burst cap.
6. **XCTest Execution in iDroid:** Headless `iDroid` hangs `xctest` runner daemons; `FinalCamCoreVerify` runs all 11 core test functions directly while `FinalCamCoreTests` is compile-verified.

---

## 7. Evidence-Based Release Readiness Score

Scores reflect **strictly verified evidence only** (unverified physical-device checks receive 0 credit rather than inflated guesses):

| Category | Max | Earned | Basis |
|---|---|---|---|
| Source-code correctness & static/ABI audit | 15 | 14 | Full line-by-line audit, 11 real bugs fixed, 9/9 Metal ABI exact matches; 3 benign Swift 6 warnings remain in `CameraCaptureEngine.swift`. |
| Compile success & IPA integrity | 20 | 20 | `ubuntu-24.04-arm` Xcode 27.3 Release `arm64` build succeeded, `default.metallib` + `Assets.car` + both frameworks + `MITNC-1.0` `LICENSE` + profiles verified, `testzip()` clean, SHA-256 matched locally. |
| Unit & core math tests | 15 | 13 | `FinalCamCoreVerify` 11/11 passed (incl. real Mertens math fix) + `FinalCamCoreTests` compile clean; `FinalCamAppTests` not runnable on Linux CI. |
| Architecture, preservation & license compliance | 15 | 15 | Modular 2-framework design, immutable vault, non-destructive `EditRecipe`, `MITNC-1.0` verbatim notice & MediaPipe excluded, no fake sliders/APIs. |
| CI reproducibility & deliverables | 10 | 10 | `ubuntu-24.04-arm` workflow, pinned SHA-256 XcodeGen `2.48.0`, logs & IPA + checksum uploaded, full docs complete. |
| Physical iPhone 17 Pro Max runtime & 15-scene IQ verification | 25 | **0** | **NOT VERIFIED** — no physical device attached. |
| **Total (Evidence-Based)** | **100** | **72 / 100** | **96.0% (72 / 75) of everything verifiable without a physical iPhone 17 Pro Max.** |

> Do not claim a 97/100 or 98/100 release sign-off until the unsigned IPA is sideloaded and verified on a physical iPhone 17 Pro Max across the 15-scene test matrix.
