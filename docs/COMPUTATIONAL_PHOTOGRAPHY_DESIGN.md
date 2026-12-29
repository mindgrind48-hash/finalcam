# FinalCam — Computational Photography Pipeline Design

This document specifies the independent, clean-room algorithms implemented in FinalCam's Swift + Metal computational photography engines. All algorithms are grounded in published academic research and standard optics — zero proprietary code, binaries, or trademarks from Google, Vivo, ZEISS, or Apple private APIs are used.

---

## 1. Pipeline Overview

```
AVCaptureSession
  ├─ Physical Camera Topology (Main / UW / Tele)
  │    ├─ Standard Photo (HEIF / JPEG + optional HDR Gain Map)
  │    ├─ Process Zero (single Bayer RAW DNG — zero merge/tone manipulation)
  │    ├─ ProRAW (single Apple ProRAW DNG via CIRAWFilter baseline)
  │    ├─ HDR+ Engine (Bayer RAW burst OR adaptive EV bracket → Align → Wiener Merge → Demosaic → Tone Map)
  │    └─ Night Sight Engine (MotionMeter → Adaptive 4–12 frame burst → Align → Noise-Aware Merge → Night AWB → Tone Map)
  └─ Virtual / TrueDepth Topology (builtInTripleCamera / builtInTrueDepthCamera)
       └─ Portrait / Depth Capture (HEIF + AVDepthData + AVPortraitEffectsMatte + Semantic Mattes + Calibration)

Post-Merge / Non-Destructive Layer Stack (editable in Gallery & Editor anytime):
  [Original Linear/HEIC Base]
    → 1. Tone & HDR Balance (Highlight Shoulder Roll-Off, Shadow/Skin Balance, Local Contrast)
    → 2. Skin & Texture Engine (Guided-Filter Frequency Separation, Pore Preservation, Eye/Hair/Lip Protection, Grain)
    → 3. Depth & Optical Bokeh Engine (Joint-Bilateral Depth Refinement, Thin-Lens CoC, 5 Original Optical PSFs)
    → 4. Output Encoder (16-bit Display P3 / HEIC with preserved Aux Data / Optional ShalielieBridge Export)
```

---

## 2. Google HDR+ Inspired Engine (`HDRMergeEngine` + `FrameAlignmentEngine` + `ToneMappingEngine`)

**Primary Reference:** Hasinoff et al., *Burst Photography for High Dynamic Range and Low-Light Imaging on Mobile Cameras*, SIGGRAPH Asia 2016.

### 2.1 Scene Analysis & Exposure Strategy
Before shutter release, `SceneAnalyzer` evaluates live viewfinder frames (`CVPixelBuffer`) + detected faces (`VNDetectFaceRectanglesRequest`):
- `sceneLumaP50`, `sceneLumaP99`, `clippedHighlightFraction` (pixels > 0.98 luma)
- `shadowFraction` (pixels < 0.08 luma)
- `faceMeanLuma` (average luma inside largest detected face bbox)
- `dynamicRangeStops = log2(max(P99, 0.001) / max(P05, 0.001))`
- `backlitPortrait = hasFace && clippedHighlightFraction > 0.025 && (sceneLumaP90 - faceMeanLuma) > 0.30`
- `motionScore` from `MotionMeter` (normalized optical flow magnitude in px/frame + max face ROI motion)

**Strategy Selection (never blind max-brightness):**
1. **Static Extreme Backlight** (`backlitPortrait && motionScore < 1.5 px` and `maxBracketedCapturePhotoCount >= 3`):  
   Use **Hybrid Exposure Bracket** (e.g. `[-2.0, -0.7, 0.0, +1.0] EV` clamped to sensor duration/ISO bounds) so sky/sun retains real sensor detail AND face shadows have superior SNR.
2. **Moving Subject / General HDR+** (`motionScore >= 1.5 px` or standard contrast):  
   Use **Constant Highlight-Protecting Exposure** (bias `-0.7` to `-2.0 EV` computed from `clippedHighlightFraction` to prevent blown highlights while keeping shutter fast enough to freeze motion). Captures `4–6` frames (capped by `maxBracketedCapturePhotoCount` + thermal state).
3. **Fallback (no Bayer RAW available, e.g., Front / Virtual camera):**  
   Processed exposure bracket fusion (Mertens-inspired exposure fusion in linear light) if `maxBracketedCapturePhotoCount >= 2`; otherwise single-frame linear-space highlight recovery & face-aware tone mapping. Clearly recorded in capture provenance metadata.

### 2.2 Reference Frame Selection
For each frame $k$ in the burst:
- Compute Laplacian variance sharpness score on a 4× downsampled green-channel proxy plane (`G_proxy(x,y) = 0.5*(G1 + G2)`).
- Exclude frames with extreme global saturation spikes or motion blur spikes.
- Pick $r = \arg\max_k \text{sharpness}(k)$ among frames with exposure nearest to the target reference exposure (for constant bursts, highest sharpness; for hybrid brackets, sharpest well-exposed/highlight-safe anchor frame so highlights never clip).

### 2.3 Coarse-to-Fine Hierarchical Alignment (`FrameAlignmentEngine`)
- Operate on the 2×2-binned grayscale Bayer proxy plane (1/2 width, 1/2 height — eliminates Bayer mosaic aliasing during alignment).
- Build a **4-level Gaussian pyramid** (scales `1, 1/2, 1/4, 1/8` of proxy).
- Tile size: `16×16` pixels at coarse levels (`32×32` at finest), stride `tile/2` (50% overlap).
- At each level, search integer displacements around the upsampled coarse displacement (`[-4, +4]` px window at coarsest, `[-2, +2]` at finer levels):
  - Coarse: **L1 Sum of Absolute Differences (SAD)**
  - Fine: **L2 Sum of Squared Differences (SSD)** + **subpixel parabolic refinement** along X and Y axes.
- Output per-tile displacement vector `(dx, dy)` + residual alignment error `err_k`.

### 2.4 Tile-Based Wiener Temporal Merge (`HDRMergeEngine` + `Shaders/HDRPlus.metal`)
- Process overlapping **32×32 Bayer tiles** (step `16` px = 50% overlap, weighted by raised-cosine / modified Hann window `w(x,y) = sin(pi*(x+0.5)/N) * sin(pi*(y+0.5)/N)` to guarantee seamless reconstruction with zero block edges).
- Estimate per-tile noise variance $\sigma^2$ from the sensor noise model:
  $$\sigma^2(\mu) = \alpha \cdot \max(\mu - B, 0) + \beta$$
  where $B$ is the black level and $(\alpha, \beta)$ are shot/read noise coefficients parsed from DNG metadata (`NoiseProfile` / `BaselineNoise`) or calibrated conservatively from active ISO (`iso / 100.0`).
- **2D Frequency-Domain Shrinkage (Hasinoff Eq. 4):**
  For each frequency bin $(\omega_x, \omega_y)$ in tile $t$ across alternate frames $k \neq r$:
  $$D_k(\omega) = F_k(\omega) - F_r(\omega)$$
  $$A_k(\omega) = \frac{|D_k(\omega)|^2}{|D_k(\omega)|^2 + c \cdot \sigma^2}$$
  $$\hat{F}_r(\omega) = F_r(\omega) + \frac{1}{N} \sum_{k \neq r} (1 - A_k(\omega)) \cdot D_k(\omega)$$
  - When frame $k$ matches cleanly ($|D_k|^2 \ll c\sigma^2$), shrinkage weight $A_k \to 0$ → full temporal noise averaging (SNR gain up to $\sqrt{N}$!).
  - When a person moves or occludes ($|D_k|^2 \gg c\sigma^2$), $A_k \to 1$ → cleanly falls back to the sharp reference frame $F_r$, **eliminating double faces and ghost edges**.
- **Spatial Noise Floor:** Residual noise after merging can receive gentle frequency-domain Wiener attenuation scaled by `1 / mergedCount` so high-contrast detail stays razor sharp.
- **Processing (v2 GPU-Wired Pipeline):**
  - **Primary Bayer RAW Path:** Extracts raw `CVPixelBuffer` + DNG `BlackLevel`/`WhiteLevel`/`AsShotNeutral`/`NoiseProfile`/`CFAPattern` → GPU `normalizeBayer` → GPU `buildBayerProxy` → `FrameAlignmentMath.alignTiles` → GPU `wienerTemporalAccumulate` (per-tile even-parity CFA shift texture) → GPU `wienerNormalizeOutput` → GPU `demosaicGreenPass` + `demosaicColorPass` → GPU `applyMertensLocalFusion` + `applyBalancedToneMap`.
  - **Secondary / Fallback Path:** Processed brackets invoke `Accelerate` `vDSP_fft2d_zip` 32×32 overlapping 2D FFT Wiener merge + GPU `applyMertensLocalFusion` + `applyBalancedToneMap`.
  - **Night Sight:** Chains sequential `AVCapturePhotoBracketSettings` chunks (up to 12 frames) guided by `CMMotionManager` gyro + optical flow `MotionMeter`, and runs `ToneMappingMath.estimateLowLightWhiteBalance` (Minkowski `p=6` low-light AWB).
  - **Skin & Texture:** O(N) multi-pass separable GPU Fast Guided Filter (`SkinTexture.metal`) with resolution-scaled radii (`rPore ≈ 0.22%`, `rBlemish ≈ 1.1%` width).
  - **Optical Bokeh:** 64-tap Golden-Angle Vogel Spiral (`137.508°`) with IGN rotation jitter, CoC depth guard, and 5 original optical PSF profiles up to 44 px.

### 2.5 Demosaicing & Linear Color Pipeline (`Shaders/Demosaic.metal`)
- **Black level subtraction & white level normalization** using DNG `BlackLevel` / `WhiteLevel` and Bayer CFA pattern (`RGGB`, `BGGR`, `GRBG`, `GBRG` detected dynamically — never hardcoded!).
- **Gradient-Directed / RCD-Inspired Demosaicing** (Ratio-Corrected Demosaicing):
  - Pass 1: Directional horizontal/vertical low-pass & high-pass green interpolation weighted by local gradient energy (prevents zippering on eyelashes, hair, and architecture).
  - Pass 2: Color-difference interpolation `(R - G)` and `(B - G)` for R/B reconstruction with anti-aliasing edge clamps.
- **White Balance & Color Matrix:** Apply DNG `AsShotNeutral` (or Night Sight AWB override) and interpolated `ColorMatrix` / `ForwardMatrix` into **Linear Display P3** working space (`RGBA16Float`).

### 2.6 Balanced Backlit-Portrait Tone Mapping (`ToneMappingEngine` + `Shaders/ToneMapping.metal`)
**Goal:** Natural contrast, detailed sun/sky, properly exposed skin — *never* flat HDR glow or washed-out brightness.
1. **Highlight Compression / Roll-Off:** Soft shoulder curve inspired by filmic/AgX roll-off: preserves slope near middle gray while asymptotically compressing extreme highlights (`> 1.0`) with gentle desaturation toward highlight white so skies retain hue & structure instead of turning clipped cyan/white.
2. **Face-Aware Exposure Targeting:** Using detected face mask (softly feathered with guided filter), compute `targetFaceLuma` (~0.38–0.44 display-referred sRGB equivalent, adjusted per skin tone lightness so dark skin tones aren't over-brightened to gray and light skin tones aren't blown out!). Gently bias exposure lift into underexposed faces **without** lifting the bright sky.
3. **Multi-Scale Local Contrast / Mertens-Inspired Exposure Fusion:** Combine 3 synthetic linear exposures (`-2 EV`, `0 EV`, `+2 EV` derived from the merged 16-bit HDR composite) using a 5-level Laplacian pyramid weighted by well-exposedness + local contrast + mild saturation. Keeps realistic midtone contrast while retaining both sun clouds and shadow texture.
4. **Shadow Guardrail:** Clamp shadow lift factor based on local SNR so deep night/indoor shadows keep natural black depth and never turn milky/noisy.

---

## 3. Google Night Sight Inspired Engine (`MotionMeter` + `NightSightEngine`)

**Primary Reference:** Liba et al., *Handheld Mobile Photography in Very Low Light*, SIGGRAPH Asia 2019.

### 3.1 Pre-Shutter Motion Metering (`MotionMeter`)
- Consumes throttled live viewfinder luma frames (`CVPixelBuffer` at ~15–30 fps, downsampled to `160×120`).
- Estimates:
  - **Global Handshake Speed** (block-matching median translational flow + optional `CMMotionManager` gyro angular velocity when available).
  - **Local Subject Motion** (95th percentile block residual flow after subtracting global shift, plus motion inside detected face boxes).
- Outputs a continuous `MotionEstimate` (`staticTripod`, `handheldSteady`, `movingSubject`, `fastAction`) with recommended `maxSafeShutterSeconds` and `recommendedFrameCount`.

### 3.2 Adaptive Burst Planning (`NightSightEngine.planCapture`)
| Scene Light & Motion | Exposure Time Cap / Frame | Target ISO Cap | Burst Frames | Mode Note |
|---|---|---|---|---|
| Dim Indoor, Moving Person | `1/60 s – 1/30 s` | `min(maxISO, 1600)` | 6–8 frames (chained brackets if `maxBracket = 4`) | Prioritize freezing face sharpness |
| Street Night, Handheld Steady | `1/15 s – 1/8 s` | `min(maxISO, 1250)` | 8–10 frames | High SNR with ghost rejection |
| Very Dark, Tripod / Near-Zero Motion | `1/4 s – 1/2 s` | `min(maxISO, 800)` | 10–12 frames | Maximum noise reduction; thermal check |
| Thermal State `.serious` / `.critical` | `1/30 s` | Sensor auto | 4 frames max | Protect battery & responsiveness |

### 3.3 Low-Light White Balance & Natural Night Rendering
- **Night AWB:** Robust gray-edge / modified Minkowski-norm (`p=6`) illuminant estimator excluding saturated sodium/LED light sources and heavily underexposed noise floor pixels, softly blending toward `AsShotNeutral` / warm-evening preservation (preventing sterile daylight-blue night casts!).
- **Natural Night Tone Curve:** Targets a lower ambient median luma (`0.14–0.24`) than daytime HDR (`0.32–0.42`) with smooth black-point anchoring so night skies remain dark, streetlights keep crisp halos without clipping white blobs, and faces remain naturally lit and readable.

---

## 4. Real Skin Smoothing & Texture Engine (`SkinTextureEngine` + `Shaders/SkinTexture.metal`)

**Inspiration:** iPhone 18 Pro Photographic Styles 3 (*Soft Skin*, *Texture*, *Grain*), implemented 100% independently on RGB pixels so it works identically on every iPhone 17 Pro Max photo (Portrait, Photo, Night, Front, Rear, RAW-derived).

### 4.1 Feature-Aware Mask Pipeline (zero Gaussian face blur!)
Builds a high-precision float `skinWeight ∈ [0, 1]` mask at working resolution:
1. **Base Skin Mask:**
   - **Preferred (Native):** Captured `AVSemanticSegmentationMatte(.skin)` upsampled via joint bilateral filter guided by RGB luma.
   - **Fallback (Estimated, clearly tagged):** `VNGeneratePersonSegmentationRequest` × adaptive per-face YCbCr/CIELAB chroma probability model calibrated from each detected face's mid-cheek/forehead patch (robust across Fitzpatrick skin tones I–VI, avoiding hardcoded pale-skin thresholds!).
2. **Mandatory Feature Exclusion Mask (protects identity & sharpness!):**
   - Eyes, irises, sclera, **eyebrows**, **eyelashes** (`VNDetectFaceLandmarksRequest` `leftEye`, `rightEye`, `leftEyebrow`, `rightEyebrow`, `leftPupil`, `rightPupil` dilated softly).
   - **Lips** & **teeth** (`outerLips`, `innerLips` + `AVSemanticSegmentationMatte(.teeth)` if available).
   - **Hair** (`AVSemanticSegmentationMatte(.hair)` if available, plus high-frequency edge suppression).
   - **Glasses** (`AVSemanticSegmentationMatte(.glasses)` if available).
   - **Background** (`1 - personMatte`).
3. Final mask: `finalSkinMask = smoothstep(baseSkin * (1 - exclusionMask))`, feather-aligned to RGB edges via guided filter.

### 4.2 Three-Band Edge-Preserving Frequency Separation
Instead of blurring pixels directly, decompose linear RGB luminance $L$ using a **Fast Guided Filter** (He et al., 2013) at two radii:
- **Base (Low Frequency):** $B = \text{GuidedFilter}(L, r_{\text{large}}, \epsilon_{\text{skin}})$ — captures illumination & facial contour shading.
- **Mid-Band (Blemishes / Uneven Blotches):** $M = \text{GuidedFilter}(L, r_{\text{pore}}, \epsilon_{\text{pore}}) - B$ — isolates redness patches, shine unevenness, and acne/blemishes without flattening cheekbone geometry.
- **High-Band (Pores & Micro-Texture):** $H = L - (B + M)$ — isolates authentic skin pores and fine vellus texture!

Processing formula (per pixel, scaled by `finalSkinMask`):
- **Skin Smoothing (`0…1`):** Attenuates mid-band $M$ aggressively (`1 - s * 0.78`) while preserving high-band pores $H$ (`1 - s * 0.25 * (1 - detailRecovery)`), yielding smooth yet authentically textured skin — zero "plastic doll" look!
- **Texture Slider (`-1…+1`):** Negative reduces mid/high micro-contrast cleanly (Soft Skin / Glow look); positive enhances micro-contrast cleanly without haloing (capped against noise amplification in low-light shadow zones!).
- **Fine Detail Preservation (`0…1`):** Directly protects high-band $H$ and applies subtle unsharp reinforcement on exclusion regions (eyes/brows/lashes) so portraits look crisp.
- **Natural Skin Tone Guard:** Keeps chroma ratios (`Cb`, `Cr` / Lab `a*`, `b*`) natural — softens excess blotchy variance in `a*` (redness spikes) minimally while preserving warm natural hue.
- **Film Grain (`0…1`):** Deterministic per-photo seeded (FNV-1a/PCG hash from capture UUID) luminance-weighted Gaussian/blue-noise film grain, attenuated in pure blacks and pure whites like real silver halide emulsion.

---

## 5. Depth & Optical Bokeh Engine (`DepthCaptureEngine` + `PortraitBokehEngine` + `Shaders/OpticalBokeh.metal`)

**Inspiration:** Vivo X-series premium portrait optics & classical thin-lens physics. Uses **original** lens profile names — zero ZEISS or Vivo trademarks, code, or assets.

### 5.1 Depth Source Hierarchy & Provenance
| Priority | Source | Accuracy Label | Notes |
|---|---|---|---|
| 1 | `AVDepthData` (disparity/depth from `builtInTripleCamera` or `builtInTrueDepthCamera`) | `CAPTURED_STEREO` / `CAPTURED_TRUEDEPTH` | Highest spatial detail for Portrait |
| 2 | `ARKit` `smoothedSceneDepth` (dToF LiDAR) | `CAPTURED_LIDAR` | Absolute meters (0.2–5.0 m), works in total darkness |
| 3 | `AVPortraitEffectsMatte` | `CAPTURED_MATTE` | Subject separation fallback when depth map unavailable |
| 4 | Vision `VNGeneratePersonInstanceMaskRequest` / `VNGenerateForegroundInstanceMaskRequest` | `ESTIMATED_VISION` | Clearly labelled **Estimated**; enables basic post-capture blur without physical depth |

### 5.2 Joint Bilateral Depth Edge Refinement
Raw depth maps (especially LiDAR `256×192` or coarse stereo disparity) bleed around wispy hair, ears, and glasses frames. FinalCam refines the depth map using:
- **Joint Bilateral Upsampling** guided by full-res RGB luma & local edge gradient.
- **Matte Fusion:** Combines refined depth with `AVPortraitEffectsMatte` + `AVSemanticSegmentationMatte(.hair, .glasses)` so fine hair strands stay sharp while distant background blurs smoothly behind them!

### 5.3 Physically Inspired Circle-of-Confusion & 5 Original Optical PSF Profiles
Using focal length $f$ (normalized to 35 mm equivalent from capture metadata), focus distance $S$ (from user tap point), simulated aperture $N \in \{1.4, 1.8, 2.0, 2.8, 4.0, 5.6, 8.0, 16.0\}$, and per-pixel depth $z$:
$$\text{CoC}(z) = k_{\text{scale}} \cdot \frac{f^2}{N \cdot (S - f)} \cdot \frac{|z - S|}{z}$$
- **Foreground Blur ($z < S$):** Smoothly supported with occlusion protection so out-of-focus foreground objects fade softly without haloing sharp subjects.
- **Background Blur ($z > S$):** Scatter-as-gather disc/kernel sampling in **linear Display P3 HDR space** with highlight boosting (`pow(luma, highlightGamma)`), producing authentic luminous bokeh orbs instead of dull muddy circles.
- **Depth-Ordered Bleed Prevention:** Rejects samples significantly closer than the destination pixel (`z_sample < z_dest`) unless in the foreground transition band, preventing blurry foregrounds or subject color leaking into the background.

| Original FinalCam Profile | Blade / PSF Geometry | Optical Characteristic | Ideal Scene |
|---|---|---|---|
| **Neutral Round** (`neutralRound`) | Circular disc, flat clean roll-off | Balanced, geometric, clean out-of-focus highlights | Street, architecture, everyday portraits |
| **Creamy Classic** (`creamyClassic`) | Smooth Gaussian-apodized disc | Ultra-soft feathered edges, gentle depth transition | Golden hour, clean studio portraits |
| **Swirly Vintage** (`swirlyVintage`) | Radial cat-eye / astigmatic stretch near edges | Swirls peripheral highlights radially around focus center | Trees, dappled sunlight, fairy lights |
| **Hex Spatial** (`hexSpatial`) | 6-blade hexagonal polygon aperture | Crisp structured geometry preserving environmental depth | 24–35 mm environmental portraits |
| **Cine Triangle** (`cineTriangle`) | Soft-rounded 3-blade cinema iris triangle | Dramatic arc-triangle specular bokeh orbs | Night neon, backlit cityscapes |

Every aperture selector explicitly displays **"Computational f/X.X (Simulated DoF)"**.
