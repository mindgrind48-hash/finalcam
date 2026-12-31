#include <metal_stdlib>
using namespace metal;

struct ToneMapParams {
    float exposureEV;
    float highlightWhitePoint;
    float highlightRecovery;
    float shadowLift;
    float contrast;
    float vibrance;
    float faceLiftEV;
    float hdrBalance;
    uint hasFaceMask;
};

static inline float highlightShoulder(float x, float wp) {
    float v = max(0.0f, x);
    // Smooth continuous C1 shoulder parameterized by whitePoint (zero jump cliff at 1.001!).
    float knee = clamp(0.85f - max(0.0f, wp - 1.5f) * 0.01f, 0.72f, 0.88f);
    if (v <= knee) {
        return v;
    }
    float headroom = 1.0f - knee;
    return clamp(knee + headroom * tanh((v - knee) / headroom), 0.0f, 1.0f);
}

static inline float luma709(float3 c) {
    return dot(c, float3(0.2126f, 0.7152f, 0.0722f));
}

static inline float sampleMaskBilinearR32(texture2d<float, access::read> tex, float2 uv) {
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
    return mix(
        mix(tex.read(uint2(x0, y0)).r, tex.read(uint2(x1, y0)).r, wx),
        mix(tex.read(uint2(x0, y1)).r, tex.read(uint2(x1, y1)).r, wx),
        wy
    );
}

static inline float mertensExposureWeight(float3 c, float localContrast) {
    float inv2Sig2 = 1.0f / (2.0f * 0.24f * 0.24f);
    float dr = c.r - 0.48f;
    float dg = c.g - 0.48f;
    float db = c.b - 0.48f;
    return max(1e-5f, exp(-(dr * dr + dg * dg + db * db) * inv2Sig2 / 3.0f) * localContrast);
}

kernel void applyMertensLocalFusion(
    texture2d<float, access::read> inputRGB [[texture(0)]],
    texture2d<float, access::write> outputRGB [[texture(1)]],
    constant float &strength [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outputRGB.get_width();
    uint h = outputRGB.get_height();
    if (gid.x >= w || gid.y >= h) {
        return;
    }

    float4 orig = inputRGB.read(gid);
    float3 base = max(float3(0.0f), orig.rgb);
    float amt = clamp(strength, 0.0f, 1.0f);
    if (amt <= 0.001f) {
        outputRGB.write(orig, gid);
        return;
    }

    float3 e0 = float3(
        highlightShoulder(base.r * 0.33f, 6.0f),
        highlightShoulder(base.g * 0.33f, 6.0f),
        highlightShoulder(base.b * 0.33f, 6.0f)
    );
    float3 e1 = float3(
        highlightShoulder(base.r, 6.0f),
        highlightShoulder(base.g, 6.0f),
        highlightShoulder(base.b, 6.0f)
    );
    float3 e2 = float3(
        highlightShoulder(base.r * 3.03f, 6.0f),
        highlightShoulder(base.g * 3.03f, 6.0f),
        highlightShoulder(base.b * 3.03f, 6.0f)
    );

    float cC = luma709(base);
    float cL = luma709(inputRGB.read(uint2(uint(max(0, int(gid.x) - 1)), gid.y)).rgb);
    float cR = luma709(inputRGB.read(uint2(uint(min(int(w) - 1, int(gid.x) + 1)), gid.y)).rgb);
    float cU = luma709(inputRGB.read(uint2(gid.x, uint(max(0, int(gid.y) - 1)))).rgb);
    float cD = luma709(inputRGB.read(uint2(gid.x, uint(min(int(h) - 1, int(gid.y) + 1)))).rgb);
    float localContrast = clamp(abs(4.0f * cC - cL - cR - cU - cD) + 0.08f, 0.08f, 1.5f);

    float w0 = mertensExposureWeight(e0, localContrast);
    float w1 = mertensExposureWeight(e1, localContrast) * 1.15f;
    float w2 = mertensExposureWeight(e2, localContrast);
    float invSum = 1.0f / (w0 + w1 + w2);
    float3 fused = (e0 * w0 + e1 * w1 + e2 * w2) * invSum;

    outputRGB.write(float4(clamp(mix(e1, fused, amt * 0.85f), 0.0f, 1.0f), orig.a), gid);
}

kernel void applyBalancedToneMap(
    texture2d<float, access::read> inputRGB [[texture(0)]],
    texture2d<float, access::read> faceMask [[texture(1)]],
    texture2d<float, access::write> outputRGB [[texture(2)]],
    constant ToneMapParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint outW = outputRGB.get_width();
    uint outH = outputRGB.get_height();
    if (gid.x >= outW || gid.y >= outH) {
        return;
    }

    float4 src = inputRGB.read(gid);
    float2 uv = (float2(gid) + 0.5f) / float2(float(max(1u, outW)), float(max(1u, outH)));
    float fWeight = params.hasFaceMask != 0u ? clamp(sampleMaskBilinearR32(faceMask, uv), 0.0f, 1.0f) : 0.0f;
    float gain = pow(2.0f, params.exposureEV + params.faceLiftEV * fWeight);

    float3 rgb = max(float3(0.0f), src.rgb * gain);
    float lumaIn = luma709(rgb);

    // Adaptive shadow lift keeping pure blacks quiet (no dark-noise boost) and true shadows rich.
    float blackGuard = smoothstep(0.0f, 0.03f, lumaIn);
    float shadowMask = pow(clamp(1.0f - lumaIn, 0.0f, 1.0f), 2.4f) * blackGuard;
    float shadowGain = 1.0f + (params.shadowLift * 0.65f + params.hdrBalance * 0.25f) * shadowMask;
    rgb *= shadowGain;

    // Smooth highlight recovery evaluated on POST-shadow-lift luminance.
    float lumaPostShadow = luma709(rgb);
    float hlMask = smoothstep(0.45f, 1.25f, lumaPostShadow);
    float hlAmt = clamp(params.highlightRecovery, 0.0f, 1.0f);
    float hlCompress = mix(1.0f, 0.72f, hlAmt * hlMask);
    rgb *= hlCompress;

    // C0-continuous monotonic shoulder (engages smoothly on lifted highlights, exposureEV > 0, or hlAmt > 0).
    float lumaMid = luma709(rgb);
    float lumaShoulder = highlightShoulder(lumaMid, max(1.5f, params.highlightWhitePoint));
    float liftEngage = smoothstep(0.75f, 1.05f, lumaMid) * min(1.0f, params.shadowLift * 1.5f);
    float lumaBlend = clamp(hlAmt + smoothstep(0.0f, 0.35f, params.exposureEV) * 0.6f + params.hdrBalance * 0.5f + liftEngage * 0.75f, 0.0f, 1.0f);
    float lumaOut = mix(clamp(lumaMid, 0.0f, 1.0f), lumaShoulder, lumaBlend);
    float scale = lumaMid > 1e-6f ? (lumaOut / lumaMid) : 1.0f;
    rgb *= scale;

    // Mild desaturation in extreme highlights preserves natural sky/sun roll-off.
    float desat = clamp((lumaOut - 0.80f) * 1.45f, 0.0f, 0.30f) * lumaBlend;
    rgb = mix(rgb, float3(lumaOut), desat);

    // Smooth perceptual S-curve contrast (never crushes linear shadows < 0.056 to solid black!).
    if (fabs(params.contrast) > 0.001f) {
        float3 p = pow(clamp(rgb, 0.0f, 1.0f), float3(1.0f / 2.2f));
        float amt = clamp(params.contrast, -1.0f, 1.0f);
        float3 sCurve = p - (amt * 0.14f) * sin(6.2831853f * p);
        rgb = pow(clamp(sCurve, 0.0f, 1.0f), float3(2.2f));
    } else {
        rgb = clamp(rgb, 0.0f, 1.0f);
    }

    // Vibrance protects already-saturated colors and natural skin tones.
    float mx = max(rgb.r, max(rgb.g, rgb.b));
    float mn = min(rgb.r, min(rgb.g, rgb.b));
    float sat = mx - mn;
    float vibAmount = params.vibrance * (1.0f - clamp(sat, 0.0f, 1.0f)) * 0.65f;
    float gray = luma709(rgb);
    rgb = clamp(mix(float3(gray), rgb, 1.0f + vibAmount), 0.0f, 1.0f);

    outputRGB.write(float4(rgb, src.a), gid);
}
