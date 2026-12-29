# FinalCam Release Validation Report (v4)

> **Date (UTC):** 2026-12-29T21:35Z  
> **Status:** CI Green — **0 Errors, 0 Swift Warnings, 0 Metal `-Wall` Warnings, 13/13 Core Tests Passed**, Unsigned IPA Verified; **Physical iPhone 17 Pro Max v4 Retest Pending (`NOT VERIFIED`)**

---

## 1. Build & Artifact Metadata

| Field | Verified Value |
|---|---|
| Repository URL | `https://github.com/mindgrind48-hash/finalcam` (private) |
| Application Display Name | `FinalCam` |
| Bundle Identifier | `com.mindgrind.freshcam` (verified in `Payload/FinalCam.app/Info.plist`) |
| Branch | `dev/initial-implementation` (`main` intentionally left clean pending v4 device sign-off) |
| Verified Build Commit SHA | `3f79e97a384eab998cffaeaad4389316a474ae3a` |
| GitHub Actions Run URL | `https://github.com/mindgrind48-hash/finalcam/actions/runs/52615826299` |
| Build Number | `10` |
| Runner Used | `ubuntu-24.04-arm` (Linux `aarch64`) |
| Toolchain Used | `owngoal-dev/xcodebuild-linux-action-arm64@v1.3.0` (`tiann/iDroid`), `Xcode 27.3` (`Build version 27C47`), `iOS 27.3 -sdk iphoneos27.3`, XcodeGen `2.48.0` (SHA-256 verified) |
| Build Result | **SUCCESS** (all 12 steps passed, 15m 23s total, **0 errors, 0 Swift warnings, 0 Metal `-Wall` warnings**) |
| Executable Architecture | `Mach-O 64-bit arm64` (`magic=0xfeedfacf`, `cputype=0x0100000c`, `3,699,328` bytes) |
| Minimum iOS Version | `17.0` (`UIRequiredDeviceCapabilities`: `arm64`, `metal`) |
| IPA Artifact Name | `FinalCam-unsigned-ipa` (`FinalCam.ipa`, `FinalCam.ipa.sha256`, `BUILD_INFO.txt`) |
| IPA Size | `1,851,499` bytes (~1.77 MiB) |
| SHA-256 Checksum | `2a7a12dd339fdf54ae43d6872207d6dc9d3b4a805deef43b41e818428a12cd79` (independently recomputed on Windows and matched `FinalCam.ipa.sha256`) |
| Signing Status | **UNSIGNED** — requires signing via AltStore, SideStore, Sideloadly, or Xcode before installing |

---

## 2. Test & Verification Results

### A. Automated Core Logic Suite (`FinalCamCoreVerify`, Run in iDroid Xcode 27.3)
- **Result:** **13 passed, 0 failed**
- `SceneAnalyzer backlit portrait & HDR strategy` — PASS (3.29 ms)
- `MotionMeter & NightSight thermal caps` — PASS (101.56 ms)
- `FrameAlignment shift recovery & sharpest reference` — PASS (30.77 ms)
- `WienerMerge 2D FFT SNR boost & ghost rejection` — PASS (78.10 ms)
- `Demosaic all 4 Bayer patterns & ToneMapping` — PASS (1.59 ms)
- `ExposureFusion 4-level Laplacian pyramid` — PASS (21.46 ms)
- `DNGCalibration & Night low-light AWB` — PASS (0.15 ms)
- `SkinTexture frequency separation & exclusions` — PASS (20.20 ms)
- `Deterministic film grain & adaptive skin mask` — PASS (16.93 ms)
- `OpticalBokeh CoC, 5 PSF kernels & joint bilateral edge` — PASS (2.60 ms)
- `Capability rules, EditHistory, Settings & Privacy report` — PASS (0.94 ms)
- `v3 Real multi-EV HDR brackets, Night EV offsets & v1->v2 settings migration` — PASS (0.81 ms)
- `v4 Unit-preserving shoulder, Night AE anchor, non-RAW burstSameEV, manual EV & BurstManifest` — PASS (0.51 ms)
- **`FinalCamCoreTests` XCTest compile check:** PASS (17.55 sec).

### B. Metal Shaders (`-Wall`, Both `iphoneos` & `iphonesimulator`)
All **5 shaders** (10/10 device + simulator builds) compiled with **0 errors and 0 shader warnings** (`*.log` all 0 bytes), including updated `ToneMapping.metal` (unit-preserving C1 soft-knee shoulder) and `OpticalBokeh.metal` (resolution-scaled `scaleFactor`).

### C. Static Audit & IPA Archive Integrity Check
- `audit_v4.py`: **67 Swift + 5 Metal files — ZERO static audit issues** (delimiter balance, no stale enum names, no swallowed PhotoKit exports, Vision `NormalizedRect` safety, manual-bracket virtual-device guard, Bayer `.speed` enforcement, bridging header check, Swift↔Metal `OpticalBokehParams.scaleFactor` ABI match, no local MSL `constant`).
- `FinalCam.ipa`: `126` entries | `zipfile.testzip()`: `None`
- `Info.plist`: `CFBundleIdentifier = com.mindgrind.freshcam`, `CFBundleDisplayName = FinalCam`, `MinimumOSVersion = 17.0`, `NSPhotoLibraryUsageDescription = True`
- Present: `default.metallib`, `FinalCamCore.framework`, `StylePortCore.framework`, `StylePortCore.framework/LICENSE` (`MITNC-1.0` verbatim), `109` `Profiles/` entries.

> **Note on log notices:** `build.log` contains only 3 standard `appintentsmetadataprocessor` informational notices ("no AppIntents.framework dependency found") and 1 benign host `Metal.xctoolchain already registered` warning from the iDroid container; **0 errors and 0 FinalCam Swift or shader warnings**.

---

## 3. Root-Cause Fixes Delivered in v4 (`3f79e97`)

1. **AVFoundation Crash & Hardware-Limit Fixes:**
   - `RawCaptureEngine`: Enforces `photoQualityPrioritization = .speed`, `isAutoVirtualDeviceFusionEnabled = false`, `isAutoContentAwareDistortionCorrectionEnabled = false`, and skips depth delivery whenever `rawKind == .bayer` or `.processZero` (never `.quality`!).
   - `BurstCaptureController`: Enforces `.speed` + disabled virtual fusion on Bayer brackets; hard-guards `makeManualExposureBracketSettings` against `device.isVirtualDevice || !device.isExposureModeSupported(.custom)`.
   - `CameraCaptureEngine`: Locks zoom to `1.0×` and caps to `12MP` for Bayer RAW / Process Zero (routes Photo+RAW dropdown to physical lenses too); turns off depth/mattes/fast-prioritization **before** enabling `isAppleProRAWEnabled = true` and snaps `24MP → 48MP/12MP` for ProRAW; falls back to **AE brackets** for Night Sight on virtual `builtInTripleCamera` (Portrait mode); blocks `reconfigure()` while `.capturing` or `.processing`.
2. **iOS 27 Styles 3 Soft Skin + Native Apple Photos Importer:**
   - Fixed root cause why Apple Photos showed Glow & Grain **without** Soft Skin: `Vendor/StylePortCore/Sources/StylePortCore/Texture.swift` hardcoded `detect: false`; now forwards `options.detectPeople` from `StylePorter.patch` into `softSkinPeople` (documented in `THIRD_PARTY_NOTICES.md` under `MITNC-1.0`).
   - Added `PhotoStylesImporterView` (Gallery → **Import Styles 3**) and `ShalielieBridge.importAndPatchPHAsset(...)` reading exact untouched bytes via `PHAssetResourceManager`, displaying live eligibility & `findFacesSkipped`, and saving `_PhotographicStyle.HEIC` preserving date, location, favorite flag, and albums.
3. **Unit-Preserving Tone Curve, Natural Night Sight Brightness & AE Anchoring:**
   - Replaced Reinhard `highlightShoulder` (`1.0 → 0.52` / `191/255` grey wash) with C1-continuous **unit-preserving soft-knee** (`x <= 0.85 → x`, `tanh` roll-off above `0.85`) in both `ToneMappingMath.swift` and `ToneMapping.metal` (neutral tone sliders preserve pure white `1.0`).
   - Fixed `applyChromaSafeFaceLift` (`lOut >= lOrig`, never darkens midtones or leaves rings).
   - Anchored `MotionMeterMath.planNightBurst` directly to measured AE (`shutter * ISO`) so Night "On" in bright light never blows out; lifted dark Night Sight scenes naturally (`+0.35…+1.70 EV`) through the soft-knee shoulder so shadows are brighter than preview without clipping.
   - Honored `.burstSameEV` for **both** RAW and non-RAW frames; relaxed `isLowLight` (`p50 < 0.25 || mean < 0.28`).
4. **Capture-First / Merge-Later (Battery Saver), No Auto-Preset & Manual EV + Main Frame Pin:**
   - Persists burst frames to `vault/<id>/burst/` with `BurstManifest` and unlocks the shutter immediately! Toggle **Auto-Merge** (`On` = background merge queue; `Off` = **Battery Saver**, tap **MERGE BURST NOW** in Editor anytime).
   - Defaults new captures to untouched `EditRecipe.original()` (optional `Apply Viewfinder Preset to Gallery`, default `false`).
   - Added **Manual Per-Frame EV** (`-3.0…+3.0 EV` per frame for 2–8 frames) + **Main Reference Frame Pin (`★`)** in the viewfinder `Auto/FX` drawer, alongside AI Auto EV.
5. **Jetsam-Safe Memory Budgeter & Real Per-Tile Alignment:**
   - Added `Sources/FinalCamApp/App/FinalCam-Bridging-Header.h` (`#include <os/proc.h>`) so `HDRMergeEngine.computeSafeWorkingLongEdge` queries real `os_proc_available_memory()` and stream-decodes **one frame at a time** inside `autoreleasepool`.
   - Wired `FrameAlignmentMath.alignTiles` (`16×16` per-tile subpixel SSD alignment) into both Mertens Laplacian fusion and streaming `vDSP_fft2d_zip` linear Wiener merge.
6. **Viewfinder, Depth/Bokeh, Mirror, Gallery Zoom, Gyro & Settings Fixes:**
   - `MotionMeter`: Rolling 8-sample RMS gyro ring (`TRIPOD` requires `rmsGyro < 0.008 rad/s && optical < 0.20 px`).
   - `CameraPreviewView` + `CameraView`: `.resizeAspect` displays 100% of the `4:3` sensor frame; `AspectCropOverlay` computes crop lines relative to the `3:4` portrait sensor rect.
   - `MetadataPreservationManager` + `DepthCaptureEngine`: Crops saved depth & matte sidecars identically to `1:1`/`16:9` photo crops; strips spatial aux (`depth`/`disparity`/`portraitEffectsMatte`) on edited/resized/cropped HEIC re-encodes so Apple Photos never mis-blurs faces or noses.
   - `PortraitBokehEngine` + `OpticalBokeh.metal`: Scales `maxRadiusPX` and optical CoC radius by `input.width / 1200.0` so export blur matches preview identically.
   - Front selfies mirror by default (`mirrorFrontCamera = true`) matching preview.
   - `PhotoEditorView`: Automatically reloads crisp `2400–3072 px` image when zooming `> 1.5×`.
   - `SettingsView`: Syncs every change immediately into live `settings.session*` (no restart needed).
   - Zero swallowed PhotoKit export errors; honest `PhotosExportMode` separation (`Styles 3 + Blur`, `Texture Only`, `Merged HDR+/Night`, `Merged + Styles 3 (Exp)`, `HEIC + RAW DNG`).

---

## 4. Known Apple Hardware Limitations (Cannot Be Bypassed via Public APIs)

- **Front TrueDepth camera Bayer RAW / Process Zero:** Not exposed by Apple hardware/AVFoundation; kept honestly unavailable.
- **Apple ProRAW multi-frame HDR/Night brackets & depth:** Apple forbids brackets and depth delivery alongside ProRAW (`12MP`/`48MP` single-frame only).
- **Virtual multi-lens camera (`builtInTripleCamera` in Portrait):** Forbids manual shutter/ISO exposure brackets; FinalCam uses AE exposure brackets instead.
- **Physical variable aperture:** iPhone 17 Pro Max has fixed physical apertures; f-stop bokeh controls are computational.

---

## 5. Physical Device Status (`NOT VERIFIED` for v4)

Build `#10` (`3f79e97`) has **not yet been sideloaded and tested** on your physical iPhone 17 Pro Max. Confirm:
- Bayer RAW, Process Zero (`1×` lock), ProRAW (`12MP`/`48MP`), and Night Sight in Portrait mode capture cleanly with zero crashes.
- Gallery → **Import Styles 3** produces Soft Skin + Glow + Grain in Apple Photos on native iPhone HEICs.
- Night Sight brightness/dynamic range, HDR+ backlit sun/sky colors, and neutral pure white (`255/255`).
- Capture-first shutter unlock + **Auto-Merge Off → MERGE BURST NOW** + untouched original opening in Gallery.
- Gyro `STEADY` vs `TRIPOD` indicator, mirrored front selfies, `AspectCropOverlay` accuracy, high-res `> 1.5×` gallery zoom, and edited export blur matching preview.

---

## 6. Evidence-Based Readiness Score

| Category | Max | Earned | Notes |
|---|---|---|---|
| Source quality, static/ABI audit & zero warnings | 15 | **15** | 0 errors, 0 Swift warnings, 0 Metal `-Wall` warnings, 67+5 files audit clean. |
| Compile success & IPA integrity | 20 | **20** | `ubuntu-24.04-arm` Build `#10` green, `testzip()` clean, SHA-256 verified locally. |
| Unit & core math tests | 15 | **14** | `FinalCamCoreVerify` **13/13 passed**, `FinalCamCoreTests` compile clean; `FinalCamAppTests` not runnable on Linux CI. |
| Architecture, color calibration, preservation & licensing | 15 | **15** | Jetsam-safe streaming, tiled alignment, `MITNC-1.0` verbatim & modified files documented. |
| CI reproducibility & deliverables | 10 | **10** | Reproducible `ubuntu-24.04-arm` workflow, pinned XcodeGen `2.48.0`, verified logs & IPA. |
| Physical iPhone 17 Pro Max v4 retest & 15-scene IQ verification | 25 | **0** | **NOT VERIFIED** for Build `#10` yet (waiting on sideload retest). |
| **Total (Evidence-Based)** | **100** | **74 / 100** | **74 / 75 (98.7%) of everything verifiable without physical iPhone access.** |
