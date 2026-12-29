# FinalCam — Shalielie Integration & License Analysis

**Primary Repository Inspected:** `https://github.com/nathanatgit/Shalielie`  
**Latest Stable Release:** `v0.7.5` (`Photographic Style Port v0.7.5`, published `2026-11-04`, HEAD commit `657e4ea`, pushed `2026-12-21`)  
**Files Audited (full local read-only clone):** `LICENSE`, `README.md`, `facts.md`, `swiftPort/Package.swift`, `swiftPort/project.yml`, `swiftPort/README.md`, `swiftPort/HANDOFF.md`, `swiftPort/Sources/StylePortCore/*.swift`, `swiftPort/Tests/StylePortCoreTests/*.swift`, `swiftPort/Resources/Profiles/`  
**Rule Compliance:** Original Shalielie repository was never modified or pushed to.

---

## 1. Crucial Distinction: Metadata Interoperability vs. Pixel Image Processing

Shalielie is **not** an RGB image-processing engine for skin smoothing, noise reduction, HDR, or bokeh. It is an **experimental ISO-BMFF / HEIC item-graph metadata interoperability tool** that enables Apple Photos (specifically iOS 27 Photos for Texture/Grain) to expose Photographic Styles 3 editing UI on photos that lacked the metadata tags.

Therefore, FinalCam separates concerns strictly:

| Responsibility | Owner in FinalCam |
|---|---|
| Real RGB skin smoothing, blemish suppression, pore preservation, texture adjust, film grain | **`SkinTextureEngine`** (FinalCam's own Metal + Vision + Core Image frequency-separation engine) |
| Optional Apple Photos iOS 27 Texture/Grain & Photographic Styles palette export | **`ShalielieBridge`** wrapping vendored pure-Swift **`StylePortCore`** (`v0.7.5-swift`, MediaPipe omitted) |
| Backup & original protection | **`PhotoAssetManager`** (original capture is ALWAYS kept immutable alongside any exported compatible copy) |

FinalCam remains **100% functional** for skin smoothing, texture editing, grain, HDR+, Night Sight, and bokeh even if Shalielie compatibility is disabled or unsupported for a given photo format.

---

## 2. License Analysis: `MITNC-1.0` (`MIT + NO CLAUDE`)

Shalielie switched from MIT to **`MIT + NO CLAUDE License (MITNC-1.0)`** (`SPDX-License-Identifier: LicenseRef-MITNC-1.0`, `Copyright (c) 2026 nathanatgit`) at commit `657e4ea`.

Key terms verified verbatim from `LICENSE`:

1. **Permission:** Granted free of charge to any person or entity **except** any Excluded Party.
2. **Excluded Party (Section 2(a)):** Anthropic, PBC, its affiliates, agents acting for Anthropic, and automated systems/models/crawlers operated by Anthropic (Claude, Claude Code, etc.).
   - *Note:* FinalCam is built in Google Antigravity using Google's Gemini models, **not** Anthropic/Claude. Under Section 2(c), independent third-party licensees are expressly permitted to use the Work for their own non-Anthropic purposes.
3. **Mandatory Notice and Flow-Down (Section 1):** Any copy, substantial portion, or derivative work **must** retain:
   - The `Copyright (c) 2026 nathanatgit` notice
   - The full MITNC-1.0 permission notice
   - **Section 2 (NO CLAUDE EXCLUSION)** verbatim
4. **Compliance Actions in FinalCam:**
   - Place vendored files cleanly inside `Vendor/StylePortCore/` with its own isolated `Vendor/StylePortCore/LICENSE` (exact verbatim copy of Shalielie's `MITNC-1.0` `LICENSE`).
   - Do **not** merge Shalielie code into FinalCam's own first-party source files or silently strip/relicense it.
   - Document license boundaries clearly in `THIRD_PARTY_NOTICES.md` and `README.md`.
   - Maintain `StylePortCore` as its own Xcode framework target (`StylePortCore.framework`) linked by FinalCam via `ShalielieBridge`.

---

## 3. Answers to All 12 Required Technical Questions

1. **Can its Swift implementation be integrated into a native Swift application?**  
   **Yes.** `swiftPort/Sources/StylePortCore/` is pure Swift (`Foundation`, `CoreGraphics`, `CoreVideo`, `ImageIO`, `UniformTypeIdentifiers`, `AVFoundation`, `VideoToolbox`, `Vision`) with zero Python, ffmpeg, or WebView dependencies. Its only external SPM dependency (`google-ai-edge/mediapipe`) is isolated inside `#if canImport(MediaPipeTasksVision) && canImport(UIKit)` in `MediaPipeFaces.swift`. Omitting `MediaPipeFaces.swift` and the Google models yields a zero-external-dependency, lightweight framework (~322 KB of donor/template profiles in `Resources/Profiles/`).

2. **Can it process photographs captured directly by FinalCam?**  
   **Conditionally yes.** FinalCam-captured HEICs (without Apple's native `metadata:styles` item) take `StylePorter`'s **full port (`photo-graph`)** route provided the HEIC has: (a) an embedded thumbnail (`discovery.thumbnail != nil`), (b) an Exif item containing an `Apple iOS` MakerNote header (required by `inject_apple_makernote_tag`), and (c) either an HDR gain map (`tmap`/gain-map tiles) or `options.sdr = true` with a known `StyleDeltaMap` size (12 MP `4032×3024`, 24 MP `5712×4284`, 48 MP `8064×6048`, front `3088×2316`). Note that `RasterImport` (`options.converted = true`) can convert arbitrary SDR images (including 18 MP square front photos or processed Metal renders) into an iPhone-shaped HEIC container first — **explicitly documented as container conversion**, preserving original Exif where possible and keeping FinalCam's untouched original separately.

3. **Can it handle native iPhone 17 Pro Max HEIC photographs?**  
   **Yes.** Native iPhone 16/17 HEICs that already contain `metadata:styles` enter the **`add-texture`** route (`Texture.addTexture(to:)`), leaving the existing primary image, HDR gain map, depth, mattes, Exif, and style plist byte-identical while appending `texture_styles` + the twelve 2026 semantic mattes + sidecars in a small appended `mdat`.

4. **Can it expose iPhone 18-style Texture/Grain controls in Apple Photos?**  
   **Yes, on iOS 27 Apple Photos.** Proven in Shalielie `facts.md` §5.2 on iPhone 15 Pro running iOS 27: BOTH `texture_styles` AND all 12 2026 semantic mattes (plus sidecars) must be present together. Note: `texture_styles` includes `HardwareModel = iPhone19,2` because substituting `iPhone16,1` caused glowing highlights in Photos (`facts.md` §5.1).

5. **What conditions are required for Soft Skin to work in Apple Photos?**  
   Per Shalielie's phone A/B matrix (`facts.md` §7), **all four** parts are simultaneously required:
   1. Per-face `TextureStylePostProcessedPeopleData` in `texture_styles` (face boxes, angles, landmarks, colour stats).
   2. One `semanticpersoninstances` matte item per face with keyed XMP sidecar (`FSINCInstanceMask9`, `0`, `1`, …).
   3. Real `semanticskinmattev2` and `semanticfaceskinmatte` items (copied from the photo's `semanticskinmatte`).
   4. Real `semanticpersonmatte` item (copied from the photo's `portraiteffectsmatte`).  
   Missing any single part causes Soft Skin to look identical to Standard (or lack real smoothing).

6. **What happens when a photo does not contain the required person, skin, or Portrait mattes?**  
   In default (strict, non-fabricating) mode (`detectPeople = false`), `StylePortCore` leaves the 2026 mattes empty and writes the 216-byte `texture_styles` record with no per-face data; Apple Photos offers Texture/Grain, but Soft Skin falls back to looking like Standard. Only when the user explicitly opts into experimental **"Estimate People Data for Photos"** (`detectPeople = true`) does `PeopleDetection.swift` use Apple's on-device `Vision` framework to estimate face rectangles, person segmentation, and chroma-based skin matte — appending `" (estimated on the device)"` to the report so it is never disguised as native Apple capture data.

7. **Does it preserve existing image pixels?**  
   **Yes.** Both `photo-graph` and `add-texture` copy the photo's primary HEVC tiles together with their exact `hvcC` and `colr` properties without re-encoding the primary pixels.

8. **Does it preserve HDR gain maps, Exif, depth, and other auxiliary image data?**  
   **Yes.** In `photo-graph` and `add-texture` modes, HDR gain-map tiles, HDR XMP headroom sidecars, `tmap` geometry & payload (v0.5.1+), depth map + depth XMP sidecar (`apdi:*`, `depthBlurEffect:*`, `portraitLightingEffect:*`), classic semantic mattes + sidecars, and Exif (only inserting/updating Apple MakerNote tag `0x54` while keeping Make/Model intact) are preserved.

9. **Can it process front-camera photographs and 12 MP, 24 MP, and 48 MP photographs?**  
   - **12 MP (`4032×3024`):** Yes (`StyleDeltaMap` `2880×2160`, 6×5 tiles).
   - **24 MP (`5712×4284`):** Yes (`StyleDeltaMap` `4096×3072`, 8×6 tiles).
   - **48 MP (`8064×6048`):** Yes (`StyleDeltaMap` `5760×4320`, 12×9 tiles of 512×512; phone-tested in Shalielie v0.6.3).
   - **Front camera (`3088×2316`):** Yes (`StyleDeltaMap` `2240×1680`, 5×4 tiles).
   - **Front 18 MP square/new aspect ratios (iPhone 17 Pro Max Center Stage):** **Not in Shalielie's native table yet.** Falls back to donor graph only if tile count matches `48-12` or `45-15`; otherwise requires either `RasterImport` fitted delta size (for experimental converted copy) or FinalCam's internal `SkinTextureEngine`.

10. **What are its limitations for photographs captured in Night mode or ordinary Photo mode?**  
    - Ordinary Photo-mode captures of people on iPhone 16/17 sometimes omit skin/Portrait mattes → Soft Skin won't activate unless estimated experimentally.
    - Night mode photos often have high ISO/noise or missing mattes; Apple Photos' Film/Texture halation showed a narrow-band red halation jump at intensity 94–97 on bright backlit scenes (`swiftPort/README.md`).
    - Turned faces (> ~30° yaw) use frontal median landmark templates, lowering Soft Skin placement accuracy.
    - Live Photos require matching styled video tracks (`texturestyle-info` + linear thumbnail track) or Photos crashes on Edit — FinalCam handles stills first and explicitly reports Live Photo video requirements before modifying any Live Photo.

11. **Which parts are suitable for integration into FinalCam?**  
    - Vendored as `Vendor/StylePortCore/` (`StylePortCore.framework`): `AppleBytes.swift`, `BinaryPlist.swift`, `ByteBuffer.swift`, `DonorProfile.swift`, `Exif.swift`, `Graft.swift`, `HEIF.swift`, `ISOBoxes.swift`, `LinearThumbnailEncoder.swift`, `LivePhotoAperture.swift`, `LivePhotoVideo.swift`, `PeopleDetection.swift`, `RasterImport.swift`, `SharedSettings.swift`, `StyleMaps.swift`, `StylePortError.swift`, `StylePorter.swift`, `Texture.swift` + `Resources/Profiles/{45-15,48-12,live-photo-video}` + verbatim `LICENSE`.
    - **Excluded:** `MediaPipeFaces.swift` (avoids external MediaPipe C++/CocoaPods/SPM binary + 20 MB downloaded Google models), `StylePortApp/` (Palettify UI), `ShareExtension/` (avoids extra App ID limit for free 7-day sideloading).

12. **Which parts need independent implementation?**  
    - FinalCam's entire camera capture, HDR+, Night Sight, skin smoothing, texture, grain, depth refinement, optical bokeh, non-destructive gallery, persistent settings, and diagnostics systems.
    - `ShalielieBridge` wrapper enforcing: (a) never overwrite the original, (b) validate eligibility before running, (c) verify output decodes cleanly via `CGImageSource` + preserves auxiliary data counts/bytes, (d) clearly disclose `estimatedPeople` when experimental Vision detection is enabled, (e) disclose exact reason when a photo is ineligible or requires Apple Photos iOS 27.

---

## 4. Safe `ShalielieBridge` Export Verification Workflow

1. Input: Immutable original HEIC URL + copy to temporary working path.
2. Inspect via `StylePorter.eligibility(of:allowSDR:)`.
   - `.addTexture` → Native iPhone 16/17 route (preserves pixels/style/HDR/depth byte-identically).
   - `.port` → Full `photo-graph` route (only if MakerNote `Apple iOS` header, thumbnail, and supported dimensions exist).
   - `.alreadyStyled` → Skip cleanly (no duplicate patching).
   - **Non-native / processed images:** Auditing `Vendor/StylePortCore/Sources/StylePortCore/Exif.swift` (lines 139–144) and `RasterImport.swift` (lines 16–39) confirmed `StylePorter.patch` strictly requires BOTH an embedded thumbnail AND an `"Apple iOS"` MakerNote header. `CGImageDestination`-encoded processed HDR+/Night renders lack both and return `.unsupported` unless the user explicitly enables **`allowContainerConversion`** (`RasterImport.convertedForPort`, creating an experimental SDR HEIC copy carrying Exif while leaving the original untouched).
3. Run `StylePorter().patch(_:options:)` off the main thread.
4. Post-patch validation:
   - Parse output with `CGImageSourceCreateWithData` — verify primary image decodes with matching pixel dimensions.
   - Compare auxiliary data presence (HDR gain map, depth, Portrait matte, semantic mattes) against source; fail and discard temp file if any source auxiliary item was unexpectedly lost.
   - Check output bytes are non-empty and `StylePorter.eligibility` now reports `.alreadyStyled` (when `texture: true`).
5. Save as a **new** sidecar/copy (`<id>_photos_compat.heic`) or new PhotoKit asset; never overwrite the original. Record the exact `StylePortReport` (`mode`, `texture`, `estimatedPeople`, `warnings`, `skippedReason`) in the asset's edit/provenance record.
