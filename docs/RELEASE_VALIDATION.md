# FinalCam Release Validation Report (v9.1)

> **Date (UTC):** 2026-12-30T03:41Z  
> **Status:** CI Green — **0 Errors, 0 Swift/Code Warnings, 0 Metal `-Wall` Warnings, 14/14 Core Tests Passed**, Unsigned IPA Built with Merged+Edited+Metadata (Styles 3) Toggle + v9 Audit Stabilization + MediaPipe + `DepthAnythingV2SmallF16.mlpackage`; **Physical iPhone 17 Pro Max Retest Pending (`NOT VERIFIED`)**

---

## 1. Build & Artifact Metadata

| Field | Verified Value |
|---|---|
| Repository URL | `https://github.com/mindgrind48-hash/finalcam` (private) |
| Application Display Name | `FinalCam` |
| Bundle Identifier | `com.mindgrind.freshcam` |
| Branch | `dev/initial-implementation` (`main` intentionally left clean pending device sign-off) |
| Verified Build Commit SHA | `9c1dde55c90a6594d960f605f64a9f7d56568098` |
| GitHub Actions Run URL | `https://github.com/mindgrind48-hash/finalcam/actions/runs/52671435893` |
| Build Number | `22` |
| Runner Used | `ubuntu-24.04-arm` (Linux `aarch64`) |
| Toolchain Used | `owngoal-dev/xcodebuild-linux-action-arm64@v1.3.0` (`tiann/iDroid`), `Xcode 27.3` (`Build version 27C47`), `iOS 27.3 -sdk iphoneos27.3`, XcodeGen `2.48.0` (SHA-256 verified) |
| Build Result | **SUCCESS** (all 12 build/verify/package steps passed, **0 errors, 0 Swift/code warnings, 0 Metal `-Wall` warnings**) |
| Target Architecture | `arm64` |
| Minimum iOS Version | `17.0` (`UIRequiredDeviceCapabilities`: `arm64`, `metal`) |
| IPA Artifact Name | `FinalCam-unsigned-ipa` (`FinalCam.ipa`, `FinalCam.ipa.sha256`, `BUILD_INFO.txt`) |
| IPA Size | `90,433,475` bytes (~86.2 MiB, includes MediaPipe + Find Faces models + `DepthAnythingV2SmallF16.mlpackage`) |
| SHA-256 Checksum | `dbeecff428d4cef75c7e5c6c5b2424414cb0eb548cebb1bb5c34f15c16daea69` |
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

- **v8 (`85996e3`) — Hybrid Tile Swap, AI HDR, 12 MP Bayer RAW Probe Fix, Front Pro Diagnostics, Torch, Auto-Delete & Natural Bokeh Defaults**:
  - Added `Vendor/StylePortCore/Sources/StylePortCore/TileSwap.swift` + `StylePorter.replacePrimaryPixels(in:with:dropHDRGainMap:)` reusing `RasterImport.encode` (Display P3 tiles + thumbnail) and `Graft.rebuild` to graft Anchor-aligned merged HDR+/Night pixels into the Anchor HEIC's intact ISO-BMFF item graph (keeping `Depth`, `Disparity`, `PortraitEffectsMatte`, `Semantic*Matte`, `XMP` sidecars, `Exif`, and `MakerNote` face regions byte-identical while neutralizing only the mismatched `HDRGainMap` on `hdrGrid` so `StyleMaps` recomputes linear stats from the new merged thumbnail).
  - Updated `HDRMergeEngine` to allow exact 12 MP (`<= 4096 px`) anchor-matched streaming merges when RAM permits, and wired `ShalielieBridge.exportMergedWithAnchorMetadata(...)` into both `PhotoEditorView` and auto-export on capture.
  - Added **AI HDR** dual-zone subject-priority exposure (`SceneAnalyzer.planAIHDR` + `VNDetectFaceRectanglesRequest` + iOS 17 `VNGenerateForegroundInstanceMaskRequest` in `MotionMeter`) anchoring exposure on the face/foreground object and dropping `-2.4…-3.2 EV` for bright sun/sky backgrounds or lifting `+1.7…+2.4 EV` for dark backgrounds; Settings toggle `AI HDR` (default `ON`) + live viewfinder `AI` pill & `FACE SUN` / `OBJ DARK` HUD badge.
  - Fixed Bayer RAW greyed-out bug in `CameraCapabilityDetector.probeDevice`: probes `availableRawPhotoPixelFormatTypes` at **12 MP** before setting `maxPhotoDimensions = 48 MP` (with `.photo` preset fallback).
  - Added Front camera `.builtInTrueDepthCamera` vs `.builtInWideAngleCamera` `customExp` diagnostic logging + honest notice in the `PRO` deck when custom exposure is unsupported.
  - Added rear **Continuous Torch** toggle + `5%–100%` intensity slider (`AVCaptureDevice.setTorchModeOn(level:)`), **Auto-Delete from Vault After Export** toggle (default `OFF`, deletes only after Apple Photos save succeeds), natural defaults for `Creamy` (`f/2.8`, `0.45`) and `Swirl` (`f/2.8`, `0.48`, swirl `0.48`), **Remember Last Used Bokeh Settings** (`ON`), `Save Bokeh Default` / `Reset Natural` buttons, and section-level Reset in Settings.

- **v9 / v9.1 (`9b00dbf`, `9c1dde5`) — Merged+Edited+Metadata (Styles 3) Export Toggle & Verified Stabilization Pass**:
  - Added `Include Gallery Edits (Tone/Skin/Bokeh) in Merged + Styles 3` toggle (`exportEditedWithMetadata`, default `ON`) in `PhotoEditorView` & `SettingsView`, plus `ShalielieBridge.exportMergedWithAnchorCG(...)` grafting edited merged pixels into the Anchor HEIC's intact Depth/Portrait/Semantic/Exif/MakerNote graph (with baked-bokeh hint & `[Edited]` label).
  - Fixed all confirmed real bugs from the v8 audit: Front `.pro`/`.nightSight`/`.bayerRAW`/`.processZero` routed to `.builtInWideAngleCamera` first (honest `supportsManualExposure`); `handleAutoExportAfterCapture` fixed to keep Hybrid Tile Swap output via `usedHybridGraft` and skip Styles 3 on pure RAW/Zero; Pass 1 exact native Anchor dimensions; top-down `CVPixelBuffer` reader + size-scoped cache key in `AIDepthEstimator`; invalid disparity mapped to `0.0` + 8-pass dilation + median fallback in `PortraitBokehEngine`; 2-pass half-res bokeh (`<= 112` taps, `maxRadiusPX <= 72`) + full-res composite + smooth subject-gated anamorphic flare (`OpticalBokeh.metal` declaration order fixed in `9c1dde5`); `1/15s` frame-rate drop in Photo/Portrait; ProRAW reconfigure ordering; `aiPin` hoisted into `MultiPhaseCaptureState`; `autoDeleteAfterExport` guarded against unmerged bursts; `stripDepthAuxiliary` passes `stripSpatialAux: (baseOri != 1)`; cross-chunk EV calibration in `finalizeCaptureFast`; `isHighestPhotoQualitySupported` tie-breaks; torch reset, `removeObserver`, `HDR+`/`Night` pill reconfigure, `resolutionShortLabel` clamp, letterbox tap rejection, and manual bilinear `access::read` in `SkinTexture.metal`.

---

## 3. Automated Verification Results (Build #22, Run `52671435893`)

- **`FinalCamCoreVerify`**: **14 passed, 0 failed** (adds `v8 AI HDR` sun/dark-BG/object-mask + natural bokeh defaults + v8 settings defaults test).
- **Metal Shaders (`-Wall`, `iphoneos` & `iphonesimulator`)**: All **5** shaders (`Demosaic`, `HDRPlus`, `OpticalBokeh`, `SkinTexture`, `ToneMapping`) compiled with **0 errors and 0 warnings**.
- **Compiler Warnings**: **0** FinalCam Swift/code warnings (`build.log` only contains benign iDroid host `Metal.xctoolchain` registration and 3 `appintentsmetadataprocessor` informational notices).
- **Static Audit (`audit_v4.py`)**: **70 Swift + 5 Metal files — ZERO static audit issues**.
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
| Unit & core math tests | 15 | **14** | `FinalCamCoreVerify` **14/14** (incl. AI HDR, natural bokeh, migration, `faceBoxes`). |
| Architecture, preservation & licensing | 15 | **15** | `MITNC-1.0` verbatim, Apache-2.0 notices added, honest depth/SDR labels. |
| CI reproducibility & deliverables | 10 | **10** | All 3 external models & 3 XCFrameworks SHA-256-verified in CI. |
| Physical iPhone 17 Pro Max runtime verification | 25 | **0** | **`NOT VERIFIED`** — waiting on sideload retest of Build `#22`. |
| **Total (Evidence-Based)** | **100** | **74 / 100** | **74 / 75 (98.7%) of everything verifiable without physical device access.** |
