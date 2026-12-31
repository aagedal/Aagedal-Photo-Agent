import CoreGraphics
import Foundation

nonisolated struct ToneCurvePoint: Codable, Sendable, Equatable {
    var x: Double  // 0-1 input brightness
    var y: Double  // 0-1 output brightness
}

extension ToneCurvePoint {
    /// Build a point from Adobe Camera Raw 0–255 coordinates, sanitizing
    /// non-finite or out-of-range input to the normalized 0...1 range. A corrupt
    /// sidecar value of `inf`/`nan` would otherwise seed a non-finite coordinate
    /// that traps on re-serialization (`Int(round(...))`) and poisons LUT generation.
    nonisolated init(acr255 x: Double, _ y: Double) {
        func normalized(_ value: Double) -> Double {
            guard value.isFinite else { return value == .infinity ? 1 : 0 }
            return min(max(value / 255, 0), 1)
        }
        self.init(x: normalized(x), y: normalized(y))
    }
}

nonisolated struct ToneCurve: Codable, Sendable, Equatable {
    var master: [ToneCurvePoint]?
    var red: [ToneCurvePoint]?
    var green: [ToneCurvePoint]?
    var blue: [ToneCurvePoint]?

    var isEmpty: Bool {
        (master?.isIdentityToneCurve ?? true)
            && (red?.isIdentityToneCurve ?? true)
            && (green?.isIdentityToneCurve ?? true)
            && (blue?.isIdentityToneCurve ?? true)
    }
}

nonisolated extension Array where Element == ToneCurvePoint {
    var isIdentityToneCurve: Bool {
        guard count >= 2 else { return true }
        let ordered = sorted { $0.x < $1.x }
        let epsilon = 0.001
        guard let first = ordered.first, let last = ordered.last,
              abs(first.x) < epsilon,
              abs(first.y) < epsilon,
              abs(last.x - 1) < epsilon,
              abs(last.y - 1) < epsilon
        else { return false }
        return ordered.allSatisfy { abs($0.x - $0.y) < epsilon }
    }
}

nonisolated struct CameraRawCrop: Codable, Sendable, Equatable {
    var top: Double?
    var left: Double?
    var bottom: Double?
    var right: Double?
    var angle: Double?
    var hasCrop: Bool?

    var isEmpty: Bool {
        top == nil
            && left == nil
            && bottom == nil
            && right == nil
            && angle == nil
            && hasCrop == nil
    }

    /// A crop the user can actually see — a non-full-frame rectangle or a straighten
    /// angle. Merely opening the crop tool persists `hasCrop = true` with a full-frame
    /// identity rect (top/left = 0, bottom/right = 1, angle = 0); that is a no-op and
    /// must not light the crop badge, so `hasCrop` alone is not enough.
    var isEffectiveCrop: Bool {
        let epsilon = 0.0001
        return abs(top ?? 0) > epsilon
            || abs(left ?? 0) > epsilon
            || abs((bottom ?? 1) - 1) > epsilon
            || abs((right ?? 1) - 1) > epsilon
            || abs(angle ?? 0) > epsilon
    }
}

// MARK: - ACR XMP boundary conversion
//
// In-app, `CameraRawCrop` stores the UPRIGHT actual crop rectangle in normalized
// sensor-frame coordinates: width/height are the straightened crop's real
// dimensions, and the rect's center — read as a point in the un-rotated image and
// mapped through the straighten rotation about the image center — is the crop's
// position (see CameraRawApproximation.applyCrop). Adobe's crs:CropLeft/Top/
// Right/Bottom are different: two opposite corners of the crop's footprint in the
// UN-ROTATED original frame — the same corner model the radial masks use (see
// EllipseMaskGeometry). Rotating both stored corners about the image center by
// −CropAngle in pixel space yields the axis-aligned crop in the straightened
// canvas. Both conventions share the corner midpoint as the crop center, so only
// the corner diagonal needs rotating; they coincide exactly at angle = 0.
//
// Authority: darktable's Lightroom-XMP importer (src/develop/lightroom.c).
// Validated against Camera Raw 18.3.2: decoding the repro file's stored values
// (CropAngle −12.786738 on 7008×4672) gives 4415×4649 px, matching ACR's render
// aspect to 4 decimals (ACR auto-shrunk the out-of-bounds app-convention values
// uniformly, preserving that aspect).
nonisolated extension CameraRawCrop {
    /// Convert Adobe-convention crs values (un-rotated-frame corners) to the
    /// app's upright-rect convention. `aspect` is the sensor-frame (un-oriented)
    /// imageWidth/imageHeight. Identity at angle 0 or when edges/aspect are missing.
    ///
    /// This is the read boundary for untrusted sidecar/embedded values, so the result is also
    /// bounded: ACR's straighten range is ±45°, and edges stay within one image size of the
    /// frame. A corrupt `1e308` edge would otherwise reach pixel-size math (`Int(_:)` traps).
    func decodedFromACR(aspect: Double?) -> CameraRawCrop {
        var bounded = self
        bounded.angle = angle.map { min(max($0, -45), 45) }
        var decoded = bounded.rotatedDiagonal(
            aspect: aspect, theta: -(bounded.angle ?? 0) * .pi / 180, absolute: true
        )
        func edge(_ value: Double?) -> Double? { value.map { min(max($0, -1), 2) } }
        decoded.top = edge(decoded.top)
        decoded.left = edge(decoded.left)
        decoded.bottom = edge(decoded.bottom)
        decoded.right = edge(decoded.right)
        return decoded
    }

    /// Inverse of `decodedFromACR`: re-encode the app's upright rect into Adobe's
    /// un-rotated-frame corners for writing to crs fields.
    func encodedForACR(aspect: Double?) -> CameraRawCrop {
        rotatedDiagonal(aspect: aspect, theta: (angle ?? 0) * .pi / 180, absolute: false)
    }

    /// Shared core: rotate the corner diagonal by `theta` in pixel-proportional
    /// space (x scaled by aspect, y-down) about the shared center. `absolute`
    /// normalizes the result to positive extents (decoding must yield a real
    /// rect; encoding keeps signed corners exactly as Adobe stores them).
    private func rotatedDiagonal(aspect: Double?, theta: Double, absolute: Bool) -> CameraRawCrop {
        guard let top, let left, let bottom, let right,
              let aspect, aspect > 0,
              abs(angle ?? 0) > 0.0001
        else { return self }

        let dx = (right - left) * aspect
        let dy = bottom - top
        var rx = dx * cos(theta) - dy * sin(theta)
        var ry = dx * sin(theta) + dy * cos(theta)
        if absolute {
            rx = abs(rx)
            ry = abs(ry)
        }

        let cx = (left + right) / 2
        let cy = (top + bottom) / 2
        var result = self
        result.left = cx - rx / (2 * aspect)
        result.right = cx + rx / (2 * aspect)
        result.top = cy - ry / 2
        result.bottom = cy + ry / 2
        return result
    }
}

/// Radial-gradient mask geometry, stored in ACR's XMP encoding so the values
/// round-trip losslessly through `crs:MaskGroupBasedCorrections`.
///
/// `radiusX`/`radiusY` are the SIGNED half-extents of the box (Left,Top)-(Right,Bottom).
/// ACR's box corners are the corners of the ellipse's ORIENTED bounding rect: the
/// half-diagonal is the ellipse corner vector rotated by `rotation` in aspect-corrected
/// (pixel-proportional) space. For rotated masks the corner can cross the center
/// (Left > Right in real ACR files), so the half-extents go negative and are NOT the
/// semi-axes. Decode (aspect = imageW/imageH, θ = rotation):
///
///     (a·aspect, b) = R(−θ) · (radiusX·aspect, radiusY)
///
/// where (a, b) are the true UV semi-axes; both must come out positive or the mask is
/// degenerate (ACR renders nothing). At rotation 0 the box half-extents ARE the
/// semi-axes — verified empirically against Camera Raw 18.3.2 (2026-06: two rotated
/// samples decode to the authored ellipse within 4 decimals; a rotated visually-circular
/// mask decodes to a pixel circle within 0.04%; a rendered export fits the rigid
/// pixel-space rotation within 0.6°). ACR additionally only accepts `rotation` in its
/// canonical (−45°, 45°] range — out-of-range angles render nothing there — so the
/// mask overlay canonicalizes the angle (swapping axes per quarter turn) on rotation.
nonisolated struct EllipseMaskGeometry: Codable, Sendable, Equatable {
    var centerX: Double = 0.5
    var centerY: Double = 0.5
    var radiusX: Double = 0.15
    var radiusY: Double = 0.10
    var rotation: Double = 0
    var feather: Double = 50
    /// Photo Agent extension layered on top of ACR's `Mask/CircularGradient` fallback.
    /// `nil` (and 1.0) is the standard ellipse; 0 is a sharp rectangle; values between
    /// are an elliptically-rounded rectangle. Optional keeps older Codable settings valid
    /// and lets an untouched ACR mask round-trip without app-private shape metadata.
    var cornerRadius: Double?

    var normalizedCornerRadius: Double {
        min(max(cornerRadius ?? 1, 0), 1)
    }

    var isStandardEllipse: Bool {
        normalizedCornerRadius >= 0.999999
    }

    /// True UV semi-axes, decoded from the oriented-corner box encoding.
    /// Components ≤ 0 mean the stored values don't describe a valid ellipse
    /// at this rotation (ACR renders nothing for these).
    func trueRadii(aspect: Double) -> (x: Double, y: Double) {
        guard aspect > 0 else { return (radiusX, radiusY) }
        let theta = rotation * .pi / 180
        let dx = radiusX * aspect
        let dy = radiusY
        let a = dx * cos(theta) + dy * sin(theta)
        let b = -dx * sin(theta) + dy * cos(theta)
        return (a / aspect, b)
    }

    /// Inverse of `trueRadii`: re-encode true UV semi-axes into the stored
    /// oriented-corner half-extents for the current rotation.
    mutating func setTrueRadii(x: Double, y: Double, aspect: Double) {
        guard aspect > 0 else { radiusX = x; radiusY = y; return }
        let theta = rotation * .pi / 180
        let ax = x * aspect
        let ay = y
        radiusX = (ax * cos(theta) - ay * sin(theta)) / aspect
        radiusY = ax * sin(theta) + ay * cos(theta)
    }

    /// Rigidly rotate the whole ellipse by `degrees` about `pivot` (normalized
    /// display UV, default the frame center) — the continuous analogue of
    /// `transformedForDisplay`, used to follow a crop STRAIGHTEN angle. A
    /// confirmed crop renders through the Metal crop viewport, which rotates
    /// sampling around the viewport (crop) centre, so the overlay (drawn through
    /// the un-rotated viewport) must bake the same rotation about that pivot.
    /// Rotation happens in aspect-corrected (pixel) space so the ellipse isn't
    /// sheared; the true semi-axes are preserved and re-encoded at the new angle.
    /// `aspect` is the display frame's pixel width/height. `degrees` uses the
    /// screen convention (positive = clockwise). Inverse: negate `degrees` (same pivot).
    func rotatedInDisplay(
        byDegrees degrees: Double,
        aspect: Double,
        around pivot: CGPoint = CGPoint(x: 0.5, y: 0.5)
    ) -> EllipseMaskGeometry {
        guard abs(degrees) > 1e-12 else { return self }
        let a = aspect > 0 ? aspect : 1
        let rad = degrees * .pi / 180
        let semi = trueRadii(aspect: a)   // rotation-invariant ellipse shape
        var result = self
        // Rotate the center about the pivot in aspect-corrected space.
        let dx = (centerX - pivot.x) * a
        let dy = centerY - pivot.y
        result.centerX = pivot.x + (dx * cos(rad) - dy * sin(rad)) / a
        result.centerY = pivot.y + (dx * sin(rad) + dy * cos(rad))
        result.rotation = rotation + degrees
        result.setTrueRadii(x: semi.x, y: semi.y, aspect: a)
        return result
    }

    /// Transform mask geometry from sensor (XMP) orientation to display
    /// orientation, mirroring `CameraRawCrop.transformedForDisplay`. The center
    /// point-maps like the crop corners. The true semi-axes are frame-relative
    /// fractions (x of width, y of height), so 90°-family orientations swap
    /// them directly; flips negate the rotation angle (reflection), and the
    /// ±90° of pure rotations is absorbed by the axis swap so the angle stays
    /// in ACR's canonical (−45°, 45°] range. `sensorAspect` is the un-oriented
    /// pixel width/height — needed to decode the oriented-corner box encoding.
    func transformedForDisplay(orientation: Int, sensorAspect: Double) -> EllipseMaskGeometry {
        let aspect = sensorAspect > 0 ? sensorAspect : 1
        var result = self
        var axes = trueRadii(aspect: aspect)
        let cx = centerX, cy = centerY
        switch orientation {
        case 2:  // flip horizontal
            result.centerX = 1 - cx
            result.rotation = -rotation
        case 3:  // rotate 180°
            result.centerX = 1 - cx
            result.centerY = 1 - cy
        case 4:  // flip vertical
            result.centerY = 1 - cy
            result.rotation = -rotation
        case 5:  // transpose
            result.centerX = cy
            result.centerY = cx
            result.rotation = -rotation
            axes = (axes.y, axes.x)
        case 6:  // rotate 90° CW
            result.centerX = 1 - cy
            result.centerY = cx
            axes = (axes.y, axes.x)
        case 7:  // transverse
            result.centerX = 1 - cy
            result.centerY = 1 - cx
            result.rotation = -rotation
            axes = (axes.y, axes.x)
        case 8:  // rotate 90° CCW
            result.centerX = cy
            result.centerY = 1 - cx
            axes = (axes.y, axes.x)
        default:
            return self  // O=1 or unknown
        }
        // A flipped boundary angle can land exactly on −45°, which ACR rejects
        // ((−45°, 45°] is the accepted range) — rotate a quarter turn into range.
        if result.rotation <= -45 {
            result.rotation += 90
            axes = (axes.y, axes.x)
        }
        let displayAspect = orientation >= 5 ? 1 / aspect : aspect
        result.setTrueRadii(x: axes.x, y: axes.y, aspect: displayAspect)
        return result
    }

    /// Inverse: transform mask geometry from display orientation back to the
    /// sensor (XMP) frame. `displayAspect` is the oriented pixel width/height
    /// (the frame the geometry currently lives in).
    func transformedForSensor(orientation: Int, displayAspect: Double) -> EllipseMaskGeometry {
        let inverse: Int
        switch orientation {
        case 6: inverse = 8  // inverse of 90° CW = 90° CCW
        case 8: inverse = 6  // inverse of 90° CCW = 90° CW
        default: inverse = orientation  // flips, 180°, transpose, transverse are self-inverse
        }
        return transformedForDisplay(orientation: inverse, sensorAspect: displayAspect)
    }
}

/// ACR-compatible linear gradient mask (`Mask/Gradient`). `start` is the 100%-coverage side
/// (`FullX`/`FullY`) and `end` is the 0%-coverage side (`ZeroX`/`ZeroY`), both in normalized
/// sensor UV [0, 1].
nonisolated struct LinearGradientMaskGeometry: Codable, Sendable, Equatable {
    var startX: Double = 0.5
    var startY: Double = 0.25
    var endX: Double = 0.5
    var endY: Double = 0.75

    func rotatedInDisplay(
        byDegrees degrees: Double,
        aspect: Double,
        around pivot: CGPoint = CGPoint(x: 0.5, y: 0.5)
    ) -> LinearGradientMaskGeometry {
        guard abs(degrees) > 1e-12 else { return self }
        let a = aspect > 0 ? aspect : 1
        let rad = degrees * .pi / 180
        let c = cos(rad)
        let s = sin(rad)
        func rotate(_ x: Double, _ y: Double) -> (Double, Double) {
            let dx = (x - pivot.x) * a
            let dy = y - pivot.y
            return (pivot.x + (dx * c - dy * s) / a, pivot.y + (dx * s + dy * c))
        }
        let p0 = rotate(startX, startY)
        let p1 = rotate(endX, endY)
        return LinearGradientMaskGeometry(startX: p0.0, startY: p0.1, endX: p1.0, endY: p1.1)
    }

    func transformedForDisplay(orientation: Int) -> LinearGradientMaskGeometry {
        guard orientation > 1 else { return self }
        let p0 = BrushMaskGeometry.mapPoint(x: startX, y: startY, orientation: orientation)
        let p1 = BrushMaskGeometry.mapPoint(x: endX, y: endY, orientation: orientation)
        return LinearGradientMaskGeometry(startX: p0.x, startY: p0.y, endX: p1.x, endY: p1.y)
    }

    func transformedForSensor(orientation: Int) -> LinearGradientMaskGeometry {
        let inverse: Int
        switch orientation {
        case 6: inverse = 8
        case 8: inverse = 6
        default: inverse = orientation
        }
        return transformedForDisplay(orientation: inverse)
    }
}

/// Perceptual (gamma-encoded 0...1) luminance-range gate that can constrain any mask layer.
/// Super-white linear values (> 1.0) map to perceptual 1.0, so `maxLuminance == 1.0` includes
/// HDR/highlight headroom without clipping it out.
nonisolated struct LuminanceRangeMask: Codable, Sendable, Equatable {
    var minLuminance: Double = 0.0
    var maxLuminance: Double = 1.0
    var featherLow: Double = 0.1
    var featherHigh: Double = 0.1
    /// Spatial blur/feather radius (0...1) applied to the luminance matte to soften high-contrast
    /// edges and grain independently of tonal smoothness (`featherLow`/`featherHigh`).
    var spatialFeather: Double = 0.0

    init(
        minLuminance: Double = 0.0,
        maxLuminance: Double = 1.0,
        featherLow: Double = 0.1,
        featherHigh: Double = 0.1,
        spatialFeather: Double = 0.0
    ) {
        self.minLuminance = minLuminance
        self.maxLuminance = maxLuminance
        self.featherLow = featherLow
        self.featherHigh = featherHigh
        self.spatialFeather = spatialFeather
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.minLuminance = try container.decodeIfPresent(Double.self, forKey: .minLuminance) ?? 0.0
        self.maxLuminance = try container.decodeIfPresent(Double.self, forKey: .maxLuminance) ?? 1.0
        self.featherLow = try container.decodeIfPresent(Double.self, forKey: .featherLow) ?? 0.1
        self.featherHigh = try container.decodeIfPresent(Double.self, forKey: .featherHigh) ?? 0.1
        self.spatialFeather = try container.decodeIfPresent(Double.self, forKey: .spatialFeather) ?? 0.0
    }

    var isFullRange: Bool {
        minLuminance <= 0.0001 && maxLuminance >= 0.9999
    }

    func clamped() -> LuminanceRangeMask {
        let lo = min(max(minLuminance, 0), 1)
        let hi = min(max(maxLuminance, lo), 1)
        return LuminanceRangeMask(
            minLuminance: lo,
            maxLuminance: hi,
            featherLow: min(max(featherLow, 0), 0.5),
            featherHigh: min(max(featherHigh, 0), 0.5),
            spatialFeather: min(max(spatialFeather, 0), 1)
        )
    }
}

/// One paint dab — a single stamped disc along a brush stroke. Coordinates are normalized UV
/// in the sensor (XMP) frame, matching ACR's `d x y` `Dabs` convention (values can slightly
/// exceed [0,1] at frame edges). `flow` and `hardness` are the brush settings in effect for
/// this dab (ACR's inline `f`/`h` records), so a stroke can vary them mid-drag.
nonisolated struct BrushDab: Codable, Sendable, Equatable {
    var x: Double
    var y: Double
    var flow: Double      // 0-1, ACR `f` record
    var hardness: Double  // 0-1, ACR `h` record (a.k.a. CenterWeight)
}

/// One brush stroke — a single mouse-down/up gesture, mirroring one ACR `Mask/Paint` sub-mask.
/// The dabs union together (or subtract, when `erase`) to form this stroke's contribution.
nonisolated struct BrushStroke: Codable, Sendable, Equatable {
    var dabs: [BrushDab]
    var radius: Double    // normalized brush radius, constant per stroke (ACR `Radius`)
    var density: Double   // 0-1 accumulated-opacity ceiling (ACR per-sub-mask `MaskValue`) — needs calibration
    var erase: Bool       // true = subtract this stroke from the accumulated mask

    init(dabs: [BrushDab] = [], radius: Double = 0.1, density: Double = 1.0, erase: Bool = false) {
        self.dabs = dabs
        self.radius = radius
        self.density = density
        self.erase = erase
    }
}

/// Freeform paint-mask geometry — a list of strokes (mirrors one ACR `Mask/Aggregate`'s
/// nested `Mask/Paint` sub-masks). A sibling of `EllipseMaskGeometry` on `MaskAdjustment`;
/// every existing per-mask adjustment (exposure, Anonymizer, Temp/Tint…) works on it
/// unchanged because they only ever see a resolved weight + rgb.
nonisolated struct BrushMaskGeometry: Codable, Sendable, Equatable {
    var strokes: [BrushStroke] = []
    var isEmpty: Bool { strokes.isEmpty }

    /// Point-maps every dab from the sensor (XMP) frame to the display frame under an EXIF
    /// orientation, mirroring `EllipseMaskGeometry.transformedForDisplay`'s center mapping.
    /// A dab is a pixel-space circle whose radius is long-edge-relative (invariant under the
    /// 90°-family axis swap), so only the position needs remapping — no aspect correction, and
    /// `radius`/`density`/flow/hardness are untouched.
    func transformedForDisplay(orientation: Int) -> BrushMaskGeometry {
        guard orientation > 1 else { return self }
        var result = self
        result.strokes = strokes.map { stroke in
            var s = stroke
            s.dabs = stroke.dabs.map { dab in
                var d = dab
                let mapped = Self.mapPoint(x: dab.x, y: dab.y, orientation: orientation)
                d.x = mapped.x
                d.y = mapped.y
                return d
            }
            return s
        }
        return result
    }

    /// Inverse of `transformedForDisplay` — maps dabs from the display frame back to the sensor
    /// (XMP) frame for writing. Only the ±90° rotations aren't self-inverse.
    func transformedForSensor(orientation: Int) -> BrushMaskGeometry {
        let inverse: Int
        switch orientation {
        case 6: inverse = 8
        case 8: inverse = 6
        default: inverse = orientation
        }
        return transformedForDisplay(orientation: inverse)
    }

    /// UV point mapping for each EXIF orientation, identical to the center mapping in
    /// `EllipseMaskGeometry.transformedForDisplay`. Normalized UV, so the 90°-family swap is a
    /// direct x/y exchange (no aspect term).
    static func mapPoint(x: Double, y: Double, orientation: Int) -> (x: Double, y: Double) {
        switch orientation {
        case 2: return (1 - x, y)          // flip horizontal
        case 3: return (1 - x, 1 - y)      // rotate 180°
        case 4: return (x, 1 - y)          // flip vertical
        case 5: return (y, x)              // transpose
        case 6: return (1 - y, x)          // rotate 90° CW
        case 7: return (1 - y, 1 - x)      // transverse
        case 8: return (y, 1 - x)          // rotate 90° CCW
        default: return (x, y)             // O=1 or unknown
        }
    }
}

/// Which photographic target an AI mask selects. One-click targets (`subject`, `sky`, `background`)
/// generate immediately without a click; interactive targets (`object`, `person`) prompt on the photo.
nonisolated enum AIMaskTarget: String, Codable, CaseIterable, Sendable, Equatable {
    case automatic
    case subject
    case background
    case sky
    case face
    case person
    case object

    var title: String {
        switch self {
        case .automatic: return String(localized: "Auto")
        case .subject: return String(localized: "Subject")
        case .background: return String(localized: "Background")
        case .sky: return String(localized: "Sky")
        case .face: return String(localized: "Face")
        case .person: return String(localized: "Person")
        case .object: return String(localized: "Object")
        }
    }

    var isOneClick: Bool {
        switch self {
        case .subject, .background, .sky: return true
        case .automatic, .face, .person, .object: return false
        }
    }

    /// One-click photo-editor mask actions (no canvas click required).
    static var oneClickCases: [AIMaskTarget] { [.subject, .sky, .background] }

    /// Interactive canvas selection targets (click or drag a box).
    static var interactiveCases: [AIMaskTarget] { [.object, .person] }

    /// Legacy compatibility list of interactive targets.
    static var selectableCases: [AIMaskTarget] { [.automatic, .person, .object] }
}

/// Which of SAM 2.1's three nested proposals an AI mask uses. SAM answers each prompt with a
/// part, a larger part and the whole; Auto keeps the one the model scores highest, which for a
/// lone click is often a part. Small/Medium/Large pick by area. Vision ignores it.
nonisolated enum AIMaskSelectionSize: String, Codable, CaseIterable, Sendable, Equatable {
    case automatic = "auto"
    case small
    case medium
    case large

    var title: String {
        switch self {
        case .automatic: return String(localized: "Auto")
        case .small: return String(localized: "Small")
        case .medium: return String(localized: "Medium")
        case .large: return String(localized: "Large")
        }
    }

    /// Index into SAM's candidates sorted by area, or nil for the best-scoring one.
    var candidateRank: Int? {
        switch self {
        case .automatic: return nil
        case .small: return 0
        case .medium: return 1
        case .large: return 2
        }
    }
}

/// One click that shaped an AI mask: top-left normalized, in the frame of the mask's PNG
/// (`AIMaskGeometry.sourceOrientation`). Positive points add to the selection, negative ones
/// exclude. Masks are regenerated from the full ordered list, so the list is the mask's recipe.
nonisolated struct AIMaskPromptPoint: Codable, Sendable, Hashable {
    var x: Double
    var y: Double
    var isPositive: Bool

    /// Upper bound for persisted and replayed points; a hand-edited sidecar cannot balloon it.
    static let maximumCount = 64

    /// Re-expresses the point in another display orientation of the same photo, via the sensor
    /// frame (display = map(sensor, orientation), and only 6/8 are not self-inverse).
    func mapped(fromOrientation source: Int, toOrientation target: Int) -> AIMaskPromptPoint {
        guard source != target else { return self }
        let inverse = source == 6 ? 8 : source == 8 ? 6 : source
        let sensor = BrushMaskGeometry.mapPoint(x: x, y: y, orientation: inverse)
        let display = BrushMaskGeometry.mapPoint(x: sensor.x, y: sensor.y, orientation: target)
        return AIMaskPromptPoint(x: display.x, y: display.y, isPositive: isPositive)
    }

    /// Compact XMP form: `+x,y;-x,y` with six decimals, in click order.
    static func encode(_ points: [AIMaskPromptPoint]) -> String {
        points.prefix(maximumCount).map { point in
            (point.isPositive ? "+" : "-") + String(format: "%.6f,%.6f", point.x, point.y)
        }.joined(separator: ";")
    }

    /// Lenient inverse of `encode`: malformed entries are dropped, coordinates are clamped to the
    /// unit square, and an empty or all-invalid value yields nil (the mask has no recipe).
    static func decode(_ value: String) -> [AIMaskPromptPoint]? {
        var points: [AIMaskPromptPoint] = []
        for entry in value.split(separator: ";").prefix(maximumCount) {
            let trimmed = entry.trimmingCharacters(in: .whitespaces)
            guard let sign = trimmed.first, sign == "+" || sign == "-" else { continue }
            let parts = trimmed.dropFirst().split(separator: ",")
            guard parts.count == 2,
                  let x = Double(parts[0]), let y = Double(parts[1]),
                  x.isFinite, y.isFinite else { continue }
            points.append(AIMaskPromptPoint(
                x: min(max(x, 0), 1),
                y: min(max(y, 0), 1),
                isPositive: sign == "+"
            ))
        }
        return points.isEmpty ? nil : points
    }
}

/// A user-drawn bounding box that prompted an interactive AI mask (top-left normalized, in the
/// frame of `AIMaskGeometry.sourceOrientation`). Runtime-agnostic for cross-platform XMP portability.
nonisolated struct AIMaskPromptBox: Codable, Sendable, Hashable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    init(x: Double, y: Double, width: Double, height: Double) {
        let minX = min(max(x, 0), 1)
        let minY = min(max(y, 0), 1)
        let maxX = min(max(x + width, minX), 1)
        let maxY = min(max(y + height, minY), 1)
        self.x = minX
        self.y = minY
        self.width = maxX - minX
        self.height = maxY - minY
    }

    init?(rect: CGRect) {
        let clamped = rect.standardized.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard clamped.width > 1e-4, clamped.height > 1e-4 else { return nil }
        self.init(
            x: Double(clamped.minX),
            y: Double(clamped.minY),
            width: Double(clamped.width),
            height: Double(clamped.height)
        )
    }

    var rect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }

    func mapped(fromOrientation source: Int, toOrientation target: Int) -> AIMaskPromptBox {
        guard source != target else { return self }
        let p1 = AIMaskPromptPoint(x: x, y: y, isPositive: true)
            .mapped(fromOrientation: source, toOrientation: target)
        let p2 = AIMaskPromptPoint(x: x + width, y: y + height, isPositive: true)
            .mapped(fromOrientation: source, toOrientation: target)
        let minX = min(p1.x, p2.x)
        let minY = min(p1.y, p2.y)
        return AIMaskPromptBox(
            x: minX,
            y: minY,
            width: max(p1.x, p2.x) - minX,
            height: max(p1.y, p2.y) - minY
        )
    }

    /// Compact XMP form: `x,y,w,h` with six decimals.
    func encoded() -> String {
        String(format: "%.6f,%.6f,%.6f,%.6f", x, y, width, height)
    }

    static func decode(_ value: String) -> AIMaskPromptBox? {
        let parts = value.trimmingCharacters(in: .whitespaces).split(separator: ",")
        guard parts.count == 4,
              let x = Double(parts[0]), let y = Double(parts[1]),
              let w = Double(parts[2]), let h = Double(parts[3]),
              x.isFinite, y.isFinite, w.isFinite, h.isFinite,
              w > 1e-4, h > 1e-4
        else { return nil }
        return AIMaskPromptBox(x: x, y: y, width: w, height: h)
    }
}

/// Photo Agent's persisted result from AI mask selection. The mask PNG is a compact,
/// resolution-independent alpha source: the render pipeline scales it to the current
/// preview/export resolution. It is intentionally Photo Agent-only; ACR has no fallback mask for
/// this layer and may ignore the custom correction entirely.
///
/// `sourceOrientation` records the display orientation in which the matte was authored.
/// `displayOrientation` is rewritten only on the transient render copy so a later in-app image
/// rotation carries the selected subject with the photo without rewriting the stored PNG.
nonisolated struct AIMaskGeometry: Codable, Sendable, Equatable {
    var width: Int
    var height: Int
    var pngData: Data
    var sourceOrientation: Int = 1
    var displayOrientation: Int = 1
    /// The target used to create this matte. Optional for backward compatibility with AI
    /// masks written before target selection was exposed; absence means Auto.
    var target: AIMaskTarget? = nil
    /// Non-destructive levels applied to the confidence matte. Optional endpoints preserve
    /// byte-for-byte rendering for masks written before refinement controls existed.
    var blackPoint: Double? = nil
    var whitePoint: Double? = nil
    /// Gaussian radius as a fraction of the mask's long edge. This makes the apparent softness
    /// stable between the compact stored PNG, the editor preview, and a full-resolution export.
    var blurRadius: Double? = nil
    /// The clicks that produced the matte, in the PNG's frame. Nil for masks made before points
    /// were recorded or for one-click / box-only masks.
    var promptPoints: [AIMaskPromptPoint]? = nil
    /// Optional user-drawn box prompt, in the PNG's frame.
    var promptBox: AIMaskPromptBox? = nil
    /// The SAM proposal the matte was built from; absence means Auto.
    var selectionSize: AIMaskSelectionSize? = nil

    var resolvedTarget: AIMaskTarget { target ?? .automatic }
    var resolvedSelectionSize: AIMaskSelectionSize { selectionSize ?? .automatic }

    /// Whether Add/Subtract can replay this mask's recipe with another point.
    var canRefineWithPoints: Bool {
        promptPoints?.first?.isPositive == true || promptBox != nil
    }

    /// The recorded points re-expressed in the photo's current display orientation, which is the
    /// frame a new click and a regenerated matte use.
    func promptPoints(inDisplayOrientation orientation: Int) -> [AIMaskPromptPoint] {
        (promptPoints ?? []).map {
            $0.mapped(fromOrientation: sourceOrientation, toOrientation: orientation)
        }
    }

    func promptBox(inDisplayOrientation orientation: Int) -> AIMaskPromptBox? {
        promptBox?.mapped(fromOrientation: sourceOrientation, toOrientation: orientation)
    }
    var resolvedBlackPoint: Double {
        guard let blackPoint, blackPoint.isFinite else { return 0 }
        return min(max(blackPoint, 0), 0.99)
    }
    var resolvedWhitePoint: Double {
        guard let whitePoint, whitePoint.isFinite else { return 1 }
        return min(max(whitePoint, 0.01), 1)
    }
    var resolvedBlurRadius: Double {
        guard let blurRadius, blurRadius.isFinite else { return 0 }
        return min(max(blurRadius, 0), 0.02)
    }
    var hasRefinements: Bool {
        resolvedBlackPoint > 0.000001
            || resolvedWhitePoint < 0.999999
            || resolvedBlurRadius > 0.000001
    }

    var isValid: Bool {
        width > 0 && height > 0 && !pngData.isEmpty
    }

    func transformedForDisplay(orientation: Int) -> AIMaskGeometry {
        var result = self
        result.displayOrientation = orientation
        return result
    }
}

nonisolated enum WatermarkDimension: String, Codable, Sendable {
    case width, height
}

nonisolated enum WatermarkSizeUnit: String, Codable, Sendable {
    case pixel, percent
}

nonisolated enum WatermarkMarginUnit: String, Codable, Sendable {
    case pixel, percent
}

/// Position + sizing for one watermark layer instance. `centerX`/`centerY` are the
/// watermark's own anchor point (its rendered center), normalized UV in the sensor (XMP)
/// frame — same convention as `EllipseMaskGeometry`'s center. Size and margin are each
/// independently expressed as either an absolute pixel value or a percentage (of the
/// relevant image dimension); the watermark's own aspect ratio determines whichever
/// dimension isn't explicitly constrained. Unlike the ellipse/brush masks there is no
/// rotation or feather — a watermark is a rigid rectangle with a hard edge.
nonisolated struct WatermarkGeometry: Codable, Sendable, Equatable {
    var centerX: Double = 1.0
    var centerY: Double = 1.0
    var sizeDimension: WatermarkDimension = .width
    var sizeUnit: WatermarkSizeUnit = .percent
    var sizeValue: Double = 20.0
    var marginUnit: WatermarkMarginUnit = .percent
    var marginValue: Double = 10.0

    /// Point-maps the center from sensor (XMP) frame to display frame under an EXIF
    /// orientation, mirroring `BrushMaskGeometry.transformedForDisplay`'s dab mapping — a
    /// watermark has no shape to reorient, so only its anchor point moves.
    func transformedForDisplay(orientation: Int) -> WatermarkGeometry {
        guard orientation > 1 else { return self }
        var result = self
        let mapped = Self.mapPoint(x: centerX, y: centerY, orientation: orientation)
        result.centerX = mapped.x
        result.centerY = mapped.y
        return result
    }

    /// Inverse of `transformedForDisplay`.
    func transformedForSensor(orientation: Int) -> WatermarkGeometry {
        let inverse: Int
        switch orientation {
        case 6: inverse = 8
        case 8: inverse = 6
        default: inverse = orientation
        }
        return transformedForDisplay(orientation: inverse)
    }

    /// Rigidly rotate the anchor point by `degrees` about `pivot` (default the frame center),
    /// to follow a crop STRAIGHTEN angle — mirrors `EllipseMaskGeometry.rotatedInDisplay`'s
    /// center rotation. `aspect` is the display frame's pixel width/height.
    func rotatedInDisplay(
        byDegrees degrees: Double,
        aspect: Double,
        around pivot: CGPoint = CGPoint(x: 0.5, y: 0.5)
    ) -> WatermarkGeometry {
        guard abs(degrees) > 1e-12 else { return self }
        let a = aspect > 0 ? aspect : 1
        let rad = degrees * .pi / 180
        var result = self
        let dx = (centerX - pivot.x) * a
        let dy = centerY - pivot.y
        result.centerX = pivot.x + (dx * cos(rad) - dy * sin(rad)) / a
        result.centerY = pivot.y + (dx * sin(rad) + dy * cos(rad))
        return result
    }

    /// UV point mapping for each EXIF orientation, identical to `BrushMaskGeometry`'s.
    private static func mapPoint(x: Double, y: Double, orientation: Int) -> (x: Double, y: Double) {
        switch orientation {
        case 2: return (1 - x, y)
        case 3: return (1 - x, 1 - y)
        case 4: return (x, 1 - y)
        case 5: return (y, x)
        case 6: return (1 - y, x)
        case 7: return (1 - y, 1 - x)
        case 8: return (y, 1 - x)
        default: return (x, y)
        }
    }

    /// The watermark's rendered half-width/half-height in normalized UV (display frame),
    /// resolved from `sizeDimension`/`sizeUnit`/`sizeValue` plus the source asset's own
    /// aspect ratio (asset pixel width / pixel height). Shared by the CPU-side drag-clamp
    /// math and the GPU param upload, so the two never disagree about where the
    /// watermark's edges actually are.
    func renderedHalfExtentUV(assetAspect: Double, imageWidth: Double, imageHeight: Double) -> (halfWidthUV: Double, halfHeightUV: Double) {
        guard imageWidth > 0, imageHeight > 0, assetAspect > 0 else { return (0, 0) }
        let widthPixels: Double
        let heightPixels: Double
        switch (sizeDimension, sizeUnit) {
        case (.width, .pixel):
            widthPixels = max(sizeValue, 0)
            heightPixels = widthPixels / assetAspect
        case (.width, .percent):
            widthPixels = imageWidth * max(sizeValue, 0) / 100
            heightPixels = widthPixels / assetAspect
        case (.height, .pixel):
            heightPixels = max(sizeValue, 0)
            widthPixels = heightPixels * assetAspect
        case (.height, .percent):
            heightPixels = imageHeight * max(sizeValue, 0) / 100
            widthPixels = heightPixels * assetAspect
        }
        return (widthPixels / imageWidth / 2, heightPixels / imageHeight / 2)
    }

    /// The margin inset in normalized UV, independently on each axis (a percent margin is a
    /// percentage of that axis's own image dimension, matching how crop insets work).
    func marginInsetUV(imageWidth: Double, imageHeight: Double) -> (x: Double, y: Double) {
        guard imageWidth > 0, imageHeight > 0 else { return (0, 0) }
        switch marginUnit {
        case .pixel:
            return (max(marginValue, 0) / imageWidth, max(marginValue, 0) / imageHeight)
        case .percent:
            let fraction = max(marginValue, 0) / 100
            return (fraction, fraction)
        }
    }

    /// The UV-space rectangle the center may occupy without the watermark crossing the
    /// margin-inset boundary on any edge. Degenerates to the single center point
    /// (0.5, 0.5) if the margin + half-extent leave no room.
    func safeAreaRect(assetAspect: Double, imageWidth: Double, imageHeight: Double) -> (minX: Double, maxX: Double, minY: Double, maxY: Double) {
        let half = renderedHalfExtentUV(assetAspect: assetAspect, imageWidth: imageWidth, imageHeight: imageHeight)
        let margin = marginInsetUV(imageWidth: imageWidth, imageHeight: imageHeight)
        var minX = margin.x + half.halfWidthUV
        var maxX = 1 - margin.x - half.halfWidthUV
        var minY = margin.y + half.halfHeightUV
        var maxY = 1 - margin.y - half.halfHeightUV
        if minX > maxX { minX = 0.5; maxX = 0.5 }
        if minY > maxY { minY = 0.5; maxY = 0.5 }
        return (minX, maxX, minY, maxY)
    }

    /// Valid size range per unit — shared by the edit-view slider and the library's
    /// default-placement field so a converted or typed value never leaves the slider's range.
    static func sizeRange(for unit: WatermarkSizeUnit) -> ClosedRange<Double> {
        switch unit {
        case .percent: return 1...100
        case .pixel: return 8...4000
        }
    }

    /// Valid margin range per unit (see `sizeRange(for:)`).
    static func marginRange(for unit: WatermarkMarginUnit) -> ClosedRange<Double> {
        switch unit {
        case .percent: return 0...45
        case .pixel: return 0...2000
        }
    }

    /// Stand-in frame (a 24 MP 3:2 image) for converting units where no real image exists,
    /// i.e. a library asset's default placement.
    static let nominalReferenceImageSize = (width: 6000.0, height: 4000.0)

    /// Re-expresses the size in `unit`, keeping the same rendered size against an image of
    /// `imageWidth` × `imageHeight`, then clamps to `sizeRange(for:)`. Switching the unit used
    /// to keep the bare number (20% → 20px), shrinking the watermark to a speck.
    func convertingSizeUnit(to unit: WatermarkSizeUnit, imageWidth: Double, imageHeight: Double) -> WatermarkGeometry {
        guard unit != sizeUnit else { return self }
        var result = self
        result.sizeUnit = unit
        let length = sizeDimension == .width ? imageWidth : imageHeight
        if length > 0 {
            result.sizeValue = unit == .pixel ? sizeValue / 100 * length : sizeValue / length * 100
        }
        let range = Self.sizeRange(for: unit)
        result.sizeValue = min(max(result.sizeValue.rounded(), range.lowerBound), range.upperBound)
        return result
    }

    /// Margin counterpart of `convertingSizeUnit`. A pixel margin is uniform while a percent
    /// margin scales per axis, so the conversion is exact on the image's shorter edge.
    func convertingMarginUnit(to unit: WatermarkMarginUnit, imageWidth: Double, imageHeight: Double) -> WatermarkGeometry {
        guard unit != marginUnit else { return self }
        var result = self
        result.marginUnit = unit
        let length = min(imageWidth, imageHeight)
        if length > 0 {
            result.marginValue = unit == .pixel ? marginValue / 100 * length : marginValue / length * 100
        }
        let range = Self.marginRange(for: unit)
        result.marginValue = min(max(result.marginValue.rounded(), range.lowerBound), range.upperBound)
        return result
    }

    /// Clamp `centerX`/`centerY` into `safeAreaRect`, returning a corrected copy.
    func clamped(assetAspect: Double, imageWidth: Double, imageHeight: Double) -> WatermarkGeometry {
        let rect = safeAreaRect(assetAspect: assetAspect, imageWidth: imageWidth, imageHeight: imageHeight)
        var result = self
        result.centerX = min(max(centerX, rect.minX), rect.maxX)
        result.centerY = min(max(centerY, rect.minY), rect.maxY)
        return result
    }

    /// The UV-space rectangle the watermark's own rendered EDGE may not cross — i.e. the
    /// margin inset directly from the image edges, independent of the watermark's own size.
    /// This is what the edit-view overlay draws as the dashed margin boundary: unlike
    /// `safeAreaRect` (where the CENTER may travel, which sits margin+half-extent inside the
    /// image), this rect's boundary IS where the watermark's visible border sits when pushed
    /// as close to the image edge as the margin allows.
    func marginBoundaryRect(imageWidth: Double, imageHeight: Double) -> (minX: Double, maxX: Double, minY: Double, maxY: Double) {
        let margin = marginInsetUV(imageWidth: imageWidth, imageHeight: imageHeight)
        return (margin.x, 1 - margin.x, margin.y, 1 - margin.y)
    }
}

/// A verbatim-preserved Camera Raw mask value node — a Codable/Sendable mirror of the subset of
/// `XMPValue` shapes an unparseable `crs` correction can contain (simple, rdf:Seq of strings,
/// single struct, or rdf:Bag/Seq of structs). Kept model-side (no SwiftExif dependency) so the
/// preserved data survives through the model; converted back to `XMPValue` at the write boundary.
nonisolated indirect enum PreservedXMPNode: Codable, Sendable, Equatable {
    case string(String)
    case strings([String])
    case structure([String: PreservedXMPNode])
    case items([[String: PreservedXMPNode]])
}

/// A Camera Raw `MaskGroupBasedCorrections` entry this app can't model or edit — an ACR
/// erase-brush `MaskBrushTable` blob, or any future Adobe mask type. Its full nested field set
/// is kept verbatim (keys are namespace-prefixed, as parsed) so a develop save re-emits it
/// byte-for-byte instead of silently dropping it. Without this, the next `replaceCameraRawBlock`
/// crs-block rewrite would delete it permanently — a real data-loss bug for files edited with an
/// ACR erase brush. Per-image (bound to specific pixels): excluded from paste/merge like as-shot WB.
nonisolated struct PreservedMaskCorrection: Codable, Sendable, Equatable {
    var fields: [String: PreservedXMPNode]
}

/// One reorderable full-frame color-transform node can either evaluate an imported 3D LUT or
/// perform a linear RGB color-space transform. The node type is shared because both operations
/// have identical ordering, opacity, persistence, and GPU-resource semantics.
nonisolated enum ColorTransformMode: String, Codable, CaseIterable, Sendable, Equatable, Hashable {
    case lut
    case cst

    var title: String {
        switch self {
        case .lut: return "LUT"
        case .cst: return "CST"
        }
    }
}

/// Linear RGB spaces supported by the first CST implementation. The editor pipeline's working
/// space is extended-linear sRGB, so keeping transfer functions linear avoids silently applying
/// an extra display gamma in the middle of the layer chain.
nonisolated enum ColorTransformSpace: String, Codable, CaseIterable, Sendable, Equatable, Hashable {
    case linearSRGB
    case linearDisplayP3
    case linearRec2020
    case linearAdobeRGB

    var title: String {
        switch self {
        case .linearSRGB: return String(localized: "Linear sRGB")
        case .linearDisplayP3: return String(localized: "Linear Display P3")
        case .linearRec2020: return String(localized: "Linear Rec. 2020")
        case .linearAdobeRGB: return String(localized: "Linear Adobe RGB")
        }
    }

    /// Compact value mirrored into the GPU mask slot for CST evaluation.
    var gpuIndex: UInt32 {
        switch self {
        case .linearSRGB: return 0
        case .linearDisplayP3: return 1
        case .linearRec2020: return 2
        case .linearAdobeRGB: return 3
        }
    }
}

nonisolated struct ColorTransformSettings: Codable, Sendable, Equatable {
    var mode: ColorTransformMode = .lut
    var lutName: String?
    /// Original UTF-8 `.cube` file. Keeping the source payload makes XMP/JSON persistence
    /// lossless and lets the GPU upload resample once to its fixed working cube size.
    var lutData: Data?
    var inputSpace: ColorTransformSpace = .linearSRGB
    var outputSpace: ColorTransformSpace = .linearDisplayP3

    var hasLUT: Bool { lutData?.isEmpty == false }
}

nonisolated struct MaskAdjustment: Codable, Sendable, Equatable, Identifiable {
    var id: UUID = UUID()
    var name: String = "Mask 1"
    var enabled: Bool = true
    var inverted: Bool = false
    var amount: Double = 1.0
    var geometry: EllipseMaskGeometry = EllipseMaskGeometry()
    /// App-private full-frame adjustment marker. Secondary Global layers deliberately reuse the
    /// local-adjustment payload and layer-order machinery, but bypass mask geometry in Photo
    /// Agent's renderer. Optional preserves synthesized-Codable compatibility with older JSON.
    /// XMP also carries this as `aaphoto:FullFrame`; the oversized ellipse remains an ACR
    /// fallback if another editor strips the app-private field.
    var fullFrame: Bool?
    /// Specialized full-frame color-transform payload. It shares this adjustment container so
    /// existing UUID ordering, enable/opacity behavior, templates, and ACR fallback persistence
    /// all continue to work without a parallel layer-chain implementation.
    var colorTransform: ColorTransformSettings?
    /// When non-nil, this is a freeform paint mask (or brush refinement layered on top of
    /// `aiMask`).
    var brush: BrushMaskGeometry?
    /// When non-nil, the correction uses a Photo Agent AI-selected raster matte. Optional
    /// `brush` strokes may refine the AI matte on the same alpha slice.
    var aiMask: AIMaskGeometry?
    /// When non-nil, this is an ACR-compatible linear gradient (`Mask/Gradient`).
    var linearGradient: LinearGradientMaskGeometry?
    /// Optional perceptual luminance-range gate multiplying the mask's spatial coverage.
    var luminanceRange: LuminanceRangeMask?
    /// Resolve-style linked mask reference: inherits spatial mask shape (ellipse, gradient,
    /// brush, or AI matte) from another mask in `localAdjustments` while keeping independent
    /// invert, luminance range, opacity, and color/tonal adjustments.
    var linkedMaskID: UUID?

    var exposure: Double?
    var contrast: Int?
    var highlights: Int?
    var shadows: Int?
    var whites: Int?
    var blacks: Int?
    var saturation: Int?
    var vibrance: Int?
    var temperature: Double?
    var tint: Double?
    var dehaze: Int?
    var anonymizer: AnonymizerSettings?

    var hasAdjustments: Bool {
        exposure != nil || contrast != nil || highlights != nil
            || shadows != nil || whites != nil || blacks != nil
            || saturation != nil || vibrance != nil
            || temperature != nil || tint != nil || dehaze != nil
            || colorTransform != nil
            || (anonymizer?.isEmpty == false)
    }

    /// Resets all tonal, color, and anonymizer adjustments while keeping mask geometry,
    /// strokes, inversion, luminance range, and link target intact.
    mutating func resetAdjustments() {
        exposure = nil
        contrast = nil
        highlights = nil
        shadows = nil
        whites = nil
        blacks = nil
        saturation = nil
        vibrance = nil
        temperature = nil
        tint = nil
        dehaze = nil
        anonymizer = nil
    }

    /// Resolves `linkedMaskID` to the upstream source mask supplying spatial shape, guarding
    /// against self-links and cycles. Returns `self` when unlinked or when the target is absent.
    func resolvedMaskShape(in masks: [MaskAdjustment]) -> MaskAdjustment {
        guard let targetID = linkedMaskID, targetID != id else { return self }
        var visited: Set<UUID> = [id]
        var currentID = targetID
        while visited.insert(currentID).inserted,
              let candidate = masks.first(where: { $0.id == currentID }) {
            if let nextID = candidate.linkedMaskID, nextID != candidate.id {
                currentID = nextID
            } else {
                return candidate
            }
        }
        return self
    }

    var isFullFrame: Bool { fullFrame == true || colorTransform != nil }

    func transformedForDisplay(orientation: Int, sensorAspect: Double) -> MaskAdjustment {
        var result = self
        result.geometry = geometry.transformedForDisplay(orientation: orientation, sensorAspect: sensorAspect)
        if let linearGradient {
            result.linearGradient = linearGradient.transformedForDisplay(orientation: orientation)
        }
        if let brush {
            result.brush = brush.transformedForDisplay(orientation: orientation)
        }
        if let aiMask {
            result.aiMask = aiMask.transformedForDisplay(orientation: orientation)
        }
        return result
    }

    func transformedForSensor(orientation: Int, displayAspect: Double) -> MaskAdjustment {
        var result = self
        result.geometry = geometry.transformedForSensor(orientation: orientation, displayAspect: displayAspect)
        if let linearGradient {
            result.linearGradient = linearGradient.transformedForSensor(orientation: orientation)
        }
        if let brush {
            result.brush = brush.transformedForSensor(orientation: orientation)
        }
        return result
    }

    /// The layer kind for icon/affordance purposes. Rounded rectangles deliberately remain
    /// backed by ACR's circular-gradient geometry so ACR can render an ellipse fallback.
    var layerKind: LayerKind {
        if colorTransform != nil { return .colorTransform }
        if isFullFrame { return .secondaryGlobal }
        if aiMask != nil { return .aiMask }
        if brush != nil { return .brushMask }
        if linearGradient != nil { return .linearGradient }
        return geometry.isStandardEllipse ? .ellipseMask : .rectangleMask
    }
}

/// One watermark layer instance — references a named PNG in the reusable Watermark
/// library (`WatermarkStore`) by `libraryAssetID` and carries only positioning, sizing,
/// and opacity. Deliberately has no color/tonal fields (unlike `MaskAdjustment`) since a
/// watermark layer has no color controls.
nonisolated struct WatermarkLayer: Codable, Sendable, Equatable, Identifiable {
    var id: UUID = UUID()
    var name: String = "Watermark 1"
    var enabled: Bool = true
    var libraryAssetID: UUID
    var geometry: WatermarkGeometry = WatermarkGeometry()
    var opacity: Double = 1.0

    var layerKind: LayerKind { .watermark }

    func transformedForDisplay(orientation: Int) -> WatermarkLayer {
        var result = self
        result.geometry = geometry.transformedForDisplay(orientation: orientation)
        return result
    }

    func transformedForSensor(orientation: Int) -> WatermarkLayer {
        var result = self
        result.geometry = geometry.transformedForSensor(orientation: orientation)
        return result
    }
}

/// Visual classification of an editing layer, used to pick an icon in the layer strip.
/// Extend with new cases as mask geometry types are added — keep it the single source
/// of truth for layer→icon mapping so new kinds don't require touching the UI call sites.
nonisolated enum LayerKind: Sendable, Equatable, Hashable {
    case global
    case secondaryGlobal
    case colorTransform
    case ellipseMask
    case rectangleMask
    case linearGradient
    case brushMask
    case aiMask
    case watermark

    /// SF Symbol name representing this layer kind.
    var systemImage: String {
        switch self {
        case .global:        return "circle.lefthalf.filled"
        case .secondaryGlobal: return "circle.fill"
        case .colorTransform: return "cube.transparent"
        case .ellipseMask:   return "circle.dashed"
        case .rectangleMask: return "rectangle.dashed"
        case .linearGradient: return "rectangle.tophalf.filled"
        case .brushMask:     return "paintbrush.pointed"
        case .aiMask:        return "viewfinder"
        case .watermark:     return "seal"
        }
    }
}

/// A stable reference to a node in the editing layer chain. `.global` is the single
/// global-adjustment node; `.mask` points at a `MaskAdjustment` by its UUID (stable across
/// reordering, unlike an array index); `.watermark` points at a `WatermarkLayer` the same
/// way. Encoded as a compact string for clean JSON sidecars: `"global"`, `"mask:<uuid>"`,
/// or `"watermark:<uuid>"`.
nonisolated enum LayerRef: Sendable, Equatable, Hashable, Codable {
    case global
    case mask(UUID)
    case watermark(UUID)

    /// Parses the compact string token grammar shared by the `Codable` conformance below
    /// and the XMP `aaphoto:LayerOrder` dict-based parser (`IPTCMetadataParsing`).
    init?(token: String) {
        if token == "global" {
            self = .global
        } else if token.hasPrefix("mask:"), let uuid = UUID(uuidString: String(token.dropFirst(5))) {
            self = .mask(uuid)
        } else if token.hasPrefix("watermark:"), let uuid = UUID(uuidString: String(token.dropFirst(10))) {
            self = .watermark(uuid)
        } else {
            return nil
        }
    }

    var token: String {
        switch self {
        case .global:             return "global"
        case .mask(let id):       return "mask:\(id.uuidString)"
        case .watermark(let id):  return "watermark:\(id.uuidString)"
        }
    }

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        guard let ref = LayerRef(token: raw) else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "Unrecognized LayerRef \"\(raw)\""))
        }
        self = ref
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(token)
    }
}

nonisolated struct HSLColorAdjustment: Codable, Sendable, Equatable {
    var saturation: Int?    // -100..+100
    var luminance: Int?     // -100..+100 ("Density" in UI)
    var hueShift: Int?      // -25..+25 (maps to ±7.5°)

    nonisolated var isEmpty: Bool {
        (saturation ?? 0) == 0 && (luminance ?? 0) == 0 && (hueShift ?? 0) == 0
    }
}

nonisolated struct HSLAdjustments: Codable, Sendable, Equatable {
    var red: HSLColorAdjustment?
    var yellow: HSLColorAdjustment?
    var green: HSLColorAdjustment?
    var cyan: HSLColorAdjustment?
    var blue: HSLColorAdjustment?
    var magenta: HSLColorAdjustment?
    var skinTone: HSLColorAdjustment?

    nonisolated var isEmpty: Bool {
        (red?.isEmpty ?? true) && (yellow?.isEmpty ?? true)
            && (green?.isEmpty ?? true) && (cyan?.isEmpty ?? true)
            && (blue?.isEmpty ?? true) && (magenta?.isEmpty ?? true)
            && (skinTone?.isEmpty ?? true)
    }
}

/// Redact Anonymizer settings (random distortion → Gaussian blur → mosaic, optional Frosted
/// Glass finish, or a hard "Black Out") — not an ACR/Lightroom concept, persisted as an
/// app-private XMP extension. Mirrors the Redact Anonymizer plugin's still-image (Photoshop)
/// parameter set; pixel values are at a 1080p short-side reference (see `RedactParameters`).
///
/// `seed` marks a Redact-era anonymizer: when it is set the Redact fields are authoritative
/// (nil fields take Redact's defaults). Without it, the anonymizer is a legacy single-strength
/// edit (`amount`, 0...100) that renders through `RedactParameters(legacyAmount:)`. `amount`
/// is still written to XMP for Redact-era settings as a compatible strength, so versions that
/// only know `AnonymizerAmount` keep redacting; it is ignored on read once `seed` is present.
nonisolated struct AnonymizerSettings: Codable, Sendable, Equatable {
    var amount: Double?
    var blackOut: Bool?
    var seed: Int?
    var distortionEnabled: Bool?
    var blurEnabled: Bool?
    var mosaicEnabled: Bool?
    var distortionAmount: Double?
    var distortionScale: Double?
    var blurRadius: Double?
    var mosaicSize: Double?
    var mosaicShape: AnonymizerMosaicShape?
    var cellNoise: Double?
    var colorNoise: Double?
    var desaturate: Double?
    var blurAfterMosaic: Bool?
    var frostedGlass: Bool?
    var frostAmount: Double?
    var frostColor: AnonymizerColor?

    init(amount: Double? = nil, blackOut: Bool? = nil) {
        self.amount = amount
        self.blackOut = blackOut
    }

    nonisolated var isEmpty: Bool {
        (amount ?? 0) <= 0 && (blackOut ?? false) == false && seed == nil
    }
}

/// App-native creative film effects. Values use a 0...100 amount scale for grain,
/// halation, bloom, and edge blur; vignette uses -100 (darken) to +100 (brighten).
/// nil/zero is neutral. These have no Adobe Camera Raw equivalent and are persisted in
/// the app-private XMP namespace while remaining part of the primary Global layer.
nonisolated struct FilmEmulationSettings: Codable, Sendable, Equatable {
    var grain: Double?
    /// Grain particle size, 0...100. nil defaults to a fine emulsion (see
    /// `FilmEmulationSettings.resolvedGrainCoarseness`); has no effect while `grain` is 0.
    var grainCoarseness: Double?
    var halation: Double?
    var bloom: Double?
    var vignette: Double?
    var edgeBlur: Double?

    nonisolated var isEmpty: Bool {
        (grain ?? 0) != 0
            || (halation ?? 0) != 0
            || (bloom ?? 0) != 0
            || (vignette ?? 0) != 0
            || (edgeBlur ?? 0) != 0
            ? false : true
    }

    nonisolated var resolvedGrainCoarseness: Double { grainCoarseness ?? 35 }

    nonisolated var hasSpatialEffects: Bool {
        (halation ?? 0) > 0 || (bloom ?? 0) > 0 || (edgeBlur ?? 0) > 0
    }
}

nonisolated struct CameraRawSettings: Codable, Sendable, Equatable {
    var version: String?
    var processVersion: String?
    var whiteBalance: String?
    var temperature: Int?
    var tint: Int?
    var incrementalTemperature: Int?
    var incrementalTint: Int?
    var exposure2012: Double?
    var contrast2012: Int?
    var highlights2012: Int?
    var shadows2012: Int?
    var whites2012: Int?
    var blacks2012: Int?
    var saturation: Int?
    var vibrance: Int?
    var globalDensity: Int?
    var sharpness: Int?
    var clarity2012: Int?
    var dehaze: Int?
    /// Scene-referred linear highlight reconstruction strength (0...100, nil when 0).
    /// Suppresses partial-channel clipping color casts and recovers luminance detail
    /// from surviving unclipped channels before the Tone LUT. App-private (`aaphoto:`).
    var highlightReconstruction: Int?
    /// Per-image RAW decode profile override (`nil` inherits Settings → RAW).
    /// App-private (`aaphoto:RAWDecodeProfile`).
    var rawDecodeProfile: RAWDecodeProfile?
    var hasSettings: Bool?
    var crop: CameraRawCrop?
    var hdrEditMode: Int?
    var hdrMaxValue: String?
    var sdrBrightness: Int?
    var sdrContrast: Int?
    var sdrClarity: Int?
    var sdrHighlights: Int?
    var sdrShadows: Int?
    var sdrWhites: Int?
    var sdrBlend: Int?
    var toneCurve: ToneCurve?
    var localAdjustments: [MaskAdjustment]?
    /// Watermark layers — app-private, no Adobe Camera Raw equivalent. Persisted separately
    /// from `localAdjustments` under `aaphoto:WatermarkLayers` (see `XMPDataBuilder`).
    var watermarkLayers: [WatermarkLayer]?
    var hslAdjustments: HSLAdjustments?
    var anonymizer: AnonymizerSettings?
    var filmEmulation: FilmEmulationSettings?

    /// Camera Raw mask corrections this app can't model (ACR erase-brush `MaskBrushTable`
    /// blobs, future Adobe mask types). Kept verbatim and re-emitted on write so a develop
    /// save doesn't permanently drop them — see `PreservedMaskCorrection`. Per-image: excluded
    /// from `merged()`/paste operations.
    var unparsedMaskCorrections: [PreservedMaskCorrection]?

    /// Explicit processing order of the editing layer chain, interleaving the global
    /// adjustment node among the masks. `nil` (all legacy edits) means the canonical
    /// order `[.global] + masks`, which reproduces the historical "global is the fixed
    /// base, masks on top in array order" behavior exactly. Resolve via
    /// `resolvedLayerOrder()` rather than reading this directly — it sanitizes stale refs.
    var layerOrder: [LayerRef]?

    /// As-shot neutral white balance from the RAW decoder (CIRAWFilter.neutralTemperature/Tint).
    /// Used as the reference point for white balance correction in renderOffscreen().
    /// Per-image metadata — excluded from isEmpty, merged(), and paste operations.
    var asShotNeutralTemperature: Double?
    var asShotNeutralTint: Double?

    /// True once this develop record was built from a state that already included the file's
    /// embedded Anonymizer redactions (see `EffectiveMetadataResolver.reconciledDevelopSettings`).
    /// A sidecar block carrying it is authoritative for redactions: a blur the user disabled or
    /// deleted in it stays off, instead of being re-added from the embedded block. Persisted
    /// app-private as `aaphoto:EmbeddedRedactionsReviewed`; per-image, excluded from isEmpty,
    /// merged() and paste/template operations.
    var embeddedRedactionsReviewed: Bool?

    /// True when the source pixels are a scene-referred RAW decode with highlight data
    /// above SDR white (RAW files always decode with full EDR headroom). Tells the tone
    /// pipeline to apply the SDR output tonemap when hdrEditMode is off, so super-white
    /// detail rolls off smoothly and stays recoverable via Exposure/Highlights.
    /// Render-time only — set on local copies at decode sites, never persisted; excluded
    /// from isEmpty, merged(), and paste operations like the as-shot fields above.
    var sourceHasHDRHeadroom: Bool?

    var isEmpty: Bool {
        version == nil
            && processVersion == nil
            && whiteBalance == nil
            && temperature == nil
            && tint == nil
            && incrementalTemperature == nil
            && incrementalTint == nil
            && exposure2012 == nil
            && contrast2012 == nil
            && highlights2012 == nil
            && shadows2012 == nil
            && whites2012 == nil
            && blacks2012 == nil
            && saturation == nil
            && vibrance == nil
            && globalDensity == nil
            && sharpness == nil
            && clarity2012 == nil
            && dehaze == nil
            && highlightReconstruction == nil
            && rawDecodeProfile == nil
            && hasSettings == nil
            && (crop?.isEmpty ?? true)
            && hdrEditMode == nil
            && hdrMaxValue == nil
            && sdrBrightness == nil
            && sdrContrast == nil
            && sdrClarity == nil
            && sdrHighlights == nil
            && sdrShadows == nil
            && sdrWhites == nil
            && sdrBlend == nil
            && (toneCurve?.isEmpty ?? true)
            && (localAdjustments?.isEmpty ?? true)
            && (watermarkLayers?.isEmpty ?? true)
            && (hslAdjustments?.isEmpty ?? true)
            && (anonymizer?.isEmpty ?? true)
            && (filmEmulation?.isEmpty ?? true)
            && (unparsedMaskCorrections?.isEmpty ?? true)
            // A reviewed record with nothing else still overrides the embedded block (the
            // user removed its last edit, e.g. a blur), so it is not empty.
            && embeddedRedactionsReviewed != true
    }

    /// True when the settings contain at least one edit the user can see. Unlike
    /// `isEmpty`, a full-frame identity crop (from merely opening the crop tool) does
    /// not count. Use for edit-badge decisions only — not for write/merge gating.
    var hasEffectiveEdits: Bool {
        if isEmpty { return false }
        var withoutCrop = self
        withoutCrop.crop = nil
        if !withoutCrop.isEmpty { return true }
        return crop?.isEffectiveCrop ?? false
    }

    /// True when the settings contain tone, white-balance, color, local-mask, or film adjustments
    /// that require the full RAW/develop rendering pipeline (as opposed to geometry-only crop
    /// and/or overlays such as anonymizer or watermarks).
    var hasDevelopToneOrColorAdjustments: Bool {
        whiteBalance != nil
            || temperature != nil
            || tint != nil
            || incrementalTemperature != nil
            || incrementalTint != nil
            || exposure2012 != nil
            || contrast2012 != nil
            || highlights2012 != nil
            || shadows2012 != nil
            || whites2012 != nil
            || blacks2012 != nil
            || saturation != nil
            || vibrance != nil
            || globalDensity != nil
            || sharpness != nil
            || clarity2012 != nil
            || dehaze != nil
            || highlightReconstruction != nil
            || rawDecodeProfile != nil
            || !(toneCurve?.isEmpty ?? true)
            || !(localAdjustments?.isEmpty ?? true)
            || !(hslAdjustments?.isEmpty ?? true)
            || !(filmEmulation?.isEmpty ?? true)
    }

    /// True when the only visible edit is a crop/straighten (no develop adjustments, no
    /// anonymizer redactions, and no watermark layers), allowing fast `CGImage` cropping
    /// of the original preview without running `CIRAWFilter` or Metal develop shaders.
    var isPureGeometryCrop: Bool {
        crop?.isEffectiveCrop == true
            && !hasDevelopToneOrColorAdjustments
            && (anonymizer?.isEmpty ?? true)
            && (watermarkLayers?.isEmpty ?? true)
    }

    func merged(preferring override: CameraRawSettings) -> CameraRawSettings {
        var result = self
        if let value = override.version, !value.isEmpty { result.version = value }
        if let value = override.processVersion, !value.isEmpty { result.processVersion = value }
        if let value = override.whiteBalance, !value.isEmpty { result.whiteBalance = value }
        if let value = override.temperature { result.temperature = value }
        if let value = override.tint { result.tint = value }
        if let value = override.incrementalTemperature { result.incrementalTemperature = value }
        if let value = override.incrementalTint { result.incrementalTint = value }
        if let value = override.exposure2012 { result.exposure2012 = value }
        if let value = override.contrast2012 { result.contrast2012 = value }
        if let value = override.highlights2012 { result.highlights2012 = value }
        if let value = override.shadows2012 { result.shadows2012 = value }
        if let value = override.whites2012 { result.whites2012 = value }
        if let value = override.blacks2012 { result.blacks2012 = value }
        if let value = override.saturation { result.saturation = value }
        if let value = override.vibrance { result.vibrance = value }
        if let value = override.globalDensity { result.globalDensity = value }
        if let value = override.sharpness { result.sharpness = value }
        if let value = override.clarity2012 { result.clarity2012 = value }
        if let value = override.dehaze { result.dehaze = value }
        if let value = override.highlightReconstruction { result.highlightReconstruction = value }
        if let value = override.rawDecodeProfile { result.rawDecodeProfile = value }
        if let value = override.hasSettings { result.hasSettings = value }
        if let crop = override.crop {
            if let existing = result.crop {
                result.crop = existing.merged(preferring: crop)
            } else {
                result.crop = crop
            }
        }
        if let value = override.hdrEditMode { result.hdrEditMode = value }
        if let value = override.hdrMaxValue, !value.isEmpty { result.hdrMaxValue = value }
        if let value = override.sdrBrightness { result.sdrBrightness = value }
        if let value = override.sdrContrast { result.sdrContrast = value }
        if let value = override.sdrClarity { result.sdrClarity = value }
        if let value = override.sdrHighlights { result.sdrHighlights = value }
        if let value = override.sdrShadows { result.sdrShadows = value }
        if let value = override.sdrWhites { result.sdrWhites = value }
        if let value = override.sdrBlend { result.sdrBlend = value }
        if let value = override.toneCurve { result.toneCurve = value }
        if let value = override.localAdjustments { result.localAdjustments = value }
        if let value = override.watermarkLayers { result.watermarkLayers = value }
        if let value = override.hslAdjustments { result.hslAdjustments = value }
        if let value = override.anonymizer { result.anonymizer = value }
        if let value = override.filmEmulation { result.filmEmulation = value }
        if let value = override.layerOrder { result.layerOrder = value }
        // Per-image, but merged() combines records for the SAME image (embedded + sidecar),
        // so prefer the override's copy rather than dropping it.
        if let value = override.unparsedMaskCorrections { result.unparsedMaskCorrections = value }
        return result
    }

    /// The processing order of the layer chain, sanitized against the current masks and
    /// watermark layers. Drops refs to layers that no longer exist, appends any layers
    /// missing from the stored order (new layers land at the end), and guarantees exactly
    /// one `.global` (prepended if the stored order somehow lacks it). When `layerOrder` is
    /// nil this returns the canonical `[.global] + masks + watermarks` order — identical to
    /// legacy rendering when there are no watermark layers.
    func resolvedLayerOrder() -> [LayerRef] {
        let masks = localAdjustments ?? []
        let watermarks = watermarkLayers ?? []
        let maskIDs = masks.map(\.id)
        let watermarkIDs = watermarks.map(\.id)
        guard let stored = layerOrder, !stored.isEmpty else {
            return [.global] + maskIDs.map(LayerRef.mask) + watermarkIDs.map(LayerRef.watermark)
        }
        let validMaskIDs = Set(maskIDs)
        let validWatermarkIDs = Set(watermarkIDs)
        var seenMaskIDs = Set<UUID>()
        var seenWatermarkIDs = Set<UUID>()
        var sawGlobal = false
        var result: [LayerRef] = []
        for ref in stored {
            switch ref {
            case .global:
                guard !sawGlobal else { continue }   // collapse duplicate globals
                sawGlobal = true
                result.append(.global)
            case .mask(let id):
                guard validMaskIDs.contains(id), !seenMaskIDs.contains(id) else { continue }
                seenMaskIDs.insert(id)
                result.append(.mask(id))
            case .watermark(let id):
                guard validWatermarkIDs.contains(id), !seenWatermarkIDs.contains(id) else { continue }
                seenWatermarkIDs.insert(id)
                result.append(.watermark(id))
            }
        }
        if !sawGlobal { result.insert(.global, at: 0) }
        // Append any layers not referenced by the stored order (e.g. just added).
        for id in maskIDs where !seenMaskIDs.contains(id) {
            result.append(.mask(id))
        }
        for id in watermarkIDs where !seenWatermarkIDs.contains(id) {
            result.append(.watermark(id))
        }
        return result
    }

    /// True when persistence needs the fully-explicit `aaphoto:LayerOrder` XMP array
    /// rather than the legacy masks-in-render-order + `GlobalLayerIndex` encoding. The
    /// legacy encoding can only place a single global node among an otherwise-homogeneous
    /// mask list by reconstructing it from one int; once a watermark layer exists there are
    /// 3 independently-positioned kinds, which that int can no longer reconstruct.
    var needsExplicitLayerOrderPersistence: Bool {
        !(watermarkLayers?.isEmpty ?? true)
    }

    // MARK: - Persistence helpers for the layer chain
    //
    // ACR's schema can't express the global node's position, so persistence (both the .xmp
    // sidecar and the embedded-XMP writer) stores masks in render-stack order and adds only
    // the global node's index. These pure helpers are the shared source of truth for that.

    /// Masks reordered to match the resolved chain's mask sub-order (ACR render-stack order).
    /// Returns `localAdjustments` unchanged when there's no custom order.
    func masksInRenderOrder() -> [MaskAdjustment]? {
        guard let masks = localAdjustments, layerOrder != nil else { return localAdjustments }
        let byID = Dictionary(masks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var ordered: [MaskAdjustment] = []
        for case .mask(let id) in resolvedLayerOrder() {
            if let mask = byID[id] { ordered.append(mask) }
        }
        return ordered.isEmpty ? localAdjustments : ordered
    }

    /// Number of masks that precede the global node in the resolved chain. nil when there's
    /// no custom order; 0 means global-first (canonical) and need not be persisted.
    func globalLayerIndex() -> Int? {
        guard layerOrder != nil else { return nil }
        let resolved = resolvedLayerOrder()
        guard let gi = resolved.firstIndex(of: .global) else { return 0 }
        return resolved[..<gi].reduce(0) { count, ref in
            if case .mask = ref { return count + 1 }
            return count
        }
    }

    /// Rebuilds a `layerOrder` from masks (already in render-stack order) plus the stored
    /// global position. nil `globalIndex` ⇒ nil (canonical global-first).
    static func layerOrder(masks: [MaskAdjustment]?, globalIndex: Int?) -> [LayerRef]? {
        guard let globalIndex else { return nil }
        var order = (masks ?? []).map { LayerRef.mask($0.id) }
        order.insert(.global, at: max(0, min(globalIndex, order.count)))
        return order
    }

    /// Mask geometry is stored in the sensor (XMP) frame, but rendering happens
    /// on display-oriented pixels — returns a copy with `localAdjustments`
    /// transformed into the display frame (the crop is handled separately by
    /// `CameraRawCrop.transformedForDisplay` at its consumers).
    /// `displayAspect` is the oriented pixel width/height of the render target.
    func masksTransformedForDisplay(orientation: Int, displayAspect: Double) -> CameraRawSettings {
        guard let masks = localAdjustments, !masks.isEmpty else { return self }
        let sensorAspect = orientation >= 5 && displayAspect > 0 ? 1 / displayAspect : displayAspect
        var result = self
        result.localAdjustments = masks.map {
            $0.transformedForDisplay(orientation: orientation, sensorAspect: sensorAspect)
        }
        return result
    }

    /// Watermark geometry is stored in the sensor (XMP) frame like mask geometry, but
    /// only carries a point (no oriented-corner box to decode), so unlike
    /// `masksTransformedForDisplay` this needs no aspect term.
    func watermarksTransformedForDisplay(orientation: Int) -> CameraRawSettings {
        guard orientation > 1, let layers = watermarkLayers, !layers.isEmpty else { return self }
        var result = self
        result.watermarkLayers = layers.map { $0.transformedForDisplay(orientation: orientation) }
        return result
    }

    /// Canonical serialization of the *simple* (non-array) crs develop settings to a
    /// metadata write-key dictionary in ACR's value style (signed ints, +exposure,
    /// 6-decimal crop). Tone curves and masks are array-typed and written separately by
    /// the engine (`applyToneCurves` / `applyMasks`). HSL is sidecar-only and not emitted
    /// here. `imageAspect` is read only for an angled crop (un-rotated-frame ACR encoding);
    /// the conversion is the identity at angle 0, so the closure is left uncalled otherwise.
    nonisolated func developWriteFields(imageAspect: () -> Double? = { nil }) -> [MetadataFieldKey: String] {
        func signedInt(_ value: Int) -> String { value > 0 ? "+\(value)" : "\(value)" }
        func signedDouble(_ value: Double, precision: Int) -> String {
            let absValue = String(format: "%.\(precision)f", abs(value))
            if value > 0 { return "+\(absValue)" }
            if value < 0 { return "-\(absValue)" }
            return absValue
        }

        var fields: [MetadataFieldKey: String] = [:]
        // ACR requires Version and ProcessVersion to recognize settings.
        fields[.crsVersion] = version ?? "15.4"
        fields[.crsProcessVersion] = processVersion ?? "15.4"

        // Present values are written; nils are emitted empty so a partial reset clears
        // any stale value rather than leaving it behind.
        fields[.crsWhiteBalance] = whiteBalance ?? ""
        fields[.crsTemperature] = temperature.map(String.init) ?? ""
        fields[.crsTint] = tint.map(signedInt) ?? ""
        fields[.crsIncrementalTemperature] = incrementalTemperature.map(signedInt) ?? ""
        fields[.crsIncrementalTint] = incrementalTint.map(signedInt) ?? ""
        fields[.crsExposure2012] = exposure2012.map { signedDouble($0, precision: 2) } ?? ""
        fields[.crsContrast2012] = contrast2012.map(signedInt) ?? ""
        fields[.crsHighlights2012] = highlights2012.map(signedInt) ?? ""
        fields[.crsShadows2012] = shadows2012.map(signedInt) ?? ""
        fields[.crsWhites2012] = whites2012.map(signedInt) ?? ""
        fields[.crsBlacks2012] = blacks2012.map(signedInt) ?? ""
        fields[.crsSaturation] = saturation.map(signedInt) ?? ""
        fields[.crsVibrance] = vibrance.map(signedInt) ?? ""
        fields[.aaphotoGlobalDensity] = globalDensity.map(signedInt) ?? ""
        fields[.aaphotoHighlightReconstruction] = highlightReconstruction.map(String.init) ?? ""
        fields[.aaphotoRAWDecodeProfile] = rawDecodeProfile?.rawValue ?? ""
        fields[.aaphotoFilmGrain] = filmEmulation?.grain.map { signedDouble($0, precision: 1) } ?? ""
        fields[.aaphotoFilmGrainCoarseness] = filmEmulation?.grainCoarseness.map { signedDouble($0, precision: 1) } ?? ""
        fields[.aaphotoFilmHalation] = filmEmulation?.halation.map { signedDouble($0, precision: 1) } ?? ""
        fields[.aaphotoFilmBloom] = filmEmulation?.bloom.map { signedDouble($0, precision: 1) } ?? ""
        fields[.aaphotoFilmVignette] = filmEmulation?.vignette.map { signedDouble($0, precision: 1) } ?? ""
        fields[.aaphotoFilmEdgeBlur] = filmEmulation?.edgeBlur.map { signedDouble($0, precision: 1) } ?? ""
        fields[.crsSharpness] = sharpness.map(String.init) ?? ""
        fields[.crsClarity2012] = clarity2012.map(signedInt) ?? ""
        fields[.crsDehaze] = dehaze.map(signedInt) ?? ""

        let settingsPresent = hasSettings ?? !isEmpty
        fields[.crsHasSettings] = settingsPresent ? "True" : "False"

        if let internalCrop = crop {
            // crs crop fields carry Adobe's un-rotated-frame corner encoding, not the
            // app's upright rect — convert at this write boundary (identity at angle 0).
            let acrCrop = abs(internalCrop.angle ?? 0) > 0.0001
                ? internalCrop.encodedForACR(aspect: imageAspect())
                : internalCrop
            fields[.crsCropTop] = acrCrop.top.map { String(format: "%.6f", $0) } ?? ""
            fields[.crsCropLeft] = acrCrop.left.map { String(format: "%.6f", $0) } ?? ""
            fields[.crsCropBottom] = acrCrop.bottom.map { String(format: "%.6f", $0) } ?? ""
            fields[.crsCropRight] = acrCrop.right.map { String(format: "%.6f", $0) } ?? ""
            fields[.crsCropAngle] = acrCrop.angle.map { String(format: "%.6f", $0) } ?? ""
            let hasCrop = acrCrop.hasCrop ?? !acrCrop.isEmpty
            fields[.crsHasCrop] = hasCrop ? "True" : "False"
            fields[.crsCropConstrainToWarp] = "0"
            fields[.crsCropConstrainToUnitSquare] = "1"
        } else {
            fields[.crsCropTop] = ""
            fields[.crsCropLeft] = ""
            fields[.crsCropBottom] = ""
            fields[.crsCropRight] = ""
            fields[.crsCropAngle] = ""
            fields[.crsHasCrop] = "False"
            fields[.crsCropConstrainToWarp] = ""
            fields[.crsCropConstrainToUnitSquare] = ""
        }

        fields[.crsHDREditMode] = hdrEditMode.map(String.init) ?? ""
        fields[.crsHDRMaxValue] = hdrMaxValue ?? ""
        fields[.crsSDRBrightness] = sdrBrightness.map(signedInt) ?? ""
        fields[.crsSDRContrast] = sdrContrast.map(signedInt) ?? ""
        fields[.crsSDRClarity] = sdrClarity.map(signedInt) ?? ""
        fields[.crsSDRHighlights] = sdrHighlights.map(signedInt) ?? ""
        fields[.crsSDRShadows] = sdrShadows.map(signedInt) ?? ""
        fields[.crsSDRWhites] = sdrWhites.map(signedInt) ?? ""
        fields[.crsSDRBlend] = sdrBlend.map(signedInt) ?? ""
        return fields
    }
}

nonisolated extension CameraRawSettings {
    /// Resolves the white-balance target used by the render pipeline.
    ///
    /// RAW files store absolute Temperature/Tint controls. When only one component has been
    /// touched, the untouched component must stay at the RAW decoder's as-shot value, not at
    /// the generic D65/0 neutral used by relative non-RAW controls. Otherwise the first drag
    /// on Tint can silently introduce a temperature correction even though the Temperature
    /// slider still displays the as-shot value.
    func resolvedWhiteBalanceTarget(
        absoluteDefaultTemperature: Double = 6500,
        absoluteDefaultTint: Double = 0
    ) -> (temperature: Double, tint: Double)? {
        if whiteBalance == "As Shot" { return nil }

        let hasAbsoluteWhiteBalance = temperature != nil || tint != nil

        let resolvedTemperature: Double?
        if let temperature {
            resolvedTemperature = Double(temperature)
        } else if let incrementalTemperature {
            // Non-RAW relative WB. Slider range is -135...+100; the negative end maps to the
            // 2000 K floor (6500 - 135*33.33 ≈ 2000), so the slope is 5000/150 ≈ 33.33 K/step.
            resolvedTemperature = 6500 + (Double(incrementalTemperature) * (5000.0 / 150.0))
        } else if hasAbsoluteWhiteBalance {
            resolvedTemperature = absoluteDefaultTemperature
        } else {
            resolvedTemperature = nil
        }

        let resolvedTint: Double?
        if let tint {
            resolvedTint = Double(tint)
        } else if let incrementalTint {
            resolvedTint = Double(incrementalTint)
        } else if hasAbsoluteWhiteBalance {
            resolvedTint = absoluteDefaultTint
        } else {
            resolvedTint = nil
        }

        guard resolvedTemperature != nil || resolvedTint != nil else { return nil }
        let finalTemperature = min(max(resolvedTemperature ?? 6500, 2000), 50000)
        let finalTint = min(max(resolvedTint ?? 0, -150), 150)
        return (temperature: finalTemperature, tint: finalTint)
    }
}

extension CameraRawCrop {
    /// Transform crop from sensor (XMP) orientation to display orientation.
    nonisolated func transformedForDisplay(orientation: Int) -> CameraRawCrop {
        // Normalize: Adobe XMP can store top > bottom or left > right
        let rawT = top ?? 0, rawL = left ?? 0, rawB = bottom ?? 1, rawR = right ?? 1
        let t = min(rawT, rawB), l = min(rawL, rawR), b = max(rawT, rawB), r = max(rawL, rawR)
        let (dt, dl, db, dr): (Double, Double, Double, Double)
        switch orientation {
        case 2: (dt, dl, db, dr) = (t, 1-r, b, 1-l)       // flip horizontal
        case 3: (dt, dl, db, dr) = (1-b, 1-r, 1-t, 1-l)   // rotate 180°
        case 4: (dt, dl, db, dr) = (1-b, l, 1-t, r)        // flip vertical
        case 5: (dt, dl, db, dr) = (l, t, r, b)             // transpose
        case 6: (dt, dl, db, dr) = (l, 1-b, r, 1-t)        // rotate 90° CW
        case 7: (dt, dl, db, dr) = (1-r, 1-b, 1-l, 1-t)    // transverse
        case 8: (dt, dl, db, dr) = (1-r, t, 1-l, b)         // rotate 90° CCW
        default: return self                                  // O=1 or unknown
        }
        return CameraRawCrop(top: dt, left: dl, bottom: db, right: dr, angle: angle, hasCrop: hasCrop)
    }

    /// Inverse: transform crop from display orientation back to sensor (XMP) orientation.
    nonisolated func transformedForSensor(orientation: Int) -> CameraRawCrop {
        // Normalize: ensure proper coordinate ordering
        let rawT = top ?? 0, rawL = left ?? 0, rawB = bottom ?? 1, rawR = right ?? 1
        let t = min(rawT, rawB), l = min(rawL, rawR), b = max(rawT, rawB), r = max(rawL, rawR)
        let (st, sl, sb, sr): (Double, Double, Double, Double)
        switch orientation {
        case 2: (st, sl, sb, sr) = (t, 1-r, b, 1-l)       // flip H is self-inverse
        case 3: (st, sl, sb, sr) = (1-b, 1-r, 1-t, 1-l)   // 180° is self-inverse
        case 4: (st, sl, sb, sr) = (1-b, l, 1-t, r)        // flip V is self-inverse
        case 5: (st, sl, sb, sr) = (l, t, r, b)             // transpose is self-inverse
        case 6: (st, sl, sb, sr) = (1-r, t, 1-l, b)        // inverse of 90° CW = 90° CCW
        case 7: (st, sl, sb, sr) = (1-r, 1-b, 1-l, 1-t)    // transverse is self-inverse
        case 8: (st, sl, sb, sr) = (l, 1-b, r, 1-t)        // inverse of 90° CCW = 90° CW
        default: return self
        }
        return CameraRawCrop(top: st, left: sl, bottom: sb, right: sr, angle: angle, hasCrop: hasCrop)
    }

    nonisolated func merged(preferring override: CameraRawCrop) -> CameraRawCrop {
        var result = self
        if let value = override.top { result.top = value }
        if let value = override.left { result.left = value }
        if let value = override.bottom { result.bottom = value }
        if let value = override.right { result.right = value }
        if let value = override.angle { result.angle = value }
        if let value = override.hasCrop { result.hasCrop = value }
        return result
    }
}

nonisolated struct DescriptionConflict: Sendable, Equatable {
    let xmpDescription: String
    let iptcCaptionAbstract: String
}

/// IPTC Creator Contact Info as structured values rather than a display-formatted string.
///
/// The collection fields deliberately retain separate values. Email addresses, telephone
/// numbers, and web URLs must not be joined with commas or semicolons because those characters
/// can be valid data and different metadata containers represent repeated values differently.
nonisolated struct CreatorContactInfo: Codable, Sendable, Equatable {
    var addressLines: [String]
    var city: String?
    var region: String?
    var postalCode: String?
    var country: String?
    var emails: [String]
    var phoneNumbers: [String]
    var webURLs: [String]

    init(
        addressLines: [String] = [],
        city: String? = nil,
        region: String? = nil,
        postalCode: String? = nil,
        country: String? = nil,
        emails: [String] = [],
        phoneNumbers: [String] = [],
        webURLs: [String] = []
    ) {
        self.addressLines = addressLines
        self.city = city
        self.region = region
        self.postalCode = postalCode
        self.country = country
        self.emails = emails
        self.phoneNumbers = phoneNumbers
        self.webURLs = webURLs
    }

    var isEmpty: Bool {
        addressLines.allSatisfy(\.isEmpty)
            && (city?.isEmpty ?? true)
            && (region?.isEmpty ?? true)
            && (postalCode?.isEmpty ?? true)
            && (country?.isEmpty ?? true)
            && emails.allSatisfy(\.isEmpty)
            && phoneNumbers.allSatisfy(\.isEmpty)
            && webURLs.allSatisfy(\.isEmpty)
    }

    private enum CodingKeys: String, CodingKey {
        case addressLines, city, region, postalCode, country, emails, phoneNumbers, webURLs
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        addressLines = try container.decodeIfPresent([String].self, forKey: .addressLines) ?? []
        city = try container.decodeIfPresent(String.self, forKey: .city)
        region = try container.decodeIfPresent(String.self, forKey: .region)
        postalCode = try container.decodeIfPresent(String.self, forKey: .postalCode)
        country = try container.decodeIfPresent(String.self, forKey: .country)
        emails = try container.decodeIfPresent([String].self, forKey: .emails) ?? []
        phoneNumbers = try container.decodeIfPresent([String].self, forKey: .phoneNumbers) ?? []
        webURLs = try container.decodeIfPresent([String].self, forKey: .webURLs) ?? []
    }
}

/// One IPTC Location structure used independently by Location Created and Location Shown.
///
/// Legacy City/Sublocation/State/Country fields remain on `IPTCMetadata`; callers must choose an
/// explicit precedence policy instead of silently flattening either structured location into the
/// legacy scalar fields.
nonisolated struct EditorialLocation: Codable, Sendable, Equatable, Hashable {
    var identifiers: [String]
    var name: String?
    var sublocation: String?
    var city: String?
    var provinceState: String?
    var countryName: String?
    var countryCode: String?
    var worldRegion: String?
    var latitude: Double?
    var longitude: Double?
    var altitudeMeters: Double?

    init(
        identifiers: [String] = [],
        name: String? = nil,
        sublocation: String? = nil,
        city: String? = nil,
        provinceState: String? = nil,
        countryName: String? = nil,
        countryCode: String? = nil,
        worldRegion: String? = nil,
        latitude: Double? = nil,
        longitude: Double? = nil,
        altitudeMeters: Double? = nil
    ) {
        self.identifiers = identifiers
        self.name = name
        self.sublocation = sublocation
        self.city = city
        self.provinceState = provinceState
        self.countryName = countryName
        self.countryCode = countryCode
        self.worldRegion = worldRegion
        self.latitude = latitude
        self.longitude = longitude
        self.altitudeMeters = altitudeMeters
    }

    var isEmpty: Bool {
        identifiers.allSatisfy(\.isEmpty)
            && (name?.isEmpty ?? true)
            && (sublocation?.isEmpty ?? true)
            && (city?.isEmpty ?? true)
            && (provinceState?.isEmpty ?? true)
            && (countryName?.isEmpty ?? true)
            && (countryCode?.isEmpty ?? true)
            && (worldRegion?.isEmpty ?? true)
            && latitude == nil
            && longitude == nil
            && altitudeMeters == nil
    }

    private enum CodingKeys: String, CodingKey {
        case identifiers, name, sublocation, city, provinceState, countryName, countryCode
        case worldRegion, latitude, longitude, altitudeMeters
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        identifiers = try container.decodeIfPresent([String].self, forKey: .identifiers) ?? []
        name = try container.decodeIfPresent(String.self, forKey: .name)
        sublocation = try container.decodeIfPresent(String.self, forKey: .sublocation)
        city = try container.decodeIfPresent(String.self, forKey: .city)
        provinceState = try container.decodeIfPresent(String.self, forKey: .provinceState)
        countryName = try container.decodeIfPresent(String.self, forKey: .countryName)
        countryCode = try container.decodeIfPresent(String.self, forKey: .countryCode)
        worldRegion = try container.decodeIfPresent(String.self, forKey: .worldRegion)
        latitude = try container.decodeIfPresent(Double.self, forKey: .latitude)
        longitude = try container.decodeIfPresent(Double.self, forKey: .longitude)
        altitudeMeters = try container.decodeIfPresent(Double.self, forKey: .altitudeMeters)
    }
}

/// One IPTC Photo Metadata CV-Term structure (`Iptc4xmpExt:AboutCvTerm`).
///
/// The term identifier is required by the standard. The vocabulary identifier, x-default name,
/// and refined-about URI are optional. Unknown vocabularies remain first-class values as long as
/// their identifiers are valid URIs; this prevents a Media Topic edit from erasing concepts that
/// another newsroom or tool owns.
nonisolated struct IPTCControlledVocabularyTerm: Codable, Hashable, Sendable {
    static let mediaTopicSchemeURI = "http://cv.iptc.org/newscodes/mediatopic/"
    static let genreSchemeURI = "http://cv.iptc.org/newscodes/genre/"

    var vocabularyIdentifier: String?
    var termIdentifier: String
    var name: String?
    var refinedAbout: String?

    init(
        vocabularyIdentifier: String? = nil,
        termIdentifier: String,
        name: String? = nil,
        refinedAbout: String? = nil
    ) {
        self.vocabularyIdentifier = Self.cleaned(vocabularyIdentifier)
        self.termIdentifier = Self.cleaned(termIdentifier) ?? ""
        self.name = Self.cleaned(name)
        self.refinedAbout = Self.cleaned(refinedAbout)
    }

    private enum CodingKeys: String, CodingKey {
        case vocabularyIdentifier, termIdentifier, name, refinedAbout
        // IPTC JSON property aliases accepted for portable fixtures and future migration.
        case cvId, cvTermId, cvTermName, cvTermRefinedAbout
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let vocabularyIdentifier = try container.decodeIfPresent(String.self, forKey: .vocabularyIdentifier)
            ?? container.decodeIfPresent(String.self, forKey: .cvId)
        let termIdentifier = try container.decodeIfPresent(String.self, forKey: .termIdentifier)
            ?? container.decodeIfPresent(String.self, forKey: .cvTermId)
            ?? ""
        let name = try container.decodeIfPresent(String.self, forKey: .name)
            ?? container.decodeIfPresent(String.self, forKey: .cvTermName)
        let refinedAbout = try container.decodeIfPresent(String.self, forKey: .refinedAbout)
            ?? container.decodeIfPresent(String.self, forKey: .cvTermRefinedAbout)
        self.init(
            vocabularyIdentifier: vocabularyIdentifier,
            termIdentifier: termIdentifier,
            name: name,
            refinedAbout: refinedAbout
        )
        guard isValid else {
            throw DecodingError.dataCorruptedError(
                forKey: .termIdentifier,
                in: container,
                debugDescription: "A CV-Term requires URI-valued identifiers."
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        guard isValid else {
            throw EncodingError.invalidValue(
                self,
                .init(codingPath: encoder.codingPath, debugDescription: "A CV-Term requires URI-valued identifiers.")
            )
        }
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(vocabularyIdentifier, forKey: .vocabularyIdentifier)
        try container.encode(termIdentifier, forKey: .termIdentifier)
        try container.encodeIfPresent(name, forKey: .name)
        try container.encodeIfPresent(refinedAbout, forKey: .refinedAbout)
    }

    var isValid: Bool {
        Self.isURI(termIdentifier)
            && vocabularyIdentifier.map(Self.isURI) ?? true
            && refinedAbout.map(Self.isURI) ?? true
    }

    var isMediaTopic: Bool {
        vocabularyIdentifier == Self.mediaTopicSchemeURI
            && termIdentifier.hasPrefix(Self.mediaTopicSchemeURI)
    }

    var mediaTopicCode: String? {
        guard isMediaTopic else { return nil }
        let code = String(termIdentifier.dropFirst(Self.mediaTopicSchemeURI.count))
        return Self.isNewsCode(code) ? code : nil
    }

    var isGenre: Bool {
        vocabularyIdentifier == Self.genreSchemeURI
            && termIdentifier.hasPrefix(Self.genreSchemeURI)
    }

    var genreCode: String? {
        guard isGenre else { return nil }
        let code = String(termIdentifier.dropFirst(Self.genreSchemeURI.count))
        return code.isEmpty ? nil : code
    }

    var editorValue: String { mediaTopicCode ?? termIdentifier }

    static func mediaTopic(metadataValue: String, name: String? = nil) -> Self? {
        let value = metadataValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let code: String
        if value.hasPrefix(mediaTopicSchemeURI) {
            code = String(value.dropFirst(mediaTopicSchemeURI.count))
        } else if value.hasPrefix("https://cv.iptc.org/newscodes/mediatopic/") {
            code = String(value.dropFirst("https://cv.iptc.org/newscodes/mediatopic/".count))
        } else if value.hasPrefix("medtop:") {
            code = String(value.dropFirst("medtop:".count))
        } else {
            code = value
        }
        guard isNewsCode(code) else { return nil }
        return Self(
            vocabularyIdentifier: mediaTopicSchemeURI,
            termIdentifier: mediaTopicSchemeURI + code,
            name: name
        )
    }

    static func genre(metadataValue: String, name: String? = nil) -> Self? {
        let value = metadataValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let code: String
        if value.hasPrefix(genreSchemeURI) {
            code = String(value.dropFirst(genreSchemeURI.count))
        } else if value.hasPrefix("https://cv.iptc.org/newscodes/genre/") {
            code = String(value.dropFirst("https://cv.iptc.org/newscodes/genre/".count))
        } else if value.hasPrefix("genre:") {
            code = String(value.dropFirst("genre:".count))
        } else {
            code = value
        }
        guard !code.isEmpty, !code.contains(where: { $0.isWhitespace || $0 == "/" }) else { return nil }
        return Self(
            vocabularyIdentifier: genreSchemeURI,
            termIdentifier: genreSchemeURI + code,
            name: name
        )
    }

    static func normalizedValues(_ values: [Self]) -> [Self] {
        var seen = Set<String>()
        return values.filter { $0.isValid && seen.insert($0.termIdentifier).inserted }
    }

    static func templateValue(for terms: [Self]) -> String? {
        let terms = normalizedValues(terms)
        guard !terms.isEmpty, let data = try? JSONEncoder().encode(terms) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func terms(
        fromTemplateValue value: String,
        fallback: (String) -> Self?
    ) -> [Self] {
        if let data = value.data(using: .utf8),
           let decoded = try? JSONDecoder().decode([Self].self, from: data) {
            return normalizedValues(decoded)
        }
        return normalizedValues(
            value.components(separatedBy: CharacterSet(charactersIn: ",;"))
                .compactMap(fallback)
        )
    }

    private static func cleaned(_ value: String?) -> String? {
        guard let value else { return nil }
        let cleaned = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func isURI(_ value: String) -> Bool {
        guard !value.contains(where: { $0.isWhitespace }),
              let components = URLComponents(string: value),
              let scheme = components.scheme, !scheme.isEmpty else { return false }
        return true
    }

    private static func isNewsCode(_ value: String) -> Bool {
        value.count == 8 && value.allSatisfy(\.isNumber)
    }
}

/// Normalization for the deprecated IPTC Subject Code vocabulary. Current editor writes use the
/// eight-digit identifier; XMP URI/QCode and legacy IIM Subject Reference projections are accepted
/// on read. Unknown values are retained verbatim and surfaced by validation instead of discarded.
nonisolated enum IPTCSubjectCode {
    static let schemeURI = "http://cv.iptc.org/newscodes/subjectcode/"

    static func normalizedValue(_ rawValue: String) -> String {
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return "" }
        let candidate: String
        if value.hasPrefix(schemeURI) {
            candidate = String(value.dropFirst(schemeURI.count))
        } else if value.hasPrefix("https://cv.iptc.org/newscodes/subjectcode/") {
            candidate = String(value.dropFirst("https://cv.iptc.org/newscodes/subjectcode/".count))
        } else if value.hasPrefix("subj:") {
            candidate = String(value.dropFirst("subj:".count))
        } else if value.hasPrefix("IPTC:") {
            candidate = value.split(separator: ":", omittingEmptySubsequences: false)
                .dropFirst().first.map(String.init) ?? value
        } else {
            candidate = value
        }
        return isCurrentSyntax(candidate) ? candidate : value
    }

    static func normalizedValues(_ values: [String]) -> [String] {
        values.map(normalizedValue).filter { !$0.isEmpty }.uniqued()
    }

    static func isCurrentSyntax(_ value: String) -> Bool {
        value.count == 8 && value.allSatisfy(\.isNumber)
    }

    static func iimValue(_ value: String) -> String {
        let normalized = normalizedValue(value)
        return isCurrentSyntax(normalized) ? "IPTC:\(normalized):::" : normalized
    }
}

/// Current IPTC Genre NewsCodes used by the controlled editor. Retired codes are deliberately
/// absent from suggestions but remain readable and preservable as unknown CV-Term values.
nonisolated struct IPTCGenreCode: Hashable, Sendable {
    let code: String
    let name: String

    var displayValue: String { "\(name) — \(code)" }

    static let all: [Self] = [
        .init(code: "Actuality", name: "Actuality"),
        .init(code: "Advertiser_Supplied", name: "Advertiser Supplied"),
        .init(code: "Advice", name: "Advice"),
        .init(code: "Advisory", name: "Advisory"),
        .init(code: "almanac", name: "On This Day"),
        .init(code: "Analysis", name: "Analysis"),
        .init(code: "Archive_material", name: "Archival material"),
        .init(code: "Background", name: "Background"),
        .init(code: "Behind_the_Story", name: "Behind the Story"),
        .init(code: "Biography", name: "Biography"),
        .init(code: "Birth_Announcement", name: "Birth Announcement"),
        .init(code: "Current", name: "Current Events"),
        .init(code: "Curtain_Raiser", name: "Curtain Raiser"),
        .init(code: "Daybook", name: "Planner"),
        .init(code: "Exclusive", name: "Exclusive"),
        .init(code: "Fact_Check", name: "Fact Check"),
        .init(code: "Feature", name: "Feature"),
        .init(code: "Fixture", name: "Fixture"),
        .init(code: "Forecast", name: "Forecast"),
        .init(code: "From_the_Scene", name: "From the Scene"),
        .init(code: "Help_Us_to_Report", name: "Help us to Report"),
        .init(code: "History", name: "History"),
        .init(code: "horoscope", name: "Horoscope"),
        .init(code: "Interview", name: "Interview"),
        .init(code: "ListingOfFacts", name: "Fact Box"),
        .init(code: "LiveCoverage", name: "Live Coverage"),
        .init(code: "Music", name: "Music"),
        .init(code: "Obituary", name: "Obituary"),
        .init(code: "Opinion", name: "Opinion"),
        .init(code: "Polls_and_Surveys", name: "Polls and Surveys"),
        .init(code: "Press_Release", name: "Press Release"),
        .init(code: "Press-Digest", name: "Press-Digest"),
        .init(code: "Preview", name: "Preview"),
        .init(code: "Profile", name: "Profile"),
        .init(code: "Question_and_Answer_Session", name: "Question and Answer Session"),
        .init(code: "Quote", name: "Quote"),
        .init(code: "Raw_Sound", name: "Raw Sound"),
        .init(code: "Response_to_a_Question", name: "Response to a Question"),
        .init(code: "Results_Listings_and_Statistics", name: "Results Listings and Statistics"),
        .init(code: "Retrospective", name: "Retrospective"),
        .init(code: "Review", name: "Review"),
        .init(code: "Satire", name: "Satire"),
        .init(code: "Side_bar_and_supporting_information", name: "Side bar and Supporting Information"),
        .init(code: "Special_Report", name: "Special Report"),
        .init(code: "Sponsored", name: "Sponsored"),
        .init(code: "Summary", name: "Briefing"),
        .init(code: "Supported", name: "Supported"),
        .init(code: "Synopsis", name: "Synopsis"),
        .init(code: "Transcript_and_Verbatim", name: "Transcript and Verbatim"),
        .init(code: "UGC", name: "User Generated Content"),
        .init(code: "Voicer", name: "Voicer"),
    ]

    static func entry(for value: String) -> Self? {
        let code = IPTCControlledVocabularyTerm.genre(metadataValue: value)?.genreCode ?? value
        return all.first { $0.code == code }
    }

    static func normalizedEditorValue(_ value: String) -> String? {
        if let entry = all.first(where: { $0.displayValue == value }) { return entry.code }
        return IPTCControlledVocabularyTerm.genre(metadataValue: value)?.genreCode
    }
}

/// One ordered language-tagged value from an XMP `rdf:Alt` property.
///
/// The language tag is stored verbatim because XMP permits `x-default` in addition to BCP 47
/// tags. Order is significant for a lossless read-modify-write even though consumers normally
/// select by language.
nonisolated struct LocalizedMetadataText: Codable, Sendable, Equatable {
    var languageTag: String
    var value: String

    init(languageTag: String, value: String) {
        self.languageTag = languageTag
        self.value = value
    }
}

nonisolated struct IPTCMetadata: Codable, Sendable, Equatable {
    // Priority fields (always visible)
    /// Editorial Headline (`photoshop:Headline` / IIM 2:105), retained under the shipped `title`
    /// JSON/API key for compatibility. This is intentionally not Dublin Core Title.
    var title: String?
    /// Ordered Dublin Core Title alternatives. `nil` means the caller did not model/edit this
    /// property and existing carrier data must remain untouched; `[]` is an explicit clear.
    var localizedTitles: [LocalizedMetadataText]?
    var description: String?
    var extendedDescription: String?
    var keywords: [String]
    var personShown: [String]
    var organisationsShownNames: [String]
    var organisationsShownCodes: [String]

    // Classification
    var digitalSourceType: DigitalSourceType?
    var urgency: Int?
    var sceneCodes: [String]
    var subjectCodes: [String]
    var mediaTopics: [IPTCControlledVocabularyTerm]
    var genres: [IPTCControlledVocabularyTerm]

    // Secondary fields (collapsible)
    /// Ordered creators as represented by `dc:creator` / repeatable IIM By-line.
    /// The legacy scalar `creator` API below remains a writable first-item compatibility alias.
    var creators: [String]
    var creator: String? {
        get { creators.first }
        set { creators = newValue.map { Self.normalizedCreators([$0]) } ?? [] }
    }
    var creatorJobTitle: String?
    var descriptionWriter: String?
    var credit: String?
    var copyright: String?
    var rightsUsageTerms: String?
    var webStatementOfRights: String?
    /// Stable image identifier supplied by the photographer, agency, or ingest workflow.
    /// Metadata edits never synthesize or rotate this value implicitly.
    var digitalImageGUID: String?
    /// Identifier assigned to this image by the supplying agency or organisation.
    /// Kept distinct from the image GUID and supplier identity structure.
    var imageSupplierImageID: String?
    /// Ordered PLUS supplier structures. Each item keeps the supplier name and identifier paired;
    /// this is distinct from `imageSupplierImageID`, which identifies the image in a supplier's
    /// own system.
    var imageSuppliers: [EditorialImageSupplier]
    var jobId: String?
    var dateCreated: String?
    var captureDate: String?
    var city: String?
    var sublocation: String?
    var provinceState: String?
    var country: String?
    var countryCode: String?
    var event: String?
    var instructions: String?
    var source: String?

    // Structured editorial metadata. These remain distinct from legacy location scalars.
    var creatorContactInfo: CreatorContactInfo?
    var locationsCreated: [EditorialLocation]
    var locationsShown: [EditorialLocation]

    // GPS
    var latitude: Double?
    var longitude: Double?

    // XMP managed alongside IPTC (persisted to JSON sidecar)
    var rating: Int?
    /// nil inherits an earlier carrier; an empty standard XMP Label explicitly clears it.
    var label: String?

    // Camera raw / orientation — in-memory only, sourced from XMP, NOT persisted to JSON sidecar
    var cameraRaw: CameraRawSettings?
    var exifOrientation: Int?

    // Exclude cameraRaw and exifOrientation from JSON sidecar serialization.
    // These are sourced exclusively from XMP (embedded in image or XMP sidecar file).
    enum CodingKeys: String, CodingKey, CaseIterable {
        case title, localizedTitles, description, extendedDescription, keywords, personShown
        case organisationsShownNames, organisationsShownCodes
        case digitalSourceType, urgency, sceneCodes, subjectCodes, mediaTopics, genres
        case creator, creators, creatorJobTitle, descriptionWriter, credit, copyright
        case rightsUsageTerms, webStatementOfRights, digitalImageGUID, imageSupplierImageID, imageSuppliers
        case jobId, dateCreated, captureDate
        case city, sublocation, provinceState, country, countryCode, event, instructions, source
        case creatorContactInfo, locationsCreated, locationsShown
        case latitude, longitude
        case rating, label
    }

    static let persistedJSONFieldNames = Set(CodingKeys.allCases.map(\.rawValue))

    init(
        title: String? = nil,
        localizedTitles: [LocalizedMetadataText]? = nil,
        description: String? = nil,
        extendedDescription: String? = nil,
        keywords: [String] = [],
        personShown: [String] = [],
        organisationsShownNames: [String] = [],
        organisationsShownCodes: [String] = [],
        digitalSourceType: DigitalSourceType? = nil,
        urgency: Int? = nil,
        sceneCodes: [String] = [],
        subjectCodes: [String] = [],
        mediaTopics: [IPTCControlledVocabularyTerm] = [],
        genres: [IPTCControlledVocabularyTerm] = [],
        latitude: Double? = nil,
        longitude: Double? = nil,
        creator: String? = nil,
        creators: [String]? = nil,
        creatorJobTitle: String? = nil,
        descriptionWriter: String? = nil,
        credit: String? = nil,
        copyright: String? = nil,
        rightsUsageTerms: String? = nil,
        webStatementOfRights: String? = nil,
        digitalImageGUID: String? = nil,
        imageSupplierImageID: String? = nil,
        imageSuppliers: [EditorialImageSupplier] = [],
        jobId: String? = nil,
        dateCreated: String? = nil,
        captureDate: String? = nil,
        city: String? = nil,
        sublocation: String? = nil,
        provinceState: String? = nil,
        country: String? = nil,
        countryCode: String? = nil,
        event: String? = nil,
        instructions: String? = nil,
        source: String? = nil,
        creatorContactInfo: CreatorContactInfo? = nil,
        locationsCreated: [EditorialLocation] = [],
        locationsShown: [EditorialLocation] = [],
        rating: Int? = nil,
        label: String? = nil,
        cameraRaw: CameraRawSettings? = nil,
        exifOrientation: Int? = nil
    ) {
        self.title = title
        self.localizedTitles = localizedTitles
        self.description = description
        self.extendedDescription = extendedDescription
        self.keywords = keywords
        self.personShown = personShown
        self.organisationsShownNames = organisationsShownNames.uniqued()
        self.organisationsShownCodes = organisationsShownCodes.uniqued()
        self.digitalSourceType = digitalSourceType
        self.urgency = urgency
        self.sceneCodes = IPTCSceneCode.normalizedValues(sceneCodes)
        self.subjectCodes = IPTCSubjectCode.normalizedValues(subjectCodes)
        self.mediaTopics = IPTCControlledVocabularyTerm.normalizedValues(mediaTopics)
        self.genres = IPTCControlledVocabularyTerm.normalizedValues(genres)
        self.latitude = latitude
        self.longitude = longitude
        self.creators = Self.normalizedCreators(creators ?? creator.map { [$0] } ?? [])
        self.creatorJobTitle = creatorJobTitle
        self.descriptionWriter = descriptionWriter
        self.credit = credit
        self.copyright = copyright
        self.rightsUsageTerms = rightsUsageTerms
        self.webStatementOfRights = webStatementOfRights
        self.digitalImageGUID = digitalImageGUID
        self.imageSupplierImageID = imageSupplierImageID
        self.imageSuppliers = EditorialImageSupplier.normalizedValues(imageSuppliers)
        self.jobId = jobId
        self.dateCreated = dateCreated
        self.captureDate = captureDate
        self.city = city
        self.sublocation = sublocation
        self.provinceState = provinceState
        self.country = country
        self.countryCode = ISO3166Country.normalizedAlpha3(countryCode)
        self.event = event
        self.instructions = instructions
        self.source = source
        self.creatorContactInfo = creatorContactInfo
        self.locationsCreated = locationsCreated
        self.locationsShown = locationsShown
        self.rating = rating
        self.label = label
        self.cameraRaw = cameraRaw
        self.exifOrientation = exifOrientation
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        localizedTitles = try container.decodeIfPresent(
            [LocalizedMetadataText].self,
            forKey: .localizedTitles
        )
        description = try container.decodeIfPresent(String.self, forKey: .description)
        extendedDescription = try container.decodeIfPresent(String.self, forKey: .extendedDescription)
        keywords = (try container.decodeIfPresent([String].self, forKey: .keywords) ?? []).uniqued()
        personShown = (try container.decodeIfPresent([String].self, forKey: .personShown) ?? []).uniqued()
        organisationsShownNames = (try container.decodeIfPresent([String].self, forKey: .organisationsShownNames) ?? []).uniqued()
        organisationsShownCodes = (try container.decodeIfPresent([String].self, forKey: .organisationsShownCodes) ?? []).uniqued()
        digitalSourceType = try container.decodeIfPresent(DigitalSourceType.self, forKey: .digitalSourceType)
        urgency = try container.decodeIfPresent(Int.self, forKey: .urgency)
        sceneCodes = IPTCSceneCode.normalizedValues(
            try container.decodeIfPresent([String].self, forKey: .sceneCodes) ?? []
        )
        subjectCodes = IPTCSubjectCode.normalizedValues(
            try container.decodeIfPresent([String].self, forKey: .subjectCodes) ?? []
        )
        mediaTopics = IPTCControlledVocabularyTerm.normalizedValues(
            try container.decodeIfPresent([IPTCControlledVocabularyTerm].self, forKey: .mediaTopics) ?? []
        )
        genres = IPTCControlledVocabularyTerm.normalizedValues(
            try container.decodeIfPresent([IPTCControlledVocabularyTerm].self, forKey: .genres) ?? []
        )
        if let persistedCreators = try container.decodeIfPresent([String].self, forKey: .creators) {
            creators = Self.normalizedCreators(persistedCreators)
        } else {
            creators = Self.normalizedCreators(
                try container.decodeIfPresent(String.self, forKey: .creator).map { [$0] } ?? []
            )
        }
        creatorJobTitle = try container.decodeIfPresent(String.self, forKey: .creatorJobTitle)
        descriptionWriter = try container.decodeIfPresent(String.self, forKey: .descriptionWriter)
        credit = try container.decodeIfPresent(String.self, forKey: .credit)
        copyright = try container.decodeIfPresent(String.self, forKey: .copyright)
        rightsUsageTerms = try container.decodeIfPresent(String.self, forKey: .rightsUsageTerms)
        webStatementOfRights = try container.decodeIfPresent(String.self, forKey: .webStatementOfRights)
        digitalImageGUID = try container.decodeIfPresent(String.self, forKey: .digitalImageGUID)
        imageSupplierImageID = try container.decodeIfPresent(String.self, forKey: .imageSupplierImageID)
        imageSuppliers = EditorialImageSupplier.normalizedValues(
            try container.decodeIfPresent([EditorialImageSupplier].self, forKey: .imageSuppliers) ?? []
        )
        jobId = try container.decodeIfPresent(String.self, forKey: .jobId)
        dateCreated = try container.decodeIfPresent(String.self, forKey: .dateCreated)
        captureDate = try container.decodeIfPresent(String.self, forKey: .captureDate)
        city = try container.decodeIfPresent(String.self, forKey: .city)
        sublocation = try container.decodeIfPresent(String.self, forKey: .sublocation)
        provinceState = try container.decodeIfPresent(String.self, forKey: .provinceState)
        country = try container.decodeIfPresent(String.self, forKey: .country)
        countryCode = ISO3166Country.normalizedAlpha3(
            try container.decodeIfPresent(String.self, forKey: .countryCode)
        )
        event = try container.decodeIfPresent(String.self, forKey: .event)
        instructions = try container.decodeIfPresent(String.self, forKey: .instructions)
        source = try container.decodeIfPresent(String.self, forKey: .source)
        creatorContactInfo = try container.decodeIfPresent(
            CreatorContactInfo.self,
            forKey: .creatorContactInfo
        )
        locationsCreated = try container.decodeIfPresent(
            [EditorialLocation].self,
            forKey: .locationsCreated
        ) ?? []
        locationsShown = try container.decodeIfPresent(
            [EditorialLocation].self,
            forKey: .locationsShown
        ) ?? []
        latitude = try container.decodeIfPresent(Double.self, forKey: .latitude)
        longitude = try container.decodeIfPresent(Double.self, forKey: .longitude)
        rating = try container.decodeIfPresent(Int.self, forKey: .rating)
        label = try container.decodeIfPresent(String.self, forKey: .label)
        // cameraRaw and exifOrientation are not decoded — sourced from XMP only
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(title, forKey: .title)
        try container.encodeIfPresent(localizedTitles, forKey: .localizedTitles)
        try container.encodeIfPresent(description, forKey: .description)
        try container.encodeIfPresent(extendedDescription, forKey: .extendedDescription)
        try container.encode(keywords, forKey: .keywords)
        try container.encode(personShown, forKey: .personShown)
        try container.encode(organisationsShownNames, forKey: .organisationsShownNames)
        try container.encode(organisationsShownCodes, forKey: .organisationsShownCodes)
        try container.encodeIfPresent(digitalSourceType, forKey: .digitalSourceType)
        try container.encodeIfPresent(urgency, forKey: .urgency)
        try container.encode(sceneCodes, forKey: .sceneCodes)
        try container.encode(subjectCodes, forKey: .subjectCodes)
        try container.encode(mediaTopics, forKey: .mediaTopics)
        try container.encode(genres, forKey: .genres)
        try container.encode(creators, forKey: .creators)
        // Keep the shipped scalar key writable for older Photo Agent builds and integrations.
        try container.encodeIfPresent(creator, forKey: .creator)
        try container.encodeIfPresent(creatorJobTitle, forKey: .creatorJobTitle)
        try container.encodeIfPresent(descriptionWriter, forKey: .descriptionWriter)
        try container.encodeIfPresent(credit, forKey: .credit)
        try container.encodeIfPresent(copyright, forKey: .copyright)
        try container.encodeIfPresent(rightsUsageTerms, forKey: .rightsUsageTerms)
        try container.encodeIfPresent(webStatementOfRights, forKey: .webStatementOfRights)
        try container.encodeIfPresent(digitalImageGUID, forKey: .digitalImageGUID)
        try container.encodeIfPresent(imageSupplierImageID, forKey: .imageSupplierImageID)
        try container.encode(imageSuppliers, forKey: .imageSuppliers)
        try container.encodeIfPresent(jobId, forKey: .jobId)
        // `dateCreated` deliberately remains the shipped scalar JSON key.
        try container.encodeIfPresent(dateCreated, forKey: .dateCreated)
        try container.encodeIfPresent(captureDate, forKey: .captureDate)
        try container.encodeIfPresent(city, forKey: .city)
        try container.encodeIfPresent(sublocation, forKey: .sublocation)
        try container.encodeIfPresent(provinceState, forKey: .provinceState)
        try container.encodeIfPresent(country, forKey: .country)
        try container.encodeIfPresent(countryCode, forKey: .countryCode)
        try container.encodeIfPresent(event, forKey: .event)
        try container.encodeIfPresent(instructions, forKey: .instructions)
        try container.encodeIfPresent(source, forKey: .source)
        try container.encodeIfPresent(creatorContactInfo, forKey: .creatorContactInfo)
        try container.encode(locationsCreated, forKey: .locationsCreated)
        try container.encode(locationsShown, forKey: .locationsShown)
        try container.encodeIfPresent(latitude, forKey: .latitude)
        try container.encodeIfPresent(longitude, forKey: .longitude)
        try container.encodeIfPresent(rating, forKey: .rating)
        try container.encodeIfPresent(label, forKey: .label)
    }

    nonisolated static func normalizedCreators(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// Familiar semicolon-separated editor presentation, separate from writer transport.
    /// Quote delimiter-bearing names so switching between text and individual rows is lossless.
    nonisolated static func creatorEditorValue(_ values: [String]) -> String {
        values.map { value in
            if value.contains(";") || value.contains("\"") {
                return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            }
            return value
        }.joined(separator: "; ")
    }

    nonisolated static func creators(fromEditorValue text: String) -> [String] {
        var values: [String] = []
        var value = ""
        var quoted = false
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            let next = text.index(after: index)
            if character == "\"", quoted {
                if next < text.endIndex, text[next] == "\"" {
                    value.append("\"")
                    index = text.index(after: next)
                    continue
                }
                quoted = false
            } else if character == "\"", value.trimmingCharacters(in: .whitespaces).isEmpty {
                quoted = true
            } else if character == ";", !quoted {
                values.append(value)
                value = ""
            } else {
                value.append(character)
            }
            index = next
        }
        values.append(value)
        return normalizedCreators(values)
    }

    /// Validated typed view of the shipped lexical Date Created string. Invalid legacy values
    /// remain preservable through `dateCreated`; new typed writes are always valid and exact.
    var editorialDateCreated: EditorialDateCreated? {
        get { dateCreated.flatMap { try? EditorialDateCreated(parsing: $0) } }
        set { dateCreated = newValue?.lexicalValue }
    }
}

extension IPTCMetadata {
    /// Returns true if any user-facing IPTC fields differ between self and another metadata instance.
    func hasIPTCDifferences(from other: IPTCMetadata) -> Bool {
        title != other.title
            || localizedTitles != other.localizedTitles
            || description != other.description
            || extendedDescription != other.extendedDescription
            || keywords != other.keywords
            || personShown != other.personShown
            || organisationsShownNames != other.organisationsShownNames
            || organisationsShownCodes != other.organisationsShownCodes
            || digitalSourceType != other.digitalSourceType
            || urgency != other.urgency
            || sceneCodes != other.sceneCodes
            || subjectCodes != other.subjectCodes
            || mediaTopics != other.mediaTopics
            || genres != other.genres
            || creators != other.creators
            || creatorJobTitle != other.creatorJobTitle
            || descriptionWriter != other.descriptionWriter
            || credit != other.credit
            || copyright != other.copyright
            || rightsUsageTerms != other.rightsUsageTerms
            || webStatementOfRights != other.webStatementOfRights
            || digitalImageGUID != other.digitalImageGUID
            || imageSupplierImageID != other.imageSupplierImageID
            || imageSuppliers != other.imageSuppliers
            || jobId != other.jobId
            || dateCreated != other.dateCreated
            || city != other.city
            || sublocation != other.sublocation
            || provinceState != other.provinceState
            || country != other.country
            || countryCode != other.countryCode
            || event != other.event
            || instructions != other.instructions
            || source != other.source
            || creatorContactInfo != other.creatorContactInfo
            || Set(locationsCreated) != Set(other.locationsCreated)
            || Set(locationsShown) != Set(other.locationsShown)
    }

    /// Whether any descriptive (editor-managed) field carries a value. The field set
    /// mirrors `SidecarReconciliation.descriptiveFieldsDiffer` / `toOverwriteFields()`.
    /// A sidecar without descriptive content (e.g. develop-settings-only `.xmp` written
    /// by `saveCameraRawOnly`) is not an IPTC record and must never be treated as one —
    /// neither authoritatively on read nor as an overwrite source on export.
    nonisolated var hasDescriptiveContent: Bool {
        if let title, !title.isEmpty { return true }
        // Non-nil is authoritative even when empty: [] is an explicit localized-Title clear.
        if localizedTitles != nil { return true }
        if let description, !description.isEmpty { return true }
        if let extendedDescription, !extendedDescription.isEmpty { return true }
        if !keywords.isEmpty { return true }
        if !personShown.isEmpty { return true }
        if !organisationsShownNames.isEmpty { return true }
        if !organisationsShownCodes.isEmpty { return true }
        if digitalSourceType != nil { return true }
        if urgency != nil { return true }
        if !sceneCodes.isEmpty { return true }
        if !subjectCodes.isEmpty { return true }
        if !mediaTopics.isEmpty { return true }
        if !genres.isEmpty { return true }
        if !creators.isEmpty { return true }
        if let creatorJobTitle, !creatorJobTitle.isEmpty { return true }
        if let descriptionWriter, !descriptionWriter.isEmpty { return true }
        if let credit, !credit.isEmpty { return true }
        if let copyright, !copyright.isEmpty { return true }
        if let rightsUsageTerms, !rightsUsageTerms.isEmpty { return true }
        if let webStatementOfRights, !webStatementOfRights.isEmpty { return true }
        if let digitalImageGUID, !digitalImageGUID.isEmpty { return true }
        if let imageSupplierImageID, !imageSupplierImageID.isEmpty { return true }
        if !imageSuppliers.isEmpty { return true }
        if let jobId, !jobId.isEmpty { return true }
        if let dateCreated, !dateCreated.isEmpty { return true }
        if let city, !city.isEmpty { return true }
        if let sublocation, !sublocation.isEmpty { return true }
        if let provinceState, !provinceState.isEmpty { return true }
        if let country, !country.isEmpty { return true }
        if let countryCode, !countryCode.isEmpty { return true }
        if let event, !event.isEmpty { return true }
        if let instructions, !instructions.isEmpty { return true }
        if let source, !source.isEmpty { return true }
        if let creatorContactInfo, !creatorContactInfo.isEmpty { return true }
        if locationsCreated.contains(where: { !$0.isEmpty }) { return true }
        if locationsShown.contains(where: { !$0.isEmpty }) { return true }
        return false
    }

    /// Photo Mechanic-style read of a sidecar record: the record's *descriptive* fields
    /// replace `self`'s wholesale — a field absent from the record stays cleared rather
    /// than inheriting the embedded value (unlike `merged(preferring:)`, which skips
    /// empties). Everything outside the descriptive domain keeps the additive merge:
    /// GPS, rating, label, capture date, Camera Raw, and orientation come from the
    /// record only when present.
    ///
    /// Only call this when `record.hasDescriptiveContent` — for develop-only sidecars
    /// use `merged(preferring:)` so embedded descriptive values show through.
    nonisolated func replacingDescriptiveFields(from record: IPTCMetadata) -> IPTCMetadata {
        var result = self

        result.title = record.title
        // Localized Title was not modeled by legacy sidecars. Preserve embedded alternatives when
        // the record has nil; only a modeled non-nil value (including explicit []) is authoritative.
        if let localizedTitles = record.localizedTitles {
            result.localizedTitles = localizedTitles
        }
        result.description = record.description
        result.extendedDescription = record.extendedDescription
        result.keywords = record.keywords
        result.personShown = record.personShown
        result.organisationsShownNames = record.organisationsShownNames
        result.organisationsShownCodes = record.organisationsShownCodes
        result.digitalSourceType = record.digitalSourceType
        result.urgency = record.urgency
        result.sceneCodes = record.sceneCodes
        result.subjectCodes = record.subjectCodes
        result.mediaTopics = record.mediaTopics
        result.genres = record.genres
        result.creators = record.creators
        result.creatorJobTitle = record.creatorJobTitle
        result.descriptionWriter = record.descriptionWriter
        result.credit = record.credit
        result.copyright = record.copyright
        result.rightsUsageTerms = record.rightsUsageTerms
        result.webStatementOfRights = record.webStatementOfRights
        result.digitalImageGUID = record.digitalImageGUID
        result.imageSupplierImageID = record.imageSupplierImageID
        result.imageSuppliers = record.imageSuppliers
        result.jobId = record.jobId
        result.dateCreated = record.dateCreated
        result.city = record.city
        result.sublocation = record.sublocation
        result.provinceState = record.provinceState
        result.country = record.country
        result.countryCode = record.countryCode
        result.event = record.event
        result.instructions = record.instructions
        result.source = record.source
        result.creatorContactInfo = record.creatorContactInfo
        result.locationsCreated = record.locationsCreated
        result.locationsShown = record.locationsShown

        if let value = record.captureDate, !value.isEmpty { result.captureDate = value }
        if let value = record.latitude { result.latitude = value }
        if let value = record.longitude { result.longitude = value }
        if let value = record.rating { result.rating = value }
        if let value = record.label { result.label = value }
        if let recordCRS = record.cameraRaw, !recordCRS.isEmpty {
            if let existingCRS = result.cameraRaw {
                result.cameraRaw = existingCRS.merged(preferring: recordCRS)
            } else {
                result.cameraRaw = recordCRS
            }
        }
        if let recordOrientation = record.exifOrientation {
            result.exifOrientation = recordOrientation
        }

        return result
    }

    nonisolated func merged(preferring override: IPTCMetadata) -> IPTCMetadata {
        var result = self

        if let value = override.title, !value.isEmpty { result.title = value }
        if let value = override.localizedTitles { result.localizedTitles = value }
        if let value = override.description, !value.isEmpty { result.description = value }
        if let value = override.extendedDescription, !value.isEmpty { result.extendedDescription = value }
        if !override.keywords.isEmpty { result.keywords = override.keywords }
        if !override.personShown.isEmpty { result.personShown = override.personShown }
        if !override.organisationsShownNames.isEmpty { result.organisationsShownNames = override.organisationsShownNames }
        if !override.organisationsShownCodes.isEmpty { result.organisationsShownCodes = override.organisationsShownCodes }
        if let value = override.digitalSourceType { result.digitalSourceType = value }
        if let value = override.urgency { result.urgency = value }
        if !override.sceneCodes.isEmpty { result.sceneCodes = override.sceneCodes }
        if !override.subjectCodes.isEmpty { result.subjectCodes = override.subjectCodes }
        if !override.mediaTopics.isEmpty { result.mediaTopics = override.mediaTopics }
        if !override.genres.isEmpty { result.genres = override.genres }
        if !override.creators.isEmpty { result.creators = override.creators }
        if let value = override.creatorJobTitle, !value.isEmpty { result.creatorJobTitle = value }
        if let value = override.descriptionWriter, !value.isEmpty { result.descriptionWriter = value }
        if let value = override.credit, !value.isEmpty { result.credit = value }
        if let value = override.copyright, !value.isEmpty { result.copyright = value }
        if let value = override.rightsUsageTerms, !value.isEmpty { result.rightsUsageTerms = value }
        if let value = override.webStatementOfRights, !value.isEmpty { result.webStatementOfRights = value }
        if let value = override.digitalImageGUID, !value.isEmpty { result.digitalImageGUID = value }
        if let value = override.imageSupplierImageID, !value.isEmpty { result.imageSupplierImageID = value }
        if !override.imageSuppliers.isEmpty { result.imageSuppliers = override.imageSuppliers }
        if let value = override.jobId, !value.isEmpty { result.jobId = value }
        if let value = override.dateCreated, !value.isEmpty { result.dateCreated = value }
        if let value = override.captureDate, !value.isEmpty { result.captureDate = value }
        if let value = override.city, !value.isEmpty { result.city = value }
        if let value = override.sublocation, !value.isEmpty { result.sublocation = value }
        if let value = override.provinceState, !value.isEmpty { result.provinceState = value }
        if let value = override.country, !value.isEmpty { result.country = value }
        if let value = override.countryCode, !value.isEmpty { result.countryCode = value }
        if let value = override.event, !value.isEmpty { result.event = value }
        if let value = override.instructions, !value.isEmpty { result.instructions = value }
        if let value = override.source, !value.isEmpty { result.source = value }
        if let value = override.creatorContactInfo, !value.isEmpty {
            result.creatorContactInfo = value
        }
        if override.locationsCreated.contains(where: { !$0.isEmpty }) {
            result.locationsCreated = override.locationsCreated
        }
        if override.locationsShown.contains(where: { !$0.isEmpty }) {
            result.locationsShown = override.locationsShown
        }
        if let value = override.latitude { result.latitude = value }
        if let value = override.longitude { result.longitude = value }
        if let value = override.rating { result.rating = value }
        if let value = override.label { result.label = value }
        // CameraRaw: prefer override (XMP) when it has data
        if let overrideCRS = override.cameraRaw, !overrideCRS.isEmpty {
            if let existingCRS = result.cameraRaw {
                result.cameraRaw = existingCRS.merged(preferring: overrideCRS)
            } else {
                result.cameraRaw = overrideCRS
            }
        }
        if let overrideOrientation = override.exifOrientation {
            result.exifOrientation = overrideOrientation
        }

        return result
    }
}

extension IPTCMetadata {
    /// Convert editable IPTC fields to a metadata write-key dictionary.
    /// Excludes rating, label, cameraRaw, and orientation (managed separately).
    nonisolated func toWriteFields() -> [MetadataFieldKey: String] {
        var fields: [MetadataFieldKey: String] = [:]
        if let v = title { fields[.headline] = v }
        if let v = description { fields[.description] = v }
        if let v = extendedDescription { fields[.extendedDescription] = v }
        if !keywords.isEmpty { fields[.subject] = keywords.joined(separator: ", ") }
        if !personShown.isEmpty { fields[.personInImage] = personShown.joined(separator: ", ") }
        if !organisationsShownNames.isEmpty { fields[.organisationInImageName] = organisationsShownNames.joined(separator: ", ") }
        if !organisationsShownCodes.isEmpty { fields[.organisationInImageCode] = organisationsShownCodes.joined(separator: ", ") }
        if let v = digitalSourceType { fields[.digitalSourceType] = v.newsCodeURI }
        if let v = urgency { fields[.urgency] = String(v) }
        if !sceneCodes.isEmpty { fields[.scene] = sceneCodes.joined(separator: ", ") }
        if !subjectCodes.isEmpty { fields[.subjectCode] = subjectCodes.joined(separator: ", ") }
        if !mediaTopics.isEmpty { fields[.mediaTopic] = mediaTopics.map(\.termIdentifier).joined(separator: ", ") }
        if !genres.isEmpty { fields[.genre] = genres.map(\.termIdentifier).joined(separator: ", ") }
        if let v = creatorTransportValue { fields[.creator] = v }
        if let v = creatorJobTitle { fields[.creatorJobTitle] = v }
        if let v = descriptionWriter { fields[.descriptionWriter] = v }
        if let v = credit { fields[.credit] = v }
        if let v = copyright { fields[.rights] = v }
        if let v = rightsUsageTerms { fields[.rightsUsageTerms] = v }
        if let v = webStatementOfRights { fields[.webStatementOfRights] = v }
        if let v = digitalImageGUID { fields[.digitalImageGUID] = v }
        if let v = imageSupplierImageID { fields[.imageSupplierImageID] = v }
        if let v = EditorialImageSupplier.canonicalJSONString(for: imageSuppliers) {
            fields[.imageSupplier] = v
        }
        if let v = jobId { fields[.transmissionReference] = v }
        if let v = dateCreated { fields[.dateCreated] = v }
        if let v = city { fields[.city] = v }
        if let v = sublocation { fields[.sublocation] = v }
        if let v = provinceState { fields[.provinceState] = v }
        if let v = country { fields[.country] = v }
        if let v = countryCode { fields[.countryCode] = v }
        if let v = event { fields[.event] = v }
        if let v = instructions { fields[.instructions] = v }
        if let v = source { fields[.source] = v }
        if let lat = latitude, let lon = longitude {
            fields[.gpsLatitude] = String(abs(lat))
            fields[.gpsLatitudeRef] = lat >= 0 ? "N" : "S"
            fields[.gpsLongitude] = String(abs(lon))
            fields[.gpsLongitudeRef] = lon >= 0 ? "E" : "W"
        }
        return fields
    }

    /// Like `toWriteFields()` but emits an empty string for every *cleared* descriptive
    /// field, so applying it replaces the target's descriptive metadata instead of only
    /// overlaying present values. Used on export, where the sidecar is the authoritative
    /// edited state: a field the user cleared must not survive from the source file's
    /// embedded metadata.
    ///
    /// GPS is deliberately additive (written only when present, never force-cleared):
    /// coordinates are technical source data that a sidecar — especially one written by
    /// an external tool, or with GPS in a format our parser can't read — may legitimately
    /// omit, and force-clearing would strip valid camera GPS from the export. Camera Raw,
    /// rating, and label are excluded (managed separately).
    nonisolated func toOverwriteFields() -> [MetadataFieldKey: String] {
        var fields: [MetadataFieldKey: String] = [:]
        fields[.headline] = title ?? ""
        fields[.description] = description ?? ""
        fields[.extendedDescription] = extendedDescription ?? ""
        fields[.subject] = keywords.uniqued().joined(separator: ", ")
        fields[.personInImage] = personShown.uniqued().joined(separator: ", ")
        fields[.organisationInImageName] = organisationsShownNames.uniqued().joined(separator: ", ")
        fields[.organisationInImageCode] = organisationsShownCodes.uniqued().joined(separator: ", ")
        fields[.digitalSourceType] = digitalSourceType?.newsCodeURI ?? ""
        fields[.urgency] = urgency.map(String.init) ?? ""
        fields[.scene] = sceneCodes.uniqued().joined(separator: ", ")
        fields[.subjectCode] = subjectCodes.uniqued().joined(separator: ", ")
        fields[.mediaTopic] = mediaTopics.map(\.termIdentifier).uniqued().joined(separator: ", ")
        fields[.genre] = genres.map(\.termIdentifier).uniqued().joined(separator: ", ")
        fields[.creator] = creatorTransportValue ?? ""
        fields[.creatorJobTitle] = creatorJobTitle ?? ""
        fields[.descriptionWriter] = descriptionWriter ?? ""
        fields[.credit] = credit ?? ""
        fields[.rights] = copyright ?? ""
        fields[.rightsUsageTerms] = rightsUsageTerms ?? ""
        fields[.webStatementOfRights] = webStatementOfRights ?? ""
        fields[.digitalImageGUID] = digitalImageGUID ?? ""
        fields[.imageSupplierImageID] = imageSupplierImageID ?? ""
        fields[.imageSupplier] = EditorialImageSupplier.canonicalJSONString(for: imageSuppliers) ?? ""
        fields[.transmissionReference] = jobId ?? ""
        fields[.dateCreated] = dateCreated ?? ""
        fields[.city] = city ?? ""
        fields[.sublocation] = sublocation ?? ""
        fields[.provinceState] = provinceState ?? ""
        fields[.country] = country ?? ""
        fields[.countryCode] = countryCode ?? ""
        fields[.event] = event ?? ""
        fields[.instructions] = instructions ?? ""
        fields[.source] = source ?? ""
        if let lat = latitude, let lon = longitude {
            fields[.gpsLatitude] = String(abs(lat))
            fields[.gpsLatitudeRef] = lat >= 0 ? "N" : "S"
            fields[.gpsLongitude] = String(abs(lon))
            fields[.gpsLongitudeRef] = lon >= 0 ? "E" : "W"
        }
        return fields
    }

    /// Backward-compatible writer transport: a single creator remains the shipped scalar value;
    /// multiple creators use a lossless JSON array which the write engine recognizes.
    nonisolated var creatorTransportValue: String? {
        let values = Self.normalizedCreators(creators)
        guard !values.isEmpty else { return nil }
        if values.count == 1 { return values[0] }
        guard let data = try? JSONEncoder().encode(values) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    nonisolated static func creators(fromTransportValue value: String) -> [String] {
        if let data = value.data(using: .utf8),
           let decoded = try? JSONDecoder().decode([String].self, from: data) {
            return normalizedCreators(decoded)
        }
        return normalizedCreators([value])
    }
}

nonisolated enum DigitalSourceType: String, Codable, CaseIterable, Sendable {
    case digitalCapture = "digitalCapture"
    case computationalCapture = "computationalCapture"
    case negativeFilm = "negativeFilm"
    case positiveFilm = "positiveFilm"
    case print = "print"
    case humanEdits = "humanEdits"
    case compositeWithTrainedAlgorithmicMedia = "compositeWithTrainedAlgorithmicMedia"
    case algorithmicallyEnhanced = "algorithmicallyEnhanced"
    case digitalCreation = "digitalCreation"
    case dataDrivenMedia = "dataDrivenMedia"
    case trainedAlgorithmicMedia = "trainedAlgorithmicMedia"
    case algorithmicMedia = "algorithmicMedia"
    case screenCapture = "screenCapture"
    case virtualRecording = "virtualRecording"
    case composite = "composite"
    case compositeCapture = "compositeCapture"
    case compositeSynthetic = "compositeSynthetic"

    /// IPTC Photo Metadata 2025.1 defines DigitalSourceType as an external URI from the required
    /// Digital Source Type NewsCodes vocabulary. Keep the enum's short raw values for stable
    /// app-side JSON/template compatibility, but always use this canonical URI at the XMP boundary.
    static let newsCodeSchemeURI = "http://cv.iptc.org/newscodes/digitalsourcetype/"

    var newsCodeURI: String {
        Self.newsCodeSchemeURI + rawValue
    }

    /// Accept the canonical URI as well as legacy values written by older Photo Agent builds.
    /// The HTTPS spelling and QCode form are tolerated because other tools may normalize the
    /// vocabulary URL or expose the compact identifier instead of the stored URI.
    init?(metadataValue: String) {
        let value = metadataValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if let direct = Self(rawValue: value) {
            self = direct
            return
        }

        let identifier: String?
        if value.hasPrefix(Self.newsCodeSchemeURI) {
            identifier = String(value.dropFirst(Self.newsCodeSchemeURI.count))
        } else {
            let httpsScheme = "https://cv.iptc.org/newscodes/digitalsourcetype/"
            if value.hasPrefix(httpsScheme) {
                identifier = String(value.dropFirst(httpsScheme.count))
            } else if value.hasPrefix("digsrctype:") {
                identifier = String(value.dropFirst("digsrctype:".count))
            } else {
                identifier = nil
            }
        }

        guard let identifier, let parsed = Self(rawValue: identifier) else { return nil }
        self = parsed
    }

    var displayName: String {
        switch self {
        case .digitalCapture: return String(localized: "Digital Capture")
        case .computationalCapture: return String(localized: "Computational Capture")
        case .negativeFilm: return String(localized: "Scanned Negative")
        case .positiveFilm: return String(localized: "Scanned Positive")
        case .print: return String(localized: "Scanned Print")
        case .humanEdits: return String(localized: "Human-Edited")
        case .compositeWithTrainedAlgorithmicMedia: return String(localized: "Edited Using Generative AI")
        case .algorithmicallyEnhanced: return String(localized: "Algorithmically Altered")
        case .digitalCreation: return String(localized: "Digital Creation")
        case .dataDrivenMedia: return String(localized: "Data-Driven Media")
        case .trainedAlgorithmicMedia: return String(localized: "Created Using Generative AI")
        case .algorithmicMedia: return String(localized: "Pure Algorithmic Media")
        case .screenCapture: return String(localized: "Screen Capture")
        case .virtualRecording: return String(localized: "Virtual Event Recording")
        case .composite: return String(localized: "Composite (Unspecified Elements)")
        case .compositeCapture: return String(localized: "Composite (Capture)")
        case .compositeSynthetic: return String(localized: "Composite (Includes Generative AI)")
        }
    }
}

/// One entry from the IPTC Scene NewsCodes controlled vocabulary.
///
/// IPTC Photo Metadata 2025.1 stores Scene as an unordered XMP bag of six-digit codes. The
/// vocabulary names are presentation-only: JSON, templates, XMP, verification, and validation
/// keep the stable code so a localized label can never leak into metadata.
nonisolated struct IPTCSceneCode: Hashable, Sendable {
    let code: String
    let name: String

    static let schemeURI = "http://cv.iptc.org/newscodes/scene/"

    /// IPTC Scene NewsCodes snapshot used by the 2025.1 editorial baseline (CC BY 4.0).
    static let all: [Self] = [
        .init(code: "010100", name: String(localized: "Headshot", comment: "IPTC Scene NewsCode name")),
        .init(code: "010200", name: String(localized: "Half-length", comment: "IPTC Scene NewsCode name")),
        .init(code: "010300", name: String(localized: "Full-length", comment: "IPTC Scene NewsCode name")),
        .init(code: "010400", name: String(localized: "Profile", comment: "IPTC Scene NewsCode name")),
        .init(code: "010500", name: String(localized: "Rear view", comment: "IPTC Scene NewsCode name")),
        .init(code: "010600", name: String(localized: "Single", comment: "IPTC Scene NewsCode name")),
        .init(code: "010700", name: String(localized: "Couple", comment: "IPTC Scene NewsCode name")),
        .init(code: "010800", name: String(localized: "Two", comment: "IPTC Scene NewsCode name")),
        .init(code: "010900", name: String(localized: "Group", comment: "IPTC Scene NewsCode name")),
        .init(code: "011000", name: String(localized: "General view", comment: "IPTC Scene NewsCode name")),
        .init(code: "011100", name: String(localized: "Panoramic view", comment: "IPTC Scene NewsCode name")),
        .init(code: "011200", name: String(localized: "Aerial view", comment: "IPTC Scene NewsCode name")),
        .init(code: "011300", name: String(localized: "Under-water", comment: "IPTC Scene NewsCode name")),
        .init(code: "011400", name: String(localized: "Night scene", comment: "IPTC Scene NewsCode name")),
        .init(code: "011500", name: String(localized: "Satellite", comment: "IPTC Scene NewsCode name")),
        .init(code: "011600", name: String(localized: "Exterior view", comment: "IPTC Scene NewsCode name")),
        .init(code: "011700", name: String(localized: "Interior view", comment: "IPTC Scene NewsCode name")),
        .init(code: "011800", name: String(localized: "Close-up", comment: "IPTC Scene NewsCode name")),
        .init(code: "011900", name: String(localized: "Action", comment: "IPTC Scene NewsCode name")),
        .init(code: "012000", name: String(localized: "Performing", comment: "IPTC Scene NewsCode name")),
        .init(code: "012100", name: String(localized: "Posing", comment: "IPTC Scene NewsCode name")),
        .init(code: "012200", name: String(localized: "Symbolic", comment: "IPTC Scene NewsCode name")),
        .init(code: "012300", name: String(localized: "Off-beat", comment: "IPTC Scene NewsCode name")),
        .init(code: "012400", name: String(localized: "Movie scene", comment: "IPTC Scene NewsCode name")),
    ]

    static let currentCodes = Set(all.map(\.code))

    var displayValue: String { "\(code) — \(name)" }

    /// Accept common URI and QCode projections on read, but always store the six-digit value
    /// required by the Photo Metadata standard. Unknown plain values remain unchanged so an
    /// unrelated edit cannot silently erase third-party metadata; validation surfaces them.
    static func normalizedValue(_ rawValue: String) -> String {
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return "" }

        let candidate: String
        if value.hasPrefix(schemeURI) {
            candidate = String(value.dropFirst(schemeURI.count))
        } else {
            let httpsScheme = "https://cv.iptc.org/newscodes/scene/"
            if value.hasPrefix(httpsScheme) {
                candidate = String(value.dropFirst(httpsScheme.count))
            } else if value.hasPrefix("scn:") {
                candidate = String(value.dropFirst("scn:".count))
            } else {
                candidate = value
            }
        }

        if candidate.count == 6, candidate.allSatisfy(\.isNumber) {
            return candidate
        }
        return value
    }

    /// Converts a type-ahead display label back to its code without broadening the normalization
    /// accepted at metadata boundaries. This keeps unknown third-party strings lossless.
    static func normalizedEditorValue(_ rawValue: String) -> String {
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if let entry = all.first(where: { $0.displayValue == value }) {
            return entry.code
        }
        return normalizedValue(value)
    }

    static func normalizedValues(_ values: [String]) -> [String] {
        values.map(normalizedValue).filter { !$0.isEmpty }.uniqued()
    }

    static func isCurrent(_ value: String) -> Bool {
        currentCodes.contains(normalizedValue(value))
    }

    static func entry(for value: String) -> Self? {
        let code = normalizedValue(value)
        return all.first { $0.code == code }
    }
}

nonisolated extension Array where Element: Hashable {
    /// Returns the array with duplicates removed, preserving the order of first occurrences.
    func uniqued() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}

extension IPTCMetadata {
    /// The descriptive record Copy IPTC carries to other photos (every IPTC Core/Extension field
    /// the editor shows, incl. location, instructions, source and creator contact info).
    /// Per-image identity (Digital Image GUID, capture date), rating/label and develop and
    /// orientation state never travel.
    nonisolated var copyableIPTCRecord: IPTCMetadata {
        var copy = self
        copy.digitalImageGUID = nil
        copy.captureDate = nil
        copy.rating = nil
        copy.label = nil
        copy.cameraRaw = nil
        copy.exifOrientation = nil
        return copy
    }

    /// Canonical list of human-readable field names that differ between `original` and `self`.
    /// Shared by the metadata inspector and browser pending-status badges so tooltips and
    /// pending summaries never drift or drop newer IPTC fields.
    nonisolated func changedFieldNames(from original: IPTCMetadata, includeOrientation: Bool = false) -> [String] {
        var names: [String] = []
        if title != original.title { names.append("Headline") }
        if localizedTitles != original.localizedTitles { names.append("Localized Titles") }
        if description != original.description { names.append("Description") }
        if extendedDescription != original.extendedDescription { names.append("Extended Description") }
        if keywords != original.keywords { names.append("Keywords") }
        if personShown != original.personShown { names.append("Person Shown") }
        if organisationsShownNames != original.organisationsShownNames { names.append("Organisation Shown Name") }
        if organisationsShownCodes != original.organisationsShownCodes { names.append("Organisation Shown Code") }
        if sceneCodes != original.sceneCodes { names.append("Scene Code") }
        if subjectCodes != original.subjectCodes { names.append("Subject Code") }
        if mediaTopics != original.mediaTopics { names.append("Media Topic") }
        if genres != original.genres { names.append("Genre") }
        if copyright != original.copyright { names.append("Copyright") }
        if rightsUsageTerms != original.rightsUsageTerms { names.append("Rights Usage Terms") }
        if webStatementOfRights != original.webStatementOfRights { names.append("Web Statement of Rights") }
        if digitalImageGUID != original.digitalImageGUID { names.append("Digital Image GUID") }
        if imageSupplierImageID != original.imageSupplierImageID { names.append("Image Supplier Image ID") }
        if imageSuppliers != original.imageSuppliers { names.append("Image Supplier") }
        if jobId != original.jobId { names.append("Job ID") }
        if creators != original.creators { names.append("Creator") }
        if creatorJobTitle != original.creatorJobTitle { names.append("Creator Job Title") }
        if creatorContactInfo != original.creatorContactInfo { names.append("Creator Contact Info") }
        if descriptionWriter != original.descriptionWriter { names.append("Description Writer") }
        if credit != original.credit { names.append("Credit") }
        if city != original.city { names.append("City") }
        if sublocation != original.sublocation { names.append("Sublocation") }
        if provinceState != original.provinceState { names.append("State / Province") }
        if country != original.country { names.append("Country") }
        if countryCode != original.countryCode { names.append("Country Code") }
        if Set(locationsCreated) != Set(original.locationsCreated) { names.append("Location Created") }
        if Set(locationsShown) != Set(original.locationsShown) { names.append("Location Shown") }
        if event != original.event { names.append("Event") }
        if instructions != original.instructions { names.append("Instructions") }
        if source != original.source { names.append("Source") }
        if digitalSourceType != original.digitalSourceType { names.append("Digital Source Type") }
        if urgency != original.urgency { names.append("Urgency") }
        if rating != original.rating { names.append("Rating") }
        if label != original.label { names.append("Label") }
        if includeOrientation, exifOrientation != original.exifOrientation { names.append("Orientation") }
        if latitude != original.latitude || longitude != original.longitude { names.append("GPS Coordinates") }
        if dateCreated != original.dateCreated { names.append("Date Created") }
        if captureDate != original.captureDate { names.append("Capture Date") }
        return names
    }

    /// Display-time translation of a name returned by `changedFieldNames(from:)`. The names
    /// themselves stay English because callers match on them (e.g. "Orientation"); call this
    /// only when presenting them in the UI. Unknown names pass through unchanged.
    nonisolated static func localizedFieldName(_ englishName: String) -> String {
        switch englishName {
        case "Headline": String(localized: "Headline")
        case "Localized Titles": String(localized: "Localized Titles")
        case "Description": String(localized: "Description")
        case "Extended Description": String(localized: "Extended Description")
        case "Keywords": String(localized: "Keywords")
        case "Person Shown": String(localized: "Person Shown")
        case "Organisation Shown Name": String(localized: "Organisation Shown Name")
        case "Organisation Shown Code": String(localized: "Organisation Shown Code")
        case "Scene Code": String(localized: "Scene Code")
        case "Subject Code": String(localized: "Subject Code")
        case "Media Topic": String(localized: "Media Topic")
        case "Genre": String(localized: "Genre")
        case "Copyright": String(localized: "Copyright")
        case "Rights Usage Terms": String(localized: "Rights Usage Terms")
        case "Web Statement of Rights": String(localized: "Web Statement of Rights")
        case "Digital Image GUID": String(localized: "Digital Image GUID")
        case "Image Supplier Image ID": String(localized: "Image Supplier Image ID")
        case "Image Supplier": String(localized: "Image Supplier")
        case "Job ID": String(localized: "Job ID")
        case "Creator": String(localized: "Creator")
        case "Creator Job Title": String(localized: "Creator Job Title")
        case "Creator Contact Info": String(localized: "Creator Contact Info")
        case "Description Writer": String(localized: "Description Writer")
        case "Credit": String(localized: "Credit")
        case "City": String(localized: "City")
        case "Sublocation": String(localized: "Sublocation")
        case "State / Province": String(localized: "State / Province")
        case "Country": String(localized: "Country")
        case "Country Code": String(localized: "Country Code")
        case "Location Created": String(localized: "Location Created")
        case "Location Shown": String(localized: "Location Shown")
        case "Event": String(localized: "Event")
        case "Instructions": String(localized: "Instructions")
        case "Source": String(localized: "Source")
        case "Digital Source Type": String(localized: "Digital Source Type")
        case "Urgency": String(localized: "Urgency")
        case "Rating": String(localized: "Rating")
        case "Label": String(localized: "Label", comment: "Metadata field name: colour label")
        case "Orientation": String(localized: "Orientation")
        case "GPS Coordinates": String(localized: "GPS Coordinates")
        case "Date Created": String(localized: "Date Created")
        case "Capture Date": String(localized: "Capture Date")
        default: englishName
        }
    }
}
