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
    if (wp <= 1.01f) {
        return min(1.0f, v);
    }
    const float knee = 0.85f;
    if (v <= knee) {
        return v;
    }
    float headroom = 1.0f - knee;
    return clamp(knee + headroom * tanh((v - knee) / headroom), 0.0f, 1.0f);
}

static inline float luma709(float3 c) {
    return dot(c, float3(0.2126f, 0.7152f, 0.0722f));
}

static inline float mertensExposureWeight(float3 c, float localContrast) {
    float inv2Sig2 = 1.0f / (2.0f * 0.24f * 0.24f);
    float dr = c.r - 0.48f;
    float dg = c.g - 0.48f;
    float db = c.b - 0.48f;
    return max(1e-5f, exp(-(dr * dr + dg * dg + db * db) * inv2Sig2 / 3.0f) * localContrast);
}

/// Synthetic 3-exposure local Mertens-inspired fusion balancing bright sun/sky highlights
/// and dark shadow/portrait details without flat HDR halos.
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

    // Generate 3 synthetic linear exposures: under (-1.6 EV), base (0 EV), over (+1.6 EV).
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

    // Local Laplacian contrast weight on luminance.
    float cC = luma709(base);
    float cL = luma709(inputRGB.read(uint2(uint(max(0, int(gid.x) - 1)), gid.y)).rgb);
    float cR = luma709(inputRGB.read(uint2(uint(min(int(w) - 1, int(gid.x) + 1)), gid.y)).rgb);
    float cU = luma709(inputRGB.read(uint2(gid.x, uint(max(0, int(gid.y) - 1)))).rgb);
    float cD = luma709(inputRGB.read(uint2(gid.x, uint(min(int(h) - 1, int(gid.y) + 1)))).rgb);
    float localContrast = clamp(abs(4.0f * cC - cL - cR - cU - cD) + 0.08f, 0.08f, 1.5f);

    float w0 = mertensExposureWeight(e0, localContrast);
    float w1 = mertensExposureWeight(e1, localContrast) * 1.15f; // Favor faithful middle exposure slightly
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
    if (gid.x >= outputRGB.get_width() || gid.y >= outputRGB.get_height()) {
        return;
    }

    float4 src = inputRGB.read(gid);
    float fWeight = params.hasFaceMask != 0u ? clamp(faceMask.read(gid).r, 0.0f, 1.0f) : 0.0f;
    float gain = pow(2.0f, params.exposureEV + params.faceLiftEV * fWeight);

    float3 rgb = max(float3(0.0f), src.rgb * gain);
    float lumaIn = luma709(rgb);

    // Adaptive shadow lift biased gently by hdrBalance (keeps true blacks anchored).
    float shadowMask = pow(clamp(1.0f - lumaIn, 0.0f, 1.0f), 2.4f);
    float shadowGain = 1.0f + (params.shadowLift * 0.65f + params.hdrBalance * 0.25f) * shadowMask;
    rgb *= shadowGain;

    // Smooth highlight recovery before shoulder roll-off.
    float hlMask = smoothstep(0.45f, 1.25f, lumaIn);
    float hlCompress = mix(1.0f, 0.72f, clamp(params.highlightRecovery, 0.0f, 1.0f) * hlMask);
    rgb *= hlCompress;

    // Only compress highlights when explicitly requested (`highlightRecovery > 0`) or when gain pushed values > 1.0!
    float lumaMid = luma709(rgb);
    float needsShoulder = (params.highlightRecovery > 0.001f || lumaMid > 1.0f) ? max(1.5f, params.highlightWhitePoint) : 1.0f;
    float lumaOut = highlightShoulder(lumaMid, needsShoulder);
    float scale = lumaMid > 1e-6f ? (lumaOut / lumaMid) : 1.0f;
    rgb *= scale;

    // Mild desaturation in extreme highlights preserves natural sky/sun roll-off.
    float desat = clamp((lumaOut - 0.78f) * 1.55f, 0.0f, 0.35f);
    rgb = mix(rgb, float3(lumaOut), desat);

    // Subtle S-curve contrast centered on middle gray (0.18).
    float cFactor = 1.0f + params.contrast * 0.45f;
    rgb = clamp((rgb - 0.18f) * cFactor + 0.18f, 0.0f, 1.0f);

    // Vibrance protects already-saturated colors and natural skin tones.
    float mx = max(rgb.r, max(rgb.g, rgb.b));
    float mn = min(rgb.r, min(rgb.g, rgb.b));
    float sat = mx - mn;
    float vibAmount = params.vibrance * (1.0f - clamp(sat, 0.0f, 1.0f)) * 0.65f;
    float gray = luma709(rgb);
    rgb = clamp(mix(float3(gray), rgb, 1.0f + vibAmount), 0.0f, 1.0f);

    outputRGB.write(float4(rgb, src.a), gid);
}
