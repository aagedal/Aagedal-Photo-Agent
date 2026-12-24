#include <metal_stdlib>
#include "EditAdjustmentsShared.h"
using namespace metal;

/// Per-instance watermark-layer parameters. `center`/`halfExtent` are UV (display frame,
/// already aspect-corrected on the CPU side via WatermarkGeometry.renderedHalfExtentUV, so
/// the shader needs no extra aspect term). `textureLayer` indexes the shared watermark
/// texture array (deduped by library asset — several layers may reuse one slice).
struct WatermarkParams {
    float2 center;
    float2 halfExtent;
    float opacity;
    uint textureLayer;
};

inline half3 applyColorTransform(
    half3 input,
    constant MaskParams &node,
    texture2d_array<half, access::sample> colorLUTs
) {
    return half3(applySharedColorTransform(float3(input), node, colorLUTs));
}

static half3 applyGlobal(half3 rgb,
                         constant EditParams &params,
                         texture1d<float, access::sample> toneLUT,
                         constant HSLParams &hslParams)
{
    return half3(applySharedGlobal(float3(rgb), params, toneLUT, hslParams));
}

static half3 applySpatialDetail(half3 rgb,
                                constant EditParams &params,
                                texture2d<half, access::sample> source,
                                float2 uv,
                                bool inputInDrawableFrame)
{
    return half3(applySharedSpatialDetail(float3(rgb), params, source, uv, inputInDrawableFrame));
}

/// Alpha-composites one watermark layer over the running color, "over"-blending in
/// premultiplied space (the texture is decoded/uploaded premultiplied — see
/// `MetalEditPipeline.loadWatermarkTextures` — so no separate un-premultiply/re-premultiply
/// step is needed). `wm.center`/`halfExtent` define the watermark's footprint in UV; a pixel
/// outside it is returned unchanged. Degenerate (zero) `halfExtent` — e.g. the layer's
/// library asset went missing — also returns `rgb` unchanged rather than dividing by zero.
static half3 applyWatermark(half3 rgb, constant WatermarkParams &wm,
                            texture2d_array<half, access::sample> tex, float2 uv)
{
    if (wm.halfExtent.x <= 0.0 || wm.halfExtent.y <= 0.0) return rgb;
    float2 local = (uv - wm.center) / wm.halfExtent;
    if (abs(local.x) > 1.0 || abs(local.y) > 1.0) return rgb;
    float2 sampleUV = local * 0.5 + 0.5;
    constexpr sampler wmSampler(filter::linear, address::clamp_to_edge);
    half4 wmColor = tex.sample(wmSampler, sampleUV, wm.textureLayer);
    half opacity = half(wm.opacity);
    half alpha = wmColor.a * opacity;
    return wmColor.rgb * opacity + rgb * (1.0h - alpha);
}

static half3 applyMaskColor(half3 rgb, constant MaskParams &mask)
{
    return half3(applySharedMaskColor(float3(rgb), mask));
}

static half3 applyFilmEmulation(
    half3 input,
    texture2d<half, access::sample> source,
    float2 inputUV,
    float2 sourceSize,
    constant EditParams &params
) {
    return half3(applySharedFilmEmulation(float3(input), source, inputUV, sourceSize, params));
}

kernel void editAdjustments(
    texture2d<half, access::sample> source [[texture(0)]],
    texture2d<half, access::write> destination [[texture(1)]],
    texture1d<float, access::sample> toneLUT [[texture(2)]],
    texture2d_array<half, access::sample> brushAlpha [[texture(3)]],
    texture2d_array<half, access::sample> watermarkTex [[texture(4)]],
    texture2d_array<half, access::sample> colorLUTs [[texture(5)]],
    // Redact Anonymizer output for this pass's anonymizer node (RedactAnonymizer.metal), in
    // the same frame and size as `source`. Bound to `source` itself in passes without one.
    texture2d<half, access::sample> redacted [[texture(6)]],
    constant EditParams &params [[buffer(0)]],
    constant MaskParams *masks [[buffer(1)]],
    constant HSLParams &hslParams [[buffer(2)]],
    constant uint *order [[buffer(3)]],
    constant WatermarkParams *watermarks [[buffer(4)]],
    uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= uint(params.drawableSize.x) || gid.y >= uint(params.drawableSize.y)) {
        return;
    }

    bool intermediatePass = (params.executionFlags & (1u << 0)) != 0;
    bool inputInDrawableFrame = (params.executionFlags & (1u << 1)) != 0;
    bool identitySourceFrame = (params.executionFlags & (1u << 2)) != 0;

    // Map drawable pixel center through viewport to source UV. Full-source intermediate passes use
    // identity coordinates so their textures remain stable across preview zoom/pan changes.
    float2 drawableNorm = (float2(gid) + 0.5) / params.drawableSize;

    // Crop mask: black out (background) outside the confirmed crop rectangle. The viewport
    // letterbox-fits the crop, so the margin between the crop rect and the drawable edge
    // still samples in-bounds image — this is what actually "cuts" the crop. (0.5,0.5) ⇒
    // no mask (full-image render).
    if (!identitySourceFrame) {
        float2 cropCentered = drawableNorm - 0.5;
        if (abs(cropCentered.x) > params.cropHalfExtent.x ||
            abs(cropCentered.y) > params.cropHalfExtent.y) {
            destination.write(half4(0.0197, 0.0197, 0.0197, 1), gid);
            return;
        }
    }

    float2 uv;
    if (identitySourceFrame) {
        uv = drawableNorm;
    } else if (params.viewportRotation != 0.0) {
        // Clean-feed crop straighten: rotate the centered offset around the crop center.
        // Rotation must happen in pixel space (sourceSize) so it isn't skewed by the
        // image's aspect ratio, then convert back to normalized UV.
        float2 off = (drawableNorm - 0.5) * params.viewportSize * params.sourceSize;
        float c = cos(params.viewportRotation);
        float s = sin(params.viewportRotation);
        float2 r = float2(off.x * c - off.y * s, off.x * s + off.y * c);
        uv = params.viewportCenter + r / params.sourceSize;
    } else {
        uv = params.viewportOrigin + drawableNorm * params.viewportSize;
    }

    // Letterbox: dark gray for pixels outside source bounds
    // 0.0197 linear ≈ sRGB 0.15, matching SwiftUI previewBackground
    if (uv.x < 0.0 || uv.x >= 1.0 || uv.y < 0.0 || uv.y >= 1.0) {
        destination.write(half4(0.0197, 0.0197, 0.0197, 1), gid);
        return;
    }

    // An intermediate rendered in the output/crop frame is sampled by drawable UV. A
    // full-source intermediate (and the original source) is sampled by source UV.
    float2 inputUV = inputInDrawableFrame ? drawableNorm : uv;
    float2 inputTextureSize = float2(source.get_width(), source.get_height());
    constexpr sampler bilinear(filter::linear, address::clamp_to_edge);
    constexpr sampler nearestNeighbor(filter::nearest, address::clamp_to_edge);
    half4 color = params.useNearestNeighbor != 0u
        ? source.sample(nearestNeighbor, inputUV)
        : source.sample(bilinear, inputUV);
    half3 rgb = color.rgb;

    // Spatial detail samples the original source. Track any redaction or watermark that has
    // already replaced the running pixel before the global node, so sharpening/clarity cannot
    // reintroduce underlying detail into that protected region.
    float spatialDetailProtection = 0.0;

    // Layer chain: apply each node in the order given by the order buffer. The global
    // adjustment block (kGlobalOrderSentinel) is reorderable among the masks — every node
    // transforms the running color in sequence, so moving the global node before/after a
    // mask changes the result. Legacy edits resolve to [global, mask0, mask1, …], which
    // reproduces the previous fixed "global first, then masks" behavior exactly.
    //
    // Order-buffer entry encoding (3 buckets): 0xFFFFFFFF = global sentinel; the top bit
    // (0x80000000) set on anything else = a watermark-layer index (low 31 bits) into
    // `watermarks`; otherwise it's a plain mask index into `masks` (< maskCount). The global
    // sentinel is checked FIRST since it also has the top bit set.
    // Snapshot of the color entering the selected overlay mask (used so luminance-range
    // gating on the mask overlay visualizes the exact luminance that mask keys against).
    float3 overlayMaskInputRGB = float3(rgb);
    bool capturedOverlayInput = false;

    for (uint k = 0; k < params.orderCount; k++) {
        uint entry = order[params.orderOffset + k];
        if (entry == 0xFFFFFFFFu) {
            // Global node: the order buffer uses 0xFFFFFFFF as the global sentinel
            // (MetalEditPipeline.globalOrderSentinel). Anonymization belongs to this node:
            // the render-plan compiler isolates it so `source` is the complete upstream
            // composite rather than the original image.
            bool globalAnonActive = (params.activeFlags & (1u << 5)) != 0;
            if (globalAnonActive) {
                spatialDetailProtection = 1.0;
                if (params.anonymizerBlackOut > 0.5) {
                    // Global Black Out is terminal. Do not let a later tone operation lift
                    // the protected image away from absolute black.
                    destination.write(half4(0.0h, 0.0h, 0.0h, 1.0h), gid);
                    return;
                } else {
                    rgb = redacted.sample(bilinear, inputUV).rgb;
                }
            }
            rgb = applyGlobal(rgb, params, toneLUT, hslParams);
            if (params.activeFlags & ((1u << 8) | (1u << 9))) {
                half3 detailed = applySpatialDetail(rgb, params, source, inputUV, inputInDrawableFrame);
                rgb = mix(rgb, detailed, half(1.0 - clamp(spatialDetailProtection, 0.0, 1.0)));
            }
            rgb = applyFilmEmulation(rgb, source, inputUV, inputTextureSize, params);
        } else if (entry & 0x80000000u) {
            uint wIdx = entry & 0x7FFFFFFFu;
            if (wIdx < params.watermarkCount) {
                float2 watermarkUV = uv;
                if (params.watermarkFrame == 1u) {
                    float2 cropMin = 0.5 - params.cropHalfExtent;
                    float2 cropSize = max(params.cropHalfExtent * 2.0, float2(0.000001));
                    watermarkUV = (drawableNorm - cropMin) / cropSize;
                }
                float2 wmLocal = (watermarkUV - watermarks[wIdx].center)
                    / max(watermarks[wIdx].halfExtent, float2(0.000001));
                if (abs(wmLocal.x) <= 1.0 && abs(wmLocal.y) <= 1.0) {
                    spatialDetailProtection = max(
                        spatialDetailProtection, clamp(watermarks[wIdx].opacity, 0.0, 1.0)
                    );
                }
                rgb = applyWatermark(rgb, watermarks[wIdx], watermarkTex, watermarkUV);
            }
        } else {
            constant MaskParams &mask = masks[entry];
            if (mask.maskType == 3u) {
                half3 transformed = applyColorTransform(rgb, mask, colorLUTs);
                rgb = mix(rgb, transformed, half(clamp(mask.amount, 0.0, 1.0)));
                continue;
            }
            // Brush/AI masks resolve coverage from the pre-rasterized alpha array (sampled in
            // source UV space); linear gradients and ellipses use analytic SDFs. Luminance
            // range gating (if enabled) multiplies the resolved spatial weight.
            if (params.maskOverlayIndex >= 0 && entry == uint(params.maskOverlayIndex)) {
                overlayMaskInputRGB = float3(rgb);
                capturedOverlayInput = true;
            }
            float weight;
            if (mask.maskType == 2u) {
                weight = mask.amount;
            } else if (mask.maskType == 1u) {
                constexpr sampler brushSampler(filter::linear, address::clamp_to_edge);
                weight = float(brushAlpha.sample(brushSampler, uv, mask.brushLayer).r);
                if (mask.inverted > 0.5) weight = 1.0 - weight;
                weight *= mask.amount;
            } else if (mask.maskType == 4u) {
                weight = linearGradientCoverage(mask, uv, params.sourceSize) * mask.amount;
            } else {
                weight = maskWeight(mask, uv, params.sourceSize);
            }
            weight *= luminanceRangeWeight(float3(rgb), mask);
            if (weight < 0.001) continue;
            half3 adjusted;
            if (mask.activeFlags & (1u << 8)) {
                spatialDetailProtection = max(spatialDetailProtection, clamp(weight, 0.0, 1.0));
                // The render-plan compiler isolates this node, so the input texture already
                // contains every upstream global/mask/watermark. Sample that composite, apply
                // this mask's own tonal controls, then let later passes process the result.
                if (mask.anonymizerBlackOut > 0.5) {
                    adjusted = half3(0.0h, 0.0h, 0.0h);
                } else {
                    adjusted = redacted.sample(bilinear, inputUV).rgb;
                    adjusted = applyMaskColor(adjusted, mask);
                }
            } else {
                adjusted = applyMaskColor(rgb, mask);
            }
            rgb = mix(rgb, adjusted, half(weight));
        }
    }

    if (!intermediatePass) {
        // Final post-layer output transform (positive-EV highlight shoulder, highlight
        // desaturation, and SDR display tone mapping). Keeping all three after the full layer
        // chain preserves linear highlight headroom for downstream local masks.
        rgb = half3(applyFinalOutputTransform(float3(rgb), params));

        // Gamut-clip soft proof: simulate target gamut by clamping out-of-gamut values.
        // In HDR mode, only clamp negative values (out-of-gamut chromaticity) — values > 1.0
        // represent HDR brightness, not out-of-gamut colors, so the upper bound stays unclamped.
        bool isHDRGamut = (params.activeFlags & (1u << 4)) != 0;
        half3 gamutHi = isHDRGamut ? half3(65504.0h) : half3(1.0h);
        float3 gamutHiF = isHDRGamut ? float3(65504.0) : float3(1.0);
        if (params.gamutClipMode == 1) {
            // sRGB: clamp (working space IS extended linear sRGB)
            rgb = clamp(rgb, half3(0), gamutHi);
        } else if (params.gamutClipMode == 2) {
            // Display P3: sRGB -> P3, clamp, P3 -> sRGB
            float3 p3 = kSRGBtoP3 * float3(rgb);
            rgb = half3(kP3toSRGB * clamp(p3, 0.0, gamutHiF));
        } else if (params.gamutClipMode == 3) {
            // Rec.2020: sRGB -> Rec.2020, clamp, Rec.2020 -> sRGB
            float3 r2020 = kSRGBtoRec2020 * float3(rgb);
            rgb = half3(kRec2020toSRGB * clamp(r2020, 0.0, gamutHiF));
        } else if (params.gamutClipMode == 4) {
            // Adobe RGB: sRGB -> Adobe RGB, clamp, Adobe RGB -> sRGB
            float3 aRgb = kSRGBtoAdobeRGB * float3(rgb);
            rgb = half3(kAdobeRGBtoSRGB * clamp(aRgb, 0.0, gamutHiF));
        }

        // Selected-mask visualization:
        // mode 0 = auto red tint for an unadjusted mask (ignoring luminance-range flag bit 12),
        // mode 1 = black/white coverage matte (independent of opacity),
        // mode 2 = forced red tint (O-key persistent overlay toggle, shown even with adjustments).
        if (params.maskOverlayIndex >= 0 && uint(params.maskOverlayIndex) < params.maskCount) {
            constant MaskParams &om = masks[params.maskOverlayIndex];
            float ow;
            if (om.maskType == 2u || om.maskType == 3u) {
                ow = 1.0;
            } else if (om.maskType == 1u) {
                constexpr sampler brushSampler(filter::linear, address::clamp_to_edge);
                ow = float(brushAlpha.sample(brushSampler, uv, om.brushLayer).r);
                if (om.inverted > 0.5) ow = 1.0 - ow;
            } else if (om.maskType == 4u) {
                ow = linearGradientCoverage(om, uv, params.sourceSize);
            } else {
                ow = params.maskOverlayMode == 1u
                    ? analyticMaskCoverage(om, uv, params.sourceSize)
                    : (params.maskOverlayMode == 2u
                        ? analyticMaskCoverage(om, uv, params.sourceSize)
                        : maskWeight(om, uv, params.sourceSize));
            }
            float3 lumSample = capturedOverlayInput ? overlayMaskInputRGB : float3(rgb);
            ow *= luminanceRangeWeight(lumSample, om);
            uint adjustmentFlags = om.activeFlags & ~(1u << 12);
            if (params.maskOverlayMode == 1u) {
                rgb = half3(clamp(ow, 0.0, 1.0));
            } else if (params.maskOverlayMode == 2u || adjustmentFlags == 0u) {
                rgb = mix(rgb, half3(0.9h, 0.1h, 0.1h), half(clamp(ow, 0.0, 1.0) * params.maskOverlayOpacity));
            }
        }
    }

    destination.write(half4(rgb, color.a), gid);
}

// ============================================================
// Brush-mask rasterization (Phase 2)
//
// A freeform paint mask is stored as a list of strokes, each a list of dabs — soft circular
// stamps in normalized UV. `stampBrush` rasterizes ONE dab into a slice of a per-brush-mask
// alpha texture array (R16Float), bounded to that dab's bounding box so the cost is the dab
// footprint, not the whole texture (the same incremental-write shape as the LUT's
// `replace(region:)` — cheap, not a full rebuild per dab). Dabs accumulate via a `max()`
// blend for additive strokes; erase strokes subtract. The array is populated two ways on the
// CPU: a full rebuild from the stroke list (image load / undo / resolution change) and live
// per-drag stamping while painting. The compositing kernel (Phase 3) samples this alpha in
// place of the analytic ellipse SDF — until then nothing reads it, so this is inert
// infrastructure verifiable in isolation against a hardcoded stroke list.
//
// Dispatches share one serial compute encoder so each dab sees the prior dab's writes
// (read_write accumulation is only race-free under serial dispatch).
// ============================================================

struct BrushDabParams {
    float2 center;    // dab center, normalized UV [0,1] in the alpha texture's frame
    float  radiusPx;  // nominal/50%-coverage radius in alpha-texture pixels
    float  hardness;  // 0-1 (ACR CenterWeight): fraction of the nominal radius at full coverage
    float  flow;      // 0-1: this dab's opacity contribution
    float  density;   // 0-1: accumulated-opacity ceiling for the owning stroke
    uint   erase;     // 0 = add (max blend), 1 = subtract
    uint   layer;     // target array slice (which brush mask)
    uint2  originPx;  // bounding-box top-left in alpha-texture pixels (grid origin)
};

/// Clears every slice of the brush alpha array to 0 before a full rebuild.
kernel void clearBrushAlpha(
    texture2d_array<half, access::write> alpha [[texture(0)]],
    uint3 gid [[thread_position_in_grid]])
{
    if (gid.x >= alpha.get_width() || gid.y >= alpha.get_height() || gid.z >= alpha.get_array_size()) {
        return;
    }
    alpha.write(half4(0.0h), uint2(gid.x, gid.y), gid.z);
}

/// Scales a compact persisted AI matte into its full-resolution shared alpha-array slice.
/// `rotationSteps` is the clockwise display-orientation delta since the matte was authored;
/// sampling applies the inverse mapping from destination UV back into the stored PNG.
struct RasterMaskBlitParams {
    uint layer;
    uint rotationSteps;
};

kernel void blitRasterMask(
    texture2d<float, access::sample> source [[texture(0)]],
    texture2d_array<half, access::write> alpha [[texture(1)]],
    constant RasterMaskBlitParams &p [[buffer(0)]],
    uint2 px [[thread_position_in_grid]])
{
    uint width = alpha.get_width();
    uint height = alpha.get_height();
    if (px.x >= width || px.y >= height || p.layer >= alpha.get_array_size()) return;

    float2 uv = (float2(px) + 0.5) / float2(width, height);
    float2 sourceUV;
    switch (p.rotationSteps & 3u) {
        case 1u: sourceUV = float2(uv.y, 1.0 - uv.x); break; // stored → display 90° CW
        case 2u: sourceUV = 1.0 - uv; break;
        case 3u: sourceUV = float2(1.0 - uv.y, uv.x); break; // stored → display 90° CCW
        default: sourceUV = uv; break;
    }
    constexpr sampler linearSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    half coverage = half(clamp(source.sample(linearSampler, sourceUV).r, 0.0, 1.0));
    alpha.write(half4(coverage, 0.0h, 0.0h, 0.0h), px, p.layer);
}

/// Zeros slice 0 of a scratch array over a bounding box (grid origin = originPx). Used to reset
/// the per-stroke envelope scratch before each stroke's dabs are stamped into it.
kernel void clearBrushRegion(
    texture2d_array<half, access::write> tex [[texture(0)]],
    constant uint2 &originPx [[buffer(0)]],
    uint2 lid [[thread_position_in_grid]])
{
    uint2 px = originPx + lid;
    if (px.x >= tex.get_width() || px.y >= tex.get_height()) return;
    tex.write(half4(0.0h), px, 0);
}

/// Composites one stroke's coverage envelope (slice 0 of `env`) into `alpha`'s `layer` slice
/// over a bounding box. This is what makes SEPARATE strokes accumulate: within a stroke the dabs
/// are max-blended into `env` (a flat envelope capped at the stroke's flow), then source-over
/// composited here — so clicking the same spot twice builds up (`a + e·(1-a)`) toward full
/// opacity instead of clamping at one stroke's flow. Erase strokes multiply the mask down
/// (`a·(1-e)`), the symmetric inverse. Pixels the stroke didn't touch (env 0) are left unchanged.
struct BrushCompositeParams {
    uint  layer;      // target alpha slice
    uint  erase;      // 0 = source-over add, 1 = multiplicative erase
    uint2 originPx;   // bounding-box top-left (grid origin)
};

kernel void compositeBrushStroke(
    texture2d_array<half, access::read_write> alpha [[texture(0)]],
    texture2d_array<half, access::read> env [[texture(1)]],
    constant BrushCompositeParams &p [[buffer(0)]],
    uint2 lid [[thread_position_in_grid]])
{
    uint2 px = p.originPx + lid;
    if (px.x >= alpha.get_width() || px.y >= alpha.get_height()) return;
    half e = env.read(px, 0).r;
    if (e <= 0.0h) return;                       // stroke didn't cover this pixel
    half a = alpha.read(px, p.layer).r;
    half result = (p.erase != 0) ? (a * (1.0h - e)) : (a + e * (1.0h - a));
    alpha.write(half4(result, 0.0h, 0.0h, 0.0h), px, p.layer);
}

/// Live-paint variant of `compositeBrushStroke`: composites the active stroke's running
/// envelope (`env`, slice 0) over the pre-stroke snapshot (`base`, slice 0) into `alpha`'s
/// `layer` slice, producing 100% identical coverage to the authoritative commit rebuild.
kernel void compositeBrushStrokeFromBase(
    texture2d_array<half, access::write> alpha [[texture(0)]],
    texture2d_array<half, access::read> base [[texture(1)]],
    texture2d_array<half, access::read> env [[texture(2)]],
    constant BrushCompositeParams &p [[buffer(0)]],
    uint2 lid [[thread_position_in_grid]])
{
    uint2 px = p.originPx + lid;
    if (px.x >= alpha.get_width() || px.y >= alpha.get_height()) return;
    half e = env.read(px, 0).r;
    half a = base.read(px, 0).r;
    half result = (e <= 0.0h) ? a : ((p.erase != 0) ? (a * (1.0h - e)) : (a + e * (1.0h - a)));
    alpha.write(half4(result, 0.0h, 0.0h, 0.0h), px, p.layer);
}

/// Rasterizes one brush dab into `alpha`'s `layer` slice, bounded to the dab's bounding box
/// (grid origin = `dab.originPx`, so `lid` is the offset within the box).
kernel void stampBrush(
    texture2d_array<half, access::read_write> alpha [[texture(0)]],
    constant BrushDabParams &dab [[buffer(0)]],
    uint2 lid [[thread_position_in_grid]])
{
    uint2 px = dab.originPx + lid;
    uint w = alpha.get_width();
    uint h = alpha.get_height();
    if (px.x >= w || px.y >= h) return;

    // Distance from the dab center in pixels (radius is already in pixel units, so the
    // profile stays circular regardless of the texture's aspect ratio).
    float2 centerPx = dab.center * float2(w, h);
    float dist = length((float2(px.x, px.y) + 0.5) - centerPx);
    // Brush size is the nominal 50%-coverage boundary shown by the solid cursor ring. Below 100%
    // hardness, a Gaussian begins at the full-strength inner radius and continues well past the
    // nominal circle. We only clip once it falls below 1/1024 coverage, where the boundary is no
    // longer perceptible; a hard brush retains a one-pixel antialiasing transition.
    float hardness = clamp(dab.hardness, 0.0, 1.0);
    float softnessRadius = dab.radiusPx * (1.0 - hardness);
    float falloff;
    if (softnessRadius <= 0.5) {
        falloff = 1.0 - smoothstep(dab.radiusPx - 0.5, dab.radiusPx + 0.5, dist);
    } else {
        float innerRadius = dab.radiusPx - softnessRadius;
        float outerRadius = innerRadius + 3.16227766017 * softnessRadius; // sqrt(log2(1024))
        if (dist > outerRadius) return;
        float t = max((dist - innerRadius) / softnessRadius, 0.0);
        falloff = exp2(-t * t); // 50% at the nominal cursor circle
    }

    float coverage = min(falloff * dab.flow, dab.density);
    half prev = alpha.read(px, dab.layer).r;
    half result;
    if (dab.erase != 0) {
        // Symmetric with the additive `max` below: over overlapping dabs in one stroke,
        // min(prev, 1 - coverage) collapses to min(prev, 1 - max(coverage)) — the erase
        // *envelope*, so the soft falloff is preserved instead of being subtracted repeatedly
        // (plain `prev - coverage` accumulates across the many overlapping dabs of a stroke and
        // saturates the edge to hard). Erasing to full 0 needs flow 1 (mirrors add capping at flow).
        result = min(prev, half(1.0 - coverage));
    } else {
        result = max(prev, half(coverage));
    }
    alpha.write(half4(result, 0.0h, 0.0h, 0.0h), px, dab.layer);
}
