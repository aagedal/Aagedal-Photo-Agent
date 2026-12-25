#ifndef EDIT_ADJUSTMENTS_SHARED_H
#define EDIT_ADJUSTMENTS_SHARED_H

#include <metal_stdlib>
using namespace metal;

// ============================================================
// Shared parameter structs — must match Swift MetalEditPipeline layouts
// ============================================================

struct MaskParams {
    float2 center;          // normalized [0,1] in image UV space
    float2 radii;           // normalized radii
    float rotation;         // radians
    float feather;          // 0-1 (normalized from 0-100 on CPU side)
    float inverted;         // 0 or 1
    float amount;           // 0-1 overall strength

    float exposure;         // EV delta
    float contrast;         // -1..1
    float highlights;       // -1..1
    float shadows;          // -1..1
    float whites;           // -1..1
    float blacks;           // -1..1
    float saturation;       // 0..2 (1=identity)
    float vibrance;         // -1..1
    uint  activeFlags;      // bitmask: bit0=exposure, bit1=contrast,
                            // bit2=highlights, bit3=shadows, bit4=whites,
                            // bit5=blacks, bit6=saturation, bit7=vibrance,
                            // bit8=anonymizer (replaces the other tonal bits when set),
                            // bit9=temperature, bit10=tint, bit11=dehaze,
                            // bit12=luminanceRange
    float anonymizerAmount;   // unused (1 when set); the Redact chain carries the parameters
    float anonymizerBlackOut; // 0 or 1 — full opaque redaction instead of the layered effect
    float temperature;       // -1..1, local white balance warm/cool shift
    float tint;              // -1..1, local white balance green/magenta shift
    float cornerRadius;      // 1 = ACR ellipse, 0 = Photo Agent rectangle
    uint  maskType;          // 0 = analytic ellipse, 1 = raster alpha, 2 = full-frame adjustment,
                             // 3 = color transform, 4 = linear gradient
    uint  brushLayer;        // slice index into the brush alpha array (maskType == 1) or color LUTs (maskType == 3)
    float dehaze;            // -1..1 local dehaze
    float lumMin;            // 0..1 perceptual lower bound
    float lumMax;            // 0..1 perceptual upper bound
    float lumFeatherLow;     // 0..0.5 lower transition width
    float lumFeatherHigh;    // 0..0.5 upper transition width
    float lumSpatialFeather; // 0..1 spatial feather blur radius for the luminance matte
};

static_assert(sizeof(MaskParams) == 120,
              "MaskParams layout changed; keep Swift and Metal structs in lockstep");

struct HSLChannelParams {
    float saturation;       // -1..1
    float luminance;        // -1..1
    float hueShift;         // degrees (-30..30)
    float _pad;
};

struct HSLParams {
    HSLChannelParams channels[7]; // 0=Red, 1=Yellow, 2=Green, 3=Cyan, 4=Blue, 5=Magenta, 6=SkinTone
    uint activeFlags;             // bit0 = any HSL active
    uint _pad0;
    uint _pad1;
    uint _pad2;
};

struct EditParams {
    float globalDensity;     // -1..1, positive = denser/darker
    float vibrance;          // -1..1
    float saturation;        // 0..2 (1=identity)
    uint gamutClipMode;      // 0=off, 1=sRGB, 2=P3, 3=Rec2020, 4=AdobeRGB

    float sharpness;         // 0..1 (ACR amount 0..150)
    float clarity;           // -1..1
    float dehaze;            // -1..1
    float globalPositiveEV;  // >0 when global exposure2012 > 0; drives deferred highlight shoulder

    float3x3 whiteBalanceMatrix; // Bradford chromatic adaptation (identity if no WB)

    uint activeFlags;        // bitmask: bit0=toneLUT, bit1=vibrance,
                             // bit2=saturation, bit3=whiteBalance, bit4=hdrMode,
                             // bit5=anonymizer (global), bit6=globalDensity,
                             // bit7=source has scene-referred HDR headroom,
                             // bit8=sharpness, bit9=clarity, bit10=dehaze,
                             // bit11=highlightReconstruction
    uint maskCount;          // number of active masks (0-16)

    float2 scale;            // source→drawable scale (stretch-to-fill)
    float2 sourceSize;       // source texture dimensions
    float2 drawableSize;     // output drawable dimensions

    float2 viewportOrigin;   // top-left of visible region in normalized [0,1] source coords
    float2 viewportSize;     // fraction of source visible per axis (1,1 = full image)

    float lutDomainMin;      // -0.5 (extended range for color matrix overshoot)
    float lutDomainMax;      // 8.0 (HDR headroom ~1600 nits)

    float2 viewportCenter;   // crop center in normalized source coords (rotation pivot)
    float viewportRotation;  // radians; rotate sampling for clean-feed crop straighten
    float _padViewport;

    float2 cropHalfExtent;   // crop rect half-size as fraction of drawable, centered.
                             // (0.5,0.5) = no crop mask. Pixels beyond → background.

    uint orderCount;         // entries in the layer-order buffer (buffer 3); always >= 1
    float anonymizerAmount;   // unused (1 when set); the Redact chain carries the parameters
    float anonymizerBlackOut; // 0 or 1 — full opaque redaction instead of the layered effect

    int  maskOverlayIndex;    // mask buffer index to visualize, or -1 = none
    float maskOverlayOpacity; // 0-1 red-tint strength (matte mode replaces the image)

    uint watermarkCount;      // number of active watermark layers (0-4), see WatermarkParams
    uint watermarkFrame;      // 0 = source UV, 1 = crop-output UV
    uint useNearestNeighbor;  // shared viewer/editor display-scaling preference
    uint maskOverlayMode;     // 0 = auto red tint (unadjusted only), 1 = B&W matte, 2 = forced red tint

    uint orderOffset;         // first order-buffer entry for this compute segment
    uint executionFlags;      // bit0=intermediate, bit1=input in drawable frame,
                              // bit2=identity/full-source working frame
    uint _padExecution0;
    uint _padExecution1;

    float filmGrain;           // 0..1
    float filmHalation;        // 0..1
    float filmBloom;           // 0..1
    float filmVignette;        // -1..1
    float filmEdgeBlur;        // 0..1
    float filmGrainCoarseness;     // 0..1, particle size
    float highlightReconstruction; // 0..1, linear highlight recovery before Tone LUT
    float _padFilm2;
};

static_assert(sizeof(EditParams) == 256,
              "EditParams layout changed; keep Swift and Metal structs in lockstep");

// ============================================================
// Gamut conversion matrices (column-major)
// ============================================================

constant float3x3 kSRGBtoP3 = float3x3(
    float3( 0.8225929,  0.0331995,  0.0170854),
    float3( 0.1775339,  0.9667835,  0.0723957),
    float3( 0.0000000,  0.0000000,  0.9103014)
);

constant float3x3 kP3toSRGB = float3x3(
    float3( 1.2247452, -0.0420579, -0.0196423),
    float3(-0.2249043,  1.0420810, -0.0786548),
    float3( 0.0000000,  0.0000000,  1.0985373)
);

constant float3x3 kSRGBtoRec2020 = float3x3(
    float3( 0.6275037,  0.0691084,  0.0163940),
    float3( 0.3292755,  0.9195192,  0.0880112),
    float3( 0.0433027,  0.0113596,  0.8953803)
);

constant float3x3 kRec2020toSRGB = float3x3(
    float3( 1.6602270, -0.1245536, -0.0181550),
    float3(-0.5875478,  1.1329261, -0.1006030),
    float3(-0.0728383, -0.0083496,  1.1189982)
);

constant float3x3 kSRGBtoAdobeRGB = float3x3(
    float3( 0.7151522,  0.0000000,  0.0000000),
    float3( 0.2848478,  0.9998940,  0.0411493),
    float3( 0.0000000,  0.0000000,  0.9587507)
);

constant float3x3 kAdobeRGBtoSRGB = float3x3(
    float3( 1.3982403,  0.0000000,  0.0000000),
    float3(-0.3982659,  1.0001061, -0.0429013),
    float3( 0.0000000,  0.0000000,  1.0427550)
);

inline float3 colorTransformToSRGB(float3 rgb, uint space) {
    switch (space) {
        case 1u: return kP3toSRGB * rgb;
        case 2u: return kRec2020toSRGB * rgb;
        case 3u: return kAdobeRGBtoSRGB * rgb;
        default: return rgb;
    }
}

inline float3 colorTransformFromSRGB(float3 rgb, uint space) {
    switch (space) {
        case 1u: return kSRGBtoP3 * rgb;
        case 2u: return kSRGBtoRec2020 * rgb;
        case 3u: return kSRGBtoAdobeRGB * rgb;
        default: return rgb;
    }
}

inline float3 applySharedColorTransform(
    float3 input,
    constant MaskParams &node,
    texture2d_array<half, access::sample> colorLUTs
) {
    // activeFlags is repurposed by maskType 3: 1=LUT, 2=CST.
    if (node.activeFlags == 2u) {
        uint inputSpace = uint(max(node.temperature, 0.0));
        uint outputSpace = uint(max(node.tint, 0.0));
        float3 linearSRGB = colorTransformToSRGB(input, inputSpace);
        return colorTransformFromSRGB(linearSRGB, outputSpace);
    }

    float3 domainMin = float3(node.center, node.rotation);
    float3 domainMax = float3(node.radii, node.feather);
    float3 coord = clamp(
        (input - domainMin) / max(domainMax - domainMin, float3(0.000001)),
        0.0, 1.0
    );
    constexpr float cubeSize = 33.0;
    float2 sampleXY = (coord.rg * (cubeSize - 1.0) + 0.5) / cubeSize;
    float blue = coord.b * (cubeSize - 1.0);
    uint b0 = uint(floor(blue));
    uint b1 = min(b0 + 1u, 32u);
    float bt = blue - float(b0);
    constexpr sampler cubeSampler(filter::linear, address::clamp_to_edge);
    float3 low = float3(colorLUTs.sample(cubeSampler, sampleXY, node.brushLayer + b0).rgb);
    float3 high = float3(colorLUTs.sample(cubeSampler, sampleXY, node.brushLayer + b1).rgb);
    return mix(low, high, bt);
}

// ============================================================
// Shared edit math — consumed by both EditAdjustments.metal and ScopeShaders.metal
// ============================================================

/// Scene-referred linear highlight reconstruction operating on CIRAWFilter's extended-dynamic-range
/// output after white balance and before the Tone LUT.
///
/// When 1–2 channels plateau near/above SDR white while another channel still carries live scene
/// gradient, this function:
///   1. Restores luminance modulation from the surviving unclipped channel(s) so pulling down
///      Exposure, Highlights, or a local mask reveals smooth tonal detail instead of a flat slab.
///   2. Suppresses false clipping color casts (especially magenta when green clips before WB gain)
///      smoothly toward neutral luminance.
/// Shadows and midtones (`maxC <= 0.78` linear, ~90% sRGB) are strictly untouched.
inline float3 applySharedHighlightReconstruction(float3 rgb, float strength) {
    float s = clamp(strength, 0.0, 1.0);
    if (s <= 0.001) return rgb;

    float maxC = max3(rgb.r, rgb.g, rgb.b);
    if (maxC <= 0.78) return rgb;

    float highlightMask = smoothstep(0.78, 1.20, maxC);
    float weight = s * highlightMask;
    if (weight <= 0.0001) return rgb;

    float minC = min3(rgb.r, rgb.g, rgb.b);
    float midC = rgb.r + rgb.g + rgb.b - maxC - minC;
    float channelSpan = max(maxC - minC, 0.0);
    float clipAsymmetry = clamp(channelSpan / max(maxC, 1e-4), 0.0, 1.0);

    float yOrig = dot(max(rgb, 0.0), float3(0.2126, 0.7152, 0.0722));
    // Distinguish 1-channel clip (midC near minC) vs 2-channel clip (midC near maxC).
    float twoChanClip = smoothstep(0.35, 0.85, (midC - minC) / max(channelSpan, 1e-4));
    float unclippedRef = mix(0.5 * (minC + midC), minC, twoChanClip);
    float yDetail = mix(yOrig, max(unclippedRef, 0.0), 0.65 * clipAsymmetry);
    float yRec = mix(yOrig, yDetail, weight);

    // Magenta cast (G < min(R, B)) is the hallmark of sensor highlight clipping after WB gain.
    float magentaClip = clamp((min(rgb.r, rgb.b) - rgb.g) / max(maxC, 1e-4), 0.0, 1.0);
    float chromaSuppress = clamp(weight * (0.78 + 0.22 * smoothstep(0.05, 0.35, magentaClip)), 0.0, 1.0);

    float lumaScale = (yOrig > 1e-4) ? (yRec / yOrig) : 1.0;
    float3 lumaAdjusted = rgb * lumaScale;
    return mix(lumaAdjusted, float3(yRec), chromaSuppress);
}

inline float3 applySharedGlobal(
    float3 rgb,
    constant EditParams &params,
    texture1d<float, access::sample> toneLUT,
    constant HSLParams &hslParams
) {
    // 1. White Balance (3x3 matrix) — chromatic adaptation before tonal (matches ACR)
    if (params.activeFlags & (1u << 3)) {
        rgb = params.whiteBalanceMatrix * rgb;
    }

    // 1.5. Highlight Reconstruction — recover partially-clipped linear highlights before Tone LUT
    if (params.activeFlags & (1u << 11)) {
        rgb = applySharedHighlightReconstruction(rgb, params.highlightReconstruction);
    }

    // 2. Tone LUT — per-channel lookup replacing exposure + all tonal operations.
    if (params.activeFlags & (1u << 0)) {
        float range = params.lutDomainMax - params.lutDomainMin;
        constexpr sampler lutSampler(filter::linear, address::clamp_to_edge);

        float ur = (rgb.r - params.lutDomainMin) / range;
        float ug = (rgb.g - params.lutDomainMin) / range;
        float ub = (rgb.b - params.lutDomainMin) / range;

        float4 rSample = toneLUT.sample(lutSampler, ur);
        float4 gSample = toneLUT.sample(lutSampler, ug);
        float4 bSample = toneLUT.sample(lutSampler, ub);
        rgb = float3(rSample.r, gSample.g, bSample.b);
    }

    // 2.5. Per-color HSL adjustments (Hue -> Saturation -> Density)
    if (hslParams.activeFlags & 1u) {
        float hdrPeak = max3(rgb.r, rgb.g, rgb.b);
        float hdrScale = 1.0;
        if (hdrPeak > 1.0) {
            hdrScale = hdrPeak;
            rgb /= hdrScale;
        }

        float maxC = max3(rgb.r, rgb.g, rgb.b);
        float minC = min3(rgb.r, rgb.g, rgb.b);
        float chroma = maxC - minC;

        if (chroma > 0.001) {
            float sat = (maxC > 0.001) ? (chroma / maxC) : 0.0;

            float hue = 0.0;
            if (maxC == rgb.r)      hue = fmod((rgb.g - rgb.b) / chroma + 6.0, 6.0) * 60.0;
            else if (maxC == rgb.g) hue = ((rgb.b - rgb.r) / chroma + 2.0) * 60.0;
            else                    hue = ((rgb.r - rgb.g) / chroma + 4.0) * 60.0;

            float centers[7] = { 0.0, 60.0, 120.0, 180.0, 240.0, 300.0, 22.0 };
            float sigmas[7] = { 30.0, 30.0, 30.0, 30.0, 30.0, 30.0, 15.0 };

            float totalSatDelta = 0.0;
            float totalDensDelta = 0.0;
            float totalHueDelta = 0.0;

            for (int i = 0; i < 7; i++) {
                float dist = abs(hue - centers[i]);
                if (dist > 180.0) dist = 360.0 - dist;
                float weight = exp(-0.5 * (dist * dist) / (sigmas[i] * sigmas[i]));
                if (i == 6) {
                    weight *= smoothstep(0.05, 0.20, sat);
                }
                totalSatDelta += weight * hslParams.channels[i].saturation;
                totalDensDelta += weight * hslParams.channels[i].luminance;
                totalHueDelta += weight * hslParams.channels[i].hueShift;
            }

            bool modifiedByHSL = false;
            if (abs(totalHueDelta) > 0.001) {
                modifiedByHSL = true;
                float mx = max3(rgb.r, rgb.g, rgb.b);
                float mn = min3(rgb.r, rgb.g, rgb.b);
                float ch = mx - mn;
                float lum2 = (mx + mn) * 0.5;
                float sat2 = 0.0;
                if (ch > 0.001) {
                    sat2 = ch / (1.0 - abs(2.0 * lum2 - 1.0) + 0.001);
                    sat2 = clamp(sat2, 0.0, 1.0);
                }
                float hue2 = 0.0;
                if (ch > 0.001) {
                    if (mx == rgb.r)      hue2 = fmod((rgb.g - rgb.b) / ch + 6.0, 6.0) * 60.0;
                    else if (mx == rgb.g) hue2 = ((rgb.b - rgb.r) / ch + 2.0) * 60.0;
                    else                  hue2 = ((rgb.r - rgb.g) / ch + 4.0) * 60.0;
                }
                hue2 = fmod(hue2 + totalHueDelta + 360.0, 360.0);
                float C = (1.0 - abs(2.0 * lum2 - 1.0)) * sat2;
                float hP = hue2 / 60.0;
                float X = C * (1.0 - abs(fmod(hP, 2.0) - 1.0));
                float3 rgb1;
                if      (hP < 1.0) rgb1 = float3(C, X, 0);
                else if (hP < 2.0) rgb1 = float3(X, C, 0);
                else if (hP < 3.0) rgb1 = float3(0, C, X);
                else if (hP < 4.0) rgb1 = float3(0, X, C);
                else if (hP < 5.0) rgb1 = float3(X, 0, C);
                else               rgb1 = float3(C, 0, X);
                rgb = rgb1 + float3(lum2 - C * 0.5);
            }

            if (abs(totalSatDelta) > 0.001) {
                modifiedByHSL = true;
                float lumR = dot(rgb, float3(0.2126, 0.7152, 0.0722));
                rgb = mix(float3(lumR), rgb, 1.0 + totalSatDelta);
            }

            if (abs(totalDensDelta) > 0.001) {
                modifiedByHSL = true;
                float Y = dot(rgb, float3(0.2126, 0.7152, 0.0722));
                float3 colorChroma = rgb - float3(Y);
                float gain = pow(2.0, -totalDensDelta);
                float Y_new = clamp(Y * gain, 0.0, 1.0);
                rgb = float3(Y_new) + colorChroma;
            }

            if (modifiedByHSL) {
                rgb = max(rgb, 0.0);
            }
        }
        // Always restore HDR peak scaling — including for neutral highlights
        // where chroma <= 0.001 skipped the hue/sat/density branch above.
        rgb *= hdrScale;
    }

    // 3. Global Density
    if (params.activeFlags & (1u << 6)) {
        float Y = dot(rgb, float3(0.2126, 0.7152, 0.0722));
        float3 colorChroma = rgb - float3(Y);
        float gain = pow(2.0, -params.globalDensity);
        float Y_new = max(Y * gain, 0.0);
        rgb = max(float3(Y_new) + colorChroma, 0.0);
    }

    // 4. Vibrance
    if (params.activeFlags & (1u << 1)) {
        float lum = dot(rgb, float3(0.2126, 0.7152, 0.0722));
        float maxC = max3(rgb.r, rgb.g, rgb.b);
        float minC = min3(rgb.r, rgb.g, rgb.b);
        float sat = (maxC > 0.001) ? ((maxC - minC) / maxC) : 0.0;
        float boost = params.vibrance * (1.0 - sat);
        rgb = mix(float3(lum), rgb, 1.0 + boost);
    }

    // 5. Saturation
    if (params.activeFlags & (1u << 2)) {
        float lum = dot(rgb, float3(0.2126, 0.7152, 0.0722));
        rgb = mix(float3(lum), rgb, params.saturation);
    }

    // 6. Dehaze
    if (params.activeFlags & (1u << 10)) {
        rgb = max(rgb, 0.0);
        if (params.dehaze > 0.0) {
            float darkChannel = clamp(min3(rgb.r, rgb.g, rgb.b), 0.0, 1.0);
            float transmission = clamp(1.0 - params.dehaze * 0.72 * darkChannel, 0.35, 1.0);
            rgb = max((rgb - float3(1.0 - transmission)) / transmission, 0.0);
        } else {
            float veil = -params.dehaze * 0.35;
            rgb = rgb * (1.0 - veil) + float3(veil);
        }
    }

    return rgb;
}

inline float3 applySharedSpatialDetail(
    float3 rgb,
    constant EditParams &params,
    texture2d<half, access::sample> source,
    float2 uv,
    bool inputInDrawableFrame = false
) {
    constexpr sampler detailSampler(filter::linear, mip_filter::linear, address::clamp_to_edge);
    float3 sourceCenter = max(float3(source.sample(detailSampler, uv, level(0.0)).rgb), 0.0);
    float sourceY = dot(sourceCenter, float3(0.2126, 0.7152, 0.0722));
    rgb = max(rgb, 0.0);
    float2 inputTextureSize = max(float2(source.get_width(), source.get_height()), float2(1.0));
    float2 effectiveSourceSize = (params.sourceSize.x > 0.0 && params.sourceSize.y > 0.0)
        ? params.sourceSize
        : inputTextureSize;

    if (params.activeFlags & (1u << 9)) {
        float shortSide = inputInDrawableFrame
            ? min(inputTextureSize.x, inputTextureSize.y)
            : max(min(effectiveSourceSize.x, effectiveSourceSize.y), 1.0);
        float radiusPx = clamp(shortSide * 0.008, 8.0, 64.0);
        float maxLevel = float(source.get_num_mip_levels() - 1);
        float mipLevel = clamp(log2(radiusPx), 0.0, maxLevel);
        float3 localAverage = max(float3(source.sample(detailSampler, uv, level(mipLevel)).rgb), 0.0);
        float localY = dot(localAverage, float3(0.2126, 0.7152, 0.0722));
        float currentY = dot(rgb, float3(0.2126, 0.7152, 0.0722));
        float midtoneWeight = smoothstep(0.02, 0.22, currentY)
            * (1.0 - smoothstep(0.72, 1.35, currentY));
        float targetY = max(currentY + (sourceY - localY) * params.clarity * 0.75 * midtoneWeight, 0.0);
        float luminanceScale = clamp(targetY / max(currentY, 0.001), 0.0, 4.0);
        rgb *= luminanceScale;
    }

    if (params.activeFlags & (1u << 8)) {
        float2 texel;
        if (inputInDrawableFrame) {
            texel = float2(1.0) / inputTextureSize;
        } else {
            float2 effectiveDrawableSize = (params.drawableSize.x > 0.0 && params.drawableSize.y > 0.0)
                ? params.drawableSize
                : effectiveSourceSize;
            float2 sourcePixelsPerDrawable = params.viewportSize * effectiveSourceSize
                / max(effectiveDrawableSize, float2(1.0));
            texel = max(sourcePixelsPerDrawable, float2(1.0))
                / max(effectiveSourceSize, float2(1.0));
        }
        float north = dot(float3(source.sample(detailSampler, uv + float2(0.0, -texel.y), level(0.0)).rgb), float3(0.2126, 0.7152, 0.0722));
        float south = dot(float3(source.sample(detailSampler, uv + float2(0.0,  texel.y), level(0.0)).rgb), float3(0.2126, 0.7152, 0.0722));
        float west  = dot(float3(source.sample(detailSampler, uv + float2(-texel.x, 0.0), level(0.0)).rgb), float3(0.2126, 0.7152, 0.0722));
        float east  = dot(float3(source.sample(detailSampler, uv + float2( texel.x, 0.0), level(0.0)).rgb), float3(0.2126, 0.7152, 0.0722));
        float blurredY = (sourceY * 4.0 + north + south + west + east) * 0.125;
        float highPass = sourceY - blurredY;
        float edgeGate = smoothstep(0.0001, 0.001, abs(highPass));
        rgb = max(rgb + float3(highPass * params.sharpness * 6.0 * edgeGate), 0.0);
    }

    return rgb;
}

inline float analyticFeatherCoverage(float dist, float feather) {
    float f = clamp(feather, 0.0, 1.0);
    if (f <= 0.0) return dist <= 1.0 ? 1.0 : 0.0;
    float inner = 1.0 - f;
    if (dist <= inner) return 1.0;
    float t = (dist - inner) / f;
    return exp2(-3.32192809489 * t * t); // 10^(-t^2): 10% at the nominal outline
}

inline float roundedRectangleGauge(float2 p, float radius) {
    float r = clamp(radius, 0.0, 1.0);
    float straight = 1.0 - r;
    float2 a = abs(p);
    float major = max(a.x, a.y);
    float minor = min(a.x, a.y);

    if (minor <= straight * major) return major;

    float radial = length(a);
    float2 direction = a / max(radial, 1e-7);
    float directionSum = direction.x + direction.y;
    float discriminant = straight * straight * directionSum * directionSum
        - (2.0 * straight * straight - r * r);
    float boundaryRadius = straight * directionSum + sqrt(max(discriminant, 0.0));
    return radial / max(boundaryRadius, 1e-7);
}

inline float analyticMaskCoverage(constant MaskParams &mask, float2 uv, float2 sourceSize) {
    float maskAspect = sourceSize.y > 0.0 ? sourceSize.x / sourceSize.y : 1.0;
    float cosR = cos(mask.rotation);
    float sinR = sin(mask.rotation);
    float2 corner = mask.radii * float2(maskAspect, 1.0);
    float2 ab = float2(corner.x * cosR + corner.y * sinR, -corner.x * sinR + corner.y * cosR);
    if (ab.x <= 0.0 || ab.y <= 0.0) return 0.0;
    float2 d = (uv - mask.center) * float2(maskAspect, 1.0);
    float2 local = float2(d.x * cosR + d.y * sinR, -d.x * sinR + d.y * cosR);
    float dist = roundedRectangleGauge(local / ab, mask.cornerRadius);
    float weight = analyticFeatherCoverage(dist, mask.feather);
    if (mask.inverted > 0.5) weight = 1.0 - weight;
    return weight;
}

inline float linearGradientCoverage(constant MaskParams &mask, float2 uv, float2 sourceSize) {
    float aspect = sourceSize.y > 0.0 ? sourceSize.x / sourceSize.y : 1.0;
    float2 scale = float2(aspect, 1.0);
    float2 start = mask.center * scale;
    float2 end = mask.radii * scale;
    float2 dir = end - start;
    float lenSq = dot(dir, dir);
    float weight;
    if (lenSq < 1e-10) {
        weight = 0.0;
    } else {
        float t = dot(uv * scale - start, dir) / lenSq;
        weight = 1.0 - smoothstep(0.0, 1.0, clamp(t, 0.0, 1.0));
    }
    if (mask.inverted > 0.5) weight = 1.0 - weight;
    return weight;
}

inline float luminanceRangeWeight(float3 rgb, constant MaskParams &mask) {
    if ((mask.activeFlags & (1u << 12)) == 0u) return 1.0;
    float luma = max(dot(rgb, float3(0.2126, 0.7152, 0.0722)), 0.0);
    // Perceptual gamma scale in [0, 1]; super-white linear values (>1) saturate to 1.0 so
    // `lumMax == 1.0` keeps all highlight headroom selected.
    float pLuma = pow(min(luma, 1.0), 1.0 / 2.2);
    float lowPass = (mask.lumMin <= 0.0001)
        ? 1.0
        : (mask.lumFeatherLow > 1e-5
            ? smoothstep(mask.lumMin - mask.lumFeatherLow, mask.lumMin, pLuma)
            : step(mask.lumMin, pLuma));
    float highPass = (mask.lumMax >= 0.9999)
        ? 1.0
        : (mask.lumFeatherHigh > 1e-5
            ? (1.0 - smoothstep(mask.lumMax, mask.lumMax + mask.lumFeatherHigh, pLuma))
            : (1.0 - step(mask.lumMax, pLuma)));
    return clamp(lowPass * highPass, 0.0, 1.0);
}

inline float maskWeight(constant MaskParams &mask, float2 uv, float2 sourceSize) {
    return analyticMaskCoverage(mask, uv, sourceSize) * mask.amount;
}

inline float3 applySharedMaskColor(float3 rgb, constant MaskParams &mask) {
    float3 adjusted = rgb;

    if (mask.activeFlags & (1u << 9)) {
        adjusted.r *= (1.0 + mask.temperature * 0.3);
        adjusted.b *= (1.0 - mask.temperature * 0.3);
    }
    if (mask.activeFlags & (1u << 10)) {
        adjusted.g *= (1.0 - mask.tint * 0.3);
    }
    if (mask.activeFlags & (1u << 0)) {
        adjusted *= exp2(mask.exposure);
    }
    if (mask.activeFlags & (1u << 1)) {
        for (int c = 0; c < 3; c++) {
            float x = adjusted[c];
            float centered = x - 0.5;
            float falloff = min(4.0 * centered * centered, 1.0);
            float gain = 1.0 + mask.contrast * 0.7 * (1.0 - falloff);
            adjusted[c] = 0.5 + centered * max(gain, 0.1f);
        }
    }
    if (mask.activeFlags & (1u << 5)) {
        for (int c = 0; c < 3; c++) {
            float x = adjusted[c];
            if (x < 0.0) continue; // preserve out-of-sRGB wide-gamut chromaticity
            float px = sqrt(x);
            float boundary = mask.blacks < 0 ? 0.50 : 0.35;
            float amplitude = mask.blacks < 0 ? 0.14 : 0.10;
            float shadowRegion = max(0.0, 1.0 - px / boundary);
            float delta = mask.blacks * amplitude * shadowRegion;
            float pxNew = max(0.0, px + delta);
            adjusted[c] = pxNew * pxNew;
        }
    }
    if (mask.activeFlags & (1u << 3)) {
        for (int c = 0; c < 3; c++) {
            float x = adjusted[c];
            if (x < 0.0) continue; // preserve out-of-sRGB wide-gamut chromaticity
            float px = sqrt(x);
            float ctr = 0.15;
            float w = 0.15;
            float d = (px - ctr) / w;
            float delta = mask.shadows * 0.08 * exp(-0.5 * d * d);
            float pxNew = max(0.0, px + delta);
            adjusted[c] = pxNew * pxNew;
        }
    }
    if (mask.activeFlags & (1u << 2)) {
        float knee = 0.15;
        for (int c = 0; c < 3; c++) {
            float x = adjusted[c];
            if (x > knee) {
                float t = min((x - knee) / 0.85, 1.0);
                float wt = t * t * (3.0 - 2.0 * t) * (1.0 - t * t * 0.3);
                adjusted[c] = x + mask.highlights * 0.30 * wt;
            }
        }
    }
    if (mask.activeFlags & (1u << 4)) {
        float knee = 0.45;
        for (int c = 0; c < 3; c++) {
            float x = adjusted[c];
            if (x > knee) {
                float t = (x - knee) / (1.0 - knee);
                float tClamped = min(t, 2.0);
                if (mask.whites > 0) {
                    float tSat = min(tClamped, 1.0);
                    float wt = tSat * tSat * (3.0 - 2.0 * tSat);
                    x += mask.whites * 1.2 * wt;
                } else {
                    float pull = sqrt(tClamped) * 0.25;
                    x -= abs(mask.whites) * pull * (1.0 - knee);
                }
                adjusted[c] = x;
            }
        }
    }
    if (mask.activeFlags & (1u << 6)) {
        float lum = dot(adjusted, float3(0.2126, 0.7152, 0.0722));
        adjusted = mix(float3(lum), adjusted, mask.saturation);
    }
    if (mask.activeFlags & (1u << 7)) {
        float lum = dot(adjusted, float3(0.2126, 0.7152, 0.0722));
        float maxC = max3(adjusted.r, adjusted.g, adjusted.b);
        float minC = min3(adjusted.r, adjusted.g, adjusted.b);
        float sat = (maxC > 0.001) ? ((maxC - minC) / maxC) : 0.0;
        float boost = mask.vibrance * (1.0 - sat);
        adjusted = mix(float3(lum), adjusted, 1.0 + boost);
    }
    if (mask.activeFlags & (1u << 11)) {
        adjusted = max(adjusted, 0.0);
        if (mask.dehaze > 0.0) {
            float darkChannel = clamp(min3(adjusted.r, adjusted.g, adjusted.b), 0.0, 1.0);
            float transmission = clamp(1.0 - mask.dehaze * 0.72 * darkChannel, 0.35, 1.0);
            adjusted = max((adjusted - float3(1.0 - transmission)) / transmission, 0.0);
        } else {
            float veil = -mask.dehaze * 0.35;
            adjusted = adjusted * (1.0 - veil) + float3(veil);
        }
    }

    return adjusted;
}

inline float sdrOutputToneMap(float x) {
    if (x <= 0.7) return x;
    float t = min((x - 0.7) / 0.9, 1.0);
    float u = t - 1.0;
    return 1.0 + 0.3 * u * u * u;
}

inline float applyExposureHighlightShoulder(float x, float positiveEV, bool isHDR, float domainMax) {
    if (positiveEV <= 0.001) return x;
    if (isHDR) {
        float threshold = 2.0;
        float strength = 1.0 / max(domainMax - threshold, 0.001);
        float overshoot = max(0.0, x - threshold);
        return overshoot > 0.0 ? (threshold + overshoot / (1.0 + overshoot * strength)) : x;
    } else {
        float threshold = 0.7;
        float strength = 1.0 + positiveEV * 0.45;
        float overshoot = max(0.0, x - threshold);
        return overshoot > 0.0 ? (threshold + overshoot / (1.0 + overshoot * strength)) : x;
    }
}

/// Final post-layer output transform shared by the preview/export kernel and scopes.
/// Running positive-EV highlight rolloff, highlight desaturation, and SDR display tone mapping
/// after the full layer chain lets downstream local masks recover globally boosted highlights
/// cleanly from linear headroom.
inline float3 applyFinalOutputTransform(float3 rgb, constant EditParams &params) {
    bool isHDR = (params.activeFlags & (1u << 4)) != 0;
    if (params.globalPositiveEV > 0.001) {
        rgb.r = applyExposureHighlightShoulder(rgb.r, params.globalPositiveEV, isHDR, params.lutDomainMax);
        rgb.g = applyExposureHighlightShoulder(rgb.g, params.globalPositiveEV, isHDR, params.lutDomainMax);
        rgb.b = applyExposureHighlightShoulder(rgb.b, params.globalPositiveEV, isHDR, params.lutDomainMax);
    }
    if ((params.activeFlags & (1u << 0)) != 0) {
        float lum = dot(rgb, float3(0.2126, 0.7152, 0.0722));
        float desatLow  = isHDR ? 1.5  : 0.85;
        float desatHigh = isHDR ? 8.0  : 1.6;
        float desatMax  = isHDR ? 0.5  : 0.40;
        float desat = smoothstep(desatLow, desatHigh, lum) * desatMax;
        rgb = mix(rgb, float3(lum), desat);
    }
    bool sourceHasHeadroom = (params.activeFlags & (1u << 7)) != 0;
    if (sourceHasHeadroom && !isHDR) {
        rgb.r = sdrOutputToneMap(rgb.r);
        rgb.g = sdrOutputToneMap(rgb.g);
        rgb.b = sdrOutputToneMap(rgb.b);
    }
    return rgb;
}

inline uint filmNoiseHash(uint x) {
    x ^= x >> 16;
    x *= 0x7feb352du;
    x ^= x >> 15;
    x *= 0x846ca68bu;
    x ^= x >> 16;
    return x;
}

inline float filmNoiseRand01(int ix, int iy, uint seed, uint channel) {
    uint h = filmNoiseHash(uint(ix) * 0x9E3779B1u
                           ^ uint(iy) * 0x85EBCA77u
                           ^ seed * 0xC2B2AE3Du
                           ^ channel * 0x27D4EB2Fu);
    return float(h) * (1.0 / 4294967295.0);
}

inline float filmNoiseValue(float px, float py, uint seed, uint channel) {
    float fx = floor(px);
    float fy = floor(py);
    int ix = int(fx);
    int iy = int(fy);
    float tx = (px - fx);
    float ty = (py - fy);
    tx = tx * tx * (3.0 - 2.0 * tx);
    ty = ty * ty * (3.0 - 2.0 * ty);
    float a = filmNoiseRand01(ix,     iy,     seed, channel);
    float b = filmNoiseRand01(ix + 1, iy,     seed, channel);
    float c = filmNoiseRand01(ix,     iy + 1, seed, channel);
    float d = filmNoiseRand01(ix + 1, iy + 1, seed, channel);
    float ab = a + (b - a) * tx;
    float cd = c + (d - c) * tx;
    return ab + (cd - ab) * ty;
}

inline float3 sampleSharedFilmEdgeBlur(
    texture2d<half, access::sample> source,
    float2 uv,
    float2 sourceSize,
    float strength
) {
    constexpr sampler blurSampler(filter::linear, mip_filter::linear, address::clamp_to_edge);
    float minimumDimension = max(min(sourceSize.x, sourceSize.y), 1.0);
    float radiusPixels = mix(1.5, minimumDimension * 0.022, strength * strength);
    float2 radius = radiusPixels / max(sourceSize, float2(1.0));
    float maxLevel = float(source.get_num_mip_levels() - 1);
    float lod = clamp(mix(0.5, 2.5, strength), 0.0, maxLevel);

    float3 result = float3(source.sample(blurSampler, uv, level(lod)).rgb) * 0.16;
    float2 inner = radius * 0.45;
    result += float3(source.sample(blurSampler, uv + float2( inner.x, 0.0), level(lod)).rgb) * 0.09;
    result += float3(source.sample(blurSampler, uv + float2(-inner.x, 0.0), level(lod)).rgb) * 0.09;
    result += float3(source.sample(blurSampler, uv + float2(0.0,  inner.y), level(lod)).rgb) * 0.09;
    result += float3(source.sample(blurSampler, uv + float2(0.0, -inner.y), level(lod)).rgb) * 0.09;

    float2 diagonal = radius * 0.55;
    result += float3(source.sample(blurSampler, uv + float2( diagonal.x,  diagonal.y), level(lod)).rgb) * 0.07;
    result += float3(source.sample(blurSampler, uv + float2(-diagonal.x,  diagonal.y), level(lod)).rgb) * 0.07;
    result += float3(source.sample(blurSampler, uv + float2( diagonal.x, -diagonal.y), level(lod)).rgb) * 0.07;
    result += float3(source.sample(blurSampler, uv + float2(-diagonal.x, -diagonal.y), level(lod)).rgb) * 0.07;

    result += float3(source.sample(blurSampler, uv + float2( radius.x, 0.0), level(lod)).rgb) * 0.05;
    result += float3(source.sample(blurSampler, uv + float2(-radius.x, 0.0), level(lod)).rgb) * 0.05;
    result += float3(source.sample(blurSampler, uv + float2(0.0,  radius.y), level(lod)).rgb) * 0.05;
    result += float3(source.sample(blurSampler, uv + float2(0.0, -radius.y), level(lod)).rgb) * 0.05;
    return result;
}

inline float3 applySharedFilmEmulation(
    float3 rgb,
    texture2d<half, access::sample> source,
    float2 inputUV,
    float2 sourceSize,
    constant EditParams &params
) {
    if (params.filmEdgeBlur <= 0.0 && params.filmBloom <= 0.0
        && params.filmHalation <= 0.0 && params.filmVignette == 0.0
        && params.filmGrain <= 0.0) {
        return rgb;
    }
    constexpr sampler mipSampler(filter::linear, mip_filter::linear, address::clamp_to_edge);
    float maxLevel = float(source.get_num_mip_levels() - 1);

    if (params.filmEdgeBlur > 0.0) {
        float3 blurred = sampleSharedFilmEdgeBlur(
            source, inputUV, sourceSize, params.filmEdgeBlur
        );
        float2 edgeCoord = abs(inputUV - 0.5) * 2.0;
        float edge = smoothstep(mix(0.90, 0.46, params.filmEdgeBlur), 1.0,
                                max(edgeCoord.x, edgeCoord.y));
        rgb = mix(rgb, blurred, edge * params.filmEdgeBlur);
    }

    if (params.filmBloom > 0.0) {
        float mipLevel = clamp(mix(3.5, 7.0, params.filmBloom), 0.0, maxLevel);
        float3 blurred = float3(source.sample(mipSampler, inputUV, level(mipLevel)).rgb);
        float3 glow = max(blurred - 0.35, 0.0);
        rgb += glow * (0.28 * params.filmBloom);
    }

    if (params.filmHalation > 0.0) {
        float mipLevel = clamp(mix(3.0, 6.0, params.filmHalation), 0.0, maxLevel);
        float3 blurred = float3(source.sample(mipSampler, inputUV, level(mipLevel)).rgb);
        float blurredLuma = dot(blurred, float3(0.2126, 0.7152, 0.0722));
        float currentLuma = dot(rgb, float3(0.2126, 0.7152, 0.0722));
        float halo = max(blurredLuma - currentLuma * 0.55 - 0.12, 0.0);
        rgb += float3(1.0, 0.20, 0.035) * halo * (0.55 * params.filmHalation);
    }

    if (params.filmVignette != 0.0) {
        float2 centered = (inputUV - 0.5) * 2.0;
        float radial = length(centered) * 0.70710678;
        float absVal = abs(params.filmVignette);
        float vignette = smoothstep(mix(0.92, 0.05, absVal), 1.0, radial);
        float amount = (0.80 * absVal + 0.60 * absVal * absVal);
        if (params.filmVignette > 0.0) {
            rgb *= 1.0 + vignette * amount;
        } else {
            // Smooth optical stop attenuation so strong negative vignette darkens
            // corners deeply without inverting negative or clipping a flat-black ring.
            rgb *= exp2(-vignette * amount * 2.5);
        }
    }

    if (params.filmGrain > 0.0) {
        float2 pixel = inputUV * max(sourceSize, float2(1.0));
        float grainScale = mix(0.9, 3.4, params.filmGrainCoarseness);
        float fineA = filmNoiseValue(
            pixel.x / grainScale, pixel.y / grainScale, 0xA341316Cu, 0u
        ) * 2.0 - 1.0;
        float fineB = filmNoiseValue(
            pixel.x / grainScale + 19.7, pixel.y / grainScale - 7.3, 0xC8013EA4u, 1u
        ) * 2.0 - 1.0;
        float clump = filmNoiseValue(
            pixel.x / (grainScale * 2.5), pixel.y / (grainScale * 2.5), 0xAD90777Du, 2u
        ) * 2.0 - 1.0;
        float lumaNoise = fineA * 0.42 + fineB * 0.42 + clump * 0.22;

        float3 chroma = float3(
            filmNoiseValue(pixel.x / grainScale + 3.1, pixel.y / grainScale + 8.2, 0xE1B3A57Fu, 3u),
            filmNoiseValue(pixel.x / grainScale - 5.4, pixel.y / grainScale + 2.7, 0x7C5F9E21u, 4u),
            filmNoiseValue(pixel.x / grainScale + 11.0, pixel.y / grainScale - 9.3, 0x2A9D3B6Eu, 5u)
        ) * 2.0 - 1.0;
        float3 noise = mix(float3(lumaNoise), chroma, 0.22);

        float luma = max(dot(rgb, float3(0.2126, 0.7152, 0.0722)), 0.0);
        float response = mix(1.0, 0.18, smoothstep(0.05, 0.95, clamp(luma, 0.0, 1.0)));
        rgb *= exp2(noise * response * (0.85 * params.filmGrain));
    }

    return max(rgb, 0.0);
}

#endif // EDIT_ADJUSTMENTS_SHARED_H
