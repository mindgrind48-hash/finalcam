#include <metal_stdlib>
using namespace metal;

struct DemosaicParams {
    uint width;
    uint height;
    uint pattern; // 0=RGGB, 1=BGGR, 2=GRBG, 3=GBRG
    float wbR;
    float wbG;
    float wbB;
};

static inline uint bayerChannel(uint x, uint y, uint pattern) {
    bool evenX = (x & 1u) == 0u;
    bool evenY = (y & 1u) == 0u;
    if (pattern == 0u) { // RGGB
        return evenY ? (evenX ? 0u : 1u) : (evenX ? 1u : 2u);
    } else if (pattern == 1u) { // BGGR
        return evenY ? (evenX ? 2u : 1u) : (evenX ? 1u : 0u);
    } else if (pattern == 2u) { // GRBG
        return evenY ? (evenX ? 1u : 0u) : (evenX ? 2u : 1u);
    } else { // GBRG
        return evenY ? (evenX ? 1u : 2u) : (evenX ? 0u : 1u);
    }
}

static inline int mirrorParity(int i, int n) {
    if (n <= 1) return 0;
    if (i < 0) i = -i;
    if (i >= n) i = 2 * (n - 1) - i;
    return clamp(i, 0, n - 1);
}

static inline float readClamped(texture2d<float, access::read> tex, int x, int y, uint w, uint h) {
    uint cx = uint(mirrorParity(x, int(w)));
    uint cy = uint(mirrorParity(y, int(h)));
    return tex.read(uint2(cx, cy)).r;
}

/// Pass 1: Gradient-directed green plane reconstruction (RCD-inspired).
kernel void demosaicGreenPass(
    texture2d<float, access::read> bayer [[texture(0)]],
    texture2d<float, access::write> greenOut [[texture(1)]],
    constant DemosaicParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= params.width || gid.y >= params.height) {
        return;
    }
    int x = int(gid.x);
    int y = int(gid.y);
    uint ch = bayerChannel(gid.x, gid.y, params.pattern);
    if (ch == 1u) {
        greenOut.write(float4(bayer.read(gid).r, 0.0f, 0.0f, 1.0f), gid);
        return;
    }

    float c = readClamped(bayer, x, y, params.width, params.height);
    float gL = readClamped(bayer, x - 1, y, params.width, params.height);
    float gR = readClamped(bayer, x + 1, y, params.width, params.height);
    float gU = readClamped(bayer, x, y - 1, params.width, params.height);
    float gD = readClamped(bayer, x, y + 1, params.width, params.height);
    float cL2 = readClamped(bayer, x - 2, y, params.width, params.height);
    float cR2 = readClamped(bayer, x + 2, y, params.width, params.height);
    float cU2 = readClamped(bayer, x, y - 2, params.width, params.height);
    float cD2 = readClamped(bayer, x, y + 2, params.width, params.height);

    float lapH = 2.0f * c - cL2 - cR2;
    float lapV = 2.0f * c - cU2 - cD2;
    float gradH = abs(gL - gR) + abs(lapH);
    float gradV = abs(gU - gD) + abs(lapV);

    float eps = 1e-5f;
    float wH = 1.0f / (gradH * gradH + eps);
    float wV = 1.0f / (gradV * gradV + eps);
    float gEstH = 0.5f * (gL + gR) + 0.25f * lapH;
    float gEstV = 0.5f * (gU + gD) + 0.25f * lapV;

    float g = clamp((wH * gEstH + wV * gEstV) / (wH + wV), 0.0f, 64.0f);
    greenOut.write(float4(g, 0.0f, 0.0f, 1.0f), gid);
}

/// Pass 2: Color-difference (R-G, B-G) interpolation preventing zippering & color fringing.
kernel void demosaicColorPass(
    texture2d<float, access::read> bayer [[texture(0)]],
    texture2d<float, access::read> greenTex [[texture(1)]],
    texture2d<float, access::write> rgbOut [[texture(2)]],
    constant DemosaicParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= params.width || gid.y >= params.height) {
        return;
    }
    int x = int(gid.x);
    int y = int(gid.y);
    uint ch = bayerChannel(gid.x, gid.y, params.pattern);
    float g = greenTex.read(gid).r;
    float r = g;
    float b = g;

    if (ch == 0u) { // Red site
        r = bayer.read(gid).r;
        float bd = 0.25f * (
            (readClamped(bayer, x - 1, y - 1, params.width, params.height) - readClamped(greenTex, x - 1, y - 1, params.width, params.height)) +
            (readClamped(bayer, x + 1, y - 1, params.width, params.height) - readClamped(greenTex, x + 1, y - 1, params.width, params.height)) +
            (readClamped(bayer, x - 1, y + 1, params.width, params.height) - readClamped(greenTex, x - 1, y + 1, params.width, params.height)) +
            (readClamped(bayer, x + 1, y + 1, params.width, params.height) - readClamped(greenTex, x + 1, y + 1, params.width, params.height))
        );
        b = g + bd;
    } else if (ch == 2u) { // Blue site
        b = bayer.read(gid).r;
        float rd = 0.25f * (
            (readClamped(bayer, x - 1, y - 1, params.width, params.height) - readClamped(greenTex, x - 1, y - 1, params.width, params.height)) +
            (readClamped(bayer, x + 1, y - 1, params.width, params.height) - readClamped(greenTex, x + 1, y - 1, params.width, params.height)) +
            (readClamped(bayer, x - 1, y + 1, params.width, params.height) - readClamped(greenTex, x - 1, y + 1, params.width, params.height)) +
            (readClamped(bayer, x + 1, y + 1, params.width, params.height) - readClamped(greenTex, x + 1, y + 1, params.width, params.height))
        );
        r = g + rd;
    } else { // Green site
        uint leftCh = bayerChannel(uint(max(0, x - 1)), gid.y, params.pattern);
        uint rightCh = bayerChannel(uint(min(int(params.width) - 1, x + 1)), gid.y, params.pattern);
        bool hIsRed = (leftCh == 0u || rightCh == 0u);
        float hd = 0.5f * (
            (readClamped(bayer, x - 1, y, params.width, params.height) - readClamped(greenTex, x - 1, y, params.width, params.height)) +
            (readClamped(bayer, x + 1, y, params.width, params.height) - readClamped(greenTex, x + 1, y, params.width, params.height))
        );
        float vd = 0.5f * (
            (readClamped(bayer, x, y - 1, params.width, params.height) - readClamped(greenTex, x, y - 1, params.width, params.height)) +
            (readClamped(bayer, x, y + 1, params.width, params.height) - readClamped(greenTex, x, y + 1, params.width, params.height))
        );
        if (hIsRed) {
            r = g + hd;
            b = g + vd;
        } else {
            b = g + hd;
            r = g + vd;
        }
    }

    r = clamp(r * params.wbR, 0.0f, 64.0f);
    g = clamp(g * params.wbG, 0.0f, 64.0f);
    b = clamp(b * params.wbB, 0.0f, 64.0f);
    rgbOut.write(float4(r, g, b, 1.0f), gid);
}
