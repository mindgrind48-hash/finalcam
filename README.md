# FinalCam

Research-first native iOS computational photography camera targeting **iPhone 17 Pro Max**, built with Swift, SwiftUI, AVFoundation, Metal, Core Image, Core ML, Vision, ARKit, ImageIO, and PhotoKit.

- **Bundle Identifier:** `com.mindgrind.freshcam`
- **CI Runner:** `ubuntu-24.04-arm` (Linux ARM64 + `owngoal-dev/xcodebuild-linux-action-arm64@v1.3.0` / iDroid Xcode 27.3)
- **Signing Status:** CI builds an **unsigned** IPA artifact (`FinalCam.ipa`). You must sign it using Sideloadly, SideStore, AltStore, or Xcode before installing on an iPhone.

## Core Capabilities

1. **Dynamic Hardware Capability Detection (`CameraCapabilityDetector`)** — Queries actual physical (`0.5×`, `1×`, `4×`, `Front`) and virtual (`builtInTripleCamera`, `builtInTrueDepthCamera`) topologies, `supportedMaxPhotoDimensions` (12 MP Bayer RAW probe before 48 MP ProRAW), `maxBracketedCapturePhotoCount`, depth zoom ranges (`supportedVideoZoomRangesForDepthDataDelivery`), Portrait/semantic mattes, LiDAR ARKit availability, and iOS 26+ dynamic aspect ratios at runtime using lock-checked `withDeviceLock`.
2. **HDR+ & HDR Enhanced Engines (`HDRMergeEngine`, `HybridHDREngine`, `FrameAlignmentEngine`, `ToneMappingEngine`, `HDRPlus.metal`, `Demosaic.metal`, `ToneMapping.metal`, `LaplacianExposureFusion.metal`)** — Capture-first/merge-later burst vault, Sobel edge-proxy anchor alignment, **AI HDR** subject-priority exposure, plus optional 12 MP **HDR Enhanced** (default OFF in Settings) running a 7-pyramid fused 16-bit Extended Linear Display P3 (`rgba16Float`/`r16Float`) Luminance-Only 6-level Laplacian pyramid ranked `#1 Max HDR` → `#2 Dual-ProRAW Rescue` → `#3 Bayer HDR+` → `#4 ProRAW Fusion` → `#5 Classic Merge`.
3. **Night Sight Inspired Engine (`MotionMeter`, `NightSightEngine`)** — Live gyroscope + optical-flow motion metering, thermal-aware burst caps, streaming `vDSP_fft2d_zip` Wiener merge, low-light AWB, and unit-preserving soft-knee night tone lift.
4. **Independent Skin Smoothing & Texture Engine (`SkinTextureEngine`, `FaceDetectionEngine`, `SubjectSegmentationEngine`, `SkinTexture.metal`)** — Proxy-normalized 3-band guided-filter frequency separation using native semantic mattes or adaptive YCbCr skin likelihood, strictly protecting eyes, eyebrows, eyelashes, lips, teeth, hair, and glasses, plus hue-preserving luminance ratio scaling and deterministic seeded film grain.
5. **Depth, 8× Optical-Quality Portrait & Calibrated Bokeh (`DepthCaptureEngine`, `PortraitBokehEngine`, `AIDepthEstimator`, `OpticalBokeh.metal`)** — Explicit depth source provenance (`CAPTURED_STEREO`, `CAPTURED_TRUEDEPTH`, `CAPTURED_LIDAR`, `CAPTURED_MATTE`, `ESTIMATED_NEURAL` via bundled Apache-2.0 `DepthAnythingV2SmallF16.mlpackage`, or `ESTIMATED_VISION`), Auto Face-Lock focus, 2-pass half-res bokeh + full-res composite (`> 1600 px`), **8** trademark-free calibrated optical bokeh profiles (`Classic`, `Creamy`, `Swirl`, `Wide`, `Triangle`, `Oval`, `Flare`, `Mirror`), and `24–200 mm` virtual lens chips.
6. **Immutable Vault, Gallery & Non-Destructive Editor** — Preserves original HEIC, original DNG/RAW, HDR gain maps, validated depth sidecars, linear matte PNGs, and JSON edit history stacks with undo/redo, compare, reset, **3 clear Save buttons** (`Original + Portrait/Styles 3`, `Merged + Portrait/Styles 3`, `Merged Only Clean`), and plain-English `ⓘ` help buttons (`InfoHelpButton`).
7. **Apple Photos iOS 27 Styles 3 Export & Importer (`ShalielieBridge` + `StylePortCore` + `MediaPipe`)** — Vendors `StylePortCore` from `nathanatgit/Shalielie` (`v0.7.5-swift`, `MITNC-1.0` verbatim at `Vendor/StylePortCore/LICENSE`) with upstream `MediaPipeFaces.swift`, SHA-256-verified `MediaPipeTasksVision` `1.2.0` XCFrameworks, `face_landmarker.task`, `selfie_multiclass_256x256.tflite` (Apache-2.0), plus `TileSwap.swift` (with ISO 21496-1 `tmap` neutralization and `ipco` cache pre-seeding) for grafting merged pixels into intact native HEIC item graphs.
8. **Developer Diagnostics (`CameraDiagnostics`, `DiagnosticsView`)** — Structured event logs, runtime hardware capability readout, Front custom-exposure probe, depth zoom-range log, and privacy-safe JSON report export.

## Documentation

- [`docs/RELEASE_VALIDATION.md`](docs/RELEASE_VALIDATION.md) — Verified CI build, test, shader, checksum, and unverified-hardware report
- [`docs/RESEARCH.md`](docs/RESEARCH.md) — Verified primary research notes
- [`docs/HARDWARE_CAPABILITY_MATRIX.md`](docs/HARDWARE_CAPABILITY_MATRIX.md) — iPhone 17 Pro Max hardware specs & runtime query matrix
- [`docs/SHALIELIE_INTEGRATION.md`](docs/SHALIELIE_INTEGRATION.md) — Shalielie v0.7.5 audit & `MITNC-1.0` compliance
- [`docs/COMPUTATIONAL_PHOTOGRAPHY_DESIGN.md`](docs/COMPUTATIONAL_PHOTOGRAPHY_DESIGN.md) — Mathematical pipeline specifications
- [`docs/TECHNICAL_RISKS.md`](docs/TECHNICAL_RISKS.md) — Risk register & mitigations
- [`docs/IMPLEMENTATION_PLAN.md`](docs/IMPLEMENTATION_PLAN.md) — Architecture, CI, tests & device evaluation matrix
- [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md) — Third-party notices, SHA-256 pins & `MITNC-1.0` flow-down

## Building & Testing

### Linux ARM64 CI (Automated)
`.github/workflows/ios-build.yml` runs on `ubuntu-24.04-arm` (`main`, `dev/**`, `audit/**`), verifies `StylePortCore` license & profiles, fetches SHA-256-verified MediaPipe `1.2.0`, `DepthAnythingV2SmallF16.mlpackage`, and XcodeGen `2.48.0`, executes:
- **Executed tests:** `FinalCamCoreVerify` deterministic CLI suite (**18/18** checks)
- **Compiled-only XCTest targets:** `FinalCamCoreTests` (via `swift build --build-tests`; XCTest execution is skipped on Linux ARM64 iDroid) and `FinalCamAppTests`
- **All 6 Metal shaders (`-Wall`, device + simulator):** `Demosaic`, `HDRPlus`, `LaplacianExposureFusion`, `OpticalBokeh`, `SkinTexture`, `ToneMapping`
- **Unsigned Release IPA:** `FinalCam.ipa` (`arm64`, `com.mindgrind.freshcam`), `FinalCam.ipa.sha256`, `BUILD_INFO.txt`

### macOS Local Build
```bash
xcodegen generate --spec project.yml
open FinalCam.xcodeproj
```

### Installing the Unsigned IPA
Download `FinalCam.ipa` from GitHub Actions artifacts and sign/install via **SideStore**, **AltStore**, **Sideloadly**, or **Xcode**. With a free Apple ID, sideloaded apps require refreshing every 7 days.

## Important Hardware & Legal Notes

- **Fixed Physical Aperture:** The iPhone 17 Pro Max does **not** have a variable physical aperture. All f-stop sliders (`f/1.4–f/16`) apply computational depth-of-field simulation.
- **Physical Device Verification:** Static checks, `FinalCamCoreVerify`, Metal `-Wall` compilation, and ARM64 Release packaging are automated in CI. Physical iPhone 17 Pro Max camera, depth, ProRAW, `tmap` neutralization, MediaPipe Soft Skin, and thermal/VRAM runtime tests remain **`NOT VERIFIED`** until tested on hardware.
- **License Separation:** First-party FinalCam code is MIT licensed (`LICENSE`). `Vendor/StylePortCore/` is governed exclusively by `MITNC-1.0` (`Vendor/StylePortCore/LICENSE`). MediaPipe & Depth Anything V2 Small are Apache-2.0.
