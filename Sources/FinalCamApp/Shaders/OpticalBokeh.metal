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
    uint profile; // 0=Classic, 1=Creamy, 2=Swirl, 3=Wide(Hex), 4=Triangle, 5=Oval, 6=Flare, 7=Mirror Ring
    float maxRadiusPX;
    float scaleFactor;
    float focusRange;
    float highlightBoost;
    float rim;
    float swirl;
    float catEye;
    float fringe;
    float flare;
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
    float denom = max(0.02f, max(1.0f, p.simulatedApertureFStop) * max(0.05f, focus - f));
    float delta = max(0.0f, fabs(depth - focus) - p.focusRange);
    float radius = (f * f / denom) * delta / depth * 20000.0f * p.depthStrength * p.bokehIntensity;
    // Apply blurFalloff BEFORE scaleFactor so 48 MP exports match 1200 px preview identically.
    radius = pow(max(0.0f, radius), clamp(p.blurFalloff, 0.2f, 2.0f)) * max(0.35f, p.scaleFactor);
    if (depth < focus) radius *= p.foregroundBlur;
    return clamp(radius, 0.0f, p.maxRadiusPX);
}

static inline float4 sampleBilinearRead(texture2d<float, access::read> tex, float2 uv) {
    uint w = tex.get_width();
    uint h = tex.get_height();
    float fx = clamp(uv.x * float(max(1u, w)) - 0.5f, 0.0f, float(max(1u, w - 1u)));
    float fy = clamp(uv.y * float(max(1u, h)) - 0.5f, 0.0f, float(max(1u, h - 1u)));
    uint x0 = uint(floor(fx)), y0 = uint(floor(fy));
    uint x1 = min(w - 1u, x0 + 1u), y1 = min(h - 1u, y0 + 1u);
    float wx = fx - float(x0), wy = fy - float(y0);
    return mix(
        mix(tex.read(uint2(x0, y0)), tex.read(uint2(x1, y0)), wx),
        mix(tex.read(uint2(x0, y1)), tex.read(uint2(x1, y1)), wx),
        wy
    );
}

kernel void upsampleR32Bilinear(
    texture2d<float, access::read> src [[texture(0)]],
    texture2d<float, access::write> dst [[texture(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint dw = dst.get_width(), dh = dst.get_height();
    if (gid.x >= dw || gid.y >= dh) return;
    float2 uv = (float2(gid) + 0.5f) / float2(float(max(1u, dw)), float(max(1u, dh)));
    float v = sampleBilinearRead(src, uv).r;
    dst.write(float4(v, 0.0f, 0.0f, 1.0f), gid);
}

kernel void downsampleHalfLinear(
    texture2d<float, access::read> src [[texture(0)]],
    texture2d<float, access::write> dst [[texture(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint dw = dst.get_width(), dh = dst.get_height();
    if (gid.x >= dw || gid.y >= dh) return;
    uint sw = src.get_width(), sh = src.get_height();
    uint x0 = min(sw - 1u, gid.x * 2u), y0 = min(sh - 1u, gid.y * 2u);
    uint x1 = min(sw - 1u, x0 + 1u), y1 = min(sh - 1u, y0 + 1u);
    float4 avg = 0.25f * (src.read(uint2(x0, y0)) + src.read(uint2(x1, y0))
                        + src.read(uint2(x0, y1)) + src.read(uint2(x1, y1)));
    dst.write(avg, gid);
}

kernel void compositeBokehFullRes(
    texture2d<float, access::read> fullRGB [[texture(0)]],
    texture2d<float, access::read> halfBokeh [[texture(1)]],
    texture2d<float, access::read> fullDepth [[texture(2)]],
    texture2d<float, access::read> fullMatte [[texture(3)]],
    texture2d<float, access::write> outRGB [[texture(4)]],
    constant OpticalBokehParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outRGB.get_width(), h = outRGB.get_height();
    if (gid.x >= w || gid.y >= h) return;
    float4 orig = fullRGB.read(gid);
    float z = fullDepth.read(gid).r;
    float nearFocus = 1.0f - smoothstep(0.35f, 0.8f, fabs(z - params.focusDepth));
    float protect = clamp(fullMatte.read(gid).r, 0.0f, 1.0f) * clamp(params.subjectEdgeRefinement, 0.0f, 1.0f) * nearFocus;
    float sc = max(0.35f, params.scaleFactor);
    float coc = computeCoC(z, params) * (1.0f - protect);
    float blend = smoothstep(0.45f * sc, 2.2f * sc, coc);
    float2 uv = (float2(gid) + 0.5f) / float2(float(max(1u, w)), float(max(1u, h)));
    float4 blurred = sampleBilinearRead(halfBokeh, uv);
    float3 sharpRGB = orig.rgb;
    // Continuous horizontal blue anamorphic flare streak (resolution-capped spacing avoids 48 MP dashed comb).
    if (params.profile == 6u && params.flare > 0.0f && protect < 0.7f && blend < 0.99f) {
        float spacing = min(5.0f, max(1.5f, float(w) * 0.0032f));
        int taps = clamp(int(ceil(float(w) * 0.16f / spacing)), 16, 48);
        float3 streak = float3(0.0f);
        float wSum = 0.0f;
        for (int i = -taps; i <= taps; ++i) {
            float fx = clamp(float(gid.x) + float(i) * spacing, 0.0f, float(w - 1u));
            int x0 = int(floor(fx));
            int x1 = min(int(w) - 1, x0 + 1);
            float t = fx - float(x0);
            float3 sCol = mix(fullRGB.read(uint2(uint(x0), gid.y)).rgb, fullRGB.read(uint2(uint(x1), gid.y)).rgb, t);
            float wt = 1.0f - float(abs(i)) / float(taps + 1);
            float hot = max(0.0f, rgbLuma(sCol) - 0.78f) * 3.8f;
            streak += hot * wt * float3(0.25f, 0.52f, 1.0f);
            wSum += wt;
        }
        streak *= (params.flare * (1.0f - protect) * 0.9f) / max(1.0f, wSum);
        sharpRGB = clamp(sharpRGB + streak, 0.0f, 1.0f);
    }
    outRGB.write(float4(mix(sharpRGB, blurred.rgb, blend), orig.a), gid);
}

static inline float apertureWeight(float2 v, uint profile, float rim) {
    float d = length(v);
    if (profile == 3u) d = polygonRadius(v, 6.0f, 0.06f);
    else if (profile == 4u) d = polygonRadius(v, 3.0f, 0.22f);
    else if (profile == 5u || profile == 6u) d = length(float2(v.x * 1.6f, v.y));
    if (d > 1.0f) return 0.0f;
    float wt = 1.0f - smoothstep(0.82f, 1.0f, d);
    if (profile == 1u) {
        wt *= exp(-1.95f * d * d);
    } else if (profile == 7u) {
        // Hollow annular catadioptric mirror-lens bokeh ring.
        float inner = smoothstep(0.45f, 0.65f, d);
        float outer = 1.0f - smoothstep(0.84f, 1.0f, d);
        wt = outer * (0.06f + 0.94f * inner);
    }
    return wt * (1.0f + rim * smoothstep(0.60f, 0.86f, d) * (1.0f - smoothstep(0.86f, 1.0f, d)));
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

    int r = clamp(params.radius, 1, 8);
    float cLuma = pow(clamp(rgbLuma(guideRGB.read(gid).rgb), 0.0f, 1.0f), 1.0f / 2.2f);
    float twoSpace = max(1.0f, 2.0f * float(r * r));
    float twoRange = max(1e-5f, 2.0f * params.rangeSigma * params.rangeSigma);

    float acc = 0.0f;
    float wSum = 0.0f;
    for (int dy = -r; dy <= r; ++dy) {
        int ny = clamp(int(gid.y) + dy, 0, int(h) - 1);
        for (int dx = -r; dx <= r; ++dx) {
            int nx = clamp(int(gid.x) + dx, 0, int(w) - 1);
            uint2 coord = uint2(uint(nx), uint(ny));
            float nl = pow(clamp(rgbLuma(guideRGB.read(coord).rgb), 0.0f, 1.0f), 1.0f / 2.2f);
            float dl = nl - cLuma;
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
    int w = int(outputRGB.get_width());
    int h = int(outputRGB.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) return;

    float4 orig = inputRGB.read(gid);
    float centerDepth = depthTex.read(gid).r;
    float noise = interleavedGradientNoise(gid);

    float nearFocus = 1.0f - smoothstep(0.35f, 0.8f, fabs(centerDepth - params.focusDepth));
    float protect = clamp(subjectMatte.read(gid).r, 0.0f, 1.0f) * clamp(params.subjectEdgeRefinement, 0.0f, 1.0f) * nearFocus;
    float coc = computeCoC(centerDepth, params) * (1.0f - protect);

    float3 streak = float3(0.0f);
    if (params.profile == 6u && params.flare > 0.0f && protect < 0.7f) {
        // Continuous horizontal blue anamorphic streak gated by subject protection so sharp faces stay clean.
        float spacing = min(5.0f, max(1.5f, float(w) * 0.0032f));
        int fTaps = clamp(int(ceil(float(w) * 0.16f / spacing)), 16, 48);
        float wSum = 0.0f;
        for (int i = -fTaps; i <= fTaps; ++i) {
            float fx = clamp(float(gid.x) + float(i) * spacing, 0.0f, float(w - 1));
            int x0 = int(floor(fx));
            int x1 = min(w - 1, x0 + 1);
            float t = fx - float(x0);
            float3 sCol = mix(inputRGB.read(uint2(uint(x0), gid.y)).rgb, inputRGB.read(uint2(uint(x1), gid.y)).rgb, t);
            float wt = 1.0f - float(abs(i)) / float(fTaps + 1);
            float hot = max(0.0f, rgbLuma(sCol) - 0.78f) * 3.8f;
            streak += hot * wt * float3(0.25f, 0.52f, 1.0f);
            wSum += wt;
        }
        streak *= (params.flare * (1.0f - protect) * 0.9f) / max(1.0f, wSum);
    }

    if (coc < 0.75f) {
        outputRGB.write(float4(clamp(orig.rgb + streak, 0.0f, 1.0f), orig.a), gid);
        return;
    }

    float maxDim = float(max(1, max(w, h)));
    float2 edge = float2(float(gid.x) - 0.5f * float(w - 1), float(gid.y) - 0.5f * float(h - 1)) / maxDim;
    float radial = clamp(length(edge) * 2.0f, 0.0f, 1.0f);
    float2 axis = length(edge) > 0.001f ? normalize(edge) : float2(1.0f, 0.0f);
    float squeeze = 1.0f + radial * (params.catEye + params.swirl * 1.35f);

    int taps = clamp(int(coc * 5.0f), 48, 112);
    float centerW = mix(0.12f, 0.0f, smoothstep(1.0f, 4.5f, coc));
    float3 sum = orig.rgb * centerW;
    float total = centerW;
    for (int i = 0; i < taps; ++i) {
        float r = sqrt((float(i) + 0.5f) / float(taps));
        float theta = float(i) * 2.39996323f + noise * 6.2831853f;
        float2 u = float2(cos(theta), sin(theta)) * r;
        // Squeeze along the radial direction: discs stretch tangentially around the centre (swirl/cat-eye).
        float2 v = u + axis * dot(u, axis) * (squeeze - 1.0f);
        float psf = apertureWeight(v, params.profile, params.rim);
        if (psf <= 0.001f) continue;

        uint2 sc = uint2(uint(clamp(int(rint(float(gid.x) + u.x * coc)), 0, w - 1)),
                         uint(clamp(int(rint(float(gid.y) + u.y * coc)), 0, h - 1)));
        float sDepth = depthTex.read(sc).r;
        float gate = 1.0f;
        if (centerDepth > params.focusDepth && sDepth + 0.12f < centerDepth) {
            float sNearFocus = 1.0f - smoothstep(0.35f, 0.8f, fabs(sDepth - params.focusDepth));
            float sProtect = clamp(subjectMatte.read(sc).r, 0.0f, 1.0f) * clamp(params.subjectEdgeRefinement, 0.0f, 1.0f) * sNearFocus;
            float sCoC = computeCoC(sDepth, params) * (1.0f - sProtect);
            gate = clamp(sCoC / max(1.0f, coc), 0.0f, 1.0f);
        } else if (centerDepth < params.focusDepth && sDepth - 0.12f > centerDepth) {
            // Foreground-over-background bleed guard when focusing deep past a close foreground edge.
            float sCoC = computeCoC(sDepth, params);
            gate = clamp(sCoC / max(1.0f, coc), 0.0f, 1.0f);
        }
        float3 col = inputRGB.read(sc).rgb;
        float luma = rgbLuma(col);
        // Specular orb boost applies strictly to bright highlights above 0.55 (avoiding pow(0,2) NaN risk — Build #31!).
        float hNorm = max(0.0f, luma - 0.55f) / 0.45f;
        float boost = 1.0f + (hNorm * hNorm) * params.highlightBoost;
        if (params.fringe > 0.0f && luma > 0.65f && r > 0.72f) {
            float k = 0.12f * params.fringe * smoothstep(0.72f, 0.96f, r);
            col.g *= 1.0f + k;
            col.r *= 1.0f - k * 0.4f;
        }
        sum += col * psf * gate * boost;
        total += psf * gate * boost;
    }
    float3 blurredColor = (total > 1e-5f) ? (sum / total) : orig.rgb;
    outputRGB.write(float4(clamp(blurredColor + streak, 0.0f, 1.0f), orig.a), gid);
}
