# FinalCam — iPhone 17 Pro Max Hardware Capability Matrix

**Target Device:** iPhone 17 Pro Max  
**OS Target:** iOS 17.0+ (Center Stage `dynamicAspectRatio` & Liquid Glass UI hooks guarded for iOS 26+/27+; Apple Photos Texture/Grain requires iOS 27)  
**Policy:** Every hardware specification below is cited from Apple's official technical specifications or reputable teardown/review sources. Every AVFoundation runtime combination is marked **Verify at Runtime** and queried dynamically by `CameraCapabilityDetector` before configuring `AVCaptureSession`.

---

## 1. Documented Physical Camera Specifications

| Spec | Fusion Main (Wide) | Fusion Ultra Wide | Telephoto (Tetraprism) | Center Stage Front |
|---|---|---|---|---|
| **Sensor Resolution** | 48 MP (quad-pixel Bayer; 12 MP binned / 24 MP fused / 48 MP native) | 48 MP | 48 MP | 18 MP (square sensor) |
| **Sensor Size / Pixel Pitch** | 1/1.28", 1.22 µm native (2.44 µm quad-pixel effective) | 1/2.55", 0.7 µm | 1/2.55", 0.7 µm | Larger square sensor (exact pitch unconfirmed publicly; query FOV at runtime) |
| **Physical Aperture** | `f/1.78` (fixed) | `f/2.2` (fixed) | `f/2.8` (fixed) | `f/1.9` (fixed) |
| **Equivalent Focal Length** | 24 mm (plus 1.2× / 28 mm, 1.5× / 35 mm, 2× / 48 mm 12 MP crops) | 13 mm (120° FOV) | ~100 mm (4× optical); 200 mm (8× optical-quality 12 MP sensor crop) | Wide FOV supporting Center Stage auto-framing |
| **Stabilization** | 2nd-gen sensor-shift OIS | Electronic / macro AF | 3D sensor-shift OIS | Electronic / ultra-stabilized video |
| **Autofocus** | 100% Focus Pixels (dual-pixel AF) | Autofocus with Focus Pixels (macro capable) | Autofocus | Autofocus with Focus Pixels |
| **Supplemental Depth** | Rear dToF LiDAR (via `ARKit` / paired virtual device) | Stereo disparity paired with Main (`builtInDualWideCamera` / `builtInTripleCamera`) | Stereo disparity paired with Main (`builtInTripleCamera`) | TrueDepth IR depth (`builtInTrueDepthCamera` if exposed; verify runtime) |
| **Variable Physical Aperture** | **NO** (iPhone 18 Pro only: 6-blade `f/1.48–f/4.0`) | **NO** | **NO** | **NO** |

---

## 2. AVFoundation Capability Matrix (Public APIs)

> **Legend:**  
> - **Documented** = Guaranteed or specified by Apple documentation / hardware spec, still confirmed dynamically in `CameraCapabilityDetector`.  
> - **Verify at Runtime** = Depends on exact active `AVCaptureDevice.Format`, session topology (physical vs. virtual device), OS build, or mutual-exclusion rules on iPhone 17 Pro Max. Never hardcoded.

| Capability | Main (`builtInWideAngleCamera`) | Ultra-Wide (`builtInUltraWideCamera`) | Telephoto (`builtInTelephotoCamera`) | Front (`builtInTrueDepthCamera` / `builtInWideAngleCamera`) |
|---|---|---|---|---|
| **Maximum supported photo resolution** | Up to `8064×6048` (48 MP) when `sessionPreset = .photo` & `maxPhotoQualityPrioritization >= .balanced` — **Verify at Runtime** (`supportedMaxPhotoDimensions`) | Up to `8064×6048` (48 MP) — **Verify at Runtime** (`supportedMaxPhotoDimensions`) | Up to `8064×6048` (48 MP) — **Verify at Runtime** (`supportedMaxPhotoDimensions`) | Up to ~18 MP square/aspect crop (`dynamicDimensions` / `supportedMaxPhotoDimensions`) — **Verify at Runtime** |
| **Bayer RAW** | Documented via `availableRawPhotoPixelFormatTypes` filtered by `isBayerRAWPixelFormat(_:)` on physical device (usually 12 MP 14-bit RGGB; 48 MP Bayer **Verify at Runtime**) | Typically supported on physical ultra-wide — **Verify at Runtime** | Typically supported on physical telephoto — **Verify at Runtime** | Historically unsupported on front TrueDepth; query `availableRawPhotoPixelFormatTypes` — **Verify at Runtime** |
| **Apple ProRAW** | Documented on iPhone 17 Pro Max (`isAppleProRAWSupported`, `isAppleProRAWEnabled = true` **before** `startRunning()`); 12 MP & 48 MP — **Verify at Runtime** | Supported on Pro phones (12 MP / 48 MP) — **Verify at Runtime** | Supported on Pro phones (12 MP / 48 MP) — **Verify at Runtime** | Typically unsupported — **Verify at Runtime** |
| **Depth (`AVDepthData`)** | On **virtual** `builtInTripleCamera` / `builtInDualWideCamera` (`isDepthDataDeliverySupported`); physical single wide device alone usually `false` — **Verify at Runtime** | Virtual dual-wide / triple camera — **Verify at Runtime** | Virtual triple camera — **Verify at Runtime** | On `builtInTrueDepthCamera` (`isDepthDataDeliverySupported`) — **Verify at Runtime** |
| **Portrait Effects Matte (`AVPortraitEffectsMatte`)** | Requires `isDepthDataDeliveryEnabled = true` & `isPortraitEffectsMatteDeliverySupported` — **Verify at Runtime** | Depends on active virtual device & depth — **Verify at Runtime** | Depends on active virtual device & depth — **Verify at Runtime** | Requires `isDepthDataDeliveryEnabled = true` on TrueDepth — **Verify at Runtime** |
| **Semantic Mattes (`AVSemanticSegmentationMatte`)** | Query `availableSemanticSegmentationMatteTypes` (`.skin`, `.hair`, `.teeth`, `.glasses`, `.sky`) — **Verify at Runtime** | Query dynamically — **Verify at Runtime** | Query dynamically — **Verify at Runtime** | Query dynamically — **Verify at Runtime** |
| **Multi-frame capture (`AVCapturePhotoBracketSettings`)** | Bayer RAW / processed formats up to `maxBracketedCapturePhotoCount` (typically 4 per call); **ProRAW disallowed**; **Verify at Runtime** | Query `maxBracketedCapturePhotoCount` — **Verify at Runtime** | Query `maxBracketedCapturePhotoCount` — **Verify at Runtime** | Processed brackets only if `maxBracketedCapturePhotoCount > 0` — **Verify at Runtime** |
| **Manual Exposure / ISO / Focus / WB** | Physical device supports `.custom` exposure duration & ISO (`activeFormat.minExposureDuration`..`maxExposureDuration`, `minISO`..`maxISO`), lens position, WB gains | Physical device only — **Verify at Runtime** | Physical device only — **Verify at Runtime** | Verify `isExposureModeSupported(.custom)` — **Verify at Runtime** |
| **HEIF / JPEG & HDR Gain Map** | Documented (`AVVideoCodecType.hevc`, `.jpeg`, `isResponsiveCaptureEnabled`, `kCGImageAuxiliaryDataTypeHDRGainMap`) | Documented | Documented | Documented |
| **Dynamic Aspect Ratio / Center Stage** | N/A (fixed 4:3 sensor) | N/A (fixed 4:3 sensor) | N/A (fixed 4:3 sensor) | `activeFormat.supportedDynamicAspectRatios` (`1x1`, `3x4`, `4x3`, `9x16`, `16x9`) + `AVCaptureSmartFramingMonitor` — **Verify at Runtime** |

---

## 3. Mandatory Pre-`startRunning()` Configuration Order

AVFoundation throws exceptions or silently drops features if configured in the wrong order. `CameraCaptureEngine` enforces this sequence inside `session.beginConfiguration() ... session.commitConfiguration()` **before** `session.startRunning()`:

1. Set `session.sessionPreset = .photo`.
2. Add the selected `AVCaptureDeviceInput` (physical camera for Bayer RAW / bursts / manual exposure; virtual `builtInTripleCamera` or `builtInTrueDepthCamera` for Portrait depth & mattes).
3. Select the optimal `device.activeFormat` matching desired resolution, frame rate, and dynamic range / HDR / Center Stage capability (locked with `lockForConfiguration()`).
4. Add `AVCapturePhotoOutput` and `AVCaptureVideoDataOutput` (for live viewfinder `MotionMeter` + preview histograms + optional live overlays).
5. Configure `photoOutput.maxPhotoQualityPrioritization = .quality` (or `.balanced` when thermally constrained).
6. Query and configure **`photoOutput.isAppleProRAWEnabled`** *before* reading `availableRawPhotoPixelFormatTypes` or calling `startRunning()`.
7. Set **`photoOutput.maxPhotoDimensions`** to the largest supported dimension from `device.activeFormat.supportedMaxPhotoDimensions` (never exceed active format ceiling).
8. Query `photoOutput.isDepthDataDeliverySupported`. Only when `true` (and compatible with current RAW/format choice):
   - Set `photoOutput.isDepthDataDeliveryEnabled = true`
   - If `isPortraitEffectsMatteDeliverySupported`, set `isPortraitEffectsMatteDeliveryEnabled = true`
   - Set `enabledSemanticSegmentationMatteTypes = photoOutput.availableSemanticSegmentationMatteTypes`
9. Set `photoOutput.isResponsiveCaptureEnabled` / `isFastCapturePrioritizationEnabled` only when supported and not conflicting with RAW/depth.
10. Commit configuration and start running on the dedicated serial `sessionQueue`.

> **Critical Mutual Exclusions Handled Safely:**
> - **ProRAW + Bracketed Capture:** Never attempt `AVCapturePhotoBracketSettings` with ProRAW pixel formats.
> - **48 MP Max Resolution + Depth/RAW:** On some devices, 48 MP disables simultaneous depth delivery or Bayer RAW. `CameraCapabilityDetector` probes both `isDepthDataDeliverySupported` and `availableRawPhotoPixelFormatTypes` for every resolution preset and exposes only verified combinations in the UI (showing disabled modes with clear explanatory tooltips).
> - **Virtual Device + Manual Exposure / Pure Bayer RAW:** `builtInTripleCamera` automatically switches lenses at `virtualDeviceSwitchOverVideoZoomFactors` and provides stereo `AVDepthData`, but restricts manual custom exposure and pure Bayer RAW. FinalCam cleanly switches between **Physical Camera Topology** (Standard / ProRAW / Bayer HDR+ / Night Sight / Process Zero) and **Virtual Depth Topology** (Portrait / Depth Bokeh).

---

## 4. Runtime Verification Export

Because no physical iPhone 17 Pro Max is attached to the build/research host, `CameraDiagnostics` includes a one-tap **"Dump Hardware Capability Matrix"** action that records, on the actual device:

- Hardware model identifier (`utsname`), iOS version, thermal state, memory footprint
- Every discovered `AVCaptureDevice` (`deviceType`, `position`, `uniqueID`, `isVirtualDevice`, `constituentDevices`, `virtualDeviceSwitchOverVideoZoomFactors`)
- Per-device `activeFormat.supportedMaxPhotoDimensions`, `minISO`/`maxISO`, `minExposureDuration`/`maxExposureDuration`, `supportedDynamicAspectRatios`, `isSmartFramingSupported`
- Per-topology `photoOutput.isAppleProRAWSupported`, `availableRawPhotoPixelFormatTypes` (classified as Bayer vs ProRAW), `maxBracketedCapturePhotoCount`, `isDepthDataDeliverySupported`, `isPortraitEffectsMatteDeliverySupported`, `availableSemanticSegmentationMatteTypes`

Until captured on a physical iPhone 17 Pro Max, every **"Verify at Runtime"** row remains labelled `NOT VERIFIED` in our release report.
