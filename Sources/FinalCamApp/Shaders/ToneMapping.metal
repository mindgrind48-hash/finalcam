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
    float num = v * (1.0f + v / (wp * wp));
    return clamp(num / (1.0f + v), 0.0f, 1.0f);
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
    float lumaIn = dot(rgb, float3(0.2126f, 0.7152f, 0.0722f));

    // Adaptive shadow lift biased gently by hdrBalance (keeps true blacks anchored).
    float shadowMask = pow(clamp(1.0f - lumaIn, 0.0f, 1.0f), 2.4f);
    float shadowGain = 1.0f + (params.shadowLift * 0.65f + params.hdrBalance * 0.25f) * shadowMask;
    rgb *= shadowGain;

    // Smooth highlight recovery before shoulder roll-off.
    float hlMask = smoothstep(0.45f, 1.25f, lumaIn);
    float hlCompress = mix(1.0f, 0.72f, clamp(params.highlightRecovery, 0.0f, 1.0f) * hlMask);
    rgb *= hlCompress;

    float lumaMid = dot(rgb, float3(0.2126f, 0.7152f, 0.0722f));
    float lumaOut = highlightShoulder(lumaMid, max(1.5f, params.highlightWhitePoint));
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
    float gray = dot(rgb, float3(0.2126f, 0.7152f, 0.0722f));
    rgb = clamp(mix(float3(gray), rgb, 1.0f + vibAmount), 0.0f, 1.0f);

    outputRGB.write(float4(rgb, src.a), gid);
}
