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

/// Extracts perceptual-gamma luminance and luma^2 so Fast Guided Filter thresholds
/// treat dark and fair skin tones (Fitzpatrick I-VI) evenly without flattening shading.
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
    float l = linearToPerceptual(luminance(inputRGB.read(gid).rgb));
    outLuma.write(float4(l, 0.0f, 0.0f, 1.0f), gid);
    outLumaSq.write(float4(l * l, 0.0f, 0.0f, 1.0f), gid);
}

/// O(r) separable horizontal box blur supporting large resolution-scaled radii cleanly.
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

/// Computes self-guided filter coefficients (a, b) from mean(I) and mean(I^2) (He et al., 2013).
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

/// Reconstructs edge-preserving filtered luminance `q = mean(a) * I + mean(b)`.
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

/// True resolution-scaled 3-band Guided-Filter frequency separation:
/// - `baseBand`: smooth facial illumination & contour shading (large radius)
/// - `midBand = poreBase - baseBand`: blemishes, acne, blotches (aggressively attenuated by `smoothing`)
/// - `highBand = origL - poreBase`: authentic pores & micro-texture (preserved by `fineDetailPreservation` / `skinDetailRecovery`)
/// Protected pixels (`skinMask == 0`: eyes, brows, lashes, lips, teeth, hair, glasses, background) stay razor-sharp.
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

    float4 orig = inputRGB.read(gid);
    float3 origRGB = orig.rgb;
    float origLinearL = luminance(origRGB);
    float origL = linearToPerceptual(origLinearL);
    float poreBase = poreBaseTex.read(gid).r;
    float baseL = blemishBaseTex.read(gid).r;
    float maskW = clamp(skinMask.read(gid).r, 0.0f, 1.0f);

    float midBand = poreBase - baseL;
    float highBand = origL - poreBase;

    float s = clamp(params.smoothing, 0.0f, 1.0f);
    float t = clamp(params.textureAdjust, -1.0f, 1.0f);
    float keepFine = max(clamp(params.fineDetailPreservation, 0.0f, 1.0f),
                         clamp(params.skinDetailRecovery, 0.0f, 1.0f));

    // Attenuate blotches strongly while keeping authentic pores intact.
    float midAtten = 1.0f - maskW * s * 0.84f;
    float highAtten = 1.0f - maskW * s * 0.30f * (1.0f - keepFine);

    // Shadow guard prevents boosting noise in dark night-time shadows.
    float shadowGuard = clamp(origL * 2.4f, 0.25f, 1.0f);
    float texScale = 1.0f + t * 0.42f * shadowGuard;

    float newPerceptualL = baseL + midBand * midAtten * texScale + highBand * highAtten * texScale;
    float newLinearL = perceptualToLinear(newPerceptualL);
    float baseLinearL = perceptualToLinear(baseL);

    // Gentle blotchy chroma evening inside skin regions only (preserves natural warmth).
    float3 chromaSmooth = mix(origRGB, float3(baseLinearL), maskW * clamp(params.naturalSkinTone, 0.0f, 1.0f) * s * 0.12f);
    float3 outRGB = chromaSmooth + float3(newLinearL - luminance(chromaSmooth));

    // Deterministic luminance-weighted film grain in perceptual space (converted cleanly back).
    if (params.filmGrainIntensity > 0.001f) {
        uint seed = params.grainSeed ^ (gid.x * 374761393u) ^ (gid.y * 668265263u);
        float u1 = max(1e-6f, pcgHashFloat(seed));
        float u2 = pcgHashFloat(seed ^ 0xA511E9B3u);
        float gauss = sqrt(-2.0f * log(u1)) * cos(6.2831853f * u2);
        float midWeight = max(0.15f, 4.0f * clamp(origL, 0.0f, 1.0f) * (1.0f - clamp(origL, 0.0f, 1.0f)));
        float grainDelta = gauss * params.filmGrainIntensity * 0.032f * midWeight;
        float gOut = perceptualToLinear(clamp(linearToPerceptual(luminance(outRGB)) + grainDelta, 0.0f, 1.0f));
        outRGB += float3(gOut - luminance(outRGB));
    }

    outputRGB.write(float4(clamp(outRGB, 0.0f, 1.0f), orig.a), gid);
}
