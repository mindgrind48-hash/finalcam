#include <metal_stdlib>
using namespace metal;

struct SkinTextureParams {
    float smoothing;
    float textureAdjust;
    float fineDetailPreservation;
    float skinDetailRecovery;
    float naturalSkinTone;
    float filmGrainIntensity;
    uint grainSeed;
    uint radiusPore;
    uint radiusBlemish;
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

/// Edge-preserving bilateral blur pass approximating base / mid-band decomposition on GPU.
static float3 bilateralSample(
    texture2d<float, access::read> tex,
    int2 center,
    int radius,
    float rangeSigma
) {
    int w = int(tex.get_width());
    int h = int(tex.get_height());
    float3 cCol = tex.read(uint2(center)).rgb;
    float cLuma = luminance(cCol);
    float twoSpace = max(1.0f, 2.0f * float(radius * radius));
    float twoRange = max(1e-5f, 2.0f * rangeSigma * rangeSigma);

    float3 sum = float3(0.0f);
    float wSum = 0.0f;
    for (int dy = -radius; dy <= radius; ++dy) {
        int ny = clamp(center.y + dy, 0, h - 1);
        for (int dx = -radius; dx <= radius; ++dx) {
            int nx = clamp(center.x + dx, 0, w - 1);
            float3 nCol = tex.read(uint2(uint(nx), uint(ny))).rgb;
            float dl = luminance(nCol) - cLuma;
            float d2 = float(dx * dx + dy * dy);
            float wt = exp(-d2 / twoSpace - (dl * dl) / twoRange);
            sum += nCol * wt;
            wSum += wt;
        }
    }
    return wSum > 1e-6f ? (sum / wSum) : cCol;
}

/// Three-band frequency separation skin smoothing & texture engine:
/// - Smooths blemish mid-band aggressively inside `skinMask`
/// - Preserves authentic pores in high-band according to `fineDetailPreservation` / `skinDetailRecovery`
/// - Leaves eyes, brows, eyelashes, lips, hair, glasses, and background untouched (`skinMask == 0`)
kernel void applyFrequencySeparationSkin(
    texture2d<float, access::read> inputRGB [[texture(0)]],
    texture2d<float, access::read> skinMask [[texture(1)]],
    texture2d<float, access::write> outputRGB [[texture(2)]],
    constant SkinTextureParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= outputRGB.get_width() || gid.y >= outputRGB.get_height()) {
        return;
    }

    float4 orig = inputRGB.read(gid);
    float3 origRGB = orig.rgb;
    float origL = luminance(origRGB);
    float w = clamp(skinMask.read(gid).r, 0.0f, 1.0f);

    int2 c = int2(gid);
    int rP = int(clamp(params.radiusPore, 1u, 3u));
    int rB = int(clamp(params.radiusBlemish, 2u, 6u));

    float3 poreBaseRGB = bilateralSample(inputRGB, c, rP, 0.045f);
    float3 blemishBaseRGB = bilateralSample(inputRGB, c, rB, 0.095f);

    float midPlusBase = luminance(poreBaseRGB);
    float baseL = luminance(blemishBaseRGB);
    float midBand = midPlusBase - baseL;     // Blemishes / blotches
    float highBand = origL - midPlusBase;    // Pores / fine texture

    float s = clamp(params.smoothing, 0.0f, 1.0f);
    float t = clamp(params.textureAdjust, -1.0f, 1.0f);
    float keepFine = max(clamp(params.fineDetailPreservation, 0.0f, 1.0f),
                         clamp(params.skinDetailRecovery, 0.0f, 1.0f));

    float midAtten = 1.0f - w * s * 0.80f;
    float highAtten = 1.0f - w * s * 0.30f * (1.0f - keepFine);

    // Protect deep shadow noise from being exaggerated when boosting positive texture.
    float shadowGuard = clamp(origL * 3.5f, 0.25f, 1.0f);
    float texScale = 1.0f + t * 0.45f * shadowGuard;

    float newL = baseL + midBand * midAtten * texScale + highBand * highAtten * texScale;

    // Gentle blotch/redness evening in chroma while maintaining natural skin warmth.
    float3 blendedChroma = mix(origRGB, blemishBaseRGB, w * clamp(params.naturalSkinTone, 0.0f, 1.0f) * s * 0.35f);
    float3 outRGB = blendedChroma + float3(newL - luminance(blendedChroma));

    // Deterministic per-photo seeded luminance-weighted film grain.
    if (params.filmGrainIntensity > 0.001f) {
        uint seed = params.grainSeed ^ (gid.x * 374761393u) ^ (gid.y * 668265263u);
        float u1 = max(1e-6f, pcgHashFloat(seed));
        float u2 = pcgHashFloat(seed ^ 0xA511E9B3u);
        float gauss = sqrt(-2.0f * log(u1)) * cos(6.2831853f * u2);
        float midWeight = max(0.15f, 4.0f * clamp(origL, 0.0f, 1.0f) * (1.0f - clamp(origL, 0.0f, 1.0f)));
        outRGB += float3(gauss * params.filmGrainIntensity * 0.030f * midWeight);
    }

    outputRGB.write(float4(clamp(outRGB, 0.0f, 1.0f), orig.a), gid);
}
