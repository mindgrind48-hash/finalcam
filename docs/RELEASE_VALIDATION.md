# FinalCam Release Validation Report (v3)

> **Date (UTC):** 2026-12-29T20:04Z  
> **Status:** CI Green — **0 Swift Warnings, 0 Metal Warnings, 12/12 Core Tests Passed**, Unsigned IPA Verified; **Physical iPhone 17 Pro Max v3 Retest Pending**

---

## 1. Build & Artifact Metadata

| Field | Verified Value |
|---|---|
| Repository URL | `https://github.com/mindgrind48-hash/finalcam` (private) |
| Application Display Name | `FinalCam` |
| Bundle Identifier | `com.mindgrind.freshcam` (verified in `Payload/FinalCam.app/Info.plist`) |
| Branch | `dev/initial-implementation` (`main` intentionally left clean pending v3 device sign-off) |
| Verified Build Commit SHA | `bb83e39abd8587bf7ed4bfbcb97b12a7c2c3f083` |
| GitHub Actions Run URL | `https://github.com/mindgrind48-hash/finalcam/actions/runs/52600625101` |
| Build Number | `9` |
| Runner Used | `ubuntu-24.04-arm` (Linux `aarch64`) |
| Toolchain Used | `owngoal-dev/xcodebuild-linux-action-arm64@v1.3.0` (`tiann/iDroid`), `Xcode 27.3` (`Build version 27C47`), `iOS 27.3 -sdk iphoneos27.3`, XcodeGen `2.48.0` (SHA-256 verified) |
| Build Result | **SUCCESS** (all steps passed, 11m 35s total, **0 errors, 0 Swift warnings, 0 Metal `-Wall` warnings**) |
| Executable Architecture | `Mach-O 64-bit arm64 executable, flags:<NOUNDEFS|DYLDLINK|TWOLEVEL|PIE>` (`2,994,592` bytes) |
| Minimum iOS Version | `17.0` (`UIRequiredDeviceCapabilities`: `arm64`, `metal`) |
| IPA Artifact Name | `FinalCam-unsigned-ipa` (`FinalCam.ipa`, `FinalCam.ipa.sha256`, `BUILD_INFO.txt`) |
| IPA Size | `1,693,947` bytes (1.62 MiB) |
| SHA-256 Checksum | `44d235909da180c795b2453c9a6ab142c471705d16f530af776d24f062480927` (independently recomputed on Windows and matched CI) |
| Signing Status | **UNSIGNED** — requires signing via AltStore, SideStore, Sideloadly, or Xcode before installing |

---

## 2. Test & Verification Results

### A. Automated Core Logic Suite (`FinalCamCoreVerify`, Run in iDroid Xcode 27.3)
- **Result:** **12 passed, 0 failed** (~163 ms total)
- `SceneAnalyzer backlit portrait & HDR strategy` — PASS (3.33 ms)
- `MotionMeter & NightSight thermal caps` — PASS (47.47 ms)
- `FrameAlignment shift recovery & sharpest reference` — PASS (17.42 ms)
- `WienerMerge 2D FFT SNR boost & ghost rejection` — PASS (53.10 ms)
- `Demosaic all 4 Bayer patterns & ToneMapping` — PASS (0.94 ms)
- `ExposureFusion 4-level Laplacian pyramid` — PASS (15.22 ms)
- `DNGCalibration & Night low-light AWB` — PASS (0.10 ms)
- `SkinTexture frequency separation & exclusions` — PASS (12.29 ms)
- `Deterministic film grain & adaptive skin mask` — PASS (10.50 ms)
- `OpticalBokeh CoC, 5 PSF kernels & joint bilateral edge` — PASS (1.54 ms)
- `Capability rules, EditHistory, Settings & Privacy report` — PASS (0.62 ms)
- `v3 Real multi-EV HDR brackets, Night EV offsets & v1->v2 settings migration` — PASS (0.52 ms)
- **`FinalCamCoreTests` XCTest compile check:** PASS (`xctest-compile.log` clean).

### B. Metal Shaders (`-Wall`, Both `iphoneos` & `iphonesimulator`)
All **5 shaders** (10/10 device + simulator builds) compiled with **0 errors and 0 warnings** (`*.log` all 0 bytes), including upgraded `OpticalBokeh.metal` (96-tap Golden-Angle Vogel Spiral, specular rim, cat-eye barrel vignetting, chromatic fringe) and `SkinTexture.metal` (perceptual-gamma luminance separation).

### C. IPA Archive Integrity Check
- `126` entries | `zipfile.testzip()`: `None`
- `FinalCam` (`2,994,592` B), `Info.plist` (`com.mindgrind.freshcam`, `FinalCam`), `default.metallib` (`99,304` B), `Assets.car` (`309,800` B), `FinalCamCore.framework` (`984,648` B), `StylePortCore.framework` (`843,136` B), `LICENSE` (`MITNC-1.0` + `NO CLAUDE EXCLUSION`), `Profiles/{48-12, 45-15, live-photo-video/template.mov}`
- Forbidden entries (`MediaPipe`, `FinalCamAppTests`): `[]`

---

## 3. Root-Cause Fixes Delivered in v3 (`bb83e39`)

Addressing every real-device issue reported after testing Build `#8`:

1. **HDR+ & Night Sight Weird Colors / Fake Filter Look:** Replaced uncalibrated raw sensor-RGB output (`Demosaic.metal` without `ColorMatrix`/`OpcodeList2`) and fake single-image `applyMertensLocalFusion` with **Apple `CIRAWFilter`-calibrated Display P3 decoding** (`boostAmount=0`, `localToneMapAmount=0`, `extendedDynamicRangeAmount=0`, `isGamutMappingEnabled=true`, `isLensCorrectionEnabled=true`, EXIF orientation baked upright).
2. **Real Multi-Exposure Bracketing & Frame Count Controls:**
   - Updated `SceneAnalyzer.planHDRCapture` and `MotionMeterMath.planNightBurst` to capture **distinct EV exposures** (`[-2.0, -0.7, 0.0, +0.7]` EV etc. for HDR+; `[0.0, -1.2, 0.0, +0.5]` mixed EV for Night Sight).
   - Fixed **`photo.photoCount` → `photo.sequenceCount`** in `PhotoCaptureCoordinator` (confirmed via Apple documentation: `photoCount` is the total count, while `sequenceCount` is the 1-based bracket frame index — previously all frames were tagged with the last EV bias!).
   - Implemented **true 5-level Laplacian Pyramid Exposure Fusion (Mertens 2007)** on aligned, exposure-compensated ghost-rejected real multi-EV frames in perceptual Display P3, plus calibrated linear Display P3 **`vDSP_fft2d_zip` 2D FFT Wiener merge** for fast same-EV bursts.
   - Added viewfinder **`Frames` (`Auto/2/3/4/6/8/12`)** and **`EV Mode` (`Auto/Bracket/Burst`)** controls.
3. **90° Sideways Saved Photos & Misaligned Depth/Mattes:** Wired `AVCaptureDevice.RotationCoordinator` on preview (`CameraPreviewView`), photo capture, and video motion feeds (`CameraCaptureEngine`), baked EXIF orientation on DNG decodes (`HDRMergeEngine`), applied `.applyingExifOrientation` to `AVDepthData`, `AVPortraitEffectsMatte`, and semantic mattes (`DepthCaptureEngine`), stripped nested `TIFF Orientation` in `MetadataPreservationManager.encodeHEIC`, and updated `MotionMeter` Vision detection to `.up`.
4. **HDR+ & Night Sight Across Photo, Portrait, RAW, and ProRAW + Depth & Styles 3:**
   - Decoupled **`HDR+` (`Off/Auto/On`)** and **`Night` (`Off/Auto/On`)** toggles from mode tabs using **two-phase hybrid capture** (Phase 1: untouched native HEIC + real depth/mattes; Phase 2: multi-EV bracket; Bayer brackets capped safely at `<=12MP`, calibrated HEIC brackets at `24MP`/`48MP`; `ProRAW` stays single-frame per Apple's bracket ban).
   - Defaulted `PhotosExportMode` to **`Styles 3 + Blur`** (patching untouched native `original.heic` via `StylePortCore` so Apple Photos sees both Portrait blur AND iOS 27 Texture/Soft Skin where supported) and added **`Texture Only`** (stripping depth only on the exported copy while leaving vault originals untouched). Fixed `saveCopyToPhotosLibrary` to actually export `photosCompatExportURL`.
5. **Viewfinder Controls, Back+Front Aspect Ratio, Live FX & Gallery Zoom:**
   - Added **`12MP / 24MP / 48MP`** picker and **Back + Front Aspect Ratio (`4:3 / 16:9 / 1:1 / 3:4 / 9:16`)** picker with live crop-frame overlay and lossless upright cropping.
   - Added expandable **Viewfinder `Auto/FX` drawer** (live `EV`, `WB K`, `Skin`, `Texture`, `Grain`, `Blur`, `EV Mode`, `Live FX Preview` toggle, `Photos Export` selector) wired to a throttled real-time Core Image viewfinder preview overlay.
   - Added **pinch-to-zoom (`1×–8×`), pan-when-zoomed, double-tap `1× ↔ 3×` zoom, and zoom reset pill** in `PhotoEditorView` with inverse-transformed Bokeh focus tapping.
6. **Optical Bokeh & Skin Tone Upgrades:** Upgraded `OpticalBokeh.metal` from 64 → **96-tap Golden-Angle Vogel Spiral** with spherical-aberration specular outer-ring bias, stronger `Swirly Vintage` cat-eye elongation + barrel vignetting, and subtle longitudinal chromatic fringe on `Cine Triangle`/`Swirly Vintage` (all original profiles, zero trademarks/copied code). Switched `SkinTexture.metal` to perceptual-gamma luminance separation (`pow(l, 1/2.2)`) for consistent smoothing across Fitzpatrick I–VI.
7. **Other Fixes:** Wired `enableDiagnosticsLogging` and `stripLocationFromDiagnosticReports` (`DiagnosticsView`), added `disparity`-fallback depth saving (`MetadataPreservationManager`) + inversion (`ProcessingPipeline`), added `v1 -> v2` `CameraSettingsProfile` migration decoding, and guarded `reconfigure()` while a multi-phase capture is in flight.

---

## 4. Physical Device Status (`NOT VERIFIED` for v3)

Build `#9` (`bb83e39`) has **not yet been sideloaded and retested** on your physical iPhone 17 Pro Max. Items to confirm during your retest:
- Natural color & dynamic range in backlit sun/sky HDR+ and mixed-light Night Sight (and exact captured EVs shown on the banner).
- Upright orientation on portrait, landscape, and selfie photos + aligned depth/mattes.
- `HDR+` / `Night` + `Portrait` two-phase capture speed and depth quality.
- Apple Photos editing controls for both `Styles 3 + Blur` and `Texture Only` export modes.
- Back + Front aspect ratio (`4:3`, `16:9`, `1:1`, `3:4`, `9:16`), `12/24/48MP`, `Auto/FX` live preview, and `PhotoEditorView` pinch zoom.

---

## 5. Evidence-Based Readiness Score

| Category | Max | Earned | Notes |
|---|---|---|---|
| Source quality, static/ABI checks & zero compiler warnings | 15 | **15** | 0 Swift warnings, 0 Metal warnings, 0 static audit errors. |
| Compile success & IPA integrity | 20 | **20** | `ubuntu-24.04-arm` Build `#9` green, `testzip()` clean, SHA-256 verified locally. |
| Unit & core math tests | 15 | **14** | `FinalCamCoreVerify` **12/12 passed**, `FinalCamCoreTests` compile clean; `FinalCamAppTests` not runnable on Linux CI. |
| Architecture, color calibration, preservation & licensing | 15 | **15** | `CIRAWFilter`-calibrated P3, real multi-EV Mertens, immutable vault, `MITNC-1.0` verbatim & MediaPipe excluded. |
| CI reproducibility & deliverables | 10 | **10** | Reproducible `ubuntu-24.04-arm` workflow, pinned XcodeGen `2.48.0`, verified logs & IPA. |
| Physical iPhone 17 Pro Max v3 retest & 15-scene IQ verification | 25 | **0** | **NOT VERIFIED** for Build `#9` yet (waiting on sideload retest). |
| **Total (Evidence-Based)** | **100** | **74 / 100** | **74 / 75 (98.7%) of everything verifiable without physical iPhone retest.** |
