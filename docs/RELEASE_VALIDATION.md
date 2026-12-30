# FinalCam Release Validation Report (v12)

> **Date (UTC):** 2026-12-30T05:13Z  
> **Status:** CI Green — **0 Errors, 0 FinalCam/StylePortCore Swift Warnings, 0 Metal `-Wall` Warnings, 17/17 Core Tests Passed**, Unsigned IPA Built (**v11/v11.1** calibrated multifocal bokeh, 8× 200 mm Portrait + AI depth fallback, 3 Save buttons, plain-English `ⓘ` help + **v12** stabilization & 7-pyramid `-40%` VRAM fused Laplacian + `tmap` neutralization + MediaPipe + `DepthAnythingV2SmallF16.mlpackage`); **Physical iPhone 17 Pro Max Retest Pending (`NOT VERIFIED`)**

---

## 1. Build & Artifact Metadata

| Field | Verified Value |
|---|---|
| Repository URL | `https://github.com/mindgrind48-hash/finalcam` (private) |
| Application Display Name | `FinalCam` |
| Bundle Identifier | `com.mindgrind.freshcam` |
| Branch | `dev/initial-implementation` (`main` intentionally left clean pending device sign-off) |
| Verified Build Commit SHA | `9226640038d4b2ca2f6e3e17d79efe4d68174996` |
| GitHub Actions Run URL | `https://github.com/mindgrind48-hash/finalcam/actions/runs/52683844305` |
| Build Number | `26` |
| Build Duration | `8m38s` (`2026-12-30T05:04:56Z` → `05:13:34Z`) |
| Runner Used | `ubuntu-24.04-arm` (Linux `aarch64`) |
| Toolchain Used | `owngoal-dev/xcodebuild-linux-action-arm64@v1.3.0` (`tiann/iDroid`), `Xcode 27.3` (`Build version 27C47`), `iOS 27.3 -sdk iphoneos27.3`, XcodeGen `2.48.0` (SHA-256 verified) |
| Build Result | **SUCCESS** (all 12 build/verify/package steps passed, **0 errors, 0 FinalCam/StylePortCore Swift warnings, 0 Metal `-Wall` warnings**) |
| Target Architecture | `arm64` (`Mach-O 64-bit arm64 executable`, `magic=0xfeedfacf`, `cputype=0x0100000c`, `4,901,632` B) |
| Minimum iOS Version | `17.0` (`UIRequiredDeviceCapabilities`: `arm64`, `metal`) |
| IPA Artifact Name | `FinalCam-unsigned-ipa` (`FinalCam.ipa`, `FinalCam.ipa.sha256`, `BUILD_INFO.txt`) |
| IPA Size | `90,612,349` bytes (~86.4 MiB, `testzip(): None`, 137 entries) |
| SHA-256 Checksum | `d5bad3ea7be806b799b680057ba5849eafd71c56f9e01815168f6dda14c7e5b4` (matches `FinalCam.ipa.sha256`) |
| Signing Status | **UNSIGNED** — requires signing via AltStore, SideStore, Sideloadly, or Xcode before installing |

---

## 2. Recent Build History (`dev/initial-implementation`)

| Build | Commit | Run ID | Result | Summary |
|---|---|---|---|---|
| **#23** | `8cf91b2` | `52677443336` | **SUCCESS** (`7m48s`) | **v10:** HDR Enhanced (12 MP 16-bit linear float luminance-only 6-level Laplacian, ranked `#1–#5` selector + `i` guide) + 6 Run #22 bug fixes (`15/15`, `90,520,119` B). |
| **#24** | `aa44b26` | `52679363620` | FAILED (exit 65) | **v11:** Swift `supportedVideoZoomRangesForDepthDataDelivery` is `[ClosedRange<CGFloat>]` (not `.minZoomFactor`/`.maxZoomFactor`). |
| **#25** | `c37699b` | `52680652625` | **SUCCESS** (`7m30s`) | **v11.1:** Fixed `.lowerBound`/`.upperBound` (`16/16`, `50mm f/2.4 = 7.59 px | 85mm f/2.2 = 26.40 px`). |
| **#26** | `9226640` | `52683844305` | **SUCCESS** (`8m38s`) | **v12:** All audited fixes + 7-pyramid `-40%` VRAM fused Laplacian + `tmap` neutralization + Soft Skin v2 reporting (`17/17`, `90,612,349` B). |

---

## 3. Summary of Changes from v10 (`8cf91b2`) → v12 (`9226640`)

### v11 / v11.1 (`aa44b26` → `c37699b`, Build `#25` green)
- **Calibrated Multifocal Optical Bokeh (`OpticalBokeh.metal`, `OpticalBokehMath.swift`, `EditRecipe.swift`):**
  - Fixed 8.7× CoC explosion (`145000.0f` → `20000.0f`), producing calibrated optical falloff at 1200 px (`S=1.5m, z=8.0m`): **`50mm f/2.4 = 7.59 px | 85mm f/2.2 = 26.40 px`**.
  - Added CoC-faded `centerW` (`mix(0.12f, 0.0f, smoothstep(1.0f, 4.5f, coc))`) to eliminate sharp double-image ghost bleed in heavy blur and hollow Mirror rings.
  - Replaced `pow(max(0.0f, luma - 0.55f) / 0.45f, 2.0f)` with NaN-safe `hNorm * hNorm` specular orb boost (`luma > 0.55f`).
  - Calibrated Mirror (`profile == 7u`) hollow ring (`smoothstep(0.45f, 0.65f, d)`, `0.06f` floor, `1.0f - smoothstep(0.84f, 1.0f, d)`).
  - Added `OpticalBokehProfile.defaultOpticalPreset` for all 8 trademark-free styles (`Classic`, `Creamy`, `Swirl`, `Wide`, `Triangle`, `Oval`, `Flare`, `Mirror`), `applyBokehStylePreset(_:)`, multifocal chips (`24–200 mm`), and Reset Style Defaults.
- **Auto Face-Lock Focus (`hasCustomFocusPoint`)** + **8× (200 mm) Portrait** with Apple `supportedVideoZoomRangesForDepthDataDelivery` (`.lowerBound`/`.upperBound`) guard disabling depth delivery inside `beginConfiguration()`/`commitConfiguration()` before zooming to `8×`, falling back seamlessly to `VNGenerateForegroundInstanceMaskRequest` / `AIDepthEstimator` (`1.0m–8.0m` range).
- **Photo Editor & Help UX:** Added 3 clear Save buttons (`Original + Portrait/Styles 3`, `Merged + Portrait/Styles 3`, `Merged Only Clean`) and reusable plain-English `InfoHelpButton.swift` (`ⓘ`) across Camera, Editor, Settings, and Styles 3 Importer.

### v12 (`9226640`, Build `#26` green) — Line-by-Line Audit Fixes
1. **ProRAW manual priority & AE recovery (`RawCaptureEngine.swift`, `CameraCaptureEngine.swift`):** Uses `.balanced` (instead of `.speed`) on manual Apple ProRAW (`output.maxPhotoQualityPrioritization` for auto ProRAW), keeps `.speed` for Bayer/Zero, checks `rescueUseBayer` on `dualRescuePending`, and guarantees `restoreAutoAE()` on completion, timeout, and catch.
2. **Photo `Auto` HDR/Night depth loss & `Classic` guard (`SettingsModels.swift`, `CameraCaptureEngine.swift`):** Added shared `CaptureMode.resolveEffectiveTopology(...)` so `Photo` only leaves virtual depth topology on explicit `.on` (not `.auto`), and `hdrMethod != .legacyMertens` keeps `Classic` out of `hdrEnhancedActive`.
3. **Front `isProRAWActive` false positive (`CameraCaptureEngine.swift`):** Changed to `self.photoOutput.isAppleProRAWEnabled`.
4. **Neutralize stale ISO 21496-1 `tmap` gain map (`Vendor/StylePortCore/Sources/StylePortCore/TileSwap.swift`):** Added `neutralizeTmapItems(in meta:)` rewriting `"tmap"` `infe` item_type to `"void"` and setting ISO 14496-12 `item_is_hidden` (`flags |= 1`) in place (exact same byte length, zero offset shift) so Apple Photos never applies an unmerged anchor ISO gain map over merged pixels. `Vendor/StylePortCore/LICENSE` untouched.
5. **Oriented semantic masks & `faceBoxes` fallback (`HybridHDREngine.swift`):** Orients masks via linear `CIContext` + `.oriented(forExifOrientation: ori)` matching `hdrLinear` aspect (`192×256` portrait / `256×192` landscape), flips bottom-up bitmap rows to top-down Metal rows, and synthesizes a feathered elliptical face mask from `st.faceBoxes` when `skin == nil`.
6. **Rescued sky chromaticity (`LaplacianExposureFusion.metal`):** Changed `mix(pRGB, max(rRGB, pRGB * 0.85f), blend)` → `mix(pRGB, rRGB, blend)` so blue skies/sunsets keep full natural chromaticity.
7. **`Bayer HDR+` extended-linear highlight ceiling, `faceBoxes` & aspect guard (`HDRMergeEngine.swift`):** Computes `refClipCeiling` / `altClipLimit` from per-frame max so extended-linear `> 1.0` highlights survive, passes `faceBoxes` → `faceMask` into `compressLinearToSDR`, and guards `anchorAlign` with `abs(aRatio - mRatio) <= 0.04`.
8. **7-pyramid fused Laplacian `-40%` VRAM (`LaplacianExposureFusion.metal`, `HybridHDREngine.swift`):** Added `blendLaplacianLevelR16F` kernel (11 pyramids → 7 pyramids, reusing `lNegG` for reconstruction) + `HybridHDREngine.safeWorkingLongEdge`. **HDR Enhanced remains capped at 12 MP** per prior user requirement.
9. **Stop unwanted DNG dumps & wasted Styles 3 work (`CameraCaptureEngine.swift`):** Attaches `exportRAW` only on `.heicAndRAW` or pure RAW captures (`st.hdrEnhancedMethod == nil && ...`), skips `TileSwap` when `originalImageURL` lacks `dimg`, and avoids SDR-wrapping HDR Enhanced previews unless `.styles3ExperimentalMerged`.
10. **Thumbnail source (`PhotoAssetManager.swift`):** Uses `(processedBaseData ?? originalHEICData)` instead of always reading `originalHEICData`.
11. **Full-resolution exports (`PhotoEditorView.swift`):** Unedited `saveMergedWithStyles3` & `saveMergedCleanOnly` use `maxDimension: 8064`; edited uses `HybridHDREngine.safeWorkingLongEdge(requestedMax: 5712)`.
12. **3 Editor UX fixes (`PhotoEditorView.swift`):** `saveMergedCleanOnly` merges pending burst first; `8×` (`>= 180mm`) overrides `virtualFocalLengthMM = 200.0` even with `rememberLastBokehSettings` ON (unless saved recipe was already `>= 180mm`); `.onChange(of: assetManager.assets)` live-syncs completed background merges.
13. **Pinch-to-zoom sync & quick `HDR-E` toggle (`CameraCaptureEngine.swift`, `CameraView.swift`):** `setZoom(_:)` updates `activeRearZoomPreset` & `isEightXUsingAIDepth`; added `HDR Enhanced (12 MP)` toggle in `fxControlsDeck`.
14. **Shader audit (`SkinTexture.metal`, `OpticalBokeh.metal`, `ToneMapping.metal`):** Confirmed `SkinTexture.metal` uses manual bilinear `sampleBilinearR32` (`access::read`). Intentionally **kept** exact horizontal blue-streak computation in `OpticalBokeh.metal` `compositeBokehFullRes` instead of `blurred.rgb - orig.rgb` to avoid bright sky halos leaking onto sharp dark hair edges.
15. **Soft Skin v2 matte reporting (`ShalielieBridge.swift`):** Also detects `semanticskinmattev2` and `semanticpersonmatte` inside patched HEIC bytes (matching `StylePortCore/Texture.swift`).

*(For v4 → v10 history see git log `3f79e97..8cf91b2`.)*

---

## 4. Automated Verification Results (Build #26, Run `52683844305`)

- **`FinalCamCoreVerify`**: **17 passed, 0 failed** (including `v11 Calibrated multifocal bokeh presets, CoC math, 8x zoom guard & hasCustomFocusPoint` printing `50mm f/2.4 = 7.59 px | 85mm f/2.2 = 26.40 px`, and `v12 Auto depth preservation, HDR-E Classic guard & topology routing`).
- **`swift build --build-tests`**: **Build complete! (10.74 sec)**.
- **Metal Shaders (`-Wall`, `iphoneos` & `iphonesimulator`)**: All **6** shaders (`Demosaic`, `HDRPlus`, `LaplacianExposureFusion`, `OpticalBokeh`, `SkinTexture`, `ToneMapping`) compiled with **0 errors and 0 warnings** (all **12** `.log` files are `0` bytes).
- **`default.metallib`**: `173,852` B — verified **12** checked kernels present: `downsampleHalfLinear`, `compositeBokehFullRes`, `jointBilateralDepthRefine`, `applyOpticalBokeh`, `spliceLinearHighlights`, `buildSyntheticExposuresAndWeights`, `downsampleGaussianR16F`, `buildLaplacianLevelR16F`, **`blendLaplacianLevelR16F`**, `blendPyramidLevelR16F`, `reconstructPyramidLevelR16F`, `applyFusedLuminanceToSDR`.
- **Compiler Warnings**: **0** FinalCam/StylePortCore Swift warnings (`build.log` contains only 1 benign iDroid host `Metal.xctoolchain` already-registered warning and 3 `appintentsmetadataprocessor` informational notices).
- **Static Audit (`audit_v4.py`)**: **Scanned 72 Swift + 6 Metal files — ZERO static audit issues.**
- **Bundled Third-Party Symbols, Models & Notices Verified Inside `FinalCam.ipa`**:
  - `StylePortCore.framework/LICENSE` (`5,163` B, `MITNC-1.0` & `NO CLAUDE EXCLUSION` present)
  - `StylePortCore.framework/StylePortCore` contains `MPPFaceLandmarker`, `MPPImageSegmenter`, `semanticskinmattev2`, `disabled:hdrgainmap`, `neutralizeTmapItems`
  - `face_landmarker.task`: `3,758,596` B (`sha256=64184e229b263107bc2b804c6625db1341ff2bb731874b0bcc2fe6544e0bc9ff` — matches `ios-build.yml`)
  - `selfie_multiclass_256x256.tflite`: `16,371,837` B (`sha256=c6748b1253a99067ef71f7e26ca71096cd449baefa8f101900ea23016507e0e0` — matches `ios-build.yml`)
  - `DepthAnythingV2SmallF16.mlpackage/Manifest.json`: `617` B (`sha256=2883ae290c48fe916dc5ececac03a7d847fa277165a49ef5652fa1d2b9cb55f7` — matches `ios-build.yml`)
  - `DepthAnythingV2SmallF16.mlpackage/Data/com.apple.CoreML/model.mlmodel`: `399,433` B (`sha256=44ac97a3efcfd52113183fb2862ff59cd0368e9ec2e30a90a54980dd11407042` — matches `ios-build.yml`)
  - `DepthAnythingV2SmallF16.mlpackage/Data/com.apple.CoreML/weights/weight.bin`: `49,419,072` B (`sha256=fa60d9b6a155734f59029ebb882fd54e549bfaee3539c1a9cbd2cbbab64a0fed` — matches `ios-build.yml`)

---

## 5. Known Limitations & Items NOT Verified Without Physical iPhone 17 Pro Max

1. **ISO 21496-1 `tmap` neutralization + MediaPipe Soft Skin end-to-end in iOS 27 Photos (`NOT VERIFIED`):** Requires checking on-device that Apple Photos accepts `"void"` + `item_is_hidden` (`flags |= 1`), renders merged pixels without stale HDR gain shifts, and shows working Soft Skin + Glow + Grain + Blur. (Upstream `Texture.swift` still skips Find Faces on mirrored front selfies carrying an `imir` box.)
2. **Dual-ProRAW `.balanced` capture timing & `BaselineExposure` matching (`NOT VERIFIED`):** Manual ProRAW `.balanced` acceptance, shutter lag, and EV scaling accuracy must be verified on iPhone 17 Pro Max hardware.
3. **`8×` `supportedVideoZoomRangesForDepthDataDelivery` runtime values (`NOT VERIFIED`):** Exact ranges for `0.5×`, `1×`, and `4×` are only available at runtime (logged in Diagnostics).
4. **`DepthAnythingV2SmallF16.mlpackage` latency, VRAM & orientation (`NOT VERIFIED`):** Bundle checksums are verified in CI; on-device `MLModel.compileModel(at:)` speed and output orientation require physical testing.
5. **7-pyramid fused Laplacian peak VRAM & thermal behavior (`NOT VERIFIED`):** Shader reduction is compiled & verified; real peak RAM/thermal metrics require on-device profiling.
6. **Hardware/API limits:** Fixed physical apertures (computational f-stop only), no Bayer RAW on Front TrueDepth (Zero uses min-proc HEIC), no depth/brackets with ProRAW or Bayer RAW, no depth on single rear physical lenses in `HDR+`/`Night`/`Pro`.
7. **Claude #7 (full-resolution 48 MP overlapping-tile HDR+/Night merge & skin/tone rendering):** Proposal-only; **not implemented** pending explicit user approval.

---

## 6. Evidence-Based Readiness Score

| Category | Max | Earned | Notes |
|---|---|---|---|
| Source quality, static audit & zero warnings | 15 | **15** | 0 errors, 0 FinalCam/StylePortCore warnings, 0 Metal `-Wall` warnings, `audit_v4.py` 0 issues. |
| Compile success & IPA integrity | 20 | **20** | Build `#26` green on `ubuntu-24.04-arm`, 12 Metal kernels + MediaPipe + Depth Anything V2 verified. |
| Unit & core math tests | 15 | **15** | `FinalCamCoreVerify` **17/17** + `xctest-compile` OK. |
| Architecture, preservation & licensing | 15 | **15** | `MITNC-1.0` verbatim, trademark-free labels, honest `tmap`/ProRAW/SDR behavior. |
| CI reproducibility & deliverables | 10 | **10** | All 3 external models & 3 XCFrameworks SHA-256-verified in CI & IPA. |
| Physical iPhone 17 Pro Max runtime verification | 25 | **0** | **`NOT VERIFIED`** — awaiting sideload retest of Build `#26`. |
| **Total (Evidence-Based)** | **100** | **75 / 100** | **75 / 75 (100%) of everything verifiable without physical device access.** |
