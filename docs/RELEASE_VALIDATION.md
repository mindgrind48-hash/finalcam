# FinalCam Release Validation Report (`v13.3` Clean Rebuild from `v9.1` — Build #35)

> **Date (UTC):** 2026-12-30T10:03Z  
> **Branch:** `rebuild/v13-from-v91` (branched cleanly from **`v9.1` commit `9c1dde55c90a6594d960f605f64a9f7d56568098`**; `main`, `dev/initial-implementation`, and `audit/finalcam-run26-final-fixes` left untouched)  
> **Status:** CI Green — **0 Errors, 0 FinalCam/StylePortCore Swift Warnings, 0 Metal `-Wall` Warnings, `FinalCamCoreVerify` 16/16 Passed**, Unsigned IPA Verified; **Physical iPhone 17 Pro Max Runtime Verification Pending (`NOT VERIFIED`)**

---

## 1. Build & Artifact Metadata

| Field | Verified Value |
|---|---|
| Repository URL | `https://github.com/mindgrind48-hash/finalcam` (private) |
| Application Display Name | `FinalCam` |
| Bundle Identifier | `com.mindgrind.freshcam` |
| Branch | `rebuild/v13-from-v91` |
| Clean Baseline Commit (`v9.1`, Build #22) | `9c1dde55c90a6594d960f605f64a9f7d56568098` |
| Verified Build Commit SHA (`v13.3`) | `5a92d80eb6931f355dcd23428f0f9048b439c26b` |
| GitHub Actions Run URL | `https://github.com/mindgrind48-hash/finalcam/actions/runs/52725154355` |
| Build Number | `35` |
| Build Duration | `10m38s` (all 12 build/verify/package steps green) |
| Runner / Toolchain | `ubuntu-24.04-arm` (`aarch64`), `owngoal-dev/xcodebuild-linux-action-arm64@v1.3.0`, `Xcode 27.3` (`27C47`), `iOS 27.3 -sdk iphoneos27.3`, XcodeGen `2.48.0` |
| Target Architecture | `arm64` (`Mach-O`, `magic=0xfeedfacf`, `cputype=0x0100000c`, `4,672,264` B) |
| Minimum iOS Version | `17.0` (`UIRequiredDeviceCapabilities`: `arm64`, `metal`) |
| IPA Filename / Size | `FinalCam.ipa` — `90,527,311` bytes (~86.3 MiB, `testzip(): None`, 137 entries) |
| IPA SHA-256 | `dc286cf32f133557028bce2dc9f79f76cb00979b9ac0753bf894921a884e4e35` (matches `FinalCam.ipa.sha256`) |
| Signing Status | **UNSIGNED** — requires signing via AltStore, SideStore, Sideloadly, or Xcode before installing |

---

## 2. Rebuild History (`rebuild/v13-from-v91`)

| Build | Commit | Run ID | Result | Summary |
|---|---|---|---|---|
| **#32** (`v13`) | `940175c` | `52720858569` | FAILED | Caught 2 real bugs in `FinalCamCoreVerify`: `skinCrispFactor` altering `skinMask == 0` eye pixels, and 64 px small-frame shift cap (`1.92 px < 2.0 px`). |
| **#33** (`v13.1`) | `6e842cf` | `52721876956` | FAILED | All tests + all 6 Metal shaders (`-Wall`) passed; caught `hdrEnhancedOn` read before `effectiveMode` declaration in `capturePhoto()`. |
| **#34** (`v13.2`) | `93eace8` | `52723138003` | **SUCCESS** (`9m58s`) | `16/16` tests, `12/12` Metal `-Wall` 0 B, IPA `90,527,521` B; audited 3 `@MainActor` isolation warnings in `reconfigure()`. |
| **#35** (`v13.3`) | `5a92d80` | `52725154355` | **SUCCESS** (`10m38s`) | Snapshotted HDR Enhanced prefs on `@MainActor` inside `reconfigure()` — **0 FinalCam/StylePortCore Swift warnings, 0 Metal `-Wall` warnings**. |

---

## 3. Clean Rebuild Architecture (`v9.1` `9c1dde5` → `v13.3` `5a92d80`)

### A. Brand-New **TrueRadiance HDR** Engine (100% From Scratch — Zero Legacy `LaplacianExposureFusion` / `HybridHDREngine` / `Durand`)
- **Files added:** `Sources/FinalCamCore/Computational/TrueRadianceMath.swift`, `Sources/FinalCamApp/Shaders/TrueRadianceHDR.metal`, `Sources/FinalCamApp/Processing/TrueRadianceHDREngine.swift`
- **4 ranked 12 MP methods** (`HDR Enhanced` master toggle defaults **OFF** so untouched `v9.1` behavior remains clean when disabled; plain-English `ⓘ` guide sheet explains ranking):
  1. **`#1 Adaptive True HDR`** (`adaptiveTrueHDR`): chooses live from `MotionMeter` + `SceneAnalyzer` (`Dual-RAW` / `Multi-EV` / `ProRAW TrueTone`).
  2. **`#2 Multi-EV Radiance Stack`** (`multiEVBayerStack`): real 3–4 frame 12 MP exposure bracket (`-3.0, -1.2, 0.0, +1.2 EV`, or night highlight-protecting `-2.2, -0.8, 0.0, 0.0 EV`).
  3. **`#3 Dual-RAW Sun Rescue`** (`dualRawSunRescue`): 2-shot fast capture (`0 EV` anchor + `-3.0 EV` / `-2.5 EV` highlight rescue).
  4. **`#4 ProRAW TrueTone`** (`proRAWTrueTone`): single 12 MP Apple ProRAW decoded in extended-linear Display P3 (`extendedDynamicRangeAmount = 1.0`, zero ghosting).
- **Pipeline:**
  1. **True linear radiance merge (`rgba16Float` / `rgba32Float`):** never truncates DNGs to `.RGBA8` before merging; expands HEIC brackets via `CIImageOption.expandToHDR`; scales alternate frames using **actual EXIF `ExposureTime × ISO`**; applies shot-noise-optimal sensor-well weighting (`sensorWellWeight`, hard-excluding clipped `>= 0.95` frames and suppressing noisy `< 0.015` shadows) + exposure-normalized de-ghosting with **zero fake grey synthesis**.
  2. **Strictly rigid global Sobel alignment (`estimateRigidShift`):** constant `(dx, dy)` translation across the entire frame — mathematically impossible to rubber-sheet stretch/compress smooth walls, faces, or the middle of a photo. Legacy HEIC Mertens fallback in `HDRMergeEngine.swift` also switched to rigid Sobel shift + real-reference deghosting, and `FrameAlignmentMath.alignTiles` gained a low-texture variance flatness guard for the Wiener FFT branch.
  3. **Edge-preserving Fast Guided Filter (`He et al. 2013`):** splits log2 luminance at quarter resolution (`ε = 0.08`) so backlit hair/sun/LED edges stay crisp with zero halos.
  4. **Crisp AgX-inspired Display P3 filmic tone mapping:** verified numerically (deep black `0.004 -> P3 2`, dark wall `0.05 -> 63`, crisp mid `0.18 -> 131`, white wall `0.85 -> 214`, lit wall `2.0 -> 236`, glare `4.0 -> 246`, rim `8.0 -> 251`, core `16.0 -> 255`, vivid sunset `(2.8, 1.1, 0.22) -> (249, 225, 166)`).
  5. **Native iOS 18+ ISO 21496-1 XDR HDR Gain Map:** encodes both the crisp Display P3 SDR base and the matched extended-linear XDR HDR radiance via `CIContext.writeHEIFRepresentation(..., options: [.hdrImage: hdrCI, .hdrGainMapAsRGB: true])` (with `CGColorSpace.displayP3` / `.extendedLinearDisplayP3`, flipped upright into Metal top-left origin before `CIContext.render` and flipped back on output). Clean SDR fallback on iOS 17.

### B. All Post-`v9.1` User-Requested Fixes & Features (Cleanly Re-Applied)
- **Apple Photos Styles 3 (`S3`) Soft Skin:** kept verified `v8`/`v9.1` `TileSwap.swift` item graph (**no `neutralizeTmapItems` `"void"` hack**), adding only the `ipco` cache pre-seed (`<= 127`) and `CVPixelBufferLockBaseAddress` return guard in `PeopleDetection.swift`. *(Upstream Shalielie `Texture.swift` still skips Find Faces on mirrored front selfies carrying `imir`.)*
- **Lens-switch `180°/90°` flash fix:** `CameraPreviewView` wraps `videoRotationAngle` & `isVideoMirrored` in `CATransaction.setDisableActions(true)` and hides `previewLayer` during `engine.state == .configuring` before fading back in (`0.14s` after `+0.06s`).
- **Gallery XDR HDR display:** added `.allowedDynamicRange(.high)` (iOS 17.0+) to the main photo `Image` in `PhotoEditorView`.
- **Independent Skin & Texture controls:** `fineDetailPreservation`, `skinDetailRecovery`, and `naturalSkinTone` all trigger `hasVisualEdits` / `needsSkinOrTexture` independently even at `skinSmoothing == 0`, with `skinCrispFactor` strictly gated by `skinMask` so eyes/brows/lashes/hair (`mask == 0`) remain 100% untouched.
- **ZEISS bokeh names, calibrated presets & `8×` (200mm) Portrait:** display names updated to `ZEISS Planar`, `ZEISS Sonnar`, `ZEISS Biotar`, `ZEISS Distagon`, `ZEISS B-Speed`, `ZEISS Cinematic`, `ZEISS Cine-flare`, `ZEISS Mirotar` (enum `rawValue`s unchanged for Vault compatibility; note registered trademark for public App Store submission). Fixed `OpticalBokeh.metal` CoC (`145000 -> 20000`), CoC-faded `centerW`, specular-only highlight boost (`luma > 0.55`), clean `Mirotar` ring, `Cine-flare` streak carry-over in `compositeBokehFullRes`, `Virtual Lens` slider range `24...200 mm`, and `8×` Portrait zoom button with AI Depth fallback.
- **3 Clear Save Buttons & Plain-English `ⓘ` Help:** `PhotoEditorView` provides *Save Original + Portrait / Styles 3*, *Save Merged + Portrait / Styles 3*, and *Save Merged Only (Clean XDR HDR)* (plus *Export Texture Only*); plain-English `ⓘ` help sheets added across Camera, Editor, Settings, and Styles 3 Importer.
- **CI & Safety:** added `defer { device.unlockForConfiguration() }` in `setTorch`, removed force-unwrap on `st.anchorRAW`, and enabled `rebuild/**` push trigger in `.github/workflows/ios-build.yml`.

---

## 4. Automated Verification Results (Build #35, Run `52725154355`)

- **Executed Tests (`FinalCamCoreVerify`):** **16 passed, 0 failed** (including `v13 TrueRadiance HDR` photon-SNR weighting, rigid Sobel shift, AgX filmic curve, ranked `HDRMethod` 1..4, `v13 independent skin controls & ZEISS display names`, plus `SkinTexture` untouched eye-pixel verification).
- **Compiled-Only XCTest Targets:** `FinalCamCoreTests` (`swift build --build-tests`: **Build complete! (11.89 sec)**); XCTest execution is not run on Linux ARM64 iDroid.
- **Metal Shaders (`-Wall`, `iphoneos` & `iphonesimulator`):** All **6** shaders — **0 errors, 0 warnings** (all **12** `.log` files are `0` B).
- **`default.metallib`:** `167,980` B — all **13** checked kernels present (all 8 new `TrueRadianceHDR.metal` kernels + 5 bokeh/skin kernels).
- **Mach-O Binary Check:** `agx_guided_v13 = True`, `durand_log_ltm = False`, `HybridHDREngine = False`, `neutralizeTmapItems = False`, `disabled:hdrgainmap = True`, `MPPFaceLandmarker = True`.
- **Swift Compiler Warnings:** **0** FinalCam/StylePortCore warnings (`build.log`: only 1 benign iDroid `Metal.xctoolchain` already-registered warning + 3 `appintentsmetadataprocessor` lines).
- **License & Model Checksums:** `StylePortCore.framework/LICENSE` (`5,163` B, `MITNC-1.0` & `NO CLAUDE EXCLUSION` intact); all 5 model SHA-256s matched `ios-build.yml`.

---

## 5. Items Still `NOT VERIFIED` (Requires Physical iPhone 17 Pro Max)

1. **Real backlit sun + face, sunset sky, and indoor LED bulb tests** with **HDR Enhanced ON** across `#1 AutoHDR+`, `#2 EVStack`, `#3 DualRAW`, and `#4 ProRAW+`:
   - Confirm orientation is upright (never upside-down after `CIContext` <-> `MTLTexture` flip),
   - Check `Data` tab `Stages` for `agx_guided_v13(w=...,p50=...,xdr=...x,isoGM=1)` and `HDR Gain Map: Preserved`,
   - Verify *Save Merged Only (Clean XDR HDR)* in Apple Photos renders true XDR OLED highlights with crisp blacks, vivid sunset hues, clear sun/LED detail, and zero shape-shift distortion.
2. **Apple Photos Styles 3 (`S3`) Soft Skin + Glow + Grain + Blur** on *Save Original + Portrait / Styles 3* and *Save Merged + Portrait / Styles 3* (non-mirrored rear + front; check `Data` tab `skin:true/false`, `portrait:true/false`).
3. **Lens switching (`0.5×` / `1×` / `4×` / `8×` / `Front`)** confirming zero `90°/180°` flash.
4. **Independent Skin & Texture sliders** (`Fine Detail Preserve`, `Skin Detail Recovery`, `Natural Skin Tone` with `Skin Smoothing = 0`), verifying eyes/brows/lashes stay untouched.
5. **All 8 `ZEISS ...` bokeh presets**, `8×` (200mm) Portrait AI Depth fallback, thermal/memory behavior on multi-EV 12 MP bursts, and `FinalCamCoreTests` XCTest execution on macOS/iOS.
