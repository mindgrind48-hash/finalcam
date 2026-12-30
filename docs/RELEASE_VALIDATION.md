# FinalCam Release Validation Report (`v16.1` Build #31 Ports + Depth/Face Fixes + Camera Control + Film LUTs + XDR Export — Build #46)

> **Date (UTC):** 2026-12-30T14:21Z  
> **Branch:** `rebuild/v13-from-v91` (branched cleanly from `v9.1` commit `9c1dde55c90a6594d960f605f64a9f7d56568098`; `main`, `dev/initial-implementation`, and `audit/finalcam-run26-final-fixes` left untouched)  
> **Status:** CI Green — **0 Errors, 0 FinalCam/StylePortCore Swift Warnings, 0 Metal `-Wall` Warnings (14/14 logs = 0 B), `FinalCamCoreVerify` 18/18 Passed**, Unsigned IPA Verified; **Physical iPhone 17 Pro Max Runtime Verification Pending (`NOT VERIFIED`)**

---

## 1. Build & Artifact Metadata

| Field | Verified Value |
|---|---|
| Repository URL | `https://github.com/mindgrind48-hash/finalcam` (private) |
| Application Display Name | `FinalCam` |
| Bundle Identifier | `com.mindgrind.freshcam` |
| Branch | `rebuild/v13-from-v91` |
| Verified Build Commit SHA (`v16.1`) | `804ba2f9692511007edfccbf92b1c3634341bf36` |
| GitHub Actions Run URL | `https://github.com/mindgrind48-hash/finalcam/actions/runs/52767576175` |
| Build Number | `46` |
| Build Duration | `7m36s` (all build/verify/package steps green) |
| Runner / Toolchain | `ubuntu-24.04-arm` (`aarch64`), `owngoal-dev/xcodebuild-linux-action-arm64@v1.3.0`, `Xcode 27.3` (`27C47`), `iOS 27.3 -sdk iphoneos27.3`, XcodeGen `2.48.0` |
| Target Architecture | `arm64` |
| Minimum iOS Version | `17.0` (`UIRequiredDeviceCapabilities`: `arm64`, `metal`) |
| IPA Filename / Size | `FinalCam.ipa` — `91,046,945` bytes (~86.8 MiB, `testzip(): None`, 137 entries) |
| IPA SHA-256 | `6da7da08dc5572e1c91b302c8ad2e40e7735fb1d50b1bba71c88e1d36be787cf` (matches `FinalCam.ipa.sha256`) |
| Signing Status | **UNSIGNED** — requires signing via AltStore, SideStore, Sideloadly, or Xcode before installation |

---

## 2. Evolution History (`v13.3` → `v15` on `rebuild/v13-from-v91`)

| Build | Commit | Run ID | Result | Summary |
|---|---|---|---|---|
| **#35** (`v13.3`) | `5a92d80` | `52725154355` | **SUCCESS** (`10m38s`) | Clean `TrueRadiance` rebuild from `v9.1` (`16/16` tests, 0 warnings). |
| **#36** (`v14`) | `63ab2b2` | `52739443866` | **SUCCESS** (`9m59s`) | 8-engine HDR Lab + pre-demosaic Bayer quad pipeline + `Demosaic.metal` 64× headroom + Night-in-Portrait (`17/17` tests, 1 unused var warning). |
| **#37–#39** (`v14.1–v14.3`) | `dc1f2ba`–`7fb34ab` | — | CANCELLED | Superseded by `v14.4` after adding Indigo 16f disk-stream, AuraHDR 5f `[3,2]`, sequential ProRAW `-2.5 EV` Rescue, `/100` ratings, AI Scene Router & `<=256 px` semantic face/sky masks. |
| **#40** (`v14.4`) | `107b898` | `52744563606` | FAILED | Caught `SceneAnalysis` → `SceneMetrics` type name in `AISceneRouter.swift`. |
| **#41** (`v14.5`) | `562054e` | `52745740058` | FAILED | `18/18` tests & `14/14` Metal `-Wall` passed; caught `else` before `else if` in `SettingsView.swift:101`. |
| **#42** (`v14.6`) | `e2751dd` | `52746927613` | CANCELLED | Superseded by `v15` real-detail upgrade. |
| **#43** (`v15`) | `e9ca78d` | `52747854612` | **SUCCESS** (`7m20s`) | **12 HDR Lab engines + AI Scene Router + `<=256 px` semantic masks + Bradford `XYZ D50 → P3` matrix + Wronski MFSR `1.5×` (27 MP) + `48→24 MP` Lanczos-2 + damped RL deconv — `18/18` tests, 0 Swift warnings, 0 Metal `-Wall` warnings.** |
| **#44** (`v15.1`) | `0faedfd` | `52751640061` | **SUCCESS** (`7m19s`) | **Replaced cramped 11-pill viewfinder row with large `HDR` button + `PRO`/`FX`/`EV` (`36 pt` tall) and collapsible upper `HDR & Night Controls` deck (AI Auto-Route, 12-engine Lab + `/100` Guide, ToneLM, HDR-E, HDR+/Night/Frames, Detail toggles, Turn Off All) — `18/18` tests, 0 Swift warnings, 0 Metal `-Wall` warnings.** |
| **#45** (`v16`) | `621e6c2` | `52765510761` | **SUCCESS** (`9m9s`) | Full `v16` flagship upgrade (Build #31 tone/skin/bokeh/face fixes, depth fix across Photo/Portrait, HDR-E tone curve, Camera Control + remote shutter, Film Looks/`.cube`/halation, RAW/WB/Tint, XDR Gain Map export, viewfinder aids, AE/AF lock, self-timer, Tv/Sv, burst picker, handheld long exposure, opt-in GPS); 6 Swift 6 `var`-capture warnings. |
| **#46** (`v16.1`) | `804ba2f` | `52767576175` | **SUCCESS** (`7m36s`) | **Snapshot immutable locals before `MainActor.run` — `18/18` tests, 0 Swift warnings, 0 Metal `-Wall` warnings (`14/14` = `0` B), `default.metallib` `269,676` B (`18/18` kernels), `5/5` model SHA-256s verified.** |

---

## 3. What Was Built & Verified in `v14`–`v15`

### A. 12 Toggleable HDR Engine Lab Engines (Clean-Room Published Math, Zero GPL Code)
Ranked inside **Settings → HDR Engine Lab → `ⓘ` Guide**:
1. **`Wronski MFSR · 1.5× Super-Res` (`96/100`)** — 12f `-1.7 EV` Bayer RAW disk-streamed, skips demosaicing, computes half-res structure tensor `J` and splats raw R/G/B photodiodes directly onto a `1.5×` (`~27 MP`) RGB grid using anisotropic Gaussian kernels + same-CFA-channel ghost check.
2. **`AuraHDR · Max Stops Bracket` (`95/100`)** — 5f `-3.0..-1.5..0..+1.0..+2.0 EV` Bayer bracket chunked evenly `[3, 2]`, strict Poisson linear radiance merge (`e²`), up to `8×` ISO 21496-1 Gain Map.
3. **`Adobe Project Indigo · Ultra Stack` (`94/100`)** — 16f `-1.7 EV` Bayer RAW streamed to disk (`<140 MB` peak RAM) -> rigid global Sobel align + Wiener shrinkage quads -> `1× RCD` demosaic.
4. **`NTIRE 2026 Two-Stage Tier` (`93/100`)** — 3 EV tiers × 2 same-EV frames (`[3, 3]` chunks); denoises each tier first, then Poisson-fuses clean tiers (ref-normalized to `exposureTime == 1.0`).
5. **`ProRAW + -2.5 EV Rescue` (`92/100`)** — 2 sequential single-shot 12 MP linear ProRAW DNGs (`AVCapturePhotoBracketSettings` explicitly forbids ProRAW) with `0.30s` AE settle & clipped-pixel-gated `max(primary, rescue/expRatio)` strictly above `0.86..0.94`.
6. **`Google Pixel HDR+ Enhanced` (`91/100`)** — 4f multi-EV Bayer + Log-Logistic Sigmoid.
7. **`HDRMerge · Poisson Selector` (`91/100`)** — 4f strict `e²` longest-unclipped-exposure selector (zero grey halo).
8. **`Google Pixel HDR+` (`90/100`)** — 6f same-EV `-1.5 EV` Bayer Wiener stack.
9. **`Oppo/Xiaomi Hybrid` (`89/100`)** — Separated linear `FusionLM` + user `ToneLM` + up to `8×` ProXDR Gain Map.
10. **`Apple ProRAW Pure` (`88/100`)** — Single 12/48 MP ProRAW DNG with adjustable `localToneMapAmount`, optional **2-iter damped Richardson-Lucy deconvolution (`σ=0.65`, clamped `[0.65, 1.55]`, RAM-guarded `>=1.4 GB` at 48 MP)** & **`48 → 24 MP` Lanczos-2 supersampling**.
11. **`PhotonCamera ESD4D` (`87/100`)** — 4f packed `2×2` Bayer `RGBA16F` quads + hot-pixel clamp.
12. **`Apple Smart HDR Native` (`86/100`)** — Untouched native 12/24/48 MP HEIC preserving hardware Depth, Portrait matte & Styles 3.

### B. Hybrid AI Layer (Both Toggleable!)
- **`AI-HDR` pill & Settings toggle (`AISceneRouter`):** Pre-shutter deterministic router switching zero-wait inside the active session topology (`thermal_safe`, `action_smart`/`action_proraw`, `portrait_native_depth`, `extreme_dr_aura`, `night_emitters_ntire`, `night_shadows_indigo`, `proraw_plus_rescue`, `backlit_gcame`/`backlit_poisson`, `everyday_gcam_plus`).
- **AI Semantic Finishing (`<= 256 px`, `< 2 MB` RAM):** Vision face rectangles + fast person segmentation + upper-frame sky likelihood mask (zero pixel hallucination!) feeding `renderHDRLabDual` (backlit face lift + bright sky highlight retention, un-oriented cleanly into sensor space).

### C. Key `v14.4` & `v15` Bug Fixes Verified
1. **DNG Bradford `XYZ D50 → Display P3` color matrix** (Python-verified D50 white `[0.96422, 1.0, 0.82521] → [1.0001, 1.0000, 0.9998]`): parsed `ForwardMatrix1/2`, fallback `ColorMatrix1/2`, `AsShotNeutral`, and `BaselineExposure` inside `BayerDNGReader.swift` + `HDRLabMath.swift` + `HDRLab.metal`.
2. **EV-compensated exposure gain (`computeLabExposureGain`)**: restores full `+1.7 EV` (`~3.25×`) on Indigo `-1.7 EV`, guards against hardware-clamped `-EV` overexposure (`scaledP50 > 0.32`), keeps pitch-black night skies moody (`1.0×`), and pulls back high-key walls gently.
3. **2-pass `refExp` lock** in `HDRLabEngine.processLinearRGBFallback` (fixes `-3 EV` vs `0 EV` overwriting `refExp` on non-Bayer `0.5×`/`4×`/`Front` lenses!).
4. **`ntireTierFusion` reference exposure re-normalization** inside `runPoissonAcrossQuads` (guarantees `ref` always has `exposureTime == 1.0` during de-ghosting!).
5. **`Demosaic.metal` HDR headroom lifted** from `1.0f`/`4.0f` to `64.0f`.
6. **Removed detail killers**: `HDRMergeEngine.computeSafeWorkingLongEdge` lifted toward `4032 px` when RAM permits; `HDRMergeEngine` & `TrueRadianceHDREngine` disable default sharpening (`sharpnessAmount = 0.0`) and heavy NR (`lum=0.05, color=0.15`) on linear merges.
7. **Zero silent gain-map failures**: clean `CIImage(cgImage:)` SDR base before `writeHEIFRepresentation(.hdrImage)` with exact error logged to `CameraDiagnostics` & `appliedStages`.
8. **Night Sight in Portrait** toggle: uses safe physical-lens denoised burst (+ bundled `DepthAnythingV2SmallF16` AI Depth ZEISS bokeh) or virtual-camera AE bracket.

---

## 4. Automated Verification Results (Build #46, Run `52767576175`)

- **Executed Tests (`FinalCamCoreVerify`):** **`18 passed, 0 failed`**
- **Compiled-Only XCTest Targets:** `FinalCamCoreTests` (`swift build --build-tests`: **Build complete!**)
- **Metal Shaders (`-Wall`, `iphoneos` & `iphonesimulator`):** All **7** shaders (**14** `.log` files) = **`0` bytes** (zero warnings, zero errors).
- **`default.metallib`:** `269,676` B — all **18/18** checked kernels present (incl. `renderTrueRadianceDual`, `applyOpticalBokeh`, `applyThreeBandSkinAndGrain`).
- **Swift Warnings (`build.log`):** **`0`** FinalCam/StylePortCore warnings (`883` lines).
- **`Info.plist`:** `NSLocationWhenInUseUsageDescription` present (`True`).
- **Mach-O Binary Verification:** All `16/16` checked tags present (`HDR & Night Controls`, `Crisp Filmic (Build #31)`, `Film Looks & 3D .cube LUTs`, `Edit Source: Linear RAW DNG`, `Crop, Straighten & Perspective`, `Burst Frame Picker`, `AE/AF Locked`, `Capture aux summary`, `HandheldLongExposureEngine`, `CameraControlBridge`, `LocationProvider`, `mfsr_1.5x_splat`, etc.); `StylePortCore`: `neutralizeTmapItems=False`, `disabled:hdrgainmap=True`, `MPPFaceLandmarker=True`, `LICENSE` (`MITNC-1.0`) intact.
- **License & Models:** **5/5** bundled model SHA-256 checksums verified.

---

## 5. Items Still `NOT VERIFIED` (Requires Physical iPhone 17 Pro Max)

1. Real-device testing across all **12 HDR Lab engines** + **`AI-HDR`** toggle in Photo, Night Sight, Portrait (with and without `Night Sight in Portrait`), `0.5×`, `1×`, `4×`, `8×`, and Front cameras.
2. Inspect `Data` tab `Stages` for `isoGM=1` (or exact error text if `isoGM=0`), `cm=1` (DNG Bradford color matrix applied), `ai_route(...)`, `ai_mask(f=...,sky=...)`, `mfsr_1.5x_splat(...)`, `supersample_48to24`, and `rl_deconv_2x`.
3. Verify orientation (upright, never rotated/flipped) and white/skin/sunset color accuracy of `.bayer16` pre-demosaic captures + `ProRAW + -2.5 EV Rescue` AE settle time (`0.30s`).
4. Measure real-device RAM, speed, and thermals on back-to-back **`Indigo 16f`**, **`Wronski MFSR 1.5×`**, and **`48 MP → 24 MP` RL deconvolution**.
5. Re-verify Styles 3 Soft Skin/Glow/Grain, lens-switch flash, independent Skin & Texture sliders, and 8 `ZEISS ...` bokeh presets on device.
6. XCTest execution (`FinalCamCoreTests`) on macOS/iOS.
