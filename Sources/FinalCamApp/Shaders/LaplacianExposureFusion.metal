#include <metal_stdlib>
using namespace metal;

struct SpliceParams {
    float rescueExposureScale;
    float clipLow;
    float clipHigh;
    uint hasTileShifts;
    uint tilesX;
    uint tilesY;
    float scaleX;
    float scaleY;
};

struct SyntheticExposureParams {
    float negEV;
    float midEV;
    float posEV;
    float exposednessSigma;
    float skinBiasStrength;
    float skyBiasStrength;
    uint hasSkinMask;
    uint hasSkyMask;
};

struct FinalSDRParams {
    float blendWithOriginal;
    float blackAnchor;
    float highlightKnee;
    float ditherStrength;
    float saturationKeep;
};

static inline float lumaP3(float3 c) {
    return dot(c, float3(0.2289746f, 0.6917385f, 0.0792869f));
}

static inline float linearToDisplayP3OETF(float x) {
    float v = clamp(x, 0.0f, 1.0f);
    return (v <= 0.0031308f) ? (v * 12.92f) : (1.055f * pow(v, 1.0f / 2.4f) - 0.055f);
}

static inline float softShoulderLinear(float x, float knee) {
    float v = max(0.0f, x);
    if (v <= knee) {
        return v;
    }
    float headroom = max(0.01f, 1.0f - knee);
    return clamp(knee + headroom * tanh((v - knee) / headroom), 0.0f, 1.0f);
}

static inline float linearToPerceptualLuma(float x) {
    // Smooth C1 monotonic filmic shoulder (knee 0.90) avoids hard clamp kinks & greyed LED halos across 6 pyramid levels.
    float compressed = softShoulderLinear(max(0.0f, x), 0.90f);
    return pow(clamp(compressed, 0.0f, 1.0f), 1.0f / 2.2f);
}

static inline float perceptualToLinearLuma(float p) {
    return pow(clamp(p, 0.0f, 1.0f), 2.2f);
}

static inline float ignNoise(uint2 p, float salt) {
    float f = 0.06711056f * (float(p.x) + salt) + 0.00583715f * (float(p.y) - salt * 0.5f);
    return fract(52.9829189f * fract(f));
}

static inline float sampleBilinearR(texture2d<float, access::read> tex, float2 uv) {
    uint w = tex.get_width();
    uint h = tex.get_height();
    float fx = clamp(uv.x, 0.0f, 1.0f) * float(max(1u, w - 1u));
    float fy = clamp(uv.y, 0.0f, 1.0f) * float(max(1u, h - 1u));
    uint x0 = uint(floor(fx));
    uint y0 = uint(floor(fy));
    uint x1 = min(w - 1u, x0 + 1u);
    uint y1 = min(h - 1u, y0 + 1u);
    float wx = fx - float(x0);
    float wy = fy - float(y0);
    float v00 = tex.read(uint2(x0, y0)).r;
    float v10 = tex.read(uint2(x1, y0)).r;
    float v01 = tex.read(uint2(x0, y1)).r;
    float v11 = tex.read(uint2(x1, y1)).r;
    return mix(mix(v00, v10, wx), mix(v01, v11, wx), wy);
}

static inline float4 sampleBilinearRGBA(texture2d<float, access::read> tex, float2 uv) {
    uint w = tex.get_width();
    uint h = tex.get_height();
    float fx = clamp(uv.x, 0.0f, 1.0f) * float(max(1u, w - 1u));
    float fy = clamp(uv.y, 0.0f, 1.0f) * float(max(1u, h - 1u));
    uint x0 = uint(floor(fx));
    uint y0 = uint(floor(fy));
    uint x1 = min(w - 1u, x0 + 1u);
    uint y1 = min(h - 1u, y0 + 1u);
    float wx = fx - float(x0);
    float wy = fy - float(y0);
    float4 c00 = tex.read(uint2(x0, y0));
    float4 c10 = tex.read(uint2(x1, y0));
    float4 c01 = tex.read(uint2(x0, y1));
    float4 c11 = tex.read(uint2(x1, y1));
    return mix(mix(c00, c10, wx), mix(c01, c11, wx), wy);
}

static inline float2 lookupBilinearShift(
    texture2d<float, access::read> shiftTex,
    uint2 gid,
    uint width,
    uint height,
    uint tilesX,
    uint tilesY,
    float scaleX,
    float scaleY
) {
    if (tilesX == 0u || tilesY == 0u) {
        return float2(0.0f);
    }
    float txF = clamp((float(gid.x) + 0.5f) * float(tilesX) / float(max(1u, width)) - 0.5f, 0.0f, float(tilesX - 1u));
    float tyF = clamp((float(gid.y) + 0.5f) * float(tilesY) / float(max(1u, height)) - 0.5f, 0.0f, float(tilesY - 1u));
    uint tx0 = uint(floor(txF));
    uint ty0 = uint(floor(tyF));
    uint tx1 = min(tilesX - 1u, tx0 + 1u);
    uint ty1 = min(tilesY - 1u, ty0 + 1u);
    float wx = txF - float(tx0);
    float wy = tyF - float(ty0);
    float2 s00 = shiftTex.read(uint2(tx0, ty0)).rg;
    float2 s10 = shiftTex.read(uint2(tx1, ty0)).rg;
    float2 s01 = shiftTex.read(uint2(tx0, ty1)).rg;
    float2 s11 = shiftTex.read(uint2(tx1, ty1)).rg;
    float2 s = mix(mix(s00, s10, wx), mix(s01, s11, wx), wy);
    return float2(s.x * scaleX, s.y * scaleY);
}

/// Smoothly splices unclipped highlights from an aligned -2.5 EV linear frame into a 0 EV primary linear HDR frame.
/// Preserves primary frame shadows & moving-object geometry via ghost guard.
kernel void spliceLinearHighlights(
    texture2d<float, access::read> primaryLinear [[texture(0)]],
    texture2d<float, access::read> rescueLinear [[texture(1)]],
    texture2d<float, access::read> tileShifts [[texture(2)]],
    texture2d<float, access::write> outLinear [[texture(3)]],
    constant SpliceParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outLinear.get_width();
    uint h = outLinear.get_height();
    if (gid.x >= w || gid.y >= h) {
        return;
    }

    float4 prim = primaryLinear.read(gid);
    float3 pRGB = max(float3(0.0f), prim.rgb);
    if (!isfinite(pRGB.r)) pRGB.r = 0.0f;
    if (!isfinite(pRGB.g)) pRGB.g = 0.0f;
    if (!isfinite(pRGB.b)) pRGB.b = 0.0f;

    float maxCh = max(pRGB.r, max(pRGB.g, pRGB.b));
    float blend = smoothstep(params.clipLow, params.clipHigh, maxCh);
    if (blend <= 0.001f) {
        outLinear.write(float4(pRGB, 1.0f), gid);
        return;
    }

    float2 shift = float2(0.0f);
    if (params.hasTileShifts != 0u) {
        shift = lookupBilinearShift(tileShifts, gid, w, h, params.tilesX, params.tilesY, params.scaleX, params.scaleY);
    }
    float2 rUV = (float2(gid) + shift) / float2(float(max(1u, w - 1u)), float(max(1u, h - 1u)));
    float3 rRGB = max(float3(0.0f), sampleBilinearRGBA(rescueLinear, rUV).rgb) * max(0.25f, params.rescueExposureScale);
    if (!isfinite(rRGB.r)) rRGB.r = pRGB.r;
    if (!isfinite(rRGB.g)) rRGB.g = pRGB.g;
    if (!isfinite(rRGB.b)) rRGB.b = pRGB.b;

    float pLuma = lumaP3(pRGB);
    float rLuma = lumaP3(rRGB);
    // Ghost guard anchored at min(pLuma, 1.2) so an unclipped -2.5 EV bulb filament (rLuma=3.2 vs pLuma=8.0)
    // is NOT falsely rejected as a dark moving object, while real dark occluders (<0.54) are still blocked!
    if (rLuma < min(pLuma, 1.2f) * 0.45f) {
        blend = 0.0f;
    }
    // Trust unclipped -2.5 EV rescue sensor data directly whenever the ghost guard passes — never clamp
    // recovered wall/bulb highlight detail back up to clipped 0 EV primary white!
    float3 spliced = mix(pRGB, rRGB, blend);
    outLinear.write(float4(clamp(spliced, 0.0f, 32.0f), 1.0f), gid);
}

/// Generates 3 perceptual luminance planes (-1.2 EV, 0.0 EV, +2.2 EV) and normalized well-exposedness weights
/// in `r16Float`, optionally biased by semantic skin & sky masks (zero toxic saturation/contrast overshoot!).
kernel void buildSyntheticExposuresAndWeights(
    texture2d<float, access::read> hdrLinear [[texture(0)]],
    texture2d<float, access::read> skinMask [[texture(1)]],
    texture2d<float, access::read> skyMask [[texture(2)]],
    texture2d<float, access::write> outNegL [[texture(3)]],
    texture2d<float, access::write> outMidL [[texture(4)]],
    texture2d<float, access::write> outPosL [[texture(5)]],
    texture2d<float, access::write> outNegW [[texture(6)]],
    texture2d<float, access::write> outMidW [[texture(7)]],
    texture2d<float, access::write> outPosW [[texture(8)]],
    constant SyntheticExposureParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = hdrLinear.get_width();
    uint h = hdrLinear.get_height();
    if (gid.x >= w || gid.y >= h) {
        return;
    }

    float3 rgb = max(float3(0.0f), hdrLinear.read(gid).rgb);
    if (!isfinite(rgb.r)) rgb.r = 0.0f;
    if (!isfinite(rgb.g)) rgb.g = 0.0f;
    if (!isfinite(rgb.b)) rgb.b = 0.0f;
    float baseL = max(0.0f, lumaP3(rgb));

    float gNeg = pow(2.0f, params.negEV);
    float gMid = pow(2.0f, params.midEV);
    float gPos = pow(2.0f, params.posEV);

    float lNeg = linearToPerceptualLuma(baseL * gNeg);
    float lMid = linearToPerceptualLuma(baseL * gMid);
    float lPos = linearToPerceptualLuma(baseL * gPos);

    float sig = max(0.10f, params.exposednessSigma);
    float inv2Sig2 = 1.0f / (2.0f * sig * sig);
    float dNeg = lNeg - 0.56f;
    float dMid = lMid - 0.56f;
    float dPos = lPos - 0.56f;

    // Preserve full highlight headroom in `wNeg` (never force clipped 0 EV / +EV planes over unclipped detail!).
    float hdrOver = smoothstep(0.95f, 2.0f, baseL);
    float wNeg = max(1e-4f, exp(-(dNeg * dNeg) * inv2Sig2) * (0.25f + 0.75f * hdrOver));
    float wMid = max(1e-4f, exp(-(dMid * dMid) * inv2Sig2) * 1.15f);
    float wPos = max(1e-4f, exp(-(dPos * dPos) * inv2Sig2));

    float2 uv = (float2(gid) + 0.5f) / float2(float(max(1u, w)), float(max(1u, h)));
    if (params.hasSkinMask != 0u && params.skinBiasStrength > 0.001f) {
        float skin = clamp(sampleBilinearR(skinMask, uv), 0.0f, 1.0f);
        // Lift dark backlit skin softly toward the +2.2 EV plane without washing out well-lit faces.
        float needsLift = 1.0f - smoothstep(0.32f, 0.58f, lMid);
        wPos *= (1.0f + skin * needsLift * params.skinBiasStrength);
    }
    if (params.hasSkyMask != 0u && params.skyBiasStrength > 0.001f) {
        float sky = clamp(sampleBilinearR(skyMask, uv), 0.0f, 1.0f);
        float isBright = smoothstep(0.45f, 0.85f, lMid);
        wNeg *= (1.0f + sky * isBright * params.skyBiasStrength);
    } else if (uv.y < 0.48f && lMid > 0.68f && params.skyBiasStrength > 0.001f) {
        // Gentle upper-frame bright highlight bias when semantic sky mask is absent.
        float topBias = (1.0f - uv.y / 0.48f) * smoothstep(0.68f, 0.94f, lMid);
        wNeg *= (1.0f + topBias * params.skyBiasStrength * 0.55f);
    }

    float invSum = 1.0f / max(1e-5f, wNeg + wMid + wPos);
    wNeg *= invSum;
    wMid *= invSum;
    wPos *= invSum;

    outNegL.write(float4(lNeg, 0.0f, 0.0f, 1.0f), gid);
    outMidL.write(float4(lMid, 0.0f, 0.0f, 1.0f), gid);
    outPosL.write(float4(lPos, 0.0f, 0.0f, 1.0f), gid);
    outNegW.write(float4(wNeg, 0.0f, 0.0f, 1.0f), gid);
    outMidW.write(float4(wMid, 0.0f, 0.0f, 1.0f), gid);
    outPosW.write(float4(wPos, 0.0f, 0.0f, 1.0f), gid);
}

/// Anti-aliased 3x3 binomial Gaussian downsample (2x per level) in `r16Float`.
kernel void downsampleGaussianR16F(
    texture2d<float, access::read> src [[texture(0)]],
    texture2d<float, access::write> dst [[texture(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint dw = dst.get_width();
    uint dh = dst.get_height();
    if (gid.x >= dw || gid.y >= dh) {
        return;
    }
    int sw = int(src.get_width());
    int sh = int(src.get_height());
    int cx = int(gid.x) * 2;
    int cy = int(gid.y) * 2;
    float acc = 0.0f;
    float wSum = 0.0f;
    const float k[3] = { 0.25f, 0.5f, 0.25f };
    for (int dy = -1; dy <= 1; ++dy) {
        int sy = clamp(cy + dy, 0, sh - 1);
        for (int dx = -1; dx <= 1; ++dx) {
            int sx = clamp(cx + dx, 0, sw - 1);
            float wt = k[dx + 1] * k[dy + 1];
            acc += src.read(uint2(uint(sx), uint(sy))).r * wt;
            wSum += wt;
        }
    }
    dst.write(float4(acc / max(1e-5f, wSum), 0.0f, 0.0f, 1.0f), gid);
}

kernel void buildLaplacianLevelR16F(
    texture2d<float, access::read> fine [[texture(0)]],
    texture2d<float, access::read> coarse [[texture(1)]],
    texture2d<float, access::write> outLap [[texture(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outLap.get_width();
    uint h = outLap.get_height();
    if (gid.x >= w || gid.y >= h) {
        return;
    }
    float2 uv = (float2(gid) + 0.5f) / float2(float(max(1u, w)), float(max(1u, h)));
    float f = fine.read(gid).r;
    float c = sampleBilinearR(coarse, uv);
    outLap.write(float4(f - c, 0.0f, 0.0f, 1.0f), gid);
}

/// Fused Laplacian band + normalized weighted blend (eliminates 3 full-res Laplacian pyramids -> ~40% less VRAM!).
kernel void blendLaplacianLevelR16F(
    texture2d<float, access::read> fine0 [[texture(0)]],
    texture2d<float, access::read> coarse0 [[texture(1)]],
    texture2d<float, access::read> fine1 [[texture(2)]],
    texture2d<float, access::read> coarse1 [[texture(3)]],
    texture2d<float, access::read> fine2 [[texture(4)]],
    texture2d<float, access::read> coarse2 [[texture(5)]],
    texture2d<float, access::read> w0 [[texture(6)]],
    texture2d<float, access::read> w1 [[texture(7)]],
    texture2d<float, access::read> w2 [[texture(8)]],
    texture2d<float, access::write> outBlended [[texture(9)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outBlended.get_width();
    uint h = outBlended.get_height();
    if (gid.x >= w || gid.y >= h) {
        return;
    }
    float2 uv = (float2(gid) + 0.5f) / float2(float(max(1u, w)), float(max(1u, h)));
    float l0 = fine0.read(gid).r - sampleBilinearR(coarse0, uv);
    float l1 = fine1.read(gid).r - sampleBilinearR(coarse1, uv);
    float l2 = fine2.read(gid).r - sampleBilinearR(coarse2, uv);
    float wt0 = max(0.0f, w0.read(gid).r);
    float wt1 = max(0.0f, w1.read(gid).r);
    float wt2 = max(0.0f, w2.read(gid).r);
    float invSum = 1.0f / max(1e-5f, wt0 + wt1 + wt2);
    float val = (l0 * wt0 + l1 * wt1 + l2 * wt2) * invSum;
    if (!isfinite(val)) val = 0.0f;
    outBlended.write(float4(val, 0.0f, 0.0f, 1.0f), gid);
}

kernel void blendPyramidLevelR16F(
    texture2d<float, access::read> l0 [[texture(0)]],
    texture2d<float, access::read> l1 [[texture(1)]],
    texture2d<float, access::read> l2 [[texture(2)]],
    texture2d<float, access::read> w0 [[texture(3)]],
    texture2d<float, access::read> w1 [[texture(4)]],
    texture2d<float, access::read> w2 [[texture(5)]],
    texture2d<float, access::write> outBlended [[texture(6)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outBlended.get_width();
    uint h = outBlended.get_height();
    if (gid.x >= w || gid.y >= h) {
        return;
    }
    float wt0 = max(0.0f, w0.read(gid).r);
    float wt1 = max(0.0f, w1.read(gid).r);
    float wt2 = max(0.0f, w2.read(gid).r);
    float invSum = 1.0f / max(1e-5f, wt0 + wt1 + wt2);
    float val = (l0.read(gid).r * wt0 + l1.read(gid).r * wt1 + l2.read(gid).r * wt2) * invSum;
    if (!isfinite(val)) val = 0.0f;
    outBlended.write(float4(val, 0.0f, 0.0f, 1.0f), gid);
}

kernel void reconstructPyramidLevelR16F(
    texture2d<float, access::read> fineLap [[texture(0)]],
    texture2d<float, access::read> coarseRecon [[texture(1)]],
    texture2d<float, access::write> outRecon [[texture(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outRecon.get_width();
    uint h = outRecon.get_height();
    if (gid.x >= w || gid.y >= h) {
        return;
    }
    float2 uv = (float2(gid) + 0.5f) / float2(float(max(1u, w)), float(max(1u, h)));
    float v = fineLap.read(gid).r + sampleBilinearR(coarseRecon, uv);
    if (!isfinite(v)) v = 0.0f;
    outRecon.write(float4(v, 0.0f, 0.0f, 1.0f), gid);
}

/// Transfers fused luminance back onto linear RGB via hue-preserving ratio scaling,
/// anchors deep blacks, applies C1 filmic shoulder with mild highlight desaturation,
/// encodes Display P3 OETF, and adds 1-LSB triangular IGN dithering (zero banding!).
kernel void applyFusedLuminanceToSDR(
    texture2d<float, access::read> hdrLinear [[texture(0)]],
    texture2d<float, access::read> fusedPerceptualL [[texture(1)]],
    texture2d<float, access::write> outSDR [[texture(2)]],
    constant FinalSDRParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outSDR.get_width();
    uint h = outSDR.get_height();
    if (gid.x >= w || gid.y >= h) {
        return;
    }

    float3 origLin = max(float3(0.0f), hdrLinear.read(gid).rgb);
    if (!isfinite(origLin.r)) origLin.r = 0.0f;
    if (!isfinite(origLin.g)) origLin.g = 0.0f;
    if (!isfinite(origLin.b)) origLin.b = 0.0f;
    float origL = max(0.0f, lumaP3(origLin));

    float fusedP = clamp(fusedPerceptualL.read(gid).r, 0.0f, 1.0f);
    float midP = linearToPerceptualLuma(origL);
    float blendedP = mix(midP, fusedP, clamp(params.blendWithOriginal, 0.0f, 1.0f));

    // White-point anchor: prevent unclipped SDR brights (white walls/paper <= 1.05) from getting pulled down grey!
    if (origL <= 1.05f && midP > 0.78f && blendedP < midP) {
        float keepW = smoothstep(0.78f, 0.94f, midP) * 0.75f;
        blendedP = mix(blendedP, midP, keepW);
    }

    // Anchor darkest shadows cleanly to true blacks (zero milky HDR floor).
    float blackAmt = clamp(params.blackAnchor, 0.0f, 0.12f);
    if (blackAmt > 0.001f) {
        float toe = smoothstep(0.0f, 0.08f, blendedP);
        blendedP = max(0.0f, blendedP - blackAmt * (1.0f - toe) * blendedP * 2.5f);
    }

    // Gentle strictly-monotonic perceptual S-curve adds crisp natural contrast (min slope 0.72 > 0!).
    blendedP = clamp(blendedP - 0.045f * sin(6.2831853f * blendedP), 0.0f, 1.0f);

    float targetLinL = perceptualToLinearLuma(blendedP);
    // Hue-preserving multiplicative luminance ratio scaling (fade cleanly to 1.0 near pure black).
    float safeOrigL = max(origL, 1e-4f);
    float ratio = clamp(targetLinL / safeOrigL, 0.0f, 6.0f);
    float shadowFade = smoothstep(0.0f, 0.0005f, origL);
    float3 rgb = origLin * mix(1.0f, ratio, shadowFade);

    // Smooth C1 filmic highlight roll-off (knee 0.90 -> crisp 252-255 whites) with mild desaturation only > 0.93!
    float outL = lumaP3(rgb);
    float knee = clamp(params.highlightKnee, 0.78f, 0.95f);
    float rolledL = softShoulderLinear(outL, knee);
    if (outL > 1e-5f) {
        rgb *= (rolledL / outL);
    }
    float desat = clamp((rolledL - 0.93f) * 2.2f, 0.0f, 0.22f) * (1.0f - clamp(params.saturationKeep, 0.0f, 1.0f) * 0.5f);
    rgb = clamp(mix(rgb, float3(rolledL), desat), 0.0f, 1.0f);

    float dither = (ignNoise(gid, 0.0f) - ignNoise(gid, 17.31f)) * (clamp(params.ditherStrength, 0.0f, 1.5f) / 255.0f);
    float rOut = clamp(linearToDisplayP3OETF(rgb.r) + dither, 0.0f, 1.0f);
    float gOut = clamp(linearToDisplayP3OETF(rgb.g) + dither, 0.0f, 1.0f);
    float bOut = clamp(linearToDisplayP3OETF(rgb.b) + dither, 0.0f, 1.0f);

    outSDR.write(float4(rOut, gOut, bOut, 1.0f), gid);
}

// MARK: - Build #30 Scene-Adaptive Log-Bilateral Local Tone Mapping (Durand & Dorsey / GCam HDR+ principle)

struct DurandLTMParams {
    float whiteRefLinear;   // Subsampled P99.9 linear luminance (<=1.0 SDR, 4..16+ bright LED/sun)
    float hdrStrength;      // 0.35...1.0 blend strength
    float blackFloor;       // Subtle lens-flare veil subtraction (keeps blacks deep & crisp, zero haze!)
    float exposureGain;     // Safe linear exposure anchor for raw boost=0 DNGs (1.0 for Apple-boosted ProRAW)
    float contrast;         // Gentle midtone S-curve (0.07 linear DNG, 0.0 when Apple already boosted)
    float detailGain;       // Highlight-only local detail multiplier (0.0 on shadows/faces/dark walls!)
    float faceLiftEV;       // Skin-mask-only backlit face lift (0.0 when Apple already boosted)
    float ditherStrength;   // 1-LSB IGN triangular dithering
    uint hasSkinMask;
};

struct BilateralLogParams {
    int radius;
    float sigmaSpace;
    float sigmaRange;
};

/// Downsamples extended-linear `rgba16Float` (0..32) by 4×4 box average into `log2` luminance (`r16Float`),
/// preserving 100% of highlight separation above 1.0 (zero pre-clipping!).
kernel void logLuminanceQuarterR16F(
    texture2d<float, access::read> hdrLinear [[texture(0)]],
    texture2d<float, access::write> outLogL [[texture(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint dw = outLogL.get_width();
    uint dh = outLogL.get_height();
    if (gid.x >= dw || gid.y >= dh) {
        return;
    }
    uint sw = hdrLinear.get_width();
    uint sh = hdrLinear.get_height();
    uint xStart = (gid.x * sw) / max(1u, dw);
    uint xEnd = min(sw, max(xStart + 1u, ((gid.x + 1u) * sw) / max(1u, dw)));
    uint yStart = (gid.y * sh) / max(1u, dh);
    uint yEnd = min(sh, max(yStart + 1u, ((gid.y + 1u) * sh) / max(1u, dh)));

    float sumLog = 0.0f;
    float count = 0.0f;
    for (uint y = yStart; y < yEnd; ++y) {
        for (uint x = xStart; x < xEnd; ++x) {
            float3 rgb = max(float3(0.0f), hdrLinear.read(uint2(x, y)).rgb);
            if (!isfinite(rgb.r)) rgb.r = 0.0f;
            if (!isfinite(rgb.g)) rgb.g = 0.0f;
            if (!isfinite(rgb.b)) rgb.b = 0.0f;
            float l = max(1e-4f, lumaP3(rgb));
            sumLog += log2(l);
            count += 1.0f;
        }
    }
    float avgLog = sumLog / max(1.0f, count);
    outLogL.write(float4(clamp(avgLog, -14.0f, 6.0f), 0.0f, 0.0f, 1.0f), gid);
}

/// Horizontal pass of separable edge-preserving bilateral filter in `log2` luminance (zero bulb halos!).
kernel void bilateralLogBaseHR16F(
    texture2d<float, access::read> srcLogL [[texture(0)]],
    texture2d<float, access::write> dstLogL [[texture(1)]],
    constant BilateralLogParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = dstLogL.get_width();
    uint h = dstLogL.get_height();
    if (gid.x >= w || gid.y >= h) {
        return;
    }
    float center = srcLogL.read(gid).r;
    int r = clamp(params.radius, 1, 20);
    float inv2S = 1.0f / (2.0f * max(0.5f, params.sigmaSpace * params.sigmaSpace));
    float inv2R = 1.0f / (2.0f * max(0.04f, params.sigmaRange * params.sigmaRange));
    float acc = 0.0f;
    float wSum = 0.0f;
    int ix = int(gid.x);
    int maxX = int(w) - 1;
    for (int dx = -r; dx <= r; ++dx) {
        int sx = clamp(ix + dx, 0, maxX);
        float v = srcLogL.read(uint2(uint(sx), gid.y)).r;
        float diffR = v - center;
        float wt = exp(-float(dx * dx) * inv2S - (diffR * diffR) * inv2R);
        acc += v * wt;
        wSum += wt;
    }
    dstLogL.write(float4(acc / max(1e-5f, wSum), 0.0f, 0.0f, 1.0f), gid);
}

/// Vertical pass of separable edge-preserving bilateral filter in `log2` luminance.
kernel void bilateralLogBaseVR16F(
    texture2d<float, access::read> srcLogL [[texture(0)]],
    texture2d<float, access::write> dstLogL [[texture(1)]],
    constant BilateralLogParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = dstLogL.get_width();
    uint h = dstLogL.get_height();
    if (gid.x >= w || gid.y >= h) {
        return;
    }
    float center = srcLogL.read(gid).r;
    int r = clamp(params.radius, 1, 20);
    float inv2S = 1.0f / (2.0f * max(0.5f, params.sigmaSpace * params.sigmaSpace));
    float inv2R = 1.0f / (2.0f * max(0.04f, params.sigmaRange * params.sigmaRange));
    float acc = 0.0f;
    float wSum = 0.0f;
    int iy = int(gid.y);
    int maxY = int(h) - 1;
    for (int dy = -r; dy <= r; ++dy) {
        int sy = clamp(iy + dy, 0, maxY);
        float v = srcLogL.read(uint2(gid.x, uint(sy))).r;
        float diffR = v - center;
        float wt = exp(-float(dy * dy) * inv2S - (diffR * diffR) * inv2R);
        acc += v * wt;
        wSum += wt;
    }
    dstLogL.write(float4(acc / max(1e-5f, wSum), 0.0f, 0.0f, 1.0f), gid);
}

/// Applies Build #31 Crisp Black-Anchored Filmic HDR + Highlight-Only Local Detail:
/// - ZERO shadow compression (deep crisp blacks, dimensional faces, zero hazy milky fog!).
/// - Highlight-only C1 rational filmic shoulder (`knee = 0.90 -> 0.68`) preserving vivid sunset orange/gold hues.
/// - Local log-bilateral detail applied ONLY inside bright highlights (`> 0.65` linear) so LED bulbs &
///   surrounding lit walls retain crisp texture with zero dark-wall halos or flat face flattening!
kernel void applyDurandLocalToneMapToSDR(
    texture2d<float, access::read> hdrLinear [[texture(0)]],
    texture2d<float, access::read> baseLogTex [[texture(1)]],
    texture2d<float, access::read> skinMask [[texture(2)]],
    texture2d<float, access::write> outSDR [[texture(3)]],
    constant DurandLTMParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outSDR.get_width();
    uint h = outSDR.get_height();
    if (gid.x >= w || gid.y >= h) {
        return;
    }

    float3 origLin = max(float3(0.0f), hdrLinear.read(gid).rgb);
    if (!isfinite(origLin.r)) origLin.r = 0.0f;
    if (!isfinite(origLin.g)) origLin.g = 0.0f;
    if (!isfinite(origLin.b)) origLin.b = 0.0f;

    float rawL = max(0.0f, lumaP3(origLin));
    // Subtract subtle lens-flare haze veil (prevents milky blacks around bright LED bulbs!)
    float veil = max(0.0f, params.blackFloor);
    float anchoredL = max(0.0f, rawL - veil);
    float gain = max(0.25f, params.exposureGain);
    float origL = anchoredL * gain;
    if (rawL > 1e-5f) {
        origLin *= (origL / rawL);
    } else {
        origLin = float3(0.0f);
    }

    float2 uv = (float2(gid) + 0.5f) / float2(float(max(1u, w)), float(max(1u, h)));

    // Optional gentle backlit face lift gated STRICTLY by skinMask (never lifts walls/blacks/skies!).
    if (params.hasSkinMask != 0u && params.faceLiftEV > 0.001f && origL > 1e-4f) {
        float sk = clamp(sampleBilinearR(skinMask, uv), 0.0f, 1.0f);
        float faceLog = log2(origL);
        float needsLift = 1.0f - smoothstep(-2.6f, -1.2f, faceLog);
        float fGain = exp2(sk * needsLift * params.faceLiftEV);
        origL *= fGain;
        origLin *= fGain;
    }

    // Highlight-only smooth C1 filmic rational shoulder (zero compression on shadows/midtones/faces!).
    float whiteRef = max(0.90f, params.whiteRefLinear * gain);
    float excessStops = max(0.0f, log2(max(1.0f, whiteRef)));
    float hdrT = clamp(excessStops / 3.0f, 0.0f, 1.0f);
    float knee = 0.90f - 0.22f * hdrT; // 0.90 (SDR) -> 0.68 (extreme 14.0+ LED bulb)
    float mapped = origL;
    if (origL > knee) {
        float hr = max(0.05f, 1.0f - knee);
        float u = origL - knee;
        mapped = knee + hr * (u / (u + hr * 1.08f));
    }

    // Highlight-only local bilateral clarity (strictly 0 on shadows/faces/dark walls -> ZERO halos or haze!).
    float hlMask = smoothstep(0.65f, 1.35f, origL);
    if (hlMask > 0.001f && params.detailGain > 0.001f && rawL > 1e-4f) {
        float fullLog = log2(rawL);
        float baseLog = sampleBilinearR(baseLogTex, uv);
        float detailLog = clamp(fullLog - baseLog, -0.55f, 0.55f);
        mapped = clamp(mapped * exp2(detailLog * params.detailGain * hlMask * 0.65f), 0.0f, 1.0f);
    }

    // Gentle crisp photographic S-curve in perceptual domain (tapers cleanly off above 0.68 -> highlights stay open!).
    float p = pow(clamp(mapped, 0.0f, 1.0f), 1.0f / 2.2f);
    if (params.contrast > 0.001f) {
        float sFade = 1.0f - smoothstep(0.68f, 0.92f, p);
        p = clamp(p - (clamp(params.contrast, 0.0f, 0.40f) * 0.35f * sFade) * sin(6.2831853f * p), 0.0f, 1.0f);
    }
    float crispL = pow(p, 2.2f);

    // Blend gently by hdrStrength against a clean raw shoulder.
    float rawShoulder = (origL > 0.90f) ? (0.90f + 0.10f * tanh((origL - 0.90f) / 0.10f)) : origL;
    float finalL = clamp(mix(clamp(rawShoulder, 0.0f, 1.0f), crispL, clamp(params.hdrStrength, 0.0f, 1.0f)), 0.0f, 1.0f);

    // Hue-preserving multiplicative luminance ratio scaling (keeps sunset skies rich orange/gold, NEVER grey!).
    float shadowFade = smoothstep(0.0f, 0.0005f, origL);
    float ratio = origL > 1e-5f ? clamp(finalL / origL, 0.0f, 6.0f) : 1.0f;
    float3 rgb = origLin * mix(1.0f, ratio, shadowFade);

    // Minimal highlight desaturation ONLY above 0.95 linear (preserves vibrant sunsets & warm bulb tint!).
    float outL = lumaP3(rgb);
    float desat = clamp((outL - 0.95f) * 2.5f, 0.0f, 0.16f);
    rgb = clamp(mix(rgb, float3(outL), desat), 0.0f, 1.0f);

    float dither = (ignNoise(gid, 0.0f) - ignNoise(gid, 17.31f)) * (clamp(params.ditherStrength, 0.0f, 1.5f) / 255.0f);
    float rOut = clamp(linearToDisplayP3OETF(rgb.r) + dither, 0.0f, 1.0f);
    float gOut = clamp(linearToDisplayP3OETF(rgb.g) + dither, 0.0f, 1.0f);
    float bOut = clamp(linearToDisplayP3OETF(rgb.b) + dither, 0.0f, 1.0f);

    outSDR.write(float4(rOut, gOut, bOut, 1.0f), gid);
}
