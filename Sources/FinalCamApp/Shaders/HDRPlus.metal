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
    uint tileStride;
    uint tilesX;
    uint tilesY;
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

/// Per-tile aligned noise-aware Wiener shrinkage accumulator for HDR+ and Night Sight Bayer bursts.
/// Reads per-tile `(dx, dy)` displacements from `tileShifts` (RG32Float) and enforces even-parity
/// Bayer CFA phase preservation when sampling alternate frames so color channels never cross-swap.
kernel void wienerTemporalAccumulate(
    texture2d<float, access::read> refTex [[texture(0)]],
    texture2d<float, access::read> altTex [[texture(1)]],
    texture2d<float, access::read> prevAccum [[texture(2)]],
    texture2d<float, access::write> nextAccum [[texture(3)]],
    texture2d<float, access::read> prevWeight [[texture(4)]],
    texture2d<float, access::write> nextWeight [[texture(5)]],
    texture2d<float, access::read> tileShifts [[texture(6)]],
    constant TemporalMergeParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= params.width || gid.y >= params.height) {
        return;
    }

    uint safeStride = max(1u, params.tileStride);
    uint tx = params.tilesX > 0u ? min(params.tilesX - 1u, gid.x / safeStride) : 0u;
    uint ty = params.tilesY > 0u ? min(params.tilesY - 1u, gid.y / safeStride) : 0u;
    float2 shift = tileShifts.read(uint2(tx, ty)).rg;

    // Snap Bayer offset to an even integer so R aligns with R, G with G, B with B.
    int dx = int(rint(shift.x * 0.5f)) * 2;
    int dy = int(rint(shift.y * 0.5f)) * 2;

    int altX = clamp(int(gid.x) + dx, 0, int(params.width) - 1);
    int altY = clamp(int(gid.y) + dy, 0, int(params.height) - 1);
    // Preserve exact CFA phase parity even when border clamping hits 0 or width/height - 1.
    if (((altX ^ int(gid.x)) & 1) != 0 && params.width > 1u) {
        altX += (altX == 0) ? 1 : -1;
    }
    if (((altY ^ int(gid.y)) & 1) != 0 && params.height > 1u) {
        altY += (altY == 0) ? 1 : -1;
    }

    float refCenter = refTex.read(gid).r;
    float altCenter = altTex.read(uint2(uint(altX), uint(altY))).r;

    // Evaluate same-phase 3x3 patch difference (stride 2) against noise model to suppress ghosts.
    float diffSqSum = 0.0f;
    float meanSum = 0.0f;
    for (int py = -2; py <= 2; py += 2) {
        for (int px = -2; px <= 2; px += 2) {
            uint rx = uint(clamp(int(gid.x) + px, 0, int(params.width) - 1));
            uint ry = uint(clamp(int(gid.y) + py, 0, int(params.height) - 1));
            uint ax = uint(clamp(altX + px, 0, int(params.width) - 1));
            uint ay = uint(clamp(altY + py, 0, int(params.height) - 1));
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
