#include <metal_stdlib>
using namespace metal;

// ============================================================
// MaskOverlayParams — matches Swift MaskOverlayParams exactly
// ============================================================

struct MaskOverlayParams {
    float2 center;       // image UV [0,1]
    float2 radii;        // image UV [0,1]
    float rotation;      // radians
    float feather;       // 0-1
    float cornerRadius;  // 1=ellipse, 0=rectangle
    float inverted;      // 0 or 1
    uint  visible;       // 0=hidden, 1=visible

    float2 scale;        // source→drawable (same as EditParams.scale)
    float2 sourceSize;   // source texture dimensions
    float2 drawableSize; // output drawable dimensions

    float2 viewportOrigin; // top-left of visible region in normalized [0,1] source coords
    float2 viewportSize;   // fraction of source visible per axis
};

// ============================================================
// Signed distance helpers
// ============================================================

/// Anti-aliased line from SDF distance. Returns alpha [0,1].
inline float lineAlpha(float dist, float lineHalfWidth, float aa) {
    return smoothstep(lineHalfWidth + aa, lineHalfWidth - aa, abs(dist));
}

/// Filled circle alpha. Returns alpha [0,1].
inline float circleAlpha(float2 pos, float2 center, float radius, float aa) {
    float d = length(pos - center);
    return smoothstep(radius + aa, radius - aa, d);
}

/// Dashed line alpha: modulates line alpha with a dash pattern.
inline float dashedLineAlpha(float dist, float lineHalfWidth, float aa, float arcPos, float dashLen) {
    float line = lineAlpha(dist, lineHalfWidth, aa);
    float dash = step(0.5, fract(arcPos / dashLen));
    return line * dash;
}

// ============================================================
// Mask Overlay Composite
// ============================================================

kernel void maskOverlay(
    texture2d<half, access::read_write> destination [[texture(0)]],
    constant MaskOverlayParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]])
{
    if (params.visible == 0) return;
    if (gid.x >= uint(params.drawableSize.x) || gid.y >= uint(params.drawableSize.y)) return;

    // Map drawable pixel center through viewport to source UV (same as editAdjustments)
    float2 drawableNorm = (float2(gid) + 0.5) / params.drawableSize;
    float2 uv = params.viewportOrigin + drawableNorm * params.viewportSize;

    // Skip overlay for letterbox pixels outside source bounds
    if (uv.x < 0.0 || uv.x >= 1.0 || uv.y < 0.0 || uv.y >= 1.0) return;

    // Anti-aliasing size in aspect-corrected space (1 drawable pixel).
    // Both `d` and `corrRadii` live in aspect-corrected space (x scaled by `aspect`),
    // so measuring dots, handles, and stroke thickness in that same space keeps circles
    // round on non-square photos and line widths uniform regardless of mask size.
    float pixelSizeU = params.viewportSize.x / params.drawableSize.x;
    float pixelSizeV = params.viewportSize.y / params.drawableSize.y;
    float aspect = params.sourceSize.y > 0.0 ? params.sourceSize.x / params.sourceSize.y : 1.0;
    float aspectAA = max(pixelSizeU * aspect, pixelSizeV);

    // Transform to ellipse local space. params.radii carries ACR's SIGNED
    // oriented-corner box half-extents (see EllipseMaskGeometry): un-rotating
    // the aspect-corrected corner vector recovers the true semi-axes. Rotation
    // happens in aspect-corrected (pixel) space — a raw-UV rotation shears the
    // ellipse by the image aspect ratio (see editAdjustments mask loop).
    float cosR = cos(params.rotation);
    float sinR = sin(params.rotation);
    float2 corner = params.radii * float2(aspect, 1.0);
    float2 corrRadii = float2(corner.x * cosR + corner.y * sinR, -corner.x * sinR + corner.y * cosR);
    if (corrRadii.x <= 0.0 || corrRadii.y <= 0.0) return;   // degenerate — nothing to draw
    float2 d = (uv - params.center) * float2(aspect, 1.0);
    float2 local = float2(d.x * cosR + d.y * sinR, -d.x * sinR + d.y * cosR);
    float2 normalized = local / corrRadii;
    float r = clamp(params.cornerRadius, 0.0, 1.0);
    float straight = 1.0 - r;
    float2 a = abs(normalized);
    float major = max(a.x, a.y);
    float minor = min(a.x, a.y);
    float dist;
    if (minor <= straight * major) {
        dist = major;
    } else {
        float radial = length(a);
        float2 direction = a / max(radial, 1e-7);
        float directionSum = direction.x + direction.y;
        float discriminant = straight * straight * directionSum * directionSum
            - (2.0 * straight * straight - r * r);
        float boundaryRadius = straight * directionSum + sqrt(max(discriminant, 0.0));
        dist = radial / max(boundaryRadius, 1e-7);
    }

    // Approximate local spatial scale converting normalized-radius SDF units into
    // aspect-corrected screen distance so stroke width stays ~1.5px on tiny and huge masks alike.
    float2 gradNormalized = normalized / max(length(normalized), 1e-5);
    float invScalePerUnit = max(length(gradNormalized / max(corrRadii, float2(1e-5))), 1e-5);
    float signedDistAspect = (dist - 1.0) / invScalePerUnit;

    // Accumulate overlay alpha and color
    half4 existing = destination.read(gid);
    float overlayAlpha = 0.0;
    float3 overlayColor = float3(1.0); // white for all overlay elements

    // --- Outer ellipse outline ---
    float lineWidth = 1.5 * aspectAA; // ~1.5 drawable pixels
    float outerAlpha = lineAlpha(signedDistAspect, lineWidth, aspectAA);
    overlayAlpha = max(overlayAlpha, outerAlpha * 0.8);

    // --- Inner feather boundary (dashed) ---
    if (params.feather > 0.01) {
        float innerScale = max(1.0 - params.feather, 0.05);
        float innerSignedDistAspect = (dist - innerScale) / invScalePerUnit;
        // Arc position for dash pattern: use angle around ellipse
        float angle = atan2(local.y / corrRadii.y, local.x / corrRadii.x);
        float arcPos = (angle + M_PI_F) / (2.0 * M_PI_F); // [0,1]
        float dashLen = 0.04; // dash period in normalized arc units
        float innerAlpha = dashedLineAlpha(innerSignedDistAspect, lineWidth * 0.5, aspectAA, arcPos, dashLen);
        overlayAlpha = max(overlayAlpha, innerAlpha * 0.35);
    }

    // --- Center dot (in aspect-corrected space so it stays circular) ---
    float dotRadius = 3.0 * aspectAA; // ~3 drawable pixels
    float dotAlpha = circleAlpha(d, float2(0.0), dotRadius, aspectAA);
    overlayAlpha = max(overlayAlpha, dotAlpha);

    // --- Edge handles (4 positions along ellipse boundary, in aspect-corrected space) ---
    float handleRadius = 5.0 * aspectAA; // ~5 drawable pixels
    float outlineRadius = handleRadius + 0.5 * aspectAA;

    float2 handleOffsets[4] = {
        float2(0, -corrRadii.y),  // top
        float2(corrRadii.x, 0),   // right
        float2(0, corrRadii.y),   // bottom
        float2(-corrRadii.x, 0),  // left
    };

    for (int i = 0; i < 4; i++) {
        // Rotate handle offset into aspect-corrected world space around params.center
        float2 hLocal = handleOffsets[i];
        float2 hWorld = float2(
            hLocal.x * cosR - hLocal.y * sinR,
            hLocal.x * sinR + hLocal.y * cosR
        );

        // Dark outline
        float outline = circleAlpha(d, hWorld, outlineRadius, aspectAA);
        if (outline > 0.001) {
            float darkAlpha = outline * 0.3;
            float3 darkColor = float3(0.0);
            float combined = max(overlayAlpha, darkAlpha);
            if (darkAlpha > overlayAlpha) {
                overlayColor = darkColor;
            }
            overlayAlpha = combined;
        }

        // White fill
        float fill = circleAlpha(d, hWorld, handleRadius, aspectAA);
        overlayAlpha = max(overlayAlpha, fill);
        if (fill > 0.5) {
            overlayColor = float3(1.0);
        }
    }

    // Composite overlay onto existing pixel
    if (overlayAlpha > 0.001) {
        half3 result = mix(existing.rgb, half3(overlayColor), half(overlayAlpha));
        destination.write(half4(result, existing.a), gid);
    }
}
