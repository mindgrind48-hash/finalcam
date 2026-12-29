#include <metal_stdlib>
using namespace metal;

struct DepthRefineParams {
    int radius;
    float rangeSigma;
};

struct OpticalBokehParams {
    float focusDepth;
    float focalLengthMM;
    float simulatedApertureFStop;
    float bokehIntensity;
    float foregroundBlur;
    float blurFalloff;
    float depthStrength;
    float subjectEdgeRefinement;
    uint profile; // 0=neutralRound, 1=creamyClassic, 2=swirlyVintage, 3=hexSpatial, 4=cineTriangle
    float maxRadiusPX;
};

static inline float rgbLuma(float3 c) {
    return dot(c, float3(0.2126f, 0.7152f, 0.0722f));
}

static inline float polygonRadius(float2 p, float sides, float rounding) {
    float angle = atan2(p.y, p.x) + 1.5707963f;
    float sector = 6.2831853f / sides;
    float a = angle - sector * floor(angle / sector) - sector * 0.5f;
    float polyR = length(p) * cos(a) / cos(sector * 0.5f);
    return mix(polyR, length(p), rounding);
}

static inline float computeCoC(float z, constant OpticalBokehParams &p) {
    float depth = max(0.15f, z);
    float focus = max(0.20f, p.focusDepth);
    float f = max(0.004f, p.focalLengthMM * 0.001f);
    float N = max(1.0f, p.simulatedApertureFStop);
    float denom = max(0.02f, N * max(0.05f, focus - f));
    float optical = (f * f / denom) * fabs(depth - focus) / depth;
    float radius = optical * 120000.0f * p.depthStrength * p.bokehIntensity;
    radius = pow(max(0.0f, radius), clamp(p.blurFalloff, 0.2f, 2.0f));
    if (depth < focus) {
        radius *= p.foregroundBlur;
    }
    return clamp(radius, 0.0f, p.maxRadiusPX);
}

kernel void jointBilateralDepthRefine(
    texture2d<float, access::read> rawDepth [[texture(0)]],
    texture2d<float, access::read> guideRGB [[texture(1)]],
    texture2d<float, access::write> refinedDepth [[texture(2)]],
    constant DepthRefineParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = refinedDepth.get_width();
    uint h = refinedDepth.get_height();
    if (gid.x >= w || gid.y >= h) {
        return;
    }

    int r = clamp(params.radius, 1, 4);
    float cLuma = rgbLuma(guideRGB.read(gid).rgb);
    float twoSpace = max(1.0f, 2.0f * float(r * r));
    float twoRange = max(1e-5f, 2.0f * params.rangeSigma * params.rangeSigma);

    float acc = 0.0f;
    float wSum = 0.0f;
    for (int dy = -r; dy <= r; ++dy) {
        int ny = clamp(int(gid.y) + dy, 0, int(h) - 1);
        for (int dx = -r; dx <= r; ++dx) {
            int nx = clamp(int(gid.x) + dx, 0, int(w) - 1);
            uint2 coord = uint2(uint(nx), uint(ny));
            float dl = rgbLuma(guideRGB.read(coord).rgb) - cLuma;
            float wt = exp(-float(dx * dx + dy * dy) / twoSpace - (dl * dl) / twoRange);
            acc += rawDepth.read(coord).r * wt;
            wSum += wt;
        }
    }
    float dOut = wSum > 1e-6f ? (acc / wSum) : rawDepth.read(gid).r;
    refinedDepth.write(float4(dOut, 0.0f, 0.0f, 1.0f), gid);
}

/// Depth-ordered scatter-as-gather optical bokeh shader with 5 original lens PSF profiles.
/// Preserves sharp hair/glasses edges via `subjectEdgeRefinement` and boosts linear specular orbs.
kernel void applyOpticalBokeh(
    texture2d<float, access::read> inputRGB [[texture(0)]],
    texture2d<float, access::read> depthTex [[texture(1)]],
    texture2d<float, access::read> subjectMatte [[texture(2)]],
    texture2d<float, access::write> outputRGB [[texture(3)]],
    constant OpticalBokehParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outputRGB.get_width();
    uint h = outputRGB.get_height();
    if (gid.x >= w || gid.y >= h) {
        return;
    }

    float4 orig = inputRGB.read(gid);
    float centerDepth = depthTex.read(gid).r;
    float coc = computeCoC(centerDepth, params);
    float subjProtect = clamp(subjectMatte.read(gid).r, 0.0f, 1.0f) * clamp(params.subjectEdgeRefinement, 0.0f, 1.0f);
    coc *= (1.0f - subjProtect * 0.88f);

    if (coc < 0.75f) {
        outputRGB.write(orig, gid);
        return;
    }

    float2 uv = float2(float(gid.x) / float(max(1u, w - 1u)), float(gid.y) / float(max(1u, h - 1u)));
    float2 edgeVec = uv - float2(0.5f);
    float radialDist = clamp(length(edgeVec) * 2.0f, 0.0f, 1.0f);
    float swirlAngle = atan2(edgeVec.y, edgeVec.x) + 1.5707963f;
    float ca = cos(-swirlAngle);
    float sa = sin(-swirlAngle);

    int tapRadius = min(14, max(2, int(ceil(coc))));
    int stepSize = tapRadius > 7 ? 2 : 1;

    float3 sumCol = float3(0.0f);
    float sumWeight = 0.0f;

    for (int ky = -tapRadius; ky <= tapRadius; ky += stepSize) {
        for (int kx = -tapRadius; kx <= tapRadius; kx += stepSize) {
            float2 u = float2(float(kx), float(ky)) / max(1.0f, coc);
            float psf = 0.0f;
            if (params.profile == 0u) { // Neutral Round
                float d = length(u);
                psf = d <= 1.0f ? (1.0f - smoothstep(0.85f, 1.0f, d)) : 0.0f;
            } else if (params.profile == 1u) { // Creamy Classic
                float d = length(u);
                psf = d <= 1.0f ? exp(-2.2f * d * d) : 0.0f;
            } else if (params.profile == 2u) { // Swirly Vintage (cat-eye tangential stretch)
                float2 ru = float2(u.x * ca - u.y * sa, u.x * sa + u.y * ca);
                float squeeze = 1.0f + radialDist * 0.85f;
                float d = length(float2(ru.x * squeeze, ru.y));
                psf = d <= 1.0f ? (1.0f - smoothstep(0.78f, 1.0f, d)) : 0.0f;
            } else if (params.profile == 3u) { // Hex Spatial (6-blade)
                float d = polygonRadius(u, 6.0f, 0.0f);
                psf = d <= 1.0f ? (1.0f - smoothstep(0.82f, 1.0f, d)) : 0.0f;
            } else { // Cine Triangle (3-blade rounded)
                float d = polygonRadius(u, 3.0f, 0.22f);
                psf = d <= 1.0f ? (1.0f - smoothstep(0.78f, 1.0f, d)) : 0.0f;
            }

            if (psf <= 0.001f) {
                continue;
            }

            int sx = clamp(int(gid.x) + kx, 0, int(w) - 1);
            int sy = clamp(int(gid.y) + ky, 0, int(h) - 1);
            uint2 sc = uint2(uint(sx), uint(sy));
            float sDepth = depthTex.read(sc).r;

            // Depth-ordered bleed guard: prevent sharp foreground subject pixels leaking onto blurry background.
            float depthGate = 1.0f;
            if (centerDepth > params.focusDepth && sDepth + 0.15f < centerDepth) {
                float sCoC = computeCoC(sDepth, params);
                depthGate = clamp(sCoC / max(1.0f, coc), 0.0f, 1.0f);
            }

            float3 sCol = inputRGB.read(sc).rgb;
            float sLuma = rgbLuma(sCol);
            // Boost specular highlights in linear space so point lights form luminous bokeh orbs.
            float highlightBoost = 1.0f + pow(clamp(sLuma, 0.0f, 1.0f), 3.0f) * 2.2f;
            float wt = psf * depthGate * highlightBoost;
            sumCol += sCol * wt;
            sumWeight += wt;
        }
    }

    float3 result = sumWeight > 1e-5f ? (sumCol / sumWeight) : orig.rgb;
    outputRGB.write(float4(clamp(result, 0.0f, 1.0f), orig.a), gid);
}
