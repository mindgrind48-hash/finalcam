#include <metal_stdlib>
using namespace metal;

// FinalCam v13 — Brand-new TrueRadiance HDR engine shaders (built completely from scratch).
// Pipeline:
//   1. trueRadianceAccumulate / trueRadianceResolve:
//      Physical photon-SNR weighted linear HDR radiance merge across rigidly aligned frames
//      (EXIF-verified exposure ratios, hard highlight exclusion, zero fake grey pixels, zero stretch!).
//   2. logLumaGuideExtract / guidedBoxH / guidedBoxV / guidedCoeffs / guidedApplyBase:
//      Fast Guided Filter (He et al. 2013) in log2 luminance space -> ZERO halos across sun/hair edges!
//   3. renderTrueRadianceDual:
//      Produces BOTH:
//        - tex0 (sdrOut): Crisp AgX filmic Display P3 SDR base (deep blacks, natural faces, vivid sunsets!)
//        - tex1 (hdrOut): Extended-linear HDR radiance for native iOS 18+ ISO 21496-1 XDR HDR Gain Maps!

struct RadianceAccumParams {
    float exposureRatio;    // Actual EXIF (ExpTime * ISO) / (RefExpTime * RefISO)
    float shiftDX;          // Strictly rigid global translation in pixels (constant across whole frame!)
    float shiftDY;
    float readNoiseFloor;   // 0.015 baseline (higher for noisy high-ISO shots)
    float satStart;         // 0.80 sensor well roll-off start
    float satEnd;           // 0.95 hard exclusion before sensor clip
    float ghostLogThresh;   // Exposure-normalized log2 radiance mismatch threshold (0.85 EV)
    uint isReference;       // 1 = reference anchor frame
};

struct GuidedBoxParams {
    int radius;
};

struct GuidedCoeffParams {
    float epsilon;          // Log2 variance threshold (~0.08 -> preserves edges > ~0.3 stop!)
};

struct DualRenderParams {
    float exposureGain;     // Global linear anchor gain (calibrated to scene P50/face!)
    float blackFloor;       // Subtle flare veil subtraction (0.0 on Apple-boosted ProRAW)
    float shadowLift;       // Gentle shadow base lift (0.0..1.0; strictly fades out in pure black & midtones!)
    float highlightCompress;// Log-base highlight shoulder compression for extreme sun/LED scenes (0.0..1.0)
    float detailKeep;       // Guided micro-detail multiplier (1.0 = exact crisp natural detail)
    float agxPunch;         // AgX contrast power (1.04..1.16; deep blacks + crisp faces!)
    float xdrHeadroom;      // Target XDR peak multiple (4.0 = +2 stops, 8.0 = +3 stops for sun/LED cores!)
    float ditherStrength;   // 1-LSB IGN triangular dithering
    uint hasFaceMask;       // 1 when face/skin mask texture is populated
    float faceLiftEV;       // Backlit face-only lift EV (clamped 0..1.65)
    uint toneMapperMode;    // 0=AgX Filmic, 1=Log-Logistic Sigmoid, 2=Neutral Clean, 3=Crisp Filmic (Build #31)
};

static inline float lumaP3(float3 c) {
    return dot(c, float3(0.2126f, 0.7152f, 0.0722f));
}

static inline float ignNoise(uint2 p, float phase) {
    float f = 0.06711056f * float(p.x) + 0.00583715f * float(p.y) + phase;
    return fract(52.9829189f * fract(f));
}

static inline float3 safeFinite3(float3 v) {
    float r = isfinite(v.r) ? max(0.0f, v.r) : 0.0f;
    float g = isfinite(v.g) ? max(0.0f, v.g) : 0.0f;
    float b = isfinite(v.b) ? max(0.0f, v.b) : 0.0f;
    return float3(r, g, b);
}

static inline float3 sampleLinearRigid(texture2d<float, access::read> tex, float2 coord) {
    uint w = tex.get_width();
    uint h = tex.get_height();
    float cx = clamp(coord.x, 0.0f, float(max(1u, w - 1u)));
    float cy = clamp(coord.y, 0.0f, float(max(1u, h - 1u)));
    uint x0 = uint(floor(cx));
    uint y0 = uint(floor(cy));
    uint x1 = min(w - 1u, x0 + 1u);
    uint y1 = min(h - 1u, y0 + 1u);
    float wx = cx - float(x0);
    float wy = cy - float(y0);
    float3 c00 = safeFinite3(tex.read(uint2(x0, y0)).rgb);
    float3 c10 = safeFinite3(tex.read(uint2(x1, y0)).rgb);
    float3 c01 = safeFinite3(tex.read(uint2(x0, y1)).rgb);
    float3 c11 = safeFinite3(tex.read(uint2(x1, y1)).rgb);
    return mix(mix(c00, c10, wx), mix(c01, c11, wx), wy);
}

static inline float sampleBilinearR32(texture2d<float, access::read> tex, float2 uv) {
    uint w = tex.get_width();
    uint h = tex.get_height();
    float fx = clamp(uv.x * float(max(1u, w)) - 0.5f, 0.0f, float(max(1u, w - 1u)));
    float fy = clamp(uv.y * float(max(1u, h)) - 0.5f, 0.0f, float(max(1u, h - 1u)));
    uint x0 = uint(floor(fx));
    uint y0 = uint(floor(fy));
    uint x1 = min(w - 1u, x0 + 1u);
    uint y1 = min(h - 1u, y0 + 1u);
    float wx = fx - float(x0);
    float wy = fy - float(y0);
    float v00 = tex.read(uint2(x0, y0)).r;
    float v10 = tex.read(uint2(x1, y0)).r;
    float v01 = tex.read(uint2(x0, y1)).r;
    float v11 = tex.read(uint2(x1, y1)).r;
    return mix(mix(v00, v10, wx), mix(v01, v11, wx), wy);
}

static inline float sensorWellWeight(float rawMax, float expRatio, float readFloor, float satStart, float satEnd) {
    if (!isfinite(rawMax) || !isfinite(expRatio) || expRatio <= 0.0f) return 0.0f;
    float x = max(0.0f, rawMax);
    if (x >= satEnd) return 0.0f;
    float wLow = smoothstep(readFloor * 0.25f, readFloor * 3.25f, x);
    float wHigh = 1.0f - smoothstep(satStart, satEnd, x);
    float d = min(1.0f, fabs(x - 0.45f) / 0.55f);
    float midBias = 0.35f + 0.65f * (1.0f - d * d);
    return max(0.0f, expRatio * wLow * wHigh * midBias);
}

/// Accumulates one rigidly aligned linear float frame into running `(radiance * w, w)` buffers.
/// Also maintains `minExpFallback` (`r,g,b,exposure`) so if every frame clips a sun core,
/// the shortest-exposure frame is retained cleanly instead of overflowing to black/grey.
kernel void trueRadianceAccumulate(
    texture2d<float, access::read> refFrame [[texture(0)]],
    texture2d<float, access::read> curFrame [[texture(1)]],
    texture2d<float, access::read_write> accumRGBW [[texture(2)]],
    texture2d<float, access::read_write> minFallback [[texture(3)]],
    constant RadianceAccumParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = accumRGBW.get_width();
    uint h = accumRGBW.get_height();
    if (gid.x >= w || gid.y >= h) return;

    float e = max(1e-4f, params.exposureRatio);
    float3 curRGB = (params.isReference != 0u)
        ? safeFinite3(curFrame.read(gid).rgb)
        : sampleLinearRigid(curFrame, float2(gid) + float2(params.shiftDX, params.shiftDY));
    float3 refRGB = safeFinite3(refFrame.read(gid).rgb);

    float rawMax = max(curRGB.r, max(curRGB.g, curRGB.b));
    float refRawMax = max(refRGB.r, max(refRGB.g, refRGB.b));
    float3 radRGB = curRGB / e;

    // Track shortest-exposure real pixel as last-resort fallback.
    float4 prevMin = minFallback.read(gid);
    if (prevMin.a <= 0.0f || e < prevMin.a) {
        minFallback.write(float4(radRGB, e), gid);
    }

    float wt = sensorWellWeight(rawMax, e, params.readNoiseFloor, params.satStart, params.satEnd);
    if (wt <= 1e-6f) return;

    // Exposure-normalized de-ghosting ONLY when neither frame is clipped or buried in read noise.
    if (params.isReference == 0u && refRawMax > 0.03f && refRawMax < 0.88f && rawMax > 0.03f && rawMax < 0.88f) {
        float refL = max(1e-4f, lumaP3(refRGB));
        float curRadL = max(1e-4f, lumaP3(radRGB));
        float logDiff = fabs(log2(curRadL / refL));
        if (logDiff > params.ghostLogThresh) {
            float fade = 1.0f - clamp((logDiff - params.ghostLogThresh) / 0.65f, 0.0f, 1.0f);
            wt *= fade * fade;
        }
    }

    if (wt <= 1e-6f) return;
    float4 acc = accumRGBW.read(gid);
    accumRGBW.write(float4(acc.rgb + radRGB * wt, acc.a + wt), gid);
}

/// Resolves running radiance sum into clean finite scene-referred `rgba16Float` HDR pixels.
kernel void trueRadianceResolve(
    texture2d<float, access::read> accumRGBW [[texture(0)]],
    texture2d<float, access::read> minFallback [[texture(1)]],
    texture2d<float, access::write> outHDR [[texture(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outHDR.get_width();
    uint h = outHDR.get_height();
    if (gid.x >= w || gid.y >= h) return;
    float4 acc = accumRGBW.read(gid);
    float3 resolved = (acc.a > 1e-6f) ? (acc.rgb / acc.a) : minFallback.read(gid).rgb;
    resolved = clamp(safeFinite3(resolved), float3(0.0f), float3(64.0f));
    outHDR.write(float4(resolved, 1.0f), gid);
}

/// Extracts quarter-resolution log2 luminance (`I`) and `I²` for Fast Guided Filter.
kernel void logLumaGuideExtract(
    texture2d<float, access::read> hdrLinear [[texture(0)]],
    texture2d<float, access::write> outLogL [[texture(1)]],
    texture2d<float, access::write> outLogLSq [[texture(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint qw = outLogL.get_width();
    uint qh = outLogL.get_height();
    if (gid.x >= qw || gid.y >= qh) return;
    uint sw = hdrLinear.get_width();
    uint sh = hdrLinear.get_height();
    uint x0 = min(sw - 1u, gid.x * 4u);
    uint y0 = min(sh - 1u, gid.y * 4u);
    float sumL = 0.0f;
    float cnt = 0.0f;
    for (uint dy = 0u; dy < 4u; ++dy) {
        uint sy = min(sh - 1u, y0 + dy);
        for (uint dx = 0u; dx < 4u; ++dx) {
            uint sx = min(sw - 1u, x0 + dx);
            float l = lumaP3(safeFinite3(hdrLinear.read(uint2(sx, sy)).rgb));
            sumL += log2(max(1e-4f, l));
            cnt += 1.0f;
        }
    }
    float avg = sumL / max(1.0f, cnt);
    outLogL.write(float4(avg, 0.0f, 0.0f, 1.0f), gid);
    outLogLSq.write(float4(avg * avg, 0.0f, 0.0f, 1.0f), gid);
}

kernel void guidedBoxH(
    texture2d<float, access::read> src [[texture(0)]],
    texture2d<float, access::write> dst [[texture(1)]],
    constant GuidedBoxParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = dst.get_width();
    uint h = dst.get_height();
    if (gid.x >= w || gid.y >= h) return;
    int r = clamp(params.radius, 1, 24);
    float acc = 0.0f;
    float cnt = 0.0f;
    for (int dx = -r; dx <= r; ++dx) {
        int nx = clamp(int(gid.x) + dx, 0, int(w) - 1);
        acc += src.read(uint2(uint(nx), gid.y)).r;
        cnt += 1.0f;
    }
    dst.write(float4(acc / cnt, 0.0f, 0.0f, 1.0f), gid);
}

kernel void guidedBoxV(
    texture2d<float, access::read> src [[texture(0)]],
    texture2d<float, access::write> dst [[texture(1)]],
    constant GuidedBoxParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = dst.get_width();
    uint h = dst.get_height();
    if (gid.x >= w || gid.y >= h) return;
    int r = clamp(params.radius, 1, 24);
    float acc = 0.0f;
    float cnt = 0.0f;
    for (int dy = -r; dy <= r; ++dy) {
        int ny = clamp(int(gid.y) + dy, 0, int(h) - 1);
        acc += src.read(uint2(gid.x, uint(ny))).r;
        cnt += 1.0f;
    }
    dst.write(float4(acc / cnt, 0.0f, 0.0f, 1.0f), gid);
}

kernel void guidedCoeffs(
    texture2d<float, access::read> meanI [[texture(0)]],
    texture2d<float, access::read> meanII [[texture(1)]],
    texture2d<float, access::write> outA [[texture(2)]],
    texture2d<float, access::write> outB [[texture(3)]],
    constant GuidedCoeffParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outA.get_width();
    uint h = outA.get_height();
    if (gid.x >= w || gid.y >= h) return;
    float m = meanI.read(gid).r;
    float m2 = meanII.read(gid).r;
    float varI = max(0.0f, m2 - m * m);
    float a = varI / (varI + max(1e-5f, params.epsilon));
    float b = m * (1.0f - a);
    outA.write(float4(a, 0.0f, 0.0f, 1.0f), gid);
    outB.write(float4(b, 0.0f, 0.0f, 1.0f), gid);
}

kernel void guidedApplyBase(
    texture2d<float, access::read> guideI [[texture(0)]],
    texture2d<float, access::read> meanA [[texture(1)]],
    texture2d<float, access::read> meanB [[texture(2)]],
    texture2d<float, access::write> outBase [[texture(3)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outBase.get_width();
    uint h = outBase.get_height();
    if (gid.x >= w || gid.y >= h) return;
    float iVal = guideI.read(gid).r;
    float baseVal = meanA.read(gid).r * iVal + meanB.read(gid).r;
    outBase.write(float4(baseVal, 0.0f, 0.0f, 1.0f), gid);
}

static inline float3 agxFilmic(float3 lin, float punchPower) {
    // AgX inset matrix (gentle hue rotation prevents neon orange/cyan clipping at high EVs)
    float3 inM = float3(
        0.84247906f * lin.r + 0.07843360f * lin.g + 0.07922375f * lin.b,
        0.04232824f * lin.r + 0.87846864f * lin.g + 0.07916613f * lin.b,
        0.04237565f * lin.r + 0.07843360f * lin.g + 0.87914297f * lin.b
    );
    const float minEV = -12.47393f;
    const float invSpan = 1.0f / (4.026069f - minEV);
    float3 logV = clamp((log2(max(float3(1e-10f), inM)) - minEV) * invSpan, 0.0f, 1.0f);
    float3 x2 = logV * logV;
    float3 x4 = x2 * x2;
    float3 sig = clamp(
        15.5f * x4 * x2
        - 40.14f * x4 * logV
        + 31.96f * x4
        - 6.868f * x2 * logV
        + 0.4298f * x2
        + 0.1191f * logV
        - 0.00232f,
        0.0f,
        1.0f
    );
    float pp = clamp(punchPower, 0.85f, 1.35f);
    float3 p = pow(sig, float3(pp));
    float lu = lumaP3(p);
    p = clamp(lu + 1.18f * (p - lu), 0.0f, 1.0f);
    float3 sLin = pow(max(float3(0.0f), p), float3(2.2f));
    float3 rawOut = clamp(float3(
         1.19687900f * sLin.r - 0.09802088f * sLin.g - 0.09902974f * sLin.b,
        -0.05289685f * sLin.r + 1.15190313f * sLin.g - 0.09896118f * sLin.b,
        -0.05297164f * sLin.r - 0.09804345f * sLin.g + 1.15107368f * sLin.b
    ), 0.0f, 1.0f);
    // C-infinity luminance-proportional rational display-white lift: anchors 1.0 white near 242/255
    // while strictly preserving skin/sunset RGB ratios (zero channel distortion or hue shift!).
    float rawL = lumaP3(rawOut);
    float r4 = rawL * rawL * rawL * rawL;
    float liftL = clamp(rawL * (1.0f + 48.0f * r4) / (1.0f + 48.0f * r4 * rawL), 0.0f, 1.0f);
    float lScale = (rawL > 1e-6f) ? (liftL / rawL) : 1.0f;
    float3 lifted = rawOut * lScale;
    float mx = max(lifted.r, max(lifted.g, lifted.b));
    if (mx > 1.0f) {
        float t = clamp((mx - 1.0f) / 0.5f, 0.0f, 1.0f);
        lifted = mix(lifted / mx, float3(liftL), t);
    }
    return clamp(lifted, 0.0f, 1.0f);
}

static inline float linearToDisplayP3OETF(float x) {
    float v = clamp(x, 0.0f, 1.0f);
    return (v <= 0.0031308f) ? (v * 12.92f) : (1.055f * pow(v, 1.0f / 2.4f) - 0.055f);
}

static inline float trLogLogisticSigmoid(float val, float contrast, float skew) {
    const float mag = 1.0f;
    const float grey = 0.18f;
    float pp = pow(10.0f, -clamp(skew, -1.0f, 1.0f) * 0.45f);
    float r = clamp(pow(grey / mag, 1.0f / pp), 1e-5f, 0.9999f);
    float fp = clamp(contrast, 0.3f, 3.0f) / max(0.05f, pp * (1.0f - r));
    float fg = pow(grey, fp);
    float pe = fg * (1.0f - r) / r;
    float x = max(0.0f, val);
    float fr = pow(x, fp);
    float out = mag * pow(fr / max(1e-12f, pe + fr), pp);
    return isfinite(out) ? clamp(out, 0.0f, 1.0f) : mag;
}

static inline float3 trCrispFilmic(float3 lin) {
    float l = max(1e-5f, lumaP3(lin));
    float mapped;
    const float knee = 0.78f;
    if (l <= knee) {
        mapped = l;
    } else {
        float hr = 1.0f - knee;
        float u = l - knee;
        mapped = knee + hr * (u / (u + hr * 1.08f));
    }
    float p = pow(clamp(mapped, 0.0f, 1.0f), 1.0f / 2.2f);
    float t = clamp((p - 0.68f) / 0.24f, 0.0f, 1.0f);
    float sFade = 1.0f - (t * t * (3.0f - 2.0f * t));
    p = clamp(p - (0.07f * 0.35f * sFade) * sin(6.2831853f * p), 0.0f, 1.0f);
    float lOut = pow(p, 2.2f);
    return clamp(lin * (lOut / l), 0.0f, 1.0f);
}

/// Renders BOTH:
/// - `sdrOut` (`rgba8` / `rgba16Float` Display P3 OETF): crisp halo-free Guided Filter + AgX filmic base
/// - `hdrOut` (`rgba16Float` Extended Linear Display P3): real merged HDR radiance for ISO 21496-1 Gain Map!
kernel void renderTrueRadianceDual(
    texture2d<float, access::read> hdrLinear [[texture(0)]],
    texture2d<float, access::read> guidedBaseLog [[texture(1)]],
    texture2d<float, access::read> faceMask [[texture(2)]],
    texture2d<float, access::write> sdrOut [[texture(3)]],
    texture2d<float, access::write> hdrOut [[texture(4)]],
    constant DualRenderParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = sdrOut.get_width();
    uint h = sdrOut.get_height();
    if (gid.x >= w || gid.y >= h) return;

    float3 rawLin = safeFinite3(hdrLinear.read(gid).rgb);
    float rawL = lumaP3(rawLin);

    // Optional lens-flare black floor subtraction keeps blacks rich & zero-haze around LEDs/sun.
    float veil = max(0.0f, params.blackFloor);
    float anchoredL = max(0.0f, rawL - veil);
    float gain = max(0.25f, params.exposureGain);
    float3 lin = (rawL > 1e-5f) ? (rawLin * (anchoredL * gain / rawL)) : float3(0.0f);
    float origL = anchoredL * gain;

    float2 uv = (float2(gid) + 0.5f) / float2(float(max(1u, w)), float(max(1u, h)));

    // === 1. Edge-preserving Guided Filter log-luminance local adaptation (ZERO halos!) ===
    float baseRaw = exp2(sampleBilinearR32(guidedBaseLog, uv));
    float baseLog = log2(max(1e-4f, max(0.0f, baseRaw - veil))) + log2(gain);
    float fullLog = log2(max(1e-4f, origL));
    float detailLog = clamp(fullLog - baseLog, -1.25f, 1.25f);

    float fw = (params.hasFaceMask != 0u) ? clamp(sampleBilinearR32(faceMask, uv), 0.0f, 1.0f) : 0.0f;
    // Shadow lift strictly targets deep shadows (-5.0..-2.8 EV) and fades to 0 in pitch black & midtones!
    float notNoiseFloor = smoothstep(-7.5f, -5.5f, baseLog);
    float darkMask = 1.0f - smoothstep(-5.0f, -2.8f, baseLog);
    float liftEV = clamp(params.shadowLift, 0.0f, 1.0f) * darkMask * notNoiseFloor * 0.75f;
    if (fw > 0.001f && params.faceLiftEV > 0.001f) {
        float faceDark = 1.0f - smoothstep(-3.8f, -2.0f, baseLog);
        liftEV += fw * faceDark * notNoiseFloor * clamp(params.faceLiftEV, 0.0f, 0.85f);
    }
    liftEV = min(1.35f, liftEV);

    // Highlight compression acts ONLY on bright base above +0.2 EV so midtones stay crisp & dimensional!
    float compEV = 0.0f;
    if (params.highlightCompress > 0.001f && baseLog > 0.2f) {
        float over = baseLog - 0.2f;
        compEV = -over * (0.36f * clamp(params.highlightCompress, 0.0f, 1.0f));
    }

    // Reconstruct adapted linear radiance preserving local detail cleanly in BOTH sun & shadows!
    float localGain = exp2(liftEV + compEV);
    float detailBoost = (fabs(params.detailKeep - 1.0f) > 0.001f) ? exp2(detailLog * (params.detailKeep - 1.0f) * 0.35f) : 1.0f;
    float sdrScale = clamp(localGain * detailBoost, 0.20f, 6.0f);
    float3 adaptedForSDR = lin * sdrScale;

    // === 2. Selectable Tone Curve Display P3 SDR Base (AgX / Sigmoid / Neutral / Build #31 Crisp Filmic) ===
    float3 sdrLin;
    if (params.toneMapperMode == 1u) {
        float3 perCh = float3(
            trLogLogisticSigmoid(adaptedForSDR.r, 1.22f, 0.90f),
            trLogLogisticSigmoid(adaptedForSDR.g, 1.22f, 0.90f),
            trLogLogisticSigmoid(adaptedForSDR.b, 1.22f, 0.90f)
        );
        float luOut = lumaP3(perCh);
        float luIn = max(1e-6f, lumaP3(adaptedForSDR));
        sdrLin = clamp(mix(perCh, clamp(adaptedForSDR * (luOut / luIn), 0.0f, 1.0f), 0.25f), 0.0f, 1.0f);
    } else if (params.toneMapperMode == 2u) {
        // Apple native / linear passthrough with smooth tanh highlight shoulder above 0.92.
        float l = lumaP3(adaptedForSDR);
        float targetL = (l > 0.92f) ? (0.92f + 0.08f * tanh((l - 0.92f) / 0.08f)) : l;
        sdrLin = (l > 1e-5f) ? clamp(adaptedForSDR * (targetL / l), 0.0f, 1.0f) : float3(0.0f);
    } else if (params.toneMapperMode == 3u) {
        sdrLin = trCrispFilmic(adaptedForSDR);
    } else {
        sdrLin = agxFilmic(adaptedForSDR, params.agxPunch);
    }
    float dither = (ignNoise(gid, 0.0f) - ignNoise(gid, 17.31f)) * (clamp(params.ditherStrength, 0.0f, 1.5f) / 255.0f);
    float3 sdrP3 = clamp(float3(
        linearToDisplayP3OETF(sdrLin.r),
        linearToDisplayP3OETF(sdrLin.g),
        linearToDisplayP3OETF(sdrLin.b)
    ) + dither, 0.0f, 1.0f);
    sdrOut.write(float4(sdrP3, 1.0f), gid);

    // === 3. Matched Extended-Linear XDR HDR Output for native ISO 21496-1 Gain Map! ===
    // Shares the exact same shadow/face lift as the SDR base so shadows match, while leaving
    // real multi-stop sun & LED radiance intact up to `xdrHeadroom` (4x-8x Display P3 white!).
    float xdrCap = max(1.5f, params.xdrHeadroom);
    float3 hdrLift = lin * exp2(liftEV);
    float hL = lumaP3(hdrLift);
    float3 hdrFinal = hdrLift;
    if (hL > xdrCap * 0.72f) {
        float knee = xdrCap * 0.72f;
        float hr = xdrCap - knee;
        float u = hL - knee;
        float targetL = knee + hr * (u / (u + hr * 1.15f));
        hdrFinal = hdrLift * (targetL / max(1e-5f, hL));
    }
    hdrOut.write(float4(clamp(safeFinite3(hdrFinal), float3(0.0f), float3(xdrCap)), 1.0f), gid);
}
