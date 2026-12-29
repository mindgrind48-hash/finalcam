# FinalCam — Implementation, Test & Release Plan

## 1. Repository & Project Structure

```
finalcam/
├── project.yml                         # XcodeGen 2.48.0 spec (Bundle ID: com.mindgrind.freshcam)
├── Package.swift                       # Pure-Swift cross-platform FinalCamCore + FinalCamCoreTests (Linux/macOS swift test)
├── LICENSE                             # FinalCam license
├── THIRD_PARTY_NOTICES.md              # Explicit MITNC-1.0 attribution & Section 2 flow-down for StylePortCore
├── README.md
├── .github/workflows/ios-build.yml     # ubuntu-24.04-arm + iDroid Xcode 27.3 CI workflow
├── docs/
│   ├── RESEARCH.md
│   ├── HARDWARE_CAPABILITY_MATRIX.md
│   ├── SHALIELIE_INTEGRATION.md
│   ├── COMPUTATIONAL_PHOTOGRAPHY_DESIGN.md
│   ├── TECHNICAL_RISKS.md
│   ├── IMPLEMENTATION_PLAN.md
│   └── RELEASE_VALIDATION.md           # Created after CI run with exact evidence
├── Vendor/
│   └── StylePortCore/                  # Vendored Shalielie v0.7.5 pure-Swift core (no MediaPipe, exact MITNC-1.0 LICENSE)
│       ├── LICENSE                     # Verbatim MITNC-1.0 license from nathanatgit/Shalielie
│       ├── Sources/StylePortCore/
│       └── Resources/Profiles/         # 45-15, 48-12, live-photo-video
├── Sources/
│   ├── FinalCamCore/                   # Pure-Swift computational photography & persistence domain models (100% testable on Linux!)
│   │   ├── Models/
│   │   │   ├── CameraModels.swift      # CaptureMode, LensChoice, ResolutionPreset, CapabilityMatrix, DepthSource
│   │   │   ├── EditRecipe.swift        # Non-destructive per-photo recipe, history stack, OpticalBokehProfile
│   │   │   ├── SettingsModels.swift    # Global defaults, session overrides, Auto vs Manual semantics
│   │   │   └── DiagnosticModels.swift  # Structured diagnostic log events & privacy-safe JSON exporter
│   │   ├── Computational/
│   │   │   ├── SceneAnalyzer.swift     # Luma histograms, clipping risk, backlit portrait detection, exposure planner
│   │   │   ├── MotionMeterMath.swift   # Block translational optical flow & adaptive Night Sight burst planner
│   │   │   ├── FrameAlignmentMath.swift# Coarse-to-fine pyramid SAD/SSD + subpixel parabolic alignment
│   │   │   ├── WienerMergeMath.swift   # Overlapping Hann-windowed 2D DFT Wiener temporal merge + ghost rejection
│   │   │   ├── DemosaicMath.swift      # Bayer CFA black/white normalize & RCD-inspired edge-directed demosaic
│   │   │   ├── ToneMappingMath.swift   # Filmic/AgX shoulder roll-off, face-aware exposure balance, night AWB
│   │   │   ├── SkinTextureMath.swift   # Fast guided filter, 3-band frequency separation, adaptive YCbCr skin model
│   │   │   └── OpticalBokehMath.swift  # Thin-lens CoC calculation, joint-bilateral depth refinement, 5 optical PSF kernels
│   │   └── Storage/
│   │       └── AssetBundleLayout.swift # Immutable original + sidecar + recipe serialization rules
│   └── FinalCamApp/                    # Native iOS SwiftUI + AVFoundation + Metal + Vision + ARKit + PhotoKit + SwiftData app
│       ├── App/
│       │   ├── FinalCamApp.swift
│       │   └── Info.plist
│       ├── Camera/
│       │   ├── CameraCapabilityDetector.swift
│       │   ├── CameraCaptureEngine.swift
│       │   ├── RawCaptureEngine.swift
│       │   ├── BurstCaptureController.swift
│       │   ├── MotionMeter.swift
│       │   └── DepthCaptureEngine.swift
│       ├── Processing/
│       │   ├── MetalContext.swift
│       │   ├── FrameAlignmentEngine.swift
│       │   ├── HDRMergeEngine.swift
│       │   ├── NightSightEngine.swift
│       │   ├── ToneMappingEngine.swift
│       │   ├── FaceDetectionEngine.swift
│       │   ├── SubjectSegmentationEngine.swift
│       │   ├── SkinTextureEngine.swift
│       │   ├── PortraitBokehEngine.swift
│       │   └── ProcessingPipeline.swift
│       ├── Interop/
│       │   └── ShalielieBridge.swift
│       ├── Storage/
│       │   ├── MetadataPreservationManager.swift
│       │   ├── PhotoAssetManager.swift
│       │   ├── NonDestructiveEditManager.swift
│       │   └── SettingsManager.swift
│       ├── Diagnostics/
│       │   └── CameraDiagnostics.swift
│       ├── Shaders/
│       │   ├── HDRPlus.metal
│       │   ├── Demosaic.metal
│       │   ├── ToneMapping.metal
│       │   ├── SkinTexture.metal
│       │   └── OpticalBokeh.metal
│       ├── UI/
│       │   ├── CameraView.swift
│       │   ├── CameraPreviewView.swift
│       │   ├── GalleryView.swift
│       │   ├── PhotoEditorView.swift
│       │   ├── SettingsView.swift
│       │   └── DiagnosticsView.swift
│       └── Resources/
│           └── Assets.xcassets/
└── Tests/
    ├── FinalCamCoreTests/              # Deterministic algorithm, metadata, recipe, and planner tests (runs in CI via swift test!)
    │   ├── ComputationalTests.swift
    │   ├── SkinAndBokehTests.swift
    │   └── PersistenceAndModelsTests.swift
    └── FinalCamAppTests/               # XCTest bundle for iOS app integration tests (compiled in Xcode project)
        └── IntegrationContractTests.swift
```

---

## 2. Build & CI Strategy

- **Runner:** `ubuntu-24.04-arm` (Linux ARM64, strictly verified via `uname -s` == `Linux` and `uname -m` == `aarch64`).
- **Action:** `owngoal-dev/xcodebuild-linux-action-arm64@v1.3.0` (`toolchain-xcode-27.3`, `xcode-27.3-trimmed.tar.zst`, `xcode-27.3-metal.tar.zst`).
- **Project Generator:** XcodeGen `2.48.0` (SHA-256 verified: `620c9f0dc10849f94728ab5df52d225ebab8187439dd6fee1925e59e80dff892`).
- **CI Steps:**
  1. Verify Linux ARM64 host.
  2. Verify vendored `StylePortCore` license (`MITNC-1.0`) and resource profiles (`45-15`, `48-12`, `live-photo-video`).
  3. Download & SHA-256-verify XcodeGen `2.48.0`.
  4. Inside iDroid guest:
     - Generate `FinalCam.xcodeproj`.
     - Compile ALL `Sources/FinalCamApp/Shaders/*.metal` shaders with `-Wall` for both `iphonesimulator` and `iphoneos` targets (and link `default.metallib`).
     - Run `swift test` on `FinalCamCore` + `FinalCamCoreTests` (capturing exact pass/fail log).
     - Build `FinalCam` scheme in `Release` configuration (`generic/platform=iOS`, `ARCHS=arm64`, unsigned).
  5. Validate `FinalCam.app` bundle: executable exists, `file` confirms `arm64`, `default.metallib` non-empty, `CFBundleIdentifier == com.mindgrind.freshcam`, `StylePortCore.framework` embedded with profiles & `LICENSE`.
  6. Package `dist/FinalCam.ipa` (explicitly labelled **UNSIGNED**), verify archive with `unzip -t`, compute `SHA-256` checksum, generate `BUILD_INFO.txt`.
  7. Upload artifacts (`FinalCam-unsigned-ipa`, `FinalCam-build-logs`).

---

## 3. Unit, Integration & Real-World Scene Test Matrix

### 3.1 Automated Unit Tests (`FinalCamCoreTests`)
- Camera capability decision logic (ProRAW vs Bayer bracket exclusion, 48 MP vs Depth mutual exclusion, front dynamic aspect ratios).
- `SceneAnalyzer`: backlit portrait detection, highlight clipping fraction, constant vs hybrid exposure bracket strategy.
- `MotionMeterMath` & `NightSightEngine` planner: static vs handheld vs moving-person vs thermal-critical burst lengths & shutter caps.
- `FrameAlignmentMath`: known subpixel shift recovery `(dx, dy)` within `< 0.25 px` on synthetic textured frames.
- `WienerMergeMath`: measurable SNR improvement (> +4 dB on 4 identical noisy frames) AND ghost rejection (moving object does NOT double into the reference frame!).
- `DemosaicMath`: synthetic Bayer RGGB/BGGR/GRBG/GBRG flat-color & checkerboard accuracy.
- `ToneMappingMath`: monotonic highlight shoulder roll-off (no clipping inversion), backlit face lift without blowing sky, night luminance remains darker than daylight HDR.
- `SkinTextureMath`: blemish variance decreases while high-frequency pore energy stays preserved; feature exclusion mask protects eyes/brows/lips/hair (`0.0` smoothing weight); deterministic seeded film grain.
- `OpticalBokehMath`: thin-lens CoC increases monotonically away from focal plane & decreases with higher f-number; all 5 optical PSF kernels normalize to `1.0`; joint bilateral depth refinement respects strong RGB edges.
- `EditRecipe` / `SettingsModels` / `AssetBundleLayout`: Codable round-trip, undo/redo history, original immutability, Auto vs Manual flag separation, privacy-safe diagnostics export strips GPS coordinates.

### 3.2 15 Real-World Physical-Device Evaluation Scenes (To Execute on iPhone 17 Pro Max)
| # | Scene | Primary Pipeline Check | Status |
|---|---|---|---|
| 1 | Person standing in front of bright sun | Backlit HDR+ / face visible / sun & sky roll-off | `NOT VERIFIED` |
| 2 | Person against bright sky | Sky detail + natural skin tone | `NOT VERIFIED` |
| 3 | Indoor dark face + bright window | Shadow SNR + window highlight retention | `NOT VERIFIED` |
| 4 | Night street, stationary buildings | Night Sight 8–12 frame merge, clean shadows | `NOT VERIFIED` |
| 5 | Night moving person | MotionMeter shutter cap, zero double face | `NOT VERIFIED` |
| 6 | Very dark indoor room | Low-light AWB, natural night contrast (not daylight-fake) | `NOT VERIFIED` |
| 7 | Portrait with complex hair edges | Joint bilateral depth + hair semantic matte | `NOT VERIFIED` |
| 8 | Portrait with glasses | Glasses exclusion matte + lens edge preservation | `NOT VERIFIED` |
| 9 | Multiple people in one frame | Multi-face ROI protection + per-face skin model | `NOT VERIFIED` |
| 10 | Ordinary Photo-mode image of person | FinalCam SkinTextureEngine + Shalielie fallback label | `NOT VERIFIED` |
| 11 | Night photo with no people | Noise reduction without artificial face lift | `NOT VERIFIED` |
| 12 | Front-camera portrait | Center Stage square sensor + TrueDepth depth check | `NOT VERIFIED` |
| 13 | Back-camera portrait | Virtual triple-cam disparity + LiDAR comparison | `NOT VERIFIED` |
| 14 | Bright landscape | Dynamic range + micro-contrast + 48 MP detail | `NOT VERIFIED` |
| 15 | Mixed artificial + natural lighting | White balance natural skin tone + highlight roll-off | `NOT VERIFIED` |

---

## 4. Branch & Release Protocol
- Develop on branch `dev/initial-implementation`.
- Keep `main` clean until CI succeeds and release checklist is audited.
- Run local source validation, syntax checks, license checks, and Swift brace/import audits before first push.
- Push to `dev/initial-implementation` to trigger `ubuntu-24.04-arm` CI. Inspect logs for every failure, fix root cause, re-push until green.
- Record final release validation report (`docs/RELEASE_VALIDATION.md`) with exact SHA, run URL, artifact size, SHA-256, verified vs. unverified features, and honest release score.
