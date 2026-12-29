# FinalCam Release Validation Report (v7)

> **Date (UTC):** 2026-12-29T23:55Z  
> **Status:** CI Green — **0 Errors, 0 Swift/Code Warnings, 0 Metal `-Wall` Warnings, 13/13 Core Tests Passed**, Unsigned IPA Built with MediaPipe + `DepthAnythingV2SmallF16.mlpackage`; **Physical iPhone 17 Pro Max Retest Pending (`NOT VERIFIED`)**

---

## 1. Build & Artifact Metadata

| Field | Verified Value |
|---|---|
| Repository URL | `https://github.com/mindgrind48-hash/finalcam` (private) |
| Application Display Name | `FinalCam` |
| Bundle Identifier | `com.mindgrind.freshcam` |
| Branch | `dev/initial-implementation` (`main` intentionally left clean pending device sign-off) |
| Verified Build Commit SHA | `c6ea1d69e91c2dfeb8264efad760acbf76863e45` |
| GitHub Actions Run URL | `https://github.com/mindgrind48-hash/finalcam/actions/runs/52639011878` |
| Build Number | `19` |
| Runner Used | `ubuntu-24.04-arm` (Linux `aarch64`) |
| Toolchain Used | `owngoal-dev/xcodebuild-linux-action-arm64@v1.3.0` (`tiann/iDroid`), `Xcode 27.3` (`Build version 27C47`), `iOS 27.3 -sdk iphoneos27.3`, XcodeGen `2.48.0` (SHA-256 verified) |
| Build Result | **SUCCESS** (all 12 build/verify/package steps passed, **0 errors, 0 Swift/code warnings, 0 Metal `-Wall` warnings**) |
| Target Architecture | `arm64` |
| Minimum iOS Version | `17.0` (`UIRequiredDeviceCapabilities`: `arm64`, `metal`) |
| IPA Artifact Name | `FinalCam-unsigned-ipa` (`FinalCam.ipa`, `FinalCam.ipa.sha256`, `BUILD_INFO.txt`) |
| IPA Size | `90,358,016` bytes (~86.2 MiB, includes MediaPipe + Find Faces models + `DepthAnythingV2SmallF16.mlpackage`) |
| SHA-256 Checksum | `70bf6c4eabf85cfdfeddb5a51887f7c7758b9ccf832524348e2fcfb718eefa33` |
| Signing Status | **UNSIGNED** — requires signing via AltStore, SideStore, Sideloadly, or Xcode before installing |

---

## 2. What Changed from v4 (`3f79e97`) → v7 (`c6ea1d6`)

- **v5 / v5.1 (`95b1f1b`, `8fa8cbd`)**: Added Pro mode (`AUTO AE` + manual Shutter/ISO/Focus/WB up to hardware `maxISO`/`maxExposureDuration`), iPhone 17 Pro Max (`440 × 956 pt`) unobstructed upper-deck UI, master `Tone` and `Skin & Texture` toggles (default OFF), and Front TrueDepth minimal-processing `Zero` mode.
- **v6 (`81e5ed2`)**: Fixed fatal `needAnchor == false` shutter bug (ProRAW, Zero, Bayer RAW, Pro manual), tap-to-focus AF/AE reset (`subjectAreaDidChangeNotification`), Pro lens-switch persistence, Auto-Merge overwrite back to `UNMERGED`, 90°-sideways aux/gain-map stripping, `LiveFX` lock, linear mattes, continuous tone shoulder + perceptual S-curve contrast, hue-preserving proxy skin smoothing, DNG tone preview + EXIF EV calibration, EV `-` crash, `.inputPriority` frame-rate drop (`1/10s`), front Pro fallback, dynamic aspect ratio, live mirror front, `.configuring` in `isBusy`, and flip button disable during capture.
- **v6.1 / v6.1.1 (`797a142`, `3b1ed73`)**:
  - Restored unmodified upstream `MediaPipeFaces.swift` from `nathanatgit/Shalielie` (`0.7.5-swift`, commit `657e4ea`); kept our `detectPeople` forwarding in `StylePorter.swift` and `Texture.swift` (the only diffs vs upstream).
  - Linked prebuilt `MediaPipeTasksVision`, `MediaPipeTasksCommon`, and `MediaPipeTaskGraphs_library.xcframework` (`google-ai-edge/mediapipe` @ `f329091f2f20a9143209897d7081e629421b9c9a`, Apache-2.0) and bundled SHA-256-verified `face_landmarker.task` (`3,758,596` B) & `selfie_multiclass_256x256.tflite` (`16,371,837` B) inside `StylePortCore.framework/Models/`.
  - Surfaced `outcome.textureSummary`, `estimatedPeople`, `findFacesSkipped`, and ImageIO `hasSkinMatte`/`hasPortraitMatte` checks in Editor, Importer, and Diagnostics.
  - Fixed `NSLock.withLock` Swift 6 concurrency warning in `CameraCaptureEngine.swift`.
- **v6.2 / v6.2.1 (`1d383c2`, `278cdb6`)**:
  - Added `settings.embeddedThumbnailPhotoFormat` (`.hevc`, `416×416` max bounding box) in `RawCaptureEngine` and `BurstCaptureController` so FinalCam's native Photo/Portrait HEICs carry a real `thmb` item (`hvcC`/`ispe`/`pixi`) and enter `StylePorter`'s direct `photo-graph` path without SDR wrapping.
  - Added `wantDepth` for `.pro` (Front TrueDepth gets depth/mattes when supported; single rear lenses remain safely off).
  - Diagnosed exact `.unsupported` HEIC reason in `ShalielieBridge`, and auto-wrapped ineligible HEICs via `RasterImport` when Find Faces is enabled (with honest `[SDR wrap]` / `no HDR/depth in Photos` status label).
  - Fixed unpacked XCFramework path (`MediaPipeTaskGraphs_library.xcframework`).
- **v7 (`c6ea1d6`) — Combined Claude + Gemini Optical Bokeh & Depth**:
  - Added `bestDepthFormat(for:)` and `bestDepthDataFormat(for:)` (`DepthFloat16` / `DisparityFloat16` max width) in `CameraCapabilityDetector` and wired `activeDepthDataFormat` + `supportedVideoZoomRangesForDepthDataDelivery` logging (`print` + `CameraDiagnostics`) in `CameraCaptureEngine`.
  - Added `AIDepthEstimator.swift` bundling Apache-2.0 `DepthAnythingV2SmallF16.mlpackage` (`Manifest.json` `617` B, `model.mlmodel` `399,433` B, `weight.bin` `49,419,072` B, SHA-256 verified) with cached `CIContext`, `w*h >= 100` guard, and on-device compiled `.mlmodelc` disk cache in `Caches/`, tagged `DepthSourceType.estimatedNeural`.
  - Expanded `OpticalBokehProfile` from 5 → **8 trademark-free profiles**: `Classic`, `Creamy`, `Swirl`, `Wide`, `Triangle`, `Oval`, `Flare`, and `Mirror` (hollow annular mirror-lens ring).
  - Added `applyBokehStyle(_:)` + **8 real optical controls** (`Virtual Lens 24–85 mm`, `Focus Range`, `Highlight Boost`, `Bokeh Rim`, `Swirl`, `Cat-eye`, `Colour Fringe`, `Flare`), updated `OpticalBokeh.metal` (48–200 Golden-Angle taps, `scaleFactor` after `pow`, `nearFocus` subject gate, radial cat-eye/swirl squeeze, horizontal blue flare streak, hollow mirror ring `profile == 7u`).

---

## 3. Automated Verification Results (Build #19, Run `52639011878`)

- **`FinalCamCoreVerify`**: **13 passed, 0 failed** (including all 8 `OpticalBokehProfile` PSF sums, `applyBokehStyle`, legacy `EditRecipe` JSON migration, and `BurstManifest.faceBoxes` round-trip).
- **Metal Shaders (`-Wall`, `iphoneos` & `iphonesimulator`)**: All **5** shaders (`Demosaic`, `HDRPlus`, `OpticalBokeh`, `SkinTexture`, `ToneMapping`) compiled with **0 errors and 0 warnings**.
- **Compiler Warnings**: **0** FinalCam Swift/code warnings (`build.log` only contains benign iDroid host `Metal.xctoolchain` registration and 3 `appintentsmetadataprocessor` informational notices).
- **Static Audit (`audit_v4.py`)**: **69 Swift + 5 Metal files — ZERO static audit issues**.
- **Bundled Third-Party Models & Notices Verified in CI**:
  - `StylePortCore.framework/LICENSE` (`MITNC-1.0` verbatim)
  - `StylePortCore.framework/StylePortCore` (linked `MPPFaceLandmarker` & `MPPImageSegmenter`)
  - `StylePortCore.framework/Models/face_landmarker.task` (`3,758,596` B, SHA-256 `OK`)
  - `StylePortCore.framework/Models/selfie_multiclass_256x256.tflite` (`16,371,837` B, SHA-256 `OK`)
  - `DepthAnythingV2SmallF16.mlpackage/{Manifest.json, Data/com.apple.CoreML/model.mlmodel, Data/com.apple.CoreML/weights/weight.bin}` (`49,419,072` B, SHA-256 `OK`)

---

## 4. Known Limitations & Items NOT Verified Without Physical iPhone 17 Pro Max

1. **Exact `supportedVideoZoomRangesForDepthDataDelivery` for `0.5×`, `1×`, and `4×`**: Only available at runtime on your physical iPhone 17 Pro Max (now logged inside FinalCam's Diagnostics screen when opening Portrait mode on each lens).
2. **`DepthAnythingV2SmallF16.mlpackage` on-device compilation & latency**: Bundle integrity is verified in CI; first-run `MLModel.compileModel(at:)` speed, memory use, and output orientation/quality on iOS 27.3 must be verified on-device.
3. **MediaPipe Soft Skin in Apple Photos (`iOS 27`)**:
   - Upstream `Texture.swift:327` explicitly skips Find Faces on mirrored front selfies carrying an `imir` box (`"the picture is mirrored"`).
   - Third-party `AVCapturePhotoOutput` HEICs lack native Camera.app `stylesItem`, so they go through `photoGraph` donor injection (unlike untouched native Camera.app photos which use `addTexture`).
   - Physical iPhone verification of `Styles 3` Soft Skin + Glow + Grain + Blur is **`NOT VERIFIED`**.
4. **Hardware/API limits**: Fixed physical apertures (computational f-stop only), no Bayer RAW on Front TrueDepth (Zero uses min-proc HEIC), no depth/brackets with ProRAW or Bayer RAW, no depth on single rear physical lenses in `HDR+`/`Night`/`Pro`.
5. **Claude #7 (full-resolution overlapping-tile HDR+/Night merge & skin/tone rendering)**: Proposed as a written plan only; **not implemented** yet pending approval.

---

## 5. Evidence-Based Readiness Score

| Category | Max | Earned | Notes |
|---|---|---|---|
| Source quality, static audit & zero warnings | 15 | **15** | 0 errors, 0 Swift warnings, 0 Metal `-Wall` warnings. |
| Compile success & IPA integrity | 20 | **20** | Build `#19` green on `ubuntu-24.04-arm`, MediaPipe + Depth Anything V2 verified. |
| Unit & core math tests | 15 | **14** | `FinalCamCoreVerify` **13/13** (8 bokeh profiles + migration + `faceBoxes`). |
| Architecture, preservation & licensing | 15 | **15** | `MITNC-1.0` verbatim, Apache-2.0 notices added, honest depth/SDR labels. |
| CI reproducibility & deliverables | 10 | **10** | All 3 external models & 3 XCFrameworks SHA-256-verified in CI. |
| Physical iPhone 17 Pro Max runtime verification | 25 | **0** | **`NOT VERIFIED`** — waiting on sideload retest of Build `#19`. |
| **Total (Evidence-Based)** | **100** | **74 / 100** | **74 / 75 (98.7%) of everything verifiable without physical device access.** |
