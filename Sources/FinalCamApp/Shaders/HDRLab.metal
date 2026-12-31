#include <metal_stdlib>
using namespace metal;

// FinalCam v14 — Clean-Room HDR Engine Lab Shaders (zero GPL code; pure published math).
// Supports:
//  - 2x2 Bayer Quad RGBA16F packing (R, Gr, Gb, B in a single texel -> zero copy overhead!)
//  - Hot-pixel suppression in quad space
//  - Google HDR+ / NTIRE Tier 1: rigid same-EV Wiener shrinkage merge on Bayer quads
//  - HDRMerge / NTIRE Tier 2: Poisson least-noisy unclipped linear radiance merge
//  - Unpack to Bayer mosaic for single-pass RCD Demosaic (`Demosaic.metal`)
//  - Dual-Output HDRLab Renderer: AgX HDR (60% hue restore) OR darktable Log-Logistic Sigmoid
//    + matched extended-linear XDR HDR output for native iOS 18+ ISO 21496-1 Gain Maps!

struct QuadPackParams {
    float4 blackLevel4; // (R, Gr, Gb, B) per-channel DNG BlackLevel
    float invRange;
    uint pattern; // 0=RGGB, 1=BGGR, 2=GRBG, 3=GBRG
    uint pad0;
    uint pad1;
};

struct QuadTierAccumParams {
    float shiftDX;      // Rigid global translation in QUAD coordinates (1 quad = 2x2 sensor pixels -> exact CFA parity!)
    float shiftDY;
    float shotAlpha;    // Signal-dependent photon shot noise variance coefficient
    float readBeta;     // Read noise variance coefficient
    float shrinkageC;   // Wiener ghost shrinkage constant (Google HDR+ style)
    uint isReference;
};

struct QuadPoissonParams {
    float exposureTime; // Actual EXIF relative exposure ratio E_k for this tier/frame
    float shiftDX;      // Rigid global translation in QUAD coordinates
    float shiftDY;
    float satCeiling;   // Hard saturation exclusion threshold (0.94 on pre-gain-map raw linear!)
    float readFloor;    // Low-end noise taper
    uint isReference;
    uint useStrictMaxUnclipped; // 1 = HDRMerge-style least-noisy preference (stronger weight to longer unclipped E_k)
    uint isRGBATex; // 1 = linear RGB+alpha=1.0 fallback (check max(r,g,b) & preserve alpha=1.0), 0 = packed Bayer quad
};

struct HDRLabRenderParams {
    float exposureGain;
    float blackFloor;
    float shadowLift;
    float sigmoidContrast;
    float sigmoidSkew;
    float agxPunch;
    float agxHueRestore;
    float xdrHeadroom;
    float ditherStrength;
    uint toneMapper;    // 0=AgX HDR 60%, 1=Log-Logistic Sigmoid, 2=Clean Linear/Apple Passthrough, 3=Crisp Filmic (Build #31)
    uint hasFaceMask;
    float faceLiftEV;
    uint hasSkyMask;
    float skyPullEV;
    uint hasGuidedBase;
    uint hasColorMatrix;
    float m00;
    float m01;
    float m02;
    float m10;
    float m11;
    float m12;
    float m20;
    float m21;
    float m22;
};

struct ProRAWRescueParams {
    float rescueExposureRatio;
    float shiftDX;
    float shiftDY;
    float rampStart;
    float rampEnd;
};

struct MFSRSplatParams {
    float scaleFactor;  // 1.5x super-resolution grid ratio
    float shiftDX;      // Sub-pixel global translation in raw Bayer sensor coordinates
    float shiftDY;
    float wbR;
    float wbG;
    float wbB;
    float blackLevel;
    float invRange;
    uint pattern;       // 0=RGGB, 1=BGGR, 2=GRBG, 3=GBRG
    uint isReference;
};

struct RLDeconvParams {
    float sigmaPX;
    float minRatio;
    float maxRatio;
    float dampingBlend;
};

struct LanczosDownParams {
    float scaleX;
    float scaleY;
};

struct HDRLabGuideParams {
    float blackFloor;
    uint hasColorMatrix;
    float m00; float m01; float m02;
    float m10; float m11; float m12;
    float m20; float m21; float m22;
};

static inline float lumaP3(float3 c) {
    return dot(c, float3(0.2126f, 0.7152f, 0.0722f));
}

static inline float ignNoise(uint2 p, float phase) {
    float f = 0.06711056f * float(p.x) + 0.00583715f * float(p.y) + phase;
    return fract(52.9829189f * fract(f));
}

static inline float4 safeFinite4(float4 v) {
    return float4(
        isfinite(v.x) ? max(0.0f, v.x) : 0.0f,
        isfinite(v.y) ? max(0.0f, v.y) : 0.0f,
        isfinite(v.z) ? max(0.0f, v.z) : 0.0f,
        isfinite(v.w) ? max(0.0f, v.w) : 0.0f
    );
}

static inline float4 safeFinite4Signed(float4 v) {
    return float4(
        isfinite(v.x) ? v.x : 0.0f,
        isfinite(v.y) ? v.y : 0.0f,
        isfinite(v.z) ? v.z : 0.0f,
        isfinite(v.w) ? v.w : 0.0f
    );
}

static inline float4 readSignedTensorBilinear(texture2d<float, access::read> tex, float2 coord) {
    uint w = tex.get_width();
    uint h = tex.get_height();
    float cx = clamp(coord.x, 0.0f, float(max(1u, w - 1u)));
    float cy = clamp(coord.y, 0.0f, float(max(1u, h - 1u)));
    uint x0 = uint(floor(cx));
    uint y0 = uint(floor(cy));
    uint x1 = min(w - 1u, x0 + 1u);
    uint y1 = min(h - 1u, y0 + 1u);
    float wx = cx - float(x0);
    float wy = cy - float(y0);
    float4 c00 = safeFinite4Signed(tex.read(uint2(x0, y0)));
    float4 c10 = safeFinite4Signed(tex.read(uint2(x1, y0)));
    float4 c01 = safeFinite4Signed(tex.read(uint2(x0, y1)));
    float4 c11 = safeFinite4Signed(tex.read(uint2(x1, y1)));
    return mix(mix(c00, c10, wx), mix(c01, c11, wx), wy);
}

static inline float4 readQuadRigid(texture2d<float, access::read> tex, float2 coord) {
    uint w = tex.get_width();
    uint h = tex.get_height();
    float cx = clamp(coord.x, 0.0f, float(max(1u, w - 1u)));
    float cy = clamp(coord.y, 0.0f, float(max(1u, h - 1u)));
    uint x0 = uint(floor(cx));
    uint y0 = uint(floor(cy));
    uint x1 = min(w - 1u, x0 + 1u);
    uint y1 = min(h - 1u, y0 + 1u);
    float wx = cx - float(x0);
    float wy = cy - float(y0);
    float4 c00 = safeFinite4(tex.read(uint2(x0, y0)));
    float4 c10 = safeFinite4(tex.read(uint2(x1, y0)));
    float4 c01 = safeFinite4(tex.read(uint2(x0, y1)));
    float4 c11 = safeFinite4(tex.read(uint2(x1, y1)));
    return mix(mix(c00, c10, wx), mix(c01, c11, wx), wy);
}

static inline float readMaskBilinear(texture2d<float, access::read> tex, float2 uv) {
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

/// Packs a raw single-channel 2x2 Bayer mosaic block into one RGBA16F quad texel `(R, Gr, Gb, B)`.
/// Eliminates CFA phase-parity errors during alignment and cuts memory bandwidth!
kernel void packBayerToQuadRGBA16F(
    texture2d<float, access::read> rawBayer [[texture(0)]],
    texture2d<float, access::write> quadOut [[texture(1)]],
    constant QuadPackParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint qw = quadOut.get_width();
    uint qh = quadOut.get_height();
    if (gid.x >= qw || gid.y >= qh) return;
    uint bx = gid.x * 2u;
    uint by = gid.y * 2u;
    uint bw = rawBayer.get_width();
    uint bh = rawBayer.get_height();
    float p00 = rawBayer.read(uint2(min(bx, bw - 1u), min(by, bh - 1u))).r;
    float p10 = rawBayer.read(uint2(min(bx + 1u, bw - 1u), min(by, bh - 1u))).r;
    float p01 = rawBayer.read(uint2(min(bx, bw - 1u), min(by + 1u, bh - 1u))).r;
    float p11 = rawBayer.read(uint2(min(bx + 1u, bw - 1u), min(by + 1u, bh - 1u))).r;

    float4 rawQ;
    if (params.pattern == 0u)      rawQ = float4(p00, p10, p01, p11); // RGGB
    else if (params.pattern == 1u) rawQ = float4(p11, p01, p10, p00); // BGGR
    else if (params.pattern == 2u) rawQ = float4(p10, p00, p11, p01); // GRBG
    else                           rawQ = float4(p01, p11, p00, p10); // GBRG
    float4 quad = clamp((rawQ - params.blackLevel4) * params.invRange, 0.0f, 1.0f);
    quadOut.write(quad, gid);
}

/// Suppresses isolated hot/dead sensor pixels per CFA channel inside packed quad space.
kernel void quadHotPixelSuppress(
    texture2d<float, access::read> src [[texture(0)]],
    texture2d<float, access::write> dst [[texture(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    int w = int(dst.get_width());
    int h = int(dst.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) return;

    float4 c = src.read(gid);
    float4 hi = float4(0.0f);
    float4 lo = float4(100.0f);
    for (int dy = -1; dy <= 1; ++dy) {
        int ny = clamp(int(gid.y) + dy, 0, h - 1);
        for (int dx = -1; dx <= 1; ++dx) {
            int nx = clamp(int(gid.x) + dx, 0, w - 1);
            if (nx == int(gid.x) && ny == int(gid.y)) continue;
            float4 nb = src.read(uint2(uint(nx), uint(ny)));
            hi = max(hi, nb);
            lo = min(lo, nb);
        }
    }
    const float tol = 0.16f;
    float4 out = clamp(c, lo - tol, hi + tol);
    dst.write(out, gid);
}

/// Stage 1 same-EV Wiener shrinkage accumulator in packed RGBA16F quad space (Google HDR+ & NTIRE Tier 1).
kernel void quadSameEVTierAccumulate(
    texture2d<float, access::read> refQuad [[texture(0)]],
    texture2d<float, access::read> curQuad [[texture(1)]],
    texture2d<float, access::read_write> accumRGBW [[texture(2)]],
    texture2d<float, access::read_write> accumW [[texture(3)]],
    constant QuadTierAccumParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = accumRGBW.get_width();
    uint h = accumRGBW.get_height();
    if (gid.x >= w || gid.y >= h) return;

    float4 refC = safeFinite4(refQuad.read(gid));
    float4 curC = (params.isReference != 0u)
        ? refC
        : readQuadRigid(curQuad, float2(gid) + float2(params.shiftDX, params.shiftDY));

    float keepW = 1.0f;
    if (params.isReference == 0u) {
        // 3x3 same-channel patch residual vs Hasinoff signal-dependent shot+read noise model.
        float diffSq = 0.0f;
        float meanL = 0.0f;
        for (int dy = -1; dy <= 1; ++dy) {
            int ry = clamp(int(gid.y) + dy, 0, int(h) - 1);
            for (int dx = -1; dx <= 1; ++dx) {
                int rx = clamp(int(gid.x) + dx, 0, int(w) - 1);
                float4 rv = safeFinite4(refQuad.read(uint2(uint(rx), uint(ry))));
                float4 av = readQuadRigid(curQuad, float2(float(rx), float(ry)) + float2(params.shiftDX, params.shiftDY));
                float4 d = av - rv;
                diffSq += dot(d, d) * 0.25f;
                meanL += (rv.x + rv.y + rv.z + rv.w) * 0.25f;
            }
        }
        float m = meanL / 9.0f;
        float mds = diffSq / 9.0f;
        float sigma2 = max(1e-6f, params.shotAlpha * max(0.0f, m) + params.readBeta);
        float ghost = mds / (mds + params.shrinkageC * sigma2);
        keepW = clamp(1.0f - ghost, 0.0f, 1.0f);
    }

    float4 prevS = accumRGBW.read(gid);
    float prevW = accumW.read(gid).r;
    accumRGBW.write(prevS + curC * keepW, gid);
    accumW.write(float4(prevW + keepW, 0.0f, 0.0f, 1.0f), gid);
}

kernel void quadSameEVTierResolve(
    texture2d<float, access::read> accumSum [[texture(0)]],
    texture2d<float, access::read> accumW [[texture(1)]],
    texture2d<float, access::write> outQuad [[texture(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outQuad.get_width();
    uint h = outQuad.get_height();
    if (gid.x >= w || gid.y >= h) return;
    float wt = max(1e-5f, accumW.read(gid).r);
    outQuad.write(clamp(safeFinite4(accumSum.read(gid) / wt), 0.0f, 64.0f), gid);
}

/// Stage 2 Poisson least-noisy unclipped radiance merge across exposures/tiers (`wjakob`/`jcelaya` math).
/// Hard-excludes clipped exposures (`>= satCeiling`) with weight 0 so bright LEDs/sun come 100% from -EV!
kernel void quadPoissonRadianceMerge(
    texture2d<float, access::read> refQuad [[texture(0)]],
    texture2d<float, access::read> curQuad [[texture(1)]],
    texture2d<float, access::read_write> accumRad [[texture(2)]],
    texture2d<float, access::read_write> accumExpW [[texture(3)]],
    texture2d<float, access::read_write> minFallback [[texture(4)]],
    constant QuadPoissonParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = accumRad.get_width();
    uint h = accumRad.get_height();
    if (gid.x >= w || gid.y >= h) return;

    float e = max(1e-4f, params.exposureTime);
    float4 cur = (params.isReference != 0u)
        ? safeFinite4(curQuad.read(gid))
        : readQuadRigid(curQuad, float2(gid) + float2(params.shiftDX, params.shiftDY));
    float4 ref = safeFinite4(refQuad.read(gid));

    float4 rad = (params.isRGBATex != 0u) ? float4(cur.rgb / e, 1.0f) : (cur / e);
    float curMax = (params.isRGBATex != 0u)
        ? max(max(cur.r, cur.g), cur.b)
        : max(max(cur.x, cur.y), max(cur.z, cur.w));
    float refMax = (params.isRGBATex != 0u)
        ? max(max(ref.r, ref.g), ref.b)
        : max(max(ref.x, ref.y), max(ref.z, ref.w));

    // Track shortest exposure as fallback ONLY if every exposure clips (single read/write of ew -> MSL compliant!).
    float4 ew = accumExpW.read(gid);
    bool updatedMinE = false;
    if (ew.g <= 0.0f || e < ew.g) {
        minFallback.write(rad, gid);
        ew.g = e;
        ew.a = 1.0f;
        updatedMinE = true;
    }

    // Hard clip rejection: strictly zero weight at sensor saturation -> zero gray LED halos!
    if (curMax >= params.satCeiling) {
        if (updatedMinE) {
            accumExpW.write(ew, gid);
        }
        return;
    }

    // Poisson photon-SNR weight proportional to exposure time `e` (squared when preferring least-noisy single tier).
    float lowRamp = smoothstep(params.readFloor * 0.25f, params.readFloor * 2.5f, curMax);
    float highRamp = 1.0f - smoothstep(params.satCeiling - 0.08f, params.satCeiling, curMax);
    float baseW = (params.useStrictMaxUnclipped != 0u) ? (e * e) : e;
    float wt = max(0.0f, baseW * max(0.05f, lowRamp) * highRamp);

    // Exposure-normalized de-ghosting strictly between valid unclipped non-noisy frames.
    if (params.isReference == 0u && refMax > 0.03f && refMax < 0.88f && curMax > 0.03f && curMax < 0.88f) {
        float refL = (params.isRGBATex != 0u)
            ? max(1e-4f, lumaP3(ref.rgb))
            : max(1e-4f, (ref.x + ref.y + ref.z + ref.w) * 0.25f);
        float radL = (params.isRGBATex != 0u)
            ? max(1e-4f, lumaP3(rad.rgb))
            : max(1e-4f, (rad.x + rad.y + rad.z + rad.w) * 0.25f);
        float logDiff = fabs(log2(radL / refL));
        if (logDiff > 0.85f) {
            float fade = 1.0f - clamp((logDiff - 0.85f) / 0.65f, 0.0f, 1.0f);
            wt *= fade * fade;
        }
    }
    if (wt <= 1e-6f) {
        if (updatedMinE) {
            accumExpW.write(ew, gid);
        }
        return;
    }

    float4 accR = accumRad.read(gid);
    accumRad.write(accR + rad * wt, gid);
    accumExpW.write(float4(ew.r + wt, ew.g, 0.0f, 1.0f), gid);
}

kernel void quadPoissonResolve(
    texture2d<float, access::read> accumRad [[texture(0)]],
    texture2d<float, access::read> accumExpW [[texture(1)]],
    texture2d<float, access::read> minFallback [[texture(2)]],
    texture2d<float, access::write> outQuad [[texture(3)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outQuad.get_width();
    uint h = outQuad.get_height();
    if (gid.x >= w || gid.y >= h) return;
    float wt = accumExpW.read(gid).r;
    float4 res = (wt > 1e-6f) ? (accumRad.read(gid) / wt) : minFallback.read(gid);
    outQuad.write(clamp(safeFinite4(res), 0.0f, 64.0f), gid);
}

/// Unpacks merged RGBA16F quad `(R, Gr, Gb, B)` back into single-plane Bayer mosaic for RCD demosaic!
kernel void quadUnpackToBayerR32(
    texture2d<float, access::read> quadTex [[texture(0)]],
    texture2d<float, access::write> bayerOut [[texture(1)]],
    constant QuadPackParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint bw = bayerOut.get_width();
    uint bh = bayerOut.get_height();
    if (gid.x >= bw || gid.y >= bh) return;
    uint2 qCoord = uint2(min(quadTex.get_width() - 1u, gid.x / 2u), min(quadTex.get_height() - 1u, gid.y / 2u));
    float4 q = safeFinite4(quadTex.read(qCoord)); // (R, Gr, Gb, B)
    bool ex = (gid.x & 1u) == 0u;
    bool ey = (gid.y & 1u) == 0u;
    float val;
    if (params.pattern == 0u)      val = ey ? (ex ? q.x : q.y) : (ex ? q.z : q.w); // RGGB
    else if (params.pattern == 1u) val = ey ? (ex ? q.w : q.z) : (ex ? q.y : q.x); // BGGR
    else if (params.pattern == 2u) val = ey ? (ex ? q.y : q.x) : (ex ? q.w : q.z); // GRBG
    else                           val = ey ? (ex ? q.z : q.w) : (ex ? q.x : q.y); // GBRG
    bayerOut.write(float4(val, 0.0f, 0.0f, 1.0f), gid);
}

static inline float dtLogLogisticSigmoid(float val, float contrast, float skew) {
    const float mag = 1.0f;
    const float grey = 0.18f;
    float pp = pow(10.0f, -clamp(skew, -1.0f, 1.0f) * 0.45f);
    float r = clamp(pow(grey / mag, 1.0f / pp), 1e-5f, 0.9999f);
    float fp = clamp(contrast, 0.3f, 3.0f) / max(0.05f, pp * (1.0f - r));
    float fg = pow(grey, fp);
    float pe = fg * (1.0f - r) / r;
    float x = max(0.0f, val);
    float fr = pow(x, fp);
    float out = mag * pow(fr / max(1e-12f, pe + fr), pp);
    return isfinite(out) ? clamp(out, 0.0f, 1.0f) : mag;
}

static inline float3 agx60HueRestore(float3 lin, float punchPower, float restoreAmt) {
    float3 inM = float3(
        0.84247906f * lin.r + 0.07843360f * lin.g + 0.07922375f * lin.b,
        0.04232824f * lin.r + 0.87846864f * lin.g + 0.07916613f * lin.b,
        0.04237565f * lin.r + 0.07843360f * lin.g + 0.87914297f * lin.b
    );
    const float minEV = -12.47393f;
    const float invSpan = 1.0f / (4.026069f - minEV);
    float3 lv = clamp((log2(max(float3(1e-10f), inM)) - minEV) * invSpan, 0.0f, 1.0f);
    float3 x2 = lv * lv;
    float3 x4 = x2 * x2;
    float3 sig = clamp(
        15.5f * x4 * x2 - 40.14f * x4 * lv + 31.96f * x4 - 6.868f * x2 * lv + 0.4298f * x2 + 0.1191f * lv - 0.00232f,
        0.0f,
        1.0f
    );
    float pp = clamp(punchPower, 0.85f, 1.35f);
    float3 sLin = pow(max(float3(0.0f), pow(sig, float3(pp))), float3(2.2f));
    float3 rawOut = clamp(float3(
         1.19687900f * sLin.r - 0.09802088f * sLin.g - 0.09902974f * sLin.b,
        -0.05289685f * sLin.r + 1.15190313f * sLin.g - 0.09896118f * sLin.b,
        -0.05297164f * sLin.r - 0.09804345f * sLin.g + 1.15107368f * sLin.b
    ), 0.0f, 1.0f);
    // C-infinity luminance-proportional rational display-white lift: anchors 1.0 white near 242/255
    // while strictly preserving skin/sunset RGB ratios (zero channel distortion or hue shift!).
    float rawL = lumaP3(rawOut);
    float r4 = rawL * rawL * rawL * rawL;
    float liftL = clamp(rawL * (1.0f + 48.0f * r4) / (1.0f + 48.0f * r4 * rawL), 0.0f, 1.0f);
    float lScale = (rawL > 1e-6f) ? (liftL / rawL) : 1.0f;
    float3 agxOut = rawOut * lScale;
    float mx = max(agxOut.r, max(agxOut.g, agxOut.b));
    if (mx > 1.0f) {
        float t = clamp((mx - 1.0f) / 0.5f, 0.0f, 1.0f);
        agxOut = mix(agxOut / mx, float3(liftL), t);
    }
    agxOut = clamp(agxOut, 0.0f, 1.0f);

    // 60% hue restoration (krojew/AgXHDR math): blend chromaticity back toward original linear hue.
    float luOut = lumaP3(agxOut);
    float luIn = max(1e-6f, lumaP3(lin));
    float3 origHue = clamp(lin * (luOut / luIn), 0.0f, 1.0f);
    float restore = clamp(restoreAmt, 0.0f, 1.0f) * (1.0f - clamp((luOut - 0.85f) / 0.14f, 0.0f, 1.0f));
    return clamp(mix(agxOut, origHue, restore), 0.0f, 1.0f);
}

static inline float linearToDisplayP3OETF(float x) {
    float v = clamp(x, 0.0f, 1.0f);
    return (v <= 0.0031308f) ? (v * 12.92f) : (1.055f * pow(v, 1.0f / 2.4f) - 0.055f);
}

/// Unified HDR Lab dual renderer: writes crisp SDR base (Display P3 OETF) AND matched extended-linear HDR
/// headroom texture (`rgba16Float`) so iPhone 17 Pro Max renders true XDR lights via ISO 21496-1 Gain Map!
kernel void renderHDRLabDual(
    texture2d<float, access::read> hdrLinear [[texture(0)]],
    texture2d<float, access::read> faceMask [[texture(1)]],
    texture2d<float, access::write> sdrOut [[texture(2)]],
    texture2d<float, access::write> hdrOut [[texture(3)]],
    texture2d<float, access::read> skyMask [[texture(4)]],
    texture2d<float, access::read> guidedBaseLog [[texture(5)]],
    constant HDRLabRenderParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = sdrOut.get_width();
    uint h = sdrOut.get_height();
    if (gid.x >= w || gid.y >= h) return;

    float3 rawLin = safeFinite4(hdrLinear.read(gid)).rgb;
    float2 uv = (float2(gid) + 0.5f) / float2(float(max(1u, w)), float(max(1u, h)));
    if (params.hasColorMatrix != 0u) {
        float3 mapped = float3(
            params.m00 * rawLin.r + params.m01 * rawLin.g + params.m02 * rawLin.b,
            params.m10 * rawLin.r + params.m11 * rawLin.g + params.m12 * rawLin.b,
            params.m20 * rawLin.r + params.m21 * rawLin.g + params.m22 * rawLin.b
        );
        rawLin = max(float3(0.0f), mapped);
    }
    float rawL = lumaP3(rawLin);
    float veil = max(0.0f, params.blackFloor);
    float anchoredL = max(0.0f, rawL - veil);
    float gain = max(0.20f, params.exposureGain);
    float3 lin = (rawL > 1e-5f) ? (rawLin * (anchoredL * gain / rawL)) : float3(0.0f);
    float origL = anchoredL * gain;

    // Halo-free Fast Guided Filter local shadow recovery + backlit face lift (targets deep shadows only!).
    float logL = (params.hasGuidedBase != 0u)
        ? (readMaskBilinear(guidedBaseLog, uv) + log2(gain))
        : log2(max(1e-4f, origL));
    float notNoiseFloor = smoothstep(-7.5f, -5.5f, logL);
    float darkMask = 1.0f - smoothstep(-5.0f, -2.8f, logL);
    float liftEV = clamp(params.shadowLift, 0.0f, 1.0f) * darkMask * notNoiseFloor * 0.75f;
    if (params.hasFaceMask != 0u && params.faceLiftEV > 0.001f) {
        float fw = clamp(readMaskBilinear(faceMask, uv), 0.0f, 1.0f);
        float faceDark = 1.0f - smoothstep(-3.8f, -2.0f, logL);
        liftEV += fw * faceDark * notNoiseFloor * clamp(params.faceLiftEV, 0.0f, 0.85f);
    }
    if (params.hasSkyMask != 0u && params.skyPullEV > 0.001f) {
        float sw = clamp(readMaskBilinear(skyMask, uv), 0.0f, 1.0f);
        float skyBright = smoothstep(0.32f, 0.85f, origL);
        liftEV -= sw * skyBright * clamp(params.skyPullEV, 0.0f, 0.65f);
    }
    float3 liftedLin = lin * exp2(clamp(liftEV, -0.65f, 1.8f));

    // Apply selected clean-room scene-referred tone mapper!
    float3 sdrLin;
    if (params.toneMapper == 0u) {
        sdrLin = agx60HueRestore(liftedLin, params.agxPunch, params.agxHueRestore);
    } else if (params.toneMapper == 1u) {
        float3 perCh = float3(
            dtLogLogisticSigmoid(liftedLin.r, params.sigmoidContrast, params.sigmoidSkew),
            dtLogLogisticSigmoid(liftedLin.g, params.sigmoidContrast, params.sigmoidSkew),
            dtLogLogisticSigmoid(liftedLin.b, params.sigmoidContrast, params.sigmoidSkew)
        );
        // Gentle 25% hue preservation keeps vivid orange sunsets & LED colors crisp.
        float luOut = lumaP3(perCh);
        float luIn = max(1e-6f, lumaP3(liftedLin));
        float3 hueRef = clamp(liftedLin * (luOut / luIn), 0.0f, 1.0f);
        sdrLin = clamp(mix(perCh, hueRef, 0.25f), 0.0f, 1.0f);
    } else if (params.toneMapper == 3u) {
        float l = max(1e-5f, lumaP3(liftedLin));
        const float knee = 0.78f;
        float mapped = (l <= knee) ? l : (knee + (1.0f - knee) * ((l - knee) / ((l - knee) + (1.0f - knee) * 1.08f)));
        float p = pow(clamp(mapped, 0.0f, 1.0f), 1.0f / 2.2f);
        float t = clamp((p - 0.68f) / 0.24f, 0.0f, 1.0f);
        float sFade = 1.0f - (t * t * (3.0f - 2.0f * t));
        p = clamp(p - (0.07f * 0.35f * sFade) * sin(6.2831853f * p), 0.0f, 1.0f);
        sdrLin = clamp(liftedLin * (pow(p, 2.2f) / l), 0.0f, 1.0f);
    } else {
        // Apple native / linear passthrough (only soft shoulder > 0.92).
        float l = lumaP3(liftedLin);
        float targetL = (l > 0.92f) ? (0.92f + 0.08f * tanh((l - 0.92f) / 0.08f)) : l;
        sdrLin = (l > 1e-5f) ? clamp(liftedLin * (targetL / l), 0.0f, 1.0f) : float3(0.0f);
    }

    float dither = (ignNoise(gid, 0.0f) - ignNoise(gid, 17.31f)) * (clamp(params.ditherStrength, 0.0f, 1.5f) / 255.0f);
    float3 sdrP3 = clamp(float3(
        linearToDisplayP3OETF(sdrLin.r),
        linearToDisplayP3OETF(sdrLin.g),
        linearToDisplayP3OETF(sdrLin.b)
    ) + dither, 0.0f, 1.0f);
    sdrOut.write(float4(sdrP3, 1.0f), gid);

    // Matched extended-linear XDR HDR output (up to 8x white headroom for ProXDR / UltraHDR OLEDs!).
    float xdrCap = max(1.5f, params.xdrHeadroom);
    float hL = lumaP3(liftedLin);
    float3 hdrFinal = liftedLin;
    if (hL > xdrCap * 0.72f) {
        float knee = xdrCap * 0.72f;
        float hr = xdrCap - knee;
        float u = hL - knee;
        float targetL = knee + hr * (u / (u + hr * 1.15f));
        hdrFinal = liftedLin * (targetL / max(1e-5f, hL));
    }
    hdrOut.write(float4(clamp(safeFinite4(float4(hdrFinal, 1.0f)).rgb, float3(0.0f), float3(xdrCap)), 1.0f), gid);
}

/// Clipped-pixel-gated linear ProRAW highlight rescue (`0 EV` primary + `-2.5 EV` rescue).
/// Strictly leaves shadows/midtones untouched from `0 EV` ProRAW and blends `max(primary, rescue / expRatio)`
/// smoothly across `rampStart...rampEnd` (`0.86...0.94`) so halos NEVER darken to gray!
kernel void proRAWHighlightRescueMerge(
    texture2d<float, access::read> primaryTex [[texture(0)]],
    texture2d<float, access::read> rescueTex [[texture(1)]],
    texture2d<float, access::write> outTex [[texture(2)]],
    constant ProRAWRescueParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outTex.get_width();
    uint h = outTex.get_height();
    if (gid.x >= w || gid.y >= h) return;

    float3 prim = safeFinite4(primaryTex.read(gid)).rgb;
    float pMax = max(prim.r, max(prim.g, prim.b));
    if (pMax <= params.rampStart) {
        outTex.write(float4(prim, 1.0f), gid);
        return;
    }

    float3 resc = readQuadRigid(rescueTex, float2(gid) + float2(params.shiftDX, params.shiftDY)).rgb;
    float relE = clamp(params.rescueExposureRatio, 0.03f, 0.95f);
    float3 rRad = resc / relE;
    float wClip = smoothstep(params.rampStart, params.rampEnd, pMax);
    float3 merged = mix(prim, max(prim, rRad), wClip);
    outTex.write(float4(clamp(safeFinite4(float4(merged, 1.0f)).rgb, float3(0.0f), float3(32.0f)), 1.0f), gid);
}

// === v15: Wronski et al. (SIGGRAPH 2019) Handheld MFSR + RL Optical Deconvolution + Lanczos-2 Supersampling ===

/// Computes local 2x2 gradient structure tensor `(Jxx, Jxy, Jyy)` on half-resolution Bayer quad luminance.
kernel void computeStructureTensorQuad(
    texture2d<float, access::read> refQuad [[texture(0)]],
    texture2d<float, access::write> tensorOut [[texture(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    int w = int(tensorOut.get_width());
    int h = int(tensorOut.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) return;

    float jxx = 0.0f, jxy = 0.0f, jyy = 0.0f;
    for (int oy = -1; oy <= 1; ++oy) {
        int cy = clamp(int(gid.y) + oy, 0, h - 1);
        for (int ox = -1; ox <= 1; ++ox) {
            int cx = clamp(int(gid.x) + ox, 0, w - 1);
            float4 qL = safeFinite4(refQuad.read(uint2(uint(max(0, cx - 1)), uint(cy))));
            float4 qR = safeFinite4(refQuad.read(uint2(uint(min(w - 1, cx + 1)), uint(cy))));
            float4 qU = safeFinite4(refQuad.read(uint2(uint(cx), uint(max(0, cy - 1)))));
            float4 qD = safeFinite4(refQuad.read(uint2(uint(cx), uint(min(h - 1, cy + 1)))));
            float gx = 0.125f * ((qR.x + qR.y + qR.z + qR.w) - (qL.x + qL.y + qL.z + qL.w));
            float gy = 0.125f * ((qD.x + qD.y + qD.z + qD.w) - (qU.x + qU.y + qU.z + qU.w));
            jxx += gx * gx;
            jxy += gx * gy;
            jyy += gy * gy;
        }
    }
    tensorOut.write(float4(jxx / 9.0f, jxy / 9.0f, jyy / 9.0f, 1.0f), gid);
}

static inline uint mfsrBayerCh(int x, int y, uint pattern) {
    bool ex = (x & 1) == 0;
    bool ey = (y & 1) == 0;
    if (pattern == 0u)      return ey ? (ex ? 0u : 1u) : (ex ? 1u : 2u); // RGGB
    else if (pattern == 1u) return ey ? (ex ? 2u : 1u) : (ex ? 1u : 0u); // BGGR
    else if (pattern == 2u) return ey ? (ex ? 1u : 0u) : (ex ? 2u : 1u); // GRBG
    else                    return ey ? (ex ? 1u : 2u) : (ex ? 0u : 1u); // GBRG
}

/// Online weighted running average MFSR splatting (skipping traditional demosaicing!).
/// Keeps peak VRAM low (~450 MB for 27 MP `1.5x` output!) using RGBA16F running RGB + RGBW textures.
kernel void mfsrAnisotropicSplatAccum(
    texture2d<float, access::read> rawBayer [[texture(0)]],
    texture2d<float, access::read> refQuad [[texture(1)]],
    texture2d<float, access::read> tensorTex [[texture(2)]],
    texture2d<float, access::read_write> accumRGB [[texture(3)]],
    texture2d<float, access::read_write> accumW [[texture(4)]],
    constant MFSRSplatParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint ow = accumRGB.get_width();
    uint oh = accumRGB.get_height();
    if (gid.x >= ow || gid.y >= oh) return;

    int bw = int(rawBayer.get_width());
    int bh = int(rawBayer.get_height());
    float invScale = 1.0f / max(1.0f, params.scaleFactor);
    float2 refPos = (float2(gid) + 0.5f) * invScale - 0.5f;
    float2 srcPos = refPos + float2(params.shiftDX, params.shiftDY);

    // Bilinear sample local structure tensor at exact quad-center coordinate (preserves signed jxy!).
    float2 qCoord = (refPos - 0.5f) * 0.5f;
    float4 J = readSignedTensorBilinear(tensorTex, qCoord);
    float jxx = max(0.0f, J.x), jxy = J.y, jyy = max(0.0f, J.z);
    float trace = jxx + jyy;
    float diff = jxx - jyy;
    float disc = sqrt(max(0.0f, diff * diff + 4.0f * jxy * jxy));
    float lam1 = max(0.0f, 0.5f * (trace + disc));
    float lam2 = max(0.0f, 0.5f * (trace - disc));
    float edgeStr = clamp((sqrt(lam1) - 0.012f) / 0.09f, 0.0f, 1.0f);
    float aniso = clamp((lam1 - lam2) / max(1e-6f, lam1 + lam2), 0.0f, 1.0f);
    float2 e1 = float2(1.0f, 0.0f);
    if (fabs(jxy) <= 1e-7f) {
        e1 = (jxx >= jyy) ? float2(1.0f, 0.0f) : float2(0.0f, 1.0f);
    } else if (jxx >= jyy) {
        float2 v = float2(lam1 - jyy, jxy);
        e1 = v / sqrt(max(1e-12f, dot(v, v)));
    } else {
        float2 v = float2(jxy, lam1 - jxx);
        e1 = v / sqrt(max(1e-12f, dot(v, v)));
    }
    float kFlat = 0.36f;
    float k1 = mix(kFlat, 0.08f + 0.06f * (1.0f - aniso), edgeStr);
    float k2 = mix(kFlat, 0.14f + 0.28f * aniso, edgeStr);
    float ik1 = 1.0f / max(0.04f, k1);
    float ik2 = 1.0f / max(0.04f, k2);
    float i00 = ik1 * e1.x * e1.x + ik2 * e1.y * e1.y;
    float i01 = (ik1 - ik2) * e1.x * e1.y;
    float i11 = ik1 * e1.y * e1.y + ik2 * e1.x * e1.x;

    // Temporal robustness weight vs SAME Bayer channel in reference quad (never falsely rejects saturated reds/blues!).
    float4 rq = readQuadRigid(refQuad, qCoord);
    float refCh[3] = { rq.x, 0.5f * (rq.y + rq.z), rq.w };
    float3 refFallback = float3(rq.x * params.wbR, 0.5f * (rq.y + rq.z) * params.wbG, rq.w * params.wbB);

    int cx = int(floor(srcPos.x + 0.5f));
    int cy = int(floor(srcPos.y + 0.5f));
    float3 num = float3(0.0f);
    float3 den = float3(0.0f);
    for (int dy = -2; dy <= 2; ++dy) {
        int sy = cy + dy;
        if (sy < 0 || sy >= bh) continue;
        for (int dx = -2; dx <= 2; ++dx) {
            int sx = cx + dx;
            if (sx < 0 || sx >= bw) continue;
            float2 d = float2(float(sx), float(sy)) - srcPos;
            float mahal = d.x * (i00 * d.x + i01 * d.y) + d.y * (i01 * d.x + i11 * d.y);
            float wk = exp(-0.5f * max(0.0f, mahal));
            float rawV = clamp((rawBayer.read(uint2(uint(sx), uint(sy))).r - params.blackLevel) * params.invRange, 0.0f, 1.0f);
            uint ch = mfsrBayerCh(sx, sy, params.pattern);
            float robW = 1.0f;
            if (params.isReference == 0u) {
                float rRef = refCh[ch];
                float delta = fabs(rawV - rRef);
                float thr = 0.055f + 0.14f * max(0.02f, rRef);
                robW = clamp(1.0f - max(0.0f, delta - thr) / max(0.04f, thr), 0.0f, 1.0f);
            }
            float wTotal = wk * robW;
            if (wTotal <= 1e-6f) continue;
            if (ch == 0u) { num.r += rawV * params.wbR * wTotal; den.r += wTotal; }
            else if (ch == 1u) { num.g += rawV * params.wbG * wTotal; den.g += wTotal; }
            else { num.b += rawV * params.wbB * wTotal; den.b += wTotal; }
        }
    }

    float3 prevRGB = safeFinite4(accumRGB.read(gid)).rgb;
    float3 prevW = safeFinite4(accumW.read(gid)).rgb;
    float3 newW = prevW + den;
    float3 blended;
    blended.r = (newW.r > 1e-5f) ? ((prevRGB.r * prevW.r + num.r) / newW.r) : ((prevW.r > 1e-5f) ? prevRGB.r : refFallback.r);
    blended.g = (newW.g > 1e-5f) ? ((prevRGB.g * prevW.g + num.g) / newW.g) : ((prevW.g > 1e-5f) ? prevRGB.g : refFallback.g);
    blended.b = (newW.b > 1e-5f) ? ((prevRGB.b * prevW.b + num.b) / newW.b) : ((prevW.b > 1e-5f) ? prevRGB.b : refFallback.b);
    accumRGB.write(float4(clamp(blended, 0.0f, 64.0f), 1.0f), gid);
    accumW.write(float4(min(newW, float3(1024.0f)), 1.0f), gid);
}

/// Extracts quarter-res log2 Display P3 luminance AFTER `camToDisplayP3` + `blackFloor` subtraction (zero extra full-res copy!).
kernel void hdrLabLogLumaGuideExtract(
    texture2d<float, access::read> hdrLinear [[texture(0)]],
    texture2d<float, access::write> outLogL [[texture(1)]],
    texture2d<float, access::write> outLogLSq [[texture(2)]],
    constant HDRLabGuideParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint qw = outLogL.get_width();
    uint qh = outLogL.get_height();
    if (gid.x >= qw || gid.y >= qh) return;
    uint sw = hdrLinear.get_width();
    uint sh = hdrLinear.get_height();
    uint x0 = min(sw - 1u, gid.x * 4u);
    uint y0 = min(sh - 1u, gid.y * 4u);
    float sumL = 0.0f;
    float cnt = 0.0f;
    for (uint dy = 0u; dy < 4u; ++dy) {
        uint sy = min(sh - 1u, y0 + dy);
        for (uint dx = 0u; dx < 4u; ++dx) {
            uint sx = min(sw - 1u, x0 + dx);
            float3 c = safeFinite4(hdrLinear.read(uint2(sx, sy))).rgb;
            if (params.hasColorMatrix != 0u) {
                c = max(float3(0.0f), float3(
                    params.m00 * c.r + params.m01 * c.g + params.m02 * c.b,
                    params.m10 * c.r + params.m11 * c.g + params.m12 * c.b,
                    params.m20 * c.r + params.m21 * c.g + params.m22 * c.b
                ));
            }
            float l = max(0.0f, lumaP3(c) - max(0.0f, params.blackFloor));
            sumL += log2(max(1e-4f, l));
            cnt += 1.0f;
        }
    }
    float avg = sumL / max(1.0f, cnt);
    outLogL.write(float4(avg, 0.0f, 0.0f, 1.0f), gid);
    outLogLSq.write(float4(avg * avg, 0.0f, 0.0f, 1.0f), gid);
}

/// Pass 1 of damped Richardson-Lucy deconvolution: computes clamped ratio d / (u * P).
kernel void richardsonLucyRatio(
    texture2d<float, access::read> observed [[texture(0)]],
    texture2d<float, access::read> estimate [[texture(1)]],
    texture2d<float, access::write> ratioOut [[texture(2)]],
    constant RLDeconvParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    int w = int(ratioOut.get_width());
    int h = int(ratioOut.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) return;

    float inv2s2 = 0.5f / max(0.08f, params.sigmaPX * params.sigmaPX);
    float3 blurEst = float3(0.0f);
    float wSum = 0.0f;
    for (int dy = -1; dy <= 1; ++dy) {
        int ny = clamp(int(gid.y) + dy, 0, h - 1);
        for (int dx = -1; dx <= 1; ++dx) {
            int nx = clamp(int(gid.x) + dx, 0, w - 1);
            float kw = exp(-float(dx * dx + dy * dy) * inv2s2);
            blurEst += safeFinite4(estimate.read(uint2(uint(nx), uint(ny)))).rgb * kw;
            wSum += kw;
        }
    }
    blurEst /= max(1e-5f, wSum);
    float3 obs = safeFinite4(observed.read(gid)).rgb;
    float3 ratio = clamp(obs / max(float3(1e-4f), blurEst), float3(params.minRatio), float3(params.maxRatio));
    ratioOut.write(float4(ratio, 1.0f), gid);
}

/// Pass 2 of damped Richardson-Lucy deconvolution: backprojects ratio * P^T (symmetric Gaussian)
/// and applies damped multiplicative update u_{k+1} = mix(u_k, u_k * (ratio * P^T), blend).
kernel void richardsonLucyBackproject(
    texture2d<float, access::read> estimate [[texture(0)]],
    texture2d<float, access::read> ratioTex [[texture(1)]],
    texture2d<float, access::write> outEst [[texture(2)]],
    constant RLDeconvParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    int w = int(outEst.get_width());
    int h = int(outEst.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) return;

    float inv2s2 = 0.5f / max(0.08f, params.sigmaPX * params.sigmaPX);
    float3 corr = float3(0.0f);
    float wSum = 0.0f;
    for (int dy = -1; dy <= 1; ++dy) {
        int ny = clamp(int(gid.y) + dy, 0, h - 1);
        for (int dx = -1; dx <= 1; ++dx) {
            int nx = clamp(int(gid.x) + dx, 0, w - 1);
            float kw = exp(-float(dx * dx + dy * dy) * inv2s2);
            corr += safeFinite4(ratioTex.read(uint2(uint(nx), uint(ny)))).rgb * kw;
            wSum += kw;
        }
    }
    corr = clamp(corr / max(1e-5f, wSum), float3(params.minRatio), float3(params.maxRatio));
    float3 est = safeFinite4(estimate.read(gid)).rgb;
    float3 nextEst = mix(est, est * corr, clamp(params.dampingBlend, 0.1f, 1.0f));
    outEst.write(float4(clamp(nextEst, 0.0f, 64.0f), 1.0f), gid);
}

static inline float lanczos2Weight(float x) {
    float ax = fabs(x);
    if (ax < 1e-4f) return 1.0f;
    if (ax >= 2.0f) return 0.0f;
    float px = 3.14159265f * ax;
    return (sin(px) / px) * (sin(px * 0.5f) / (px * 0.5f));
}

/// High-acutance scaled-support 2D Lanczos-2 downsampling (ideal for 48 MP ProRAW -> 24 MP clean supersampling!).
kernel void downsampleLanczos2(
    texture2d<float, access::read> src [[texture(0)]],
    texture2d<float, access::write> dst [[texture(1)]],
    constant LanczosDownParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint dw = dst.get_width();
    uint dh = dst.get_height();
    if (gid.x >= dw || gid.y >= dh) return;
    int sw = int(src.get_width());
    int sh = int(src.get_height());
    float supX = max(1.0f, params.scaleX);
    float supY = max(1.0f, params.scaleY);
    float invSupX = 1.0f / supX;
    float invSupY = 1.0f / supY;
    float fx = (float(gid.x) + 0.5f) * params.scaleX - 0.5f;
    float fy = (float(gid.y) + 0.5f) * params.scaleY - 0.5f;
    int ix = int(floor(fx));
    int iy = int(floor(fy));
    int rx = min(6, int(ceil(2.0f * supX)));
    int ry = min(6, int(ceil(2.0f * supY)));
    float3 acc = float3(0.0f);
    float wSum = 0.0f;
    for (int dy = -ry + 1; dy <= ry; ++dy) {
        int sy = clamp(iy + dy, 0, sh - 1);
        float wy = lanczos2Weight((fy - float(iy + dy)) * invSupY);
        if (wy == 0.0f) continue;
        for (int dx = -rx + 1; dx <= rx; ++dx) {
            int sx = clamp(ix + dx, 0, sw - 1);
            float wx = lanczos2Weight((fx - float(ix + dx)) * invSupX);
            float w = wy * wx;
            acc += safeFinite4(src.read(uint2(uint(sx), uint(sy)))).rgb * w;
            wSum += w;
        }
    }
    dst.write(float4(clamp(acc / max(1e-5f, wSum), 0.0f, 64.0f), 1.0f), gid);
}
