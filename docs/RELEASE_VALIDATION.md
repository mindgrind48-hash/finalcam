# FinalCam Release Validation Report (Run #26 Final Audit — Build #28)

> **Date (UTC):** 2026-12-30T06:00Z  
> **Branch:** `audit/finalcam-run26-final-fixes` (branched strictly from Run #26 commit `9226640038d4b2ca2f6e3e17d79efe4d68174996`; `dev/initial-implementation` and `main` left untouched)  
> **Status:** CI Green — **0 Errors, 0 FinalCam/StylePortCore Swift Warnings, 0 Metal `-Wall` Warnings, `FinalCamCoreVerify` 18/18 Passed**, Unsigned IPA Verified; **Physical iPhone 17 Pro Max Runtime Verification Pending (`NOT VERIFIED`)**

---

## 1. Build & Artifact Metadata

| Field | Verified Value |
|---|---|
| Repository URL | `https://github.com/mindgrind48-hash/finalcam` (private) |
| Application Display Name | `FinalCam` |
| Bundle Identifier | `com.mindgrind.freshcam` |
| Branch | `audit/finalcam-run26-final-fixes` |
| Base Commit (Run #26) | `9226640038d4b2ca2f6e3e17d79efe4d68174996` |
| Verified Build Commit SHA | `378166076eff78a5f4ca1af5e20d19176c06f86c` |
| GitHub Actions Run URL | `https://github.com/mindgrind48-hash/finalcam/actions/runs/52690037185` |
| Build Number | `28` |
| Build Duration | `8m38s` (all 12 build/verify/package steps green) |
| Runner / Toolchain | `ubuntu-24.04-arm` (`aarch64`), `owngoal-dev/xcodebuild-linux-action-arm64@v1.3.0`, `Xcode 27.3` (`27C47`), `iOS 27.3 -sdk iphoneos27.3`, XcodeGen `2.48.0` |
| Target Architecture | `arm64` (`Mach-O`, `magic=0xfeedfacf`, `cputype=0x0100000c`, `4,981,104` B) |
| Minimum iOS Version | `17.0` (`UIRequiredDeviceCapabilities`: `arm64`, `metal`) |
| IPA Filename / Size | `FinalCam.ipa` — `90,636,927` bytes (~86.4 MiB, `testzip(): None`, 137 entries) |
| IPA SHA-256 | `760acb646edea4dc392c1c67d3230e51ce4914f38d559775aec63d0868593ba6` (matches `FinalCam.ipa.sha256`) |
| Signing Status | **UNSIGNED** — requires signing via AltStore, SideStore, Sideloadly, or Xcode before installing |

---

## 2. Recent Audit Build History (`audit/finalcam-run26-final-fixes`)

| Build | Commit | Run ID | Result | Summary |
|---|---|---|---|---|
| **#26** | `9226640` | `52683844305` | **SUCCESS** (`8m38s`) | Base Run #26 commit (`17/17`, `90,612,349` B). |
| **#27** | `eb4360f` | `52688989988` | FAILED (exit 1) | `DeviceLockHelper.withLock` marked `rethrows` caused Swift to require `try` at `FinalCamCoreVerify/main.swift:517`. |
| **#28** | `3781660` | `52690037185` | **SUCCESS** (`8m38s`) | Made `DeviceLockHelper.withLock` non-throwing (`body: () -> T`); **`18/18`**, **0** Swift/Metal warnings, `90,636,927` B. |

---

## 3. Verified Fixes Applied (`9226640` → `3781660`)

- **Part 1 — Critical Crashes, Locking & Data Integrity (`C1–C5`, `G1–G4`):**
  - `C1`: `DeviceLockHelper.withLock` + `CameraCapabilityDetector.withDeviceLock` (both sites in `probeDevice`).
  - `C2`: `CVPixelBufferLockBaseAddress(..., .readOnly) == kCVReturnSuccess` before `defer` unlock in `MotionMeter` (2), `SubjectSegmentationEngine` (1), `AIDepthEstimator` (1), `MetadataPreservationManager` (2 via `lockAndScan`), and `StylePortCore/PeopleDetection.swift` (1; noted in `THIRD_PARTY_NOTICES.md`, `LICENSE` untouched).
  - `G1`: Exact `CMTimeMaximum(format.minExposureDuration, CMTimeMinimum(format.maxExposureDuration, rawCM))` clamping in `CameraCaptureEngine.setManualExposure`, `dualRescuePending`, and `BurstCaptureController.makeManualExposureBracketSettings`.
  - `G2`: Unconditional reset of `isPortraitEffectsMatteDeliveryEnabled`, `isDepthDataDeliveryEnabled`, `enabledSemanticSegmentationMatteTypes`, and `isAppleProRAWEnabled` right after `session.beginConfiguration()` and BEFORE removing/swapping `videoInput`.
  - `G3`: `dualRescuePending` timeout/catch sets `fired = true` immediately, synchronously restores `.continuousAutoExposure` on `sessionQueue`, and advances cleanly via `dispatchNextPhase()` instead of firing a 0 EV fake `-2.5 EV` shot.
  - `G4`: Hoisted `linearMaskCIContext` + top-down `CGImage` → `CIImage(cgImage:)` → `.oriented(forExifOrientation:)` → `createCGImage(..., format: .L8)` → top-down `CGContext` read in `HybridHDREngine.extractSemanticMasks`.
  - `C3`: `DepthSidecarHeader.validatedByteCount(availableBytes:)` (rejects `<= 0`, overflow, `> 64M` px, truncated, and wildly oversized corrupt payloads) wired into `MetadataPreservationManager.loadDepthSidecar`.
  - `C4 & C5`: `AssetVaultFileOps.removeDirectoryIfPresent` + `@discardableResult deleteAsset(_:) -> Bool` (checked at all 6 callers), throwing `markBurstMerged(bundle:)` called before clearing `hasPendingBurstMerge`, and `BurstManifest.isSafeFrameFilename` + standardized prefix check in `HDRMergeEngine.mergeBurstFromDisk`.
- **Part 2 — High & Medium Fixes (`G5–G16`):**
  - `G5`: `pendingMergeCompletions` queue in `PhotoAssetManager.mergePendingBurst` so Save Buttons 2 & 3 never hang while a merge is already in flight.
  - `G6`: `CaptureMode.wantsClassicHDREnhanced(...)` wired into `CameraCaptureEngine.capturePhoto()` so `#5 Classic Merge` merges in `Photo`/`HDR+` modes.
  - `G7`: `ShalielieBridge` checks `result.report.texture.contains("Soft Skin for ") || result.data.range(of: Data("semanticpersoninstances".utf8)) != nil` instead of empty-frame `semanticskinmattev2`/`semanticpersonmatte` substrings.
  - `G8` (+ extra Pass 3 catch): `finalizeCaptureFast` selects `st.dngFrames.min(by: { abs($0.evBias) < abs($1.evBias) })?.data`, AND removed premature `cur.anchorRAW = result.dngFrames.first?.data` assignments in both bracket callbacks (`pendingEVChunks` and `nightManualSpec`).
  - `G9`: `SettingsView` tracks `hasAppliedChanges` and syncs/applies on `.onDisappear` when dismissed via swipe-down.
  - `G10`: `HDRMergeEngine.mergeLinear16FAndCompress` anchors `refHighlightCeiling` at `0.90` for darker rescue frames (`gain > 1.1`) so single specular pixels (`> 2.0`) never block `1.0–1.8` sky rescue.
  - `G11`: `TileSwap.swift` pre-seeds `appendedCache` with existing `ipco` boxes (`index <= 127`) and bounds-guards `neutralizeTmapItems` (`body + 4 <= entry.offset + entry.size`).
  - `G12`: Published `activeResolutionPreset` derived from `chosenPD` and bound `CameraView.resolutionShortLabel` + menu checkmarks/highlight to it.
  - `G13`: `skippedStyles3ByDesign` allows `autoDeleteAfterExport` on HDR Enhanced when Styles 3 was skipped by design.
  - `G14`: `"Apply Natural Portrait Preset"` in `PhotoEditorView` updates only Tone + Skin fields, preserving bokeh focus/style/focal length.
  - `G15` (+ extra Pass 3 guard): `CameraCaptureEngine.setZoom(_:)` re-enables hardware depth/mattes when pinching back from `8×` into a depth-supported range (guarded by `!isCaptureBusy` captured on `@MainActor` + `sessionAllowsHWDepth` on `sessionQueue`); `AIDepthEstimator` caches by path + rounded aspect ratio.
  - `G16`: Observes `AVCaptureSession.runtimeErrorNotification`, `wasInterruptedNotification`, and `interruptionEndedNotification` (rate-limited restart, removes observers on `stop()`/`deinit`); ALL 7 `cmd.waitUntilCompleted()` call sites check `cmd.status == .completed && cmd.error == nil`.
- **Part 3 — Docs, CI & Regression Tests:**
  - Updated stale `README.md` counts (6 Metal shaders, 8 bokeh profiles, MediaPipe `1.2.0` + `DepthAnythingV2SmallF16`, `18/18` executed tests vs compiled-only XCTest).
  - Added `audit/**` to `.github/workflows/ios-build.yml` `on.push.branches`.
  - Added comprehensive regression tests in `FinalCamCoreVerify/main.swift` and `PersistenceAndModelsTests.swift`.

---

## 4. Automated Verification Results (Build #28, Run `52690037185`)

- **Executed Tests (`FinalCamCoreVerify`):** **18 passed, 0 failed** (includes `Run #26 final audit: depth sidecar bounds, path traversal, delete helper, device lock & Classic HDR-E` and `Calibrated CoC @ 1200px (S=1.5m, z=8.0m): 50mm f/2.4 = 7.59 px | 85mm f/2.2 = 26.40 px`).
- **Compiled-Only XCTest Targets:** `FinalCamCoreTests` (`swift build --build-tests`: **Build complete! (10.99 sec)**); XCTest execution is not run on Linux ARM64 iDroid.
- **Metal Shaders (`-Wall`, `iphoneos` & `iphonesimulator`):** All **6** shaders (`Demosaic`, `HDRPlus`, `LaplacianExposureFusion`, `OpticalBokeh`, `SkinTexture`, `ToneMapping`) — **0 errors, 0 warnings** (all **12** `.log` files are `0` B).
- **`default.metallib`:** `173,852` B — all **12** checked kernels verified present (`downsampleHalfLinear`, `compositeBokehFullRes`, `jointBilateralDepthRefine`, `applyOpticalBokeh`, `spliceLinearHighlights`, `buildSyntheticExposuresAndWeights`, `downsampleGaussianR16F`, `buildLaplacianLevelR16F`, `blendLaplacianLevelR16F`, `blendPyramidLevelR16F`, `reconstructPyramidLevelR16F`, `applyFusedLuminanceToSDR`).
- **Swift Compiler Warnings:** **0** FinalCam/StylePortCore warnings (`build.log`: only 1 benign iDroid `Metal.xctoolchain` already-registered warning + 3 `appintentsmetadataprocessor` informational lines).
- **Static Audit (`audit_v4.py`):** **72 Swift + 6 Metal files — 0 issues**.
- **License, Binary Symbols & Model Checksums (verified inside `FinalCam.ipa`):**
  - `StylePortCore.framework/LICENSE` (`5,163` B, `MITNC-1.0` & `NO CLAUDE EXCLUSION` intact)
  - `StylePortCore` symbols: `MPPFaceLandmarker`, `MPPImageSegmenter`, `semanticskinmattev2`, `disabled:hdrgainmap`, `neutralizeTmapItems` — all present
  - `face_landmarker.task` (`3,758,596` B), `selfie_multiclass_256x256.tflite` (`16,371,837` B), `Manifest.json` (`617` B), `model.mlmodel` (`399,433` B), `weight.bin` (`49,419,072` B) — all SHA-256 matched `ios-build.yml`.

---

## 5. Items Still `NOT VERIFIED` (Requires Physical iPhone 17 Pro Max)

1. `AVCaptureDevice.lockForConfiguration`, `setExposureModeCustom` `CMTime` clamping, `AVCaptureSession` interruption/runtime error recovery, and `setZoom` pinch-out depth re-enable on real hardware.
2. Dual-ProRAW `.balanced` timing, timeout fallback behavior, and `BaselineExposure` scaling.
3. ISO 21496-1 `tmap` neutralization (`"void"` + `flags |= 1`), `TileSwap` `ipco` cache reuse on real Portrait photos, and end-to-end iOS 27 Photos Soft Skin + Glow + Grain + Blur (upstream `Texture.swift` still skips Find Faces on mirrored selfies carrying `imir`).
4. Runtime `supportedVideoZoomRangesForDepthDataDelivery` values for `0.5×`, `1×`, and `4×` (logged in Diagnostics) and `8×` AI Depth fallback latency/orientation.
5. Real semantic mask orientation (`ori == 6` portrait & `ori == 1` landscape) inside `HybridHDREngine` and peak VRAM/thermal behavior of the 7-pyramid fused Laplacian.
6. XCTest execution on macOS/iOS simulator (`FinalCamCoreTests` / `FinalCamAppTests` are compile-verified only on Linux ARM64 iDroid).
7. Fixed physical apertures (all f-stop controls are computational); **Claude #7** (48 MP overlapping-tile HDR+/Night merge & skin/tone rendering) remains proposal-only.
