#include <metal_stdlib>
using namespace metal;

struct BayerNormParams {
    float blackLevel;
    float invRange;
    uint width;
    uint height;
};

struct TemporalMergeParams {
    float shotAlpha;
    float readBeta;
    float shrinkageC;
    float blendWeight;
    uint width;
    uint height;
    int shiftX;
    int shiftY;
};

kernel void normalizeBayer(
    texture2d<float, access::read> rawInput [[texture(0)]],
    texture2d<float, access::write> normOutput [[texture(1)]],
    constant BayerNormParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= params.width || gid.y >= params.height) {
        return;
    }
    float v = rawInput.read(gid).r;
    float normalized = clamp((v - params.blackLevel) * params.invRange, 0.0f, 1.0f);
    normOutput.write(float4(normalized, 0.0f, 0.0f, 1.0f), gid);
}

kernel void buildBayerProxy(
    texture2d<float, access::read> bayer [[texture(0)]],
    texture2d<float, access::write> proxy [[texture(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint pw = proxy.get_width();
    uint ph = proxy.get_height();
    if (gid.x >= pw || gid.y >= ph) {
        return;
    }
    uint bx = gid.x * 2u;
    uint by = gid.y * 2u;
    float s00 = bayer.read(uint2(bx, by)).r;
    float s10 = bayer.read(uint2(min(bx + 1u, bayer.get_width() - 1u), by)).r;
    float s01 = bayer.read(uint2(bx, min(by + 1u, bayer.get_height() - 1u))).r;
    float s11 = bayer.read(uint2(min(bx + 1u, bayer.get_width() - 1u), min(by + 1u, bayer.get_height() - 1u))).r;
    float avg = 0.25f * (s00 + s10 + s01 + s11);
    proxy.write(float4(avg, 0.0f, 0.0f, 1.0f), gid);
}

/// Streaming noise-aware Wiener shrinkage accumulator kernel for HDR+ and Night Sight bursts.
/// Evaluates local 3x3 patch difference against shot+read noise variance so moved regions
/// cleanly fall back to the reference frame without double-face ghosting.
kernel void wienerTemporalAccumulate(
    texture2d<float, access::read> refTex [[texture(0)]],
    texture2d<float, access::read> altTex [[texture(1)]],
    texture2d<float, access::read> prevAccum [[texture(2)]],
    texture2d<float, access::write> nextAccum [[texture(3)]],
    texture2d<float, access::read> prevWeight [[texture(4)]],
    texture2d<float, access::write> nextWeight [[texture(5)]],
    constant TemporalMergeParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= params.width || gid.y >= params.height) {
        return;
    }

    int altX = clamp(int(gid.x) + params.shiftX, 0, int(params.width) - 1);
    int altY = clamp(int(gid.y) + params.shiftY, 0, int(params.height) - 1);

    float refCenter = refTex.read(gid).r;
    float altCenter = altTex.read(uint2(uint(altX), uint(altY))).r;

    // Evaluate local patch power difference to reject ghosts and alignment outliers.
    float diffSqSum = 0.0f;
    float meanSum = 0.0f;
    for (int dy = -1; dy <= 1; ++dy) {
        for (int dx = -1; dx <= 1; ++dx) {
            uint rx = uint(clamp(int(gid.x) + dx, 0, int(params.width) - 1));
            uint ry = uint(clamp(int(gid.y) + dy, 0, int(params.height) - 1));
            uint ax = uint(clamp(altX + dx, 0, int(params.width) - 1));
            uint ay = uint(clamp(altY + dy, 0, int(params.height) - 1));
            float rv = refTex.read(uint2(rx, ry)).r;
            float av = altTex.read(uint2(ax, ay)).r;
            float d = av - rv;
            diffSqSum += d * d;
            meanSum += rv;
        }
    }

    float meanPatch = meanSum / 9.0f;
    float meanDiffSq = diffSqSum / 9.0f;
    float sigma2 = max(1e-7f, params.shotAlpha * max(0.0f, meanPatch) + params.readBeta);
    float ghostA = meanDiffSq / (meanDiffSq + params.shrinkageC * sigma2);
    float keepW = (1.0f - ghostA) * params.blendWeight;

    float mergedVal = prevAccum.read(gid).r + altCenter * keepW;
    float totalW = prevWeight.read(gid).r + keepW;

    // Suppress unaligned border drift by keeping reference dominant when keepW is near zero.
    if (totalW < 1e-5f) {
        mergedVal = refCenter;
        totalW = 1.0f;
    }

    nextAccum.write(float4(mergedVal, 0.0f, 0.0f, 1.0f), gid);
    nextWeight.write(float4(totalW, 0.0f, 0.0f, 1.0f), gid);
}

kernel void wienerNormalizeOutput(
    texture2d<float, access::read> accum [[texture(0)]],
    texture2d<float, access::read> weights [[texture(1)]],
    texture2d<float, access::write> output [[texture(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= output.get_width() || gid.y >= output.get_height()) {
        return;
    }
    float w = max(1e-5f, weights.read(gid).r);
    float val = clamp(accum.read(gid).r / w, 0.0f, 1.0f);
    output.write(float4(val, 0.0f, 0.0f, 1.0f), gid);
}
