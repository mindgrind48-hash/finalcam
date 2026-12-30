# FinalCam Release Validation Report (LED Highlight & Log-Bilateral HDR — Build #30)

> **Date (UTC):** 2026-12-30T07:38Z  
> **Branch:** `audit/finalcam-run26-final-fixes` (branched from Run #26 commit `9226640038d4b2ca2f6e3e17d79efe4d68174996`; `dev/initial-implementation` and `main` left untouched)  
> **Status:** CI Green — **0 Errors, 0 FinalCam/StylePortCore Swift Warnings, 0 Metal `-Wall` Warnings, `FinalCamCoreVerify` 20/20 Passed**, Unsigned IPA Verified; **Physical iPhone 17 Pro Max Runtime Verification Pending (`NOT VERIFIED`)**

---

## 1. Build & Artifact Metadata

| Field | Verified Value |
|---|---|
| Repository URL | `https://github.com/mindgrind48-hash/finalcam` (private) |
| Application Display Name | `FinalCam` |
| Bundle Identifier | `com.mindgrind.freshcam` |
| Branch | `audit/finalcam-run26-final-fixes` |
| Base Commit (Run #26) | `9226640038d4b2ca2f6e3e17d79efe4d68174996` |
| Previous Verified Build Commit (Build #29) | `6bb3214bb07a0c6b8c5bbc175f467b55e678073f` |
| Verified Build Commit SHA | `69f1b77fdb1dd970b5ff34d846aadbf98b309d6e` |
| GitHub Actions Run URL | `https://github.com/mindgrind48-hash/finalcam/actions/runs/52703180298` |
| Build Number | `30` |
| Build Duration | `7m20s` (all 12 build/verify/package steps green) |
| Runner / Toolchain | `ubuntu-24.04-arm` (`aarch64`), `owngoal-dev/xcodebuild-linux-action-arm64@v1.3.0`, `Xcode 27.3` (`27C47`), `iOS 27.3 -sdk iphoneos27.3`, XcodeGen `2.48.0` |
| Target Architecture | `arm64` (`Mach-O`, `magic=0xfeedfacf`, `cputype=0x0100000c`, `4,961,520` B) |
| Minimum iOS Version | `17.0` (`UIRequiredDeviceCapabilities`: `arm64`, `metal`) |
| IPA Filename / Size | `FinalCam.ipa` — `90,647,893` bytes (~86.4 MiB, `testzip(): None`, 137 entries) |
| IPA SHA-256 | `39aded663d63582dcc3fa1f24713e5c5917f3dbead195ba6f5968ee284545d5c` (matches `FinalCam.ipa.sha256`) |
| Signing Status | **UNSIGNED** — requires signing via AltStore, SideStore, Sideloadly, or Xcode before installing |

---

## 2. Recent Audit Build History (`audit/finalcam-run26-final-fixes`)

| Build | Commit | Run ID | Result | Summary |
|---|---|---|---|---|
| **#26** | `9226640` | `52683844305` | **SUCCESS** (`8m38s`) | Base Run #26 commit (`17/17`, `90,612,349` B). |
| **#27** | `eb4360f` | `52688989988` | FAILED (exit 1) | `DeviceLockHelper.withLock` `rethrows` error at `FinalCamCoreVerify/main.swift:517`. |
| **#28** | `3781660` | `52690037185` | **SUCCESS** (`8m38s`) | Run #26 4-pass audit fixes (`18/18`, **0** Swift/Metal warnings, `90,636,927` B). |
| **#29** | `6bb3214` | `52698784308` | **SUCCESS** (`7m17s`) | Rigid anchor shift, independent skin controls, ZEISS display names, 2 cleanups (`19/19`, `90,644,600` B). |
| **#30** | `69f1b77` | `52703180298` | **SUCCESS** (`7m20s`) | Scene-adaptive Durand log-bilateral HDR tone mapping, linear 16-bit DNG burst routing, shadow-weighted Night Sight lift, 1.5% bulb trigger & unclipped highlight splice (`20/20`, `90,647,893` B). |

---

## 3. Root Causes Proven & Fixed in Build #30 (`2c35f8a` → `69f1b77`)

Physical simulation of Build #29 showed why bright LED bulbs and surrounding lit walls crushed flat white with zero detail:
- `baseL = 1.0 → 16.0` linear (4 full stops above SDR white) ALL collapsed onto Display P3 **`251–252/255`** with **`0–2 LSB`** of texture because `negEV = -0.80` (`gNeg = 0.574`) + `softShoulderLinear(0.90)` clamped every plane to `1.000`, `emitterBias` boosted clipped `0/+EV` planes by `2.5×–3.5×`, and `white-point anchor` + bright S-curve pushed lit walls back up to `1.0`.
- Standard HDR+ / Night Sight Bayer DNG bursts passed `linear: false` (Apple's full `boostAmount = 1.0` + `localToneMapAmount = 1.0` into 8-bit `.RGBA8`), then re-processed them through Mertens + `restoreWhitePointAndContrast` (up to `1.22×`) + flat global Night Sight lift (`+0.20..+1.15 EV`).
- `spliceLinearHighlights` and `mergeLinear16FAndCompress` blocked unclipped `-2.5 EV` bulb filaments via `rLuma < pLuma * 0.45` and clamped recovered highlights back up with `max(pRGB, mixed)`.
- Night Sight only injected `-EV` frames when `clippedHighlightFraction > 0.08` (8%), missing 1.5%–5% indoor LED bulbs.

### Fixes Applied
1. **`LaplacianExposureFusion.metal` & `HybridHDREngine.swift`:**
   - Added 4 Metal kernels (`logLuminanceQuarterR16F`, `bilateralLogBaseHR16F`, `bilateralLogBaseVR16F`, `applyDurandLocalToneMapToSDR`) implementing **scene-adaptive edge-preserving log-bilateral tone mapping** (Durand & Dorsey 2002 / GCam HDR+ LTM principle) at 1/4-res `r16Float` (~10× lower VRAM than the legacy 7-pyramid graph).
   - `computeWhiteRefLinear(hdrLinear:)` measures P99.9 linear scene peak: SDR scenes (`whiteRef <= 1.05`) keep white walls crisp (`0.85 → ~237/255` P3 untouched), while extreme LED scenes (`whiteRef = 4..16+`) allocate upper display range smoothly across lit wall (`~225`), glare (`~239`), bulb rim (`~242`), and core (`~253`) while retaining **`22–34 LSB`** of surface texture!
   - Fixed `spliceLinearHighlights`: lowered `clipLow/clipHigh` (`0.78/0.96`), anchored ghost guard at `min(pLuma, 1.2) * 0.45`, and trusted unclipped `-2.5 EV` `mixed` data directly (removed `max(pRGB, mixed)` clamp-up). Removed destructive `emitterBias`.
2. **`HDRMergeEngine.swift`:**
   - Routed **ALL** multi-frame Bayer/ProRAW DNG bursts (`dngFrames.count >= 2`) through the 16-bit extended-linear float pipeline (`mergeLinear16FAndCompress` → `durand_log_ltm`) so Apple's 8-bit `linear: false` curve never double-processes/clips DNG bursts!
   - Lowered `refHighlightCeiling` (`0.90 → 0.82`) and fixed ghost guard (`min(refL, 1.2) * 0.45`).
   - For HEIC bursts: removed `refL > 0.78 && tCompL < refL - ghostLow` rejection; capped `restoreWhitePointAndContrast` (`maxGain <= 1.10`, only when `refP995 < 0.94 && fusedP995 < 0.84`, tapering down above `0.78`); switched **both** Night Sight lift loops (Mertens & Wiener FFT) to **shadow-weighted lift** tapering to `0.0 EV` above `0.58` perceptual.
3. **`ExposureFusionMath.swift`, `MotionMeterMath.swift`, `ToneMappingMath.swift`:**
   - Balanced bright-emitter weighting (`desiredE = 0.78 - 0.36 * sClip`) so HEIC Mertens keeps luminous **unclipped** highlight detail (`~0.83`) instead of forcing clipped `0.96/1.0` frames.
   - Lowered Night Sight highlight-protection threshold (`0.08 → 0.015`, i.e., `1.5%` LED bulb), injecting `-2.0 EV` (plus `-1.0 EV` for `>= 4f`).
   - Added pure `ToneMappingMath.compressHDRBase(linearLuma:whiteRef:shadowLift:)` matching `applyDurandLocalToneMapToSDR` for direct unit-test execution.
4. **`CameraCaptureEngine.swift`:**
   - Guarded `dualRescuePending`'s `rescueUseBayer` with `abs(device.videoZoomFactor - 1.0) < 0.01` so zoomed `Dual-ProRAW` shots (`2×`/`4×`) never request Bayer RAW outside `1×` zoom.
   - *(Documented Apple AVFoundation note: `.balanced` ProRAW can override manual exposure in dark scenes; at `1×`, Shot 2 uses `.speed` Bayer RAW to strictly honor `-2.5 EV`.)*
5. **Tests:** Updated `FinalCamCoreVerify/main.swift` and `Tests/FinalCamCoreTests/ComputationalTests.swift`, adding `Build #30 LED highlight compression & unclipped detail preservation`.

---

## 4. Automated Verification Results (Build #30, Run `52703180298`)

- **Executed Tests (`FinalCamCoreVerify`):** **20 passed, 0 failed** (including `Build #30 LED highlight compression & unclipped detail preservation` — `0.26 ms`).
- **Compiled-Only XCTest Targets:** `FinalCamCoreTests` (`swift build --build-tests`: **Build complete! (6.97 sec)**); XCTest execution is not run on Linux ARM64 iDroid.
- **Metal Shaders (`-Wall`, `iphoneos` & `iphonesimulator`):** All **6** shaders — **0 errors, 0 warnings** (all **12** `.log` files are `0` B).
- **`default.metallib`:** `201,340` B — all **4** new Build #30 kernels (`logLuminanceQuarterR16F`, `bilateralLogBaseHR16F`, `bilateralLogBaseVR16F`, `applyDurandLocalToneMapToSDR`) plus existing kernels verified present; `FinalCam` Mach-O contains `"durand_log_ltm"`.
- **Swift Compiler Warnings:** **0** FinalCam/StylePortCore warnings (`build.log`: only 1 benign iDroid `Metal.xctoolchain` already-registered warning + 3 `appintentsmetadataprocessor` lines).
- **Static Audit (`audit_v4.py`):** **72 Swift + 6 Metal files — 0 issues**.
- **License & Model Checksums:** `StylePortCore.framework/LICENSE` (`5,163` B, `MITNC-1.0` & `NO CLAUDE EXCLUSION` intact); all 5 model SHA-256s matched `ios-build.yml`.

---

## 5. Items Still `NOT VERIFIED` (Requires Physical iPhone 17 Pro Max)

1. Real LED-bulb & brightly-lit-wall photos across **HDR Enhanced (`MaxHDR`, `DualRAW`, `ProRAW+`, `Bayer+`)**, **Standard HDR+ (12 MP Bayer & 24/48 MP HEIC)**, and **Night Sight** — inspect exact `durand_log_ltm(w=...)` stage tags in Diagnostics/Metadata and confirm bulb rim/filament & nearby wall plaster stay detailed without washout or dark halos.
2. Normal daylight / indoor SDR scenes (no bulb) confirming crisp white walls (~`230–240/255`) with zero flat/grey dimming.
3. `Dual-ProRAW` `1×` `.speed` Bayer rescue timing/color matching vs `0.5×`/`4×` `.balanced` ProRAW rescue (check actual EXIF exposure ratio in `highlight_splice(scale=...)`!).
4. Interactive `Fine Detail Preserve`, `Skin Detail Recovery`, and `Natural Skin Tone` sliders with `Skin Smoothing = 0`, plus the 8 `ZEISS ...` display labels & Vault compatibility.
5. Hardware `lockForConfiguration`, `CMTime` clamping, session interruption recovery, pinch-out depth re-enable, `8×` AI Depth fallback, iOS 27 Photos Soft Skin + Glow + Grain + Blur (upstream `Texture.swift` still skips Find Faces on mirrored selfies carrying `imir`), 480 px Gallery thumbnail speed, and XCTest execution on macOS/iOS.
