#include <metal_stdlib>
using namespace metal;

struct BoxBlurParams {
    int radius;
};

struct GuidedCoeffParams {
    float epsilon;
};

struct SkinTextureParams {
    float smoothing;
    float textureAdjust;
    float fineDetailPreservation;
    float skinDetailRecovery;
    float naturalSkinTone;
    float filmGrainIntensity;
    uint grainSeed;
};

static inline float pcgHashFloat(uint state) {
    uint s = state * 747796405u + 2891336453u;
    uint word = ((s >> ((s >> 28u) + 4u)) ^ s) * 277803737u;
    uint h = (word >> 22u) ^ word;
    return float(h) * (1.0f / 4294967296.0f);
}

static inline float luminance(float3 c) {
    return dot(c, float3(0.2126f, 0.7152f, 0.0722f));
}

static inline float linearToPerceptual(float l) {
    return pow(clamp(l, 0.0f, 1.0f), 1.0f / 2.2f);
}

static inline float perceptualToLinear(float p) {
    return pow(clamp(p, 0.0f, 1.0f), 2.2f);
}

kernel void extractLumaAndSquare(
    texture2d<float, access::read> inputRGB [[texture(0)]],
    texture2d<float, access::write> outLuma [[texture(1)]],
    texture2d<float, access::write> outLumaSq [[texture(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outLuma.get_width();
    uint h = outLuma.get_height();
    if (gid.x >= w || gid.y >= h) {
        return;
    }
    // Area-averaged downscale prevents aliasing pores/lashes into guided-filter variance on 48 MP inputs!
    uint iw = inputRGB.get_width();
    uint ih = inputRGB.get_height();
    float scaleX = float(iw) / float(max(1u, w));
    float scaleY = float(ih) / float(max(1u, h));
    int sx0 = clamp(int(floor(float(gid.x) * scaleX)), 0, int(iw) - 1);
    int sy0 = clamp(int(floor(float(gid.y) * scaleY)), 0, int(ih) - 1);
    int sx1 = clamp(int(ceil(float(gid.x + 1u) * scaleX)) - 1, sx0, int(iw) - 1);
    int sy1 = clamp(int(ceil(float(gid.y + 1u) * scaleY)) - 1, sy0, int(ih) - 1);
    int stepX = max(1, (sx1 - sx0 + 3) / 4);
    int stepY = max(1, (sy1 - sy0 + 3) / 4);
    float3 sumRGB = float3(0.0f);
    float cnt = 0.0f;
    for (int sy = sy0; sy <= sy1; sy += stepY) {
        for (int sx = sx0; sx <= sx1; sx += stepX) {
            sumRGB += inputRGB.read(uint2(uint(sx), uint(sy))).rgb;
            cnt += 1.0f;
        }
    }
    float3 rgb = sumRGB / max(1.0f, cnt);
    float l = linearToPerceptual(luminance(rgb));
    outLuma.write(float4(l, 0.0f, 0.0f, 1.0f), gid);
    outLumaSq.write(float4(l * l, 0.0f, 0.0f, 1.0f), gid);
}

kernel void boxFilterHorizontalR32(
    texture2d<float, access::read> src [[texture(0)]],
    texture2d<float, access::write> dst [[texture(1)]],
    constant BoxBlurParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = dst.get_width();
    uint h = dst.get_height();
    if (gid.x >= w || gid.y >= h) {
        return;
    }
    int r = clamp(params.radius, 1, 24);
    float sum = 0.0f;
    float cnt = 0.0f;
    for (int dx = -r; dx <= r; ++dx) {
        int nx = clamp(int(gid.x) + dx, 0, int(w) - 1);
        sum += src.read(uint2(uint(nx), gid.y)).r;
        cnt += 1.0f;
    }
    dst.write(float4(sum / cnt, 0.0f, 0.0f, 1.0f), gid);
}

kernel void boxFilterVerticalR32(
    texture2d<float, access::read> src [[texture(0)]],
    texture2d<float, access::write> dst [[texture(1)]],
    constant BoxBlurParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = dst.get_width();
    uint h = dst.get_height();
    if (gid.x >= w || gid.y >= h) {
        return;
    }
    int r = clamp(params.radius, 1, 24);
    float sum = 0.0f;
    float cnt = 0.0f;
    for (int dy = -r; dy <= r; ++dy) {
        int ny = clamp(int(gid.y) + dy, 0, int(h) - 1);
        sum += src.read(uint2(gid.x, uint(ny))).r;
        cnt += 1.0f;
    }
    dst.write(float4(sum / cnt, 0.0f, 0.0f, 1.0f), gid);
}

kernel void guidedFilterCoeffs(
    texture2d<float, access::read> meanI [[texture(0)]],
    texture2d<float, access::read> meanII [[texture(1)]],
    texture2d<float, access::write> outA [[texture(2)]],
    texture2d<float, access::write> outB [[texture(3)]],
    constant GuidedCoeffParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outA.get_width();
    uint h = outA.get_height();
    if (gid.x >= w || gid.y >= h) {
        return;
    }
    float m = meanI.read(gid).r;
    float m2 = meanII.read(gid).r;
    float varI = max(0.0f, m2 - m * m);
    float a = varI / (varI + max(1e-6f, params.epsilon));
    float b = m * (1.0f - a);
    outA.write(float4(a, 0.0f, 0.0f, 1.0f), gid);
    outB.write(float4(b, 0.0f, 0.0f, 1.0f), gid);
}

kernel void guidedFilterApply(
    texture2d<float, access::read> origLuma [[texture(0)]],
    texture2d<float, access::read> meanA [[texture(1)]],
    texture2d<float, access::read> meanB [[texture(2)]],
    texture2d<float, access::write> outFiltered [[texture(3)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outFiltered.get_width();
    uint h = outFiltered.get_height();
    if (gid.x >= w || gid.y >= h) {
        return;
    }
    float iVal = origLuma.read(gid).r;
    float q = meanA.read(gid).r * iVal + meanB.read(gid).r;
    outFiltered.write(float4(clamp(q, 0.0f, 1.0f), 0.0f, 0.0f, 1.0f), gid);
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

/// Resolution-invariant 3-band Guided-Filter skin smoothing + hue-preserving luminance ratio scaling.
/// `poreBaseTex` & `blemishBaseTex` are computed on a normalized ~1200 px proxy and manually bilinearly read
/// so 1200 px preview and 48 MP export match identically on ALL Apple GPUs (Build #31).
kernel void applyThreeBandSkinAndGrain(
    texture2d<float, access::read> inputRGB [[texture(0)]],
    texture2d<float, access::read> poreBaseTex [[texture(1)]],
    texture2d<float, access::read> blemishBaseTex [[texture(2)]],
    texture2d<float, access::read> skinMask [[texture(3)]],
    texture2d<float, access::write> outputRGB [[texture(4)]],
    constant SkinTextureParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outputRGB.get_width();
    uint h = outputRGB.get_height();
    if (gid.x >= w || gid.y >= h) {
        return;
    }

    float2 uv = (float2(gid) + 0.5f) / float2(float(max(1u, w)), float(max(1u, h)));

    float4 orig = inputRGB.read(gid);
    float3 origRGB = orig.rgb;
    float origLinearL = luminance(origRGB);
    float origL = linearToPerceptual(origLinearL);
    float poreBase = sampleBilinearR32(poreBaseTex, uv);
    float baseL = sampleBilinearR32(blemishBaseTex, uv);
    float maskW = clamp(sampleBilinearR32(skinMask, uv), 0.0f, 1.0f);

    float midBand = poreBase - baseL;
    float highBand = origL - poreBase;

    float sAmt = clamp(params.smoothing, 0.0f, 1.0f);
    float t = clamp(params.textureAdjust, -1.0f, 1.0f);
    float fineKeep = clamp(params.fineDetailPreservation, 0.0f, 1.0f);
    float recAmt = clamp(params.skinDetailRecovery, 0.0f, 1.0f);
    float toneAmt = clamp(params.naturalSkinTone, 0.0f, 1.0f);

    // Independent controls (Build #31 — zero cancellation!):
    // - fineDetailPreservation resists smoothing on pores/micro-edges.
    // - skinDetailRecovery independently recovers natural skin micro-texture even when smoothing == 0.
    float midAtten = 1.0f - maskW * sAmt * 0.84f;
    float highAtten = 1.0f - maskW * sAmt * 0.82f * (1.0f - fineKeep);

    float shadowGuard = clamp(origL * 2.4f, 0.25f, 1.0f);
    float texScale = 1.0f + t * 0.42f * shadowGuard;
    float highOut = highBand * highAtten * texScale + highBand * maskW * recAmt * 0.75f * shadowGuard;

    float newPerceptualL = baseL + midBand * midAtten * texScale + highOut;
    float newLinearL = perceptualToLinear(newPerceptualL);

    // Hue-preserving multiplicative luminance ratio scaling (ZERO gray desaturation or pink/orange shift!).
    float lumRatio = origLinearL > 1e-5f ? (newLinearL / origLinearL) : 1.0f;
    float3 outRGB = clamp(origRGB * clamp(lumRatio, 0.0f, 4.0f), 0.0f, 1.0f);

    // Independent Fitzpatrick-safe perceptual skin-tone balancing & redness calming (Build #31!).
    if (toneAmt > 0.001f && maskW > 0.001f) {
        float3 pRGB = pow(max(outRGB, float3(0.0f)), float3(1.0f / 2.2f));
        float pL = max(0.08f, luminance(pRGB));
        float redRatio = (pRGB.r - pRGB.g) / pL;
        float excess = max(0.0f, redRatio - 0.18f);
        if (excess > 0.0f) {
            float calm = maskW * toneAmt * clamp(excess * 2.2f, 0.0f, 1.0f) * 0.55f;
            float targetR = pRGB.g + 0.18f * pL;
            pRGB.r = mix(pRGB.r, targetR, calm);
            pRGB.g = mix(pRGB.g, pL, calm * 0.15f);
            pRGB.b = mix(pRGB.b, pL, calm * 0.08f);
        }
        // Removed hardcoded pale-peach warmNeutral mix so deep Fitzpatrick V-VI skin tones never turn ashy!
        outRGB = pow(clamp(pRGB, 0.0f, 1.0f), float3(2.2f));
    }

    // Resolution-invariant deterministic film grain (sampled on normalized ~1200 px grid so 48 MP == preview!).
    if (params.filmGrainIntensity > 0.001f) {
        uint gx = uint(clamp(uv.x, 0.0f, 1.0f) * 1200.0f);
        uint gy = uint(clamp(uv.y, 0.0f, 1.0f) * 1200.0f * (float(max(1u, h)) / float(max(1u, w))));
        uint seed = params.grainSeed ^ (gx * 374761393u) ^ (gy * 668265263u);
        float u1 = max(1e-6f, pcgHashFloat(seed));
        float u2 = pcgHashFloat(seed ^ 0xA511E9B3u);
        float gauss = sqrt(-2.0f * log(u1)) * cos(6.2831853f * u2);
        float midWeight = max(0.15f, 4.0f * clamp(origL, 0.0f, 1.0f) * (1.0f - clamp(origL, 0.0f, 1.0f)));
        float grainDelta = gauss * params.filmGrainIntensity * 0.032f * midWeight;
        float curL = luminance(outRGB);
        float gOut = perceptualToLinear(clamp(linearToPerceptual(curL) + grainDelta, 0.0f, 1.0f));
        float gRatio = curL > 1e-5f ? (gOut / curL) : 1.0f;
        outRGB *= clamp(gRatio, 0.0f, 4.0f);
    }

    outputRGB.write(float4(clamp(outRGB, 0.0f, 1.0f), orig.a), gid);
}
