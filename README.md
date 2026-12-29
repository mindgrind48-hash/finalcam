# FinalCam

Research-first native iOS computational photography camera targeting **iPhone 17 Pro Max**, built with Swift, SwiftUI, AVFoundation, Metal, Core Image, Vision, ARKit, ImageIO, and PhotoKit.

- **Bundle Identifier:** `com.mindgrind.freshcam`
- **CI Runner:** `ubuntu-24.04-arm` (Linux ARM64 + `owngoal-dev/xcodebuild-linux-action-arm64@v1.3.0` / iDroid Xcode 27.3)
- **Signing Status:** CI builds an **unsigned** IPA artifact (`FinalCam.ipa`). You must sign it using Sideloadly, SideStore, AltStore, or Xcode before installing on an iPhone.

## Core Capabilities

1. **Dynamic Hardware Capability Detection (`CameraCapabilityDetector`)** — Queries actual physical (`0.5×`, `1×`, `4×`, `Front`) and virtual (`builtInTripleCamera`, `builtInTrueDepthCamera`) topologies, `supportedMaxPhotoDimensions`, Bayer RAW vs Apple ProRAW pixel formats, `maxBracketedCapturePhotoCount`, depth, Portrait/semantic mattes, LiDAR ARKit availability, and iOS 26+ Center Stage `dynamicAspectRatio` at runtime.
2. **HDR+ Inspired Engine (`HDRMergeEngine`, `FrameAlignmentEngine`, `ToneMappingEngine`, `HDRPlus.metal`, `Demosaic.metal`, `ToneMapping.metal`)** — Backlit-portrait scene analyzer choosing between constant highlight-protecting Bayer bursts (anti-ghosting) and hybrid EV brackets (static extreme backlight), pyramid alignment with subpixel refinement, noise-aware Wiener shrinkage merging, RCD-inspired gradient-directed demosaicing, filmic/AgX shoulder roll-off, and balanced face-aware tone mapping.
3. **Night Sight Inspired Engine (`MotionMeter`, `NightSightEngine`)** — Live viewfinder block-matching optical flow estimating camera handshake vs subject motion, adaptive burst length & shutter caps (thermal-aware!), noise-aware merging, low-light Minkowski-norm AWB, and natural dark-sky night tone rendering.
4. **Independent Skin Smoothing & Texture Engine (`SkinTextureEngine`, `FaceDetectionEngine`, `SubjectSegmentationEngine`, `SkinTexture.metal`)** — Real 3-band edge-preserving frequency separation (Base / Blemish Mid-Band / Pore High-Band) using native semantic mattes or adaptive YCbCr cheek-calibrated skin likelihood, strictly protecting eyes, eyebrows, eyelashes, lips, teeth, hair, and glasses, plus deterministic seeded film grain.
5. **Depth & Optical Bokeh Engine (`DepthCaptureEngine`, `PortraitBokehEngine`, `OpticalBokeh.metal`)** — Explicit depth source provenance (`CAPTURED_STEREO`, `CAPTURED_TRUEDEPTH`, `CAPTURED_LIDAR`, `CAPTURED_MATTE`, or `ESTIMATED_VISION`), joint-bilateral depth edge refinement, thin-lens Circle-of-Confusion simulator (clearly labelled **Computational DoF** — iPhone 17 Pro Max has fixed physical apertures), and 5 original optical PSF profiles (`Neutral Round`, `Creamy Classic`, `Swirly Vintage`, `Hex Spatial`, `Cine Triangle`).
6. **Immutable Vault, Gallery & Non-Destructive Editor** — Preserves original HEIC, original DNG/RAW, HDR gain maps, depth maps + calibration headers, semantic mattes, and JSON edit history stacks with undo/redo, before/after comparison, reset to original, and Photos Library export.
7. **Optional Apple Photos iOS 27 Styles 3 Export (`ShalielieBridge` + `StylePortCore`)** — Vendors pure-Swift `StylePortCore` from `nathanatgit/Shalielie` (`v0.7.5`, MediaPipe excluded) strictly under its verbatim `MITNC-1.0` license (`Vendor/StylePortCore/LICENSE`). Always creates a separate compatibility copy and verifies ImageIO decoding & auxiliary preservation; never overwrites originals.
8. **Developer Diagnostics (`CameraDiagnostics`, `DiagnosticsView`)** — Structured event logs, runtime hardware capability readout, and privacy-safe JSON report export (strips GPS/location & media by default).

## Documentation

- [`docs/RESEARCH.md`](docs/RESEARCH.md) — Verified primary research & 98/100 research gate evaluation
- [`docs/HARDWARE_CAPABILITY_MATRIX.md`](docs/HARDWARE_CAPABILITY_MATRIX.md) — iPhone 17 Pro Max hardware specs & runtime query matrix
- [`docs/SHALIELIE_INTEGRATION.md`](docs/SHALIELIE_INTEGRATION.md) — Complete Shalielie v0.7.5 audit, 12-question review & MITNC-1.0 compliance
- [`docs/COMPUTATIONAL_PHOTOGRAPHY_DESIGN.md`](docs/COMPUTATIONAL_PHOTOGRAPHY_DESIGN.md) — Mathematical pipeline specifications
- [`docs/TECHNICAL_RISKS.md`](docs/TECHNICAL_RISKS.md) — Risk register & mitigations
- [`docs/IMPLEMENTATION_PLAN.md`](docs/IMPLEMENTATION_PLAN.md) — Architecture, CI, unit tests & 15-scene device evaluation matrix
- [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md) — Open-source / source-available notices & `MITNC-1.0` flow-down

## Building & Testing

### Linux ARM64 CI (Automated)
`.github/workflows/ios-build.yml` runs on `ubuntu-24.04-arm`, verifies `StylePortCore` license & profiles, downloads SHA-256-verified XcodeGen `2.48.0`, executes `FinalCamCoreVerify` deterministic unit tests (`11/11`) plus `swift build --build-tests` compile verification for `FinalCamCoreTests`, compiles all 5 Metal shaders with `-Wall` for both simulator and device targets, builds `FinalCam` Release (`arm64`, unsigned), verifies Bundle ID `com.mindgrind.freshcam`, and uploads `FinalCam-unsigned-ipa` (`FinalCam.ipa` + `FinalCam.ipa.sha256` + `BUILD_INFO.txt`).

### macOS Local Build
```bash
xcodegen generate --spec project.yml
open FinalCam.xcodeproj
```

### Installing the Unsigned IPA
Download `FinalCam.ipa` from GitHub Actions artifacts and sign/install via **SideStore**, **AltStore**, **Sideloadly**, or **LiveContainer**. With a free Apple ID, sideloaded apps require refreshing every 7 days.

## Important Hardware & Legal Notes

- **Fixed Physical Aperture:** The iPhone 17 Pro Max does **not** have the iPhone 18 Pro's variable physical aperture. All f-stop sliders (`f/1.4–f/16`) apply computational depth-of-field simulation.
- **Physical Device Verification:** Unit tests and ARM64 compilation are automated in CI. Physical-device camera/depth/thermal tests remain marked `NOT VERIFIED` until run on an actual iPhone 17 Pro Max.
- **License Separation:** First-party FinalCam code is MIT licensed (`LICENSE`). `Vendor/StylePortCore/` is governed exclusively by `MITNC-1.0` (`Vendor/StylePortCore/LICENSE`).
