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
    float scaleFactor;
};

static inline float rgbLuma(float3 c) {
    return dot(c, float3(0.2126f, 0.7152f, 0.0722f));
}

/// Interleaved Gradient Noise (Jimenez 2014) for ring-free per-pixel spiral rotation jitter.
static inline float interleavedGradientNoise(uint2 p) {
    float f = 0.06711056f * float(p.x) + 0.00583715f * float(p.y);
    return fract(52.9829189f * fract(f));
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
    // Scale AFTER pow(falloff) so preview (1200 px) and full-res export scale linearly by `scaleFactor`!
    float baseRadius = optical * 145000.0f * p.depthStrength * p.bokehIntensity;
    float shaped = pow(max(0.0f, baseRadius), clamp(p.blurFalloff, 0.2f, 2.0f));
    float radius = shaped * max(0.35f, p.scaleFactor);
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

/// 64-tap Golden-Angle Vogel Spiral scatter-as-gather optical bokeh kernel.
/// Eliminates grid/ring artifacts, preserves sharp hair/glasses via subjectMatte + CoC depth guard,
/// renders 5 original lens optical PSF shapes, and boosts linear specular highlights into luminous orbs.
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
    float centerCoC = computeCoC(centerDepth, params);
    // Gate subject protection on whether the subject is actually near `focusDepth`
    // so tapping the background blurs the foreground person properly!
    float relFocusDiff = fabs(centerDepth - params.focusDepth) / max(0.5f, params.focusDepth);
    float subjectInFocusGate = 1.0f - smoothstep(0.08f, 0.35f, relFocusDiff);
    float subjProtect = clamp(subjectMatte.read(gid).r, 0.0f, 1.0f)
        * clamp(params.subjectEdgeRefinement, 0.0f, 1.0f)
        * subjectInFocusGate;
    float coc = centerCoC * (1.0f - subjProtect * 0.90f);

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

    const int kTapCount = coc > 42.0f ? 144 : 96;
    const float kGoldenAngle = 2.39996323f;
    float baseAngle = interleavedGradientNoise(gid) * 6.2831853f;

    float3 sumCol = orig.rgb * 0.12f;
    float sumWeight = 0.12f;
    // Slight peripheral optical vignetting on Swirly Vintage only (mimics mechanical lens barrel).
    float barrelVig = (params.profile == 2u) ? (1.0f - radialDist * radialDist * 0.14f) : 1.0f;

    for (int i = 0; i < kTapCount; ++i) {
        float t = (float(i) + 0.5f) / float(kTapCount);
        float rNorm = sqrt(t);
        float theta = float(i) * kGoldenAngle + baseAngle;
        float2 u = float2(cos(theta), sin(theta)) * rNorm;

        // Evaluate original optical PSF aperture shape, smooth apodization & specular outer-ring bias.
        float psf = 0.0f;
        float dShape = 1.0f;
        if (params.profile == 0u) { // Neutral Round (symmetrical flat-field clean discs)
            dShape = length(u);
            psf = dShape <= 1.0f ? (1.0f - smoothstep(0.84f, 1.0f, dShape)) : 0.0f;
        } else if (params.profile == 1u) { // Creamy Classic (smooth Gaussian apodized transition)
            dShape = length(u);
            psf = dShape <= 1.0f ? exp(-1.95f * dShape * dShape) * (1.0f - smoothstep(0.82f, 1.0f, dShape)) : 0.0f;
        } else if (params.profile == 2u) { // Swirly Vintage (strong tangential cat-eye + barrel swirl)
            float2 ru = float2(u.x * ca - u.y * sa, u.x * sa + u.y * ca);
            float squeeze = 1.0f + radialDist * 1.35f;
            dShape = length(float2(ru.x * squeeze, ru.y));
            if (dShape <= 1.0f) {
                float edgeRim = 1.0f + 0.35f * smoothstep(0.58f, 0.88f, dShape) * (1.0f - smoothstep(0.88f, 1.0f, dShape));
                psf = (1.0f - smoothstep(0.80f, 1.0f, dShape)) * edgeRim;
            }
        } else if (params.profile == 3u) { // Hex Spatial (6-blade structured iris with crisp rim)
            dShape = polygonRadius(u, 6.0f, 0.06f);
            if (dShape <= 1.0f) {
                float edgeRim = 1.0f + 0.28f * smoothstep(0.62f, 0.88f, dShape) * (1.0f - smoothstep(0.88f, 1.0f, dShape));
                psf = (1.0f - smoothstep(0.82f, 1.0f, dShape)) * edgeRim;
            }
        } else { // Cine Triangle (3-blade rounded cinema iris with pronounced bubble edge)
            dShape = polygonRadius(u, 3.0f, 0.22f);
            if (dShape <= 1.0f) {
                float edgeRim = 1.0f + 0.42f * smoothstep(0.60f, 0.86f, dShape) * (1.0f - smoothstep(0.86f, 1.0f, dShape));
                psf = (1.0f - smoothstep(0.78f, 1.0f, dShape)) * edgeRim;
            }
        }

        if (psf <= 0.001f) {
            continue;
        }

        int sx = clamp(int(rint(float(gid.x) + u.x * coc)), 0, int(w) - 1);
        int sy = clamp(int(rint(float(gid.y) + u.y * coc)), 0, int(h) - 1);
        uint2 sc = uint2(uint(sx), uint(sy));
        float sDepth = depthTex.read(sc).r;
        float sCoC = computeCoC(sDepth, params);

        // CoC-based depth guard preventing sharp foreground subject color from bleeding onto blurry background.
        float depthGate = 1.0f;
        if (centerDepth > params.focusDepth && sDepth + 0.12f < centerDepth) {
            depthGate = clamp(sCoC / max(1.0f, coc), 0.0f, 1.0f);
        }

        float3 sCol = inputRGB.read(sc).rgb;
        float sLuma = rgbLuma(sCol);
        float highlightBoost = 1.0f + pow(clamp(sLuma, 0.0f, 1.0f), 2.5f) * 3.4f;

        // Subtle longitudinal chromatic bokeh edge fringe on bright highlights (vintage & cinema glass).
        if ((params.profile == 2u || params.profile == 4u) && sLuma > 0.65f && dShape > 0.72f) {
            float fringe = (params.profile == 4u ? 0.06f : 0.04f) * smoothstep(0.72f, 0.96f, dShape);
            sCol.g *= (1.0f + fringe);
            sCol.r *= (1.0f - fringe * 0.4f);
        }

        float wt = psf * depthGate * highlightBoost;
        sumCol += sCol * wt;
        sumWeight += wt;
    }

    float3 result = (sumWeight > 1e-5f ? (sumCol / sumWeight) : orig.rgb) * barrelVig;
    outputRGB.write(float4(clamp(result, 0.0f, 1.0f), orig.a), gid);
}
