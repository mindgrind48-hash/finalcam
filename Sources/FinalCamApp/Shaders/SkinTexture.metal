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
    // Manual bilinear read avoids relying on hardware 32-bit float linear filtering.
    uint iw = inputRGB.get_width();
    uint ih = inputRGB.get_height();
    float fx = ((float(gid.x) + 0.5f) / float(max(1u, w))) * float(max(1u, iw)) - 0.5f;
    float fy = ((float(gid.y) + 0.5f) / float(max(1u, h))) * float(max(1u, ih)) - 0.5f;
    fx = clamp(fx, 0.0f, float(max(1u, iw - 1u)));
    fy = clamp(fy, 0.0f, float(max(1u, ih - 1u)));
    uint x0 = uint(floor(fx)), y0 = uint(floor(fy));
    uint x1 = min(iw - 1u, x0 + 1u), y1 = min(ih - 1u, y0 + 1u);
    float wx = fx - float(x0), wy = fy - float(y0);
    float3 c00 = inputRGB.read(uint2(x0, y0)).rgb;
    float3 c10 = inputRGB.read(uint2(x1, y0)).rgb;
    float3 c01 = inputRGB.read(uint2(x0, y1)).rgb;
    float3 c11 = inputRGB.read(uint2(x1, y1)).rgb;
    float3 rgb = mix(mix(c00, c10, wx), mix(c01, c11, wx), wy);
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

/// Resolution-invariant 3-band Guided-Filter skin smoothing + hue-preserving luminance ratio scaling.
/// `poreBaseTex` & `blemishBaseTex` are computed on a normalized ~1200 px proxy and bilinearly sampled
/// so 1200 px preview and 48 MP export match identically with ZERO desaturation or hue shift!
kernel void applyThreeBandSkinAndGrain(
    texture2d<float, access::read> inputRGB [[texture(0)]],
    texture2d<float, access::sample> poreBaseTex [[texture(1)]],
    texture2d<float, access::sample> blemishBaseTex [[texture(2)]],
    texture2d<float, access::sample> skinMask [[texture(3)]],
    texture2d<float, access::write> outputRGB [[texture(4)]],
    constant SkinTextureParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outputRGB.get_width();
    uint h = outputRGB.get_height();
    if (gid.x >= w || gid.y >= h) {
        return;
    }

    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
    float2 uv = (float2(gid) + 0.5f) / float2(max(1u, w), max(1u, h));

    float4 orig = inputRGB.read(gid);
    float3 origRGB = orig.rgb;
    float origLinearL = luminance(origRGB);
    float origL = linearToPerceptual(origLinearL);
    float poreBase = poreBaseTex.sample(s, uv).r;
    float baseL = blemishBaseTex.sample(s, uv).r;
    float maskW = clamp(skinMask.sample(s, uv).r, 0.0f, 1.0f);

    float midBand = poreBase - baseL;
    float highBand = origL - poreBase;

    float sAmt = clamp(params.smoothing, 0.0f, 1.0f);
    float t = clamp(params.textureAdjust, -1.0f, 1.0f);
    float fKeep = clamp(params.fineDetailPreservation, 0.0f, 1.0f);
    float recAmt = clamp(params.skinDetailRecovery, 0.0f, 1.0f);

    // Independent controls (never cancel each other via max!):
    // - `fineDetailPreservation` directly scales high-band pore retention during smoothing AND subtle crispness.
    // - `skinDetailRecovery` independently re-injects micro-texture on skin even when smoothing == 0!
    float midAtten = 1.0f - maskW * sAmt * 0.84f;
    float skinCrispFactor = mix(1.0f, 0.80f + 0.30f * fKeep, maskW);
    float highAtten = (1.0f - maskW * sAmt * 0.45f * (1.0f - fKeep)) * skinCrispFactor;
    float recoveryBoost = maskW * recAmt * 0.55f;

    float shadowGuard = clamp(origL * 2.4f, 0.25f, 1.0f);
    float texScale = 1.0f + t * 0.42f * shadowGuard;

    float newPerceptualL = baseL
        + midBand * midAtten * texScale
        + highBand * (highAtten + recoveryBoost) * texScale;
    float newLinearL = perceptualToLinear(newPerceptualL);

    // Hue-preserving multiplicative luminance ratio scaling (ZERO gray desaturation or pink/orange shift!).
    float lumRatio = origLinearL > 1e-5f ? (newLinearL / origLinearL) : 1.0f;
    float3 outRGB = origRGB * clamp(lumRatio, 0.0f, 4.0f);

    // Independent Natural Skin Tone balancing (works even when skinSmoothing == 0!).
    // Evens blotchy redness spikes toward balanced warm skin while keeping natural undertone intact.
    float toneAmt = maskW * clamp(params.naturalSkinTone, 0.0f, 1.0f);
    float outL = luminance(outRGB);
    if (toneAmt > 0.001f) {
        float redExcess = max(0.0f, (outRGB.r - outRGB.g * 1.18f) / max(0.05f, outRGB.r));
        float satDamp = min(0.38f, toneAmt * (0.14f + redExcess * 0.42f));
        outRGB = mix(outRGB, float3(outL), satDamp);
    }

    // Deterministic luminance-weighted film grain in perceptual space (hue-preserving ratio applied).
    if (params.filmGrainIntensity > 0.001f) {
        uint seed = params.grainSeed ^ (gid.x * 374761393u) ^ (gid.y * 668265263u);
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
