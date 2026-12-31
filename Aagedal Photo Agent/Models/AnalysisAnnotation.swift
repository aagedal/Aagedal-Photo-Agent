import CoreGraphics
import Foundation

nonisolated enum AnalysisAnnotationKind: String, Codable, CaseIterable, Sendable {
    case line
    case arrow
    case distance
    case rectangle
    case ellipse
    case polygon
    case label
    case counter
}

/// A point in the original image's display-oriented coordinate space.
///
/// Both axes use the closed `0...1` interval with a top-left origin. Keeping annotation
/// geometry in this space makes it independent of preview size and zoom while the shared
/// `DisplayImageTransform` remains responsible for source-pixel and report conversions.
nonisolated struct AnalysisNormalizedPoint: Codable, Equatable, Sendable {
    var x: Double
    var y: Double

    var isValid: Bool {
        x.isFinite && y.isFinite && (0...1).contains(x) && (0...1).contains(y)
    }
}

nonisolated struct AnalysisNormalizedBounds: Codable, Equatable, Sendable {
    var minimum: AnalysisNormalizedPoint
    var maximum: AnalysisNormalizedPoint

    var isValid: Bool {
        minimum.isValid
            && maximum.isValid
            && minimum.x < maximum.x
            && minimum.y < maximum.y
    }
}

nonisolated enum AnalysisAnnotationGeometry: Codable, Equatable, Sendable {
    case segment(start: AnalysisNormalizedPoint, end: AnalysisNormalizedPoint)
    case bounds(AnalysisNormalizedBounds)
    case polygon([AnalysisNormalizedPoint])
    case anchor(AnalysisNormalizedPoint)

    fileprivate var isValid: Bool {
        switch self {
        case .segment(let start, let end):
            start.isValid && end.isValid && start != end
        case .bounds(let bounds):
            bounds.isValid
        case .polygon(let points):
            points.count >= 3
                && points.count <= 1_000
                && points.allSatisfy(\.isValid)
                && Set(points.map { "\($0.x),\($0.y)" }).count >= 3
        case .anchor(let point):
            point.isValid
        }
    }
}

/// Stable palette identifiers are persisted rather than platform color-space values.
///
/// The exact accessible rendering colors and custom-color picker are supplied by the markup UI
/// slice. Persisting the semantic choice here avoids baking display-profile conversions into a
/// source-bound case document.
nonisolated enum AnalysisAnnotationPaletteColor: String, Codable, CaseIterable, Sendable {
    case yellow
    case red
    case green
    case cyan
    case blue
    case orange
    case purple
    case white
    case black
}

nonisolated struct AnalysisAnnotationCustomColor: Codable, Equatable, Sendable {
    var red: Double
    var green: Double
    var blue: Double
    var opacity: Double

    var isValid: Bool {
        [red, green, blue, opacity].allSatisfy {
            $0.isFinite && (0...1).contains($0)
        }
    }
}

nonisolated enum AnalysisAnnotationColor: Codable, Equatable, Sendable {
    case palette(AnalysisAnnotationPaletteColor)
    case custom(AnalysisAnnotationCustomColor)

    fileprivate var isValid: Bool {
        switch self {
        case .palette:
            true
        case .custom(let color):
            color.isValid
        }
    }
}

nonisolated struct AnalysisAnnotationStyle: Codable, Equatable, Sendable {
    var color: AnalysisAnnotationColor
    var lineWidthPoints: Double
    var fillOpacity: Double

    static let `default` = AnalysisAnnotationStyle(
        color: .palette(.yellow),
        lineWidthPoints: 2,
        fillOpacity: 0
    )

    fileprivate var isValid: Bool {
        color.isValid
            && lineWidthPoints.isFinite
            && (0.5...32).contains(lineWidthPoints)
            && fillOpacity.isFinite
            && (0...1).contains(fillOpacity)
    }
}

nonisolated enum AnalysisAnnotationValidationError: Error, Equatable, Sendable {
    case invalidGeometry
    case invalidCounterNumber
    case invalidStyle
    case invalidText
    case invalidNote
    case invalidCalibration
    case invalidTimestamps
    case invalidFindingReferences
}

nonisolated enum AnalysisMeasurementUnit: String, Codable, CaseIterable, Identifiable, Sendable {
    case millimeters
    case centimeters
    case meters
    case inches
    case feet

    var id: Self { self }

    var displayName: String {
        switch self {
        case .millimeters: String(localized: "Millimeters")
        case .centimeters: String(localized: "Centimeters")
        case .meters: String(localized: "Meters")
        case .inches: String(localized: "Inches")
        case .feet: String(localized: "Feet")
        }
    }

    var symbol: String {
        switch self {
        case .millimeters: "mm"
        case .centimeters: "cm"
        case .meters: "m"
        case .inches: "in"
        case .feet: "ft"
        }
    }

    fileprivate var metersPerUnit: Double {
        switch self {
        case .millimeters: 0.001
        case .centimeters: 0.01
        case .meters: 1
        case .inches: 0.0254
        case .feet: 0.3048
        }
    }
}

/// A known real-world length assigned to one distance annotation.
///
/// The segment geometry remains the source of its pixel length. Persisting only the known length
/// and unit prevents calibration from becoming stale when the source transform is re-resolved.
nonisolated struct AnalysisMeasurementCalibration: Codable, Equatable, Sendable {
    var knownLength: Double
    var unit: AnalysisMeasurementUnit

    var isValid: Bool {
        knownLength.isFinite && knownLength > 0
    }

    var formattedKnownLength: String {
        Self.formatted(knownLength, unit: unit)
    }

    fileprivate static func formatted(_ value: Double, unit: AnalysisMeasurementUnit) -> String {
        let magnitude = abs(value)
        let formattedNumber: String
        switch magnitude {
        case 100...:
            formattedNumber = value.formatted(
                .number.precision(.fractionLength(0...1)).grouping(.automatic)
            )
        case 10..<100:
            formattedNumber = value.formatted(
                .number.precision(.fractionLength(0...2)).grouping(.automatic)
            )
        default:
            formattedNumber = value.formatted(
                .number.precision(.fractionLength(0...3)).grouping(.automatic)
            )
        }
        return formattedNumber + " " + unit.symbol
    }
}

nonisolated struct AnalysisAnnotation: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var kind: AnalysisAnnotationKind
    var geometry: AnalysisAnnotationGeometry
    /// Optional on-curve midpoint anchor (`0...1`, top-left origin) for `.arrow` annotations.
    /// When `nil`, the arrow is straight; when set, the arrow renders as a smooth quadratic
    /// Bézier curve passing directly through `curveMidpoint` at `t = 0.5`.
    var curveMidpoint: AnalysisNormalizedPoint?
    var text: String?
    var note: String?
    var style: AnalysisAnnotationStyle
    var isVisible: Bool
    var findingIDs: [String]
    var measurementCalibration: AnalysisMeasurementCalibration?
    var counterNumber: Int?
    let createdAt: Date
    var updatedAt: Date

    init(
        id: UUID = UUID(),
        kind: AnalysisAnnotationKind,
        geometry: AnalysisAnnotationGeometry,
        curveMidpoint: AnalysisNormalizedPoint? = nil,
        text: String? = nil,
        note: String? = nil,
        style: AnalysisAnnotationStyle = .default,
        isVisible: Bool = true,
        findingIDs: [String] = [],
        measurementCalibration: AnalysisMeasurementCalibration? = nil,
        counterNumber: Int? = nil,
        now: Date = Date()
    ) {
        self.id = id
        self.kind = kind
        self.geometry = geometry
        self.curveMidpoint = curveMidpoint
        self.text = text
        self.note = note
        self.style = style
        self.isVisible = isVisible
        self.findingIDs = findingIDs
        self.measurementCalibration = measurementCalibration
        self.counterNumber = counterNumber
        createdAt = now
        updatedAt = now
    }

    /// Computes the quadratic Bézier control point `P1` so the curve from `start` (`P0`) to
    /// `end` (`P2`) passes directly through `midpoint` at `t = 0.5`.
    static func quadraticControlPoint(
        start: CGPoint,
        midpoint: CGPoint,
        end: CGPoint
    ) -> CGPoint {
        CGPoint(
            x: 2 * midpoint.x - (start.x + end.x) / 2,
            y: 2 * midpoint.y - (start.y + end.y) / 2
        )
    }

    /// Evaluates a quadratic Bézier curve `(start, control, end)` at parameter `t` in `0...1`.
    static func quadraticPoint(
        start: CGPoint,
        control: CGPoint,
        end: CGPoint,
        t: CGFloat
    ) -> CGPoint {
        let u = 1 - t
        return CGPoint(
            x: u * u * start.x + 2 * u * t * control.x + t * t * end.x,
            y: u * u * start.y + 2 * u * t * control.y + t * t * end.y
        )
    }

    mutating func markUpdated(now: Date = Date()) {
        updatedAt = max(now, createdAt)
    }

    /// True for region-defining shape annotations whose bounded image area can be inspected
    /// as a zoomed close-up (`rectangle`, `ellipse`, `polygon`).
    var isRegionShape: Bool {
        switch kind {
        case .rectangle, .ellipse, .polygon: true
        case .line, .arrow, .distance, .label, .counter: false
        }
    }

    /// Normalized display-space bounding box (`0...1`, top-left origin) for region annotations
    /// (`rectangle`, `ellipse`, `polygon`). Returns `nil` for non-region annotations.
    var regionNormalizedRect: CGRect? {
        guard isRegionShape else { return nil }
        switch geometry {
        case .bounds(let bounds):
            let width = bounds.maximum.x - bounds.minimum.x
            let height = bounds.maximum.y - bounds.minimum.y
            guard width > 0, height > 0 else { return nil }
            return CGRect(x: bounds.minimum.x, y: bounds.minimum.y, width: width, height: height)
        case .polygon(let points):
            guard let minX = points.map(\.x).min(),
                  let maxX = points.map(\.x).max(),
                  let minY = points.map(\.y).min(),
                  let maxY = points.map(\.y).max(),
                  maxX > minX, maxY > minY else { return nil }
            return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        case .segment, .anchor:
            return nil
        }
    }

    /// Human-readable title matching the Layers panel (custom label or numbered kind).
    func reportTitle(layerIndex: Int) -> String {
        if let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            return text
        }
        let kindLabel: String = switch kind {
        case .line: String(localized: "Line", comment: "Annotation kind")
        case .arrow: String(localized: "Arrow", comment: "Annotation kind")
        case .distance: String(localized: "Distance", comment: "Annotation kind")
        case .rectangle: String(localized: "Rectangle", comment: "Annotation kind")
        case .ellipse: String(localized: "Ellipse", comment: "Annotation kind")
        case .polygon: String(localized: "Polygon", comment: "Annotation kind")
        case .label: String(localized: "Label", comment: "Annotation kind: a text label drawn on the image")
        case .counter: String(localized: "Counter", comment: "Annotation kind")
        }
        return String(localized: "\(kindLabel) \(layerIndex + 1)", comment: "Annotation layer title: kind and number, e.g. Arrow 2")
    }

    /// Adds or removes one stable analyzer-finding reference.
    ///
    /// Finding availability is intentionally not validated here. Analyzer output may be
    /// temporarily unavailable or replaced by a newer run, while the annotation must preserve
    /// the source-bound reference for later display and reporting.
    @discardableResult
    mutating func setFindingLinked(_ findingID: String, isLinked: Bool) -> Bool {
        guard !findingID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }

        if isLinked {
            guard !findingIDs.contains(findingID) else { return false }
            findingIDs.append(findingID)
            return true
        }

        guard let index = findingIDs.firstIndex(of: findingID) else { return false }
        findingIDs.remove(at: index)
        return true
    }

    func validate() throws {
        guard geometry.isValid, geometry.matches(kind) else {
            throw AnalysisAnnotationValidationError.invalidGeometry
        }
        if let curveMidpoint {
            guard kind == .arrow, curveMidpoint.isValid else {
                throw AnalysisAnnotationValidationError.invalidGeometry
            }
        }
        guard kind == .counter ? (counterNumber.map { $0 > 0 } ?? false) : counterNumber == nil else {
            throw AnalysisAnnotationValidationError.invalidCounterNumber
        }
        guard style.isValid else {
            throw AnalysisAnnotationValidationError.invalidStyle
        }

        let trimmedText = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        if kind == .label {
            guard let trimmedText, !trimmedText.isEmpty else {
                throw AnalysisAnnotationValidationError.invalidText
            }
        } else if text != nil, trimmedText?.isEmpty != false {
            throw AnalysisAnnotationValidationError.invalidText
        }

        if let note,
           note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw AnalysisAnnotationValidationError.invalidNote
        }

        if let measurementCalibration {
            guard kind == .distance, measurementCalibration.isValid else {
                throw AnalysisAnnotationValidationError.invalidCalibration
            }
        }

        guard updatedAt >= createdAt else {
            throw AnalysisAnnotationValidationError.invalidTimestamps
        }
        guard Set(findingIDs).count == findingIDs.count,
              findingIDs.allSatisfy({
                  !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
              }) else {
            throw AnalysisAnnotationValidationError.invalidFindingReferences
        }
    }
}

/// Creates independent annotations for another source image.
///
/// Geometry, labels, notes, and styling are portable because they use the normalized upright
/// image coordinate space. Finding links and measurement calibration are intentionally
/// source-specific and are therefore not carried to another image.
nonisolated enum AnalysisAnnotationTransfer {
    static func copies(
        of annotations: [AnalysisAnnotation],
        now: Date = Date()
    ) -> [AnalysisAnnotation] {
        annotations.map { annotation in
            AnalysisAnnotation(
                kind: annotation.kind,
                geometry: annotation.geometry,
                curveMidpoint: annotation.curveMidpoint,
                text: annotation.text,
                note: annotation.note,
                style: annotation.style,
                isVisible: annotation.isVisible,
                now: now
            )
        }
    }
}

/// Converts between the case's stable full-image annotation frame and the representation that is
/// currently visible. The two transforms deliberately meet in source-pixel normalized space.
nonisolated struct AnalysisAnnotationCoordinateMapper: Sendable {
    let annotationTransform: DisplayImageTransform
    let displayTransform: DisplayImageTransform

    func displayPoint(from annotationPoint: AnalysisNormalizedPoint) -> CGPoint {
        let sourcePoint = annotationTransform.sourceNormalizedPoint(
            fromDisplayNormalized: CGPoint(x: annotationPoint.x, y: annotationPoint.y)
        )
        return displayTransform.displayNormalizedPoint(fromSourceNormalized: sourcePoint)
    }

    func annotationPoint(from displayPoint: CGPoint) -> AnalysisNormalizedPoint {
        let sourcePoint = displayTransform.sourceNormalizedPoint(
            fromDisplayNormalized: displayPoint
        )
        let annotationPoint = annotationTransform.displayNormalizedPoint(
            fromSourceNormalized: sourcePoint
        )
        return AnalysisNormalizedPoint(
            x: Self.clampUnit(annotationPoint.x),
            y: Self.clampUnit(annotationPoint.y)
        )
    }

    private static func clampUnit(_ value: CGFloat) -> Double {
        Double(min(1, max(0, value)))
    }
}

nonisolated enum AnalysisAnnotationGeometryBuilder {
    static func geometry(
        for kind: AnalysisAnnotationKind,
        start: AnalysisNormalizedPoint,
        end: AnalysisNormalizedPoint
    ) -> AnalysisAnnotationGeometry? {
        switch kind {
        case .line, .arrow, .distance:
            guard start != end else { return nil }
            return .segment(start: start, end: end)
        case .rectangle, .ellipse:
            let bounds = AnalysisNormalizedBounds(
                minimum: AnalysisNormalizedPoint(
                    x: min(start.x, end.x),
                    y: min(start.y, end.y)
                ),
                maximum: AnalysisNormalizedPoint(
                    x: max(start.x, end.x),
                    y: max(start.y, end.y)
                )
            )
            guard bounds.isValid else { return nil }
            return .bounds(bounds)
        case .polygon:
            return nil
        case .label, .counter:
            return .anchor(start)
        }
    }
}

nonisolated enum AnalysisAnnotationControlPoint: Equatable, Sendable {
    case segmentStart
    case segmentEnd
    case arrowMidpoint
    case boundsMinimum
    case boundsMaximumXMinimumY
    case boundsMaximum
    case boundsMinimumXMaximumY
    case polygonVertex(Int)
}

/// Pure source-frame edits used by the Select tool.
///
/// Editing the normalized annotation geometry here keeps move and resize behavior independent of
/// the current preview size, representation, and zoom. The view converts its drag points into this
/// frame before asking the editor for an updated geometry.
nonisolated enum AnalysisAnnotationGeometryEditor {
    /// Translates an entire annotation (including an arrow's optional curve midpoint),
    /// clamping movement so every control point stays within `0...1`.
    static func movingAnnotation(
        _ annotation: AnalysisAnnotation,
        from start: AnalysisNormalizedPoint,
        to current: AnalysisNormalizedPoint
    ) -> AnalysisAnnotation {
        var extent = extent(of: annotation.geometry)
        if let midpoint = annotation.curveMidpoint {
            extent = AnalysisNormalizedBounds(
                minimum: AnalysisNormalizedPoint(
                    x: min(extent.minimum.x, midpoint.x),
                    y: min(extent.minimum.y, midpoint.y)
                ),
                maximum: AnalysisNormalizedPoint(
                    x: max(extent.maximum.x, midpoint.x),
                    y: max(extent.maximum.y, midpoint.y)
                )
            )
        }
        let deltaX = min(max(current.x - start.x, -extent.minimum.x), 1 - extent.maximum.x)
        let deltaY = min(max(current.y - start.y, -extent.minimum.y), 1 - extent.maximum.y)
        func translated(_ point: AnalysisNormalizedPoint) -> AnalysisNormalizedPoint {
            AnalysisNormalizedPoint(x: point.x + deltaX, y: point.y + deltaY)
        }

        var updated = annotation
        switch annotation.geometry {
        case .segment(let segmentStart, let segmentEnd):
            updated.geometry = .segment(start: translated(segmentStart), end: translated(segmentEnd))
        case .bounds(let bounds):
            updated.geometry = .bounds(AnalysisNormalizedBounds(
                minimum: translated(bounds.minimum),
                maximum: translated(bounds.maximum)
            ))
        case .polygon(let points):
            updated.geometry = .polygon(points.map(translated))
        case .anchor(let point):
            updated.geometry = .anchor(translated(point))
        }
        if let midpoint = annotation.curveMidpoint {
            updated.curveMidpoint = translated(midpoint)
        }
        return updated
    }

    /// Moves a group of annotations rigidly by the same clamped delta so their relative layout
    /// stays intact when any member reaches an edge of the normalized `0...1` canvas.
    static func movingAnnotations(
        _ annotations: [AnalysisAnnotation],
        from start: AnalysisNormalizedPoint,
        to current: AnalysisNormalizedPoint
    ) -> [AnalysisAnnotation] {
        guard !annotations.isEmpty else { return annotations }
        var minX = Double.greatestFiniteMagnitude
        var maxX = -Double.greatestFiniteMagnitude
        var minY = Double.greatestFiniteMagnitude
        var maxY = -Double.greatestFiniteMagnitude
        for annotation in annotations {
            let bounds = extent(of: annotation.geometry)
            minX = min(minX, bounds.minimum.x)
            maxX = max(maxX, bounds.maximum.x)
            minY = min(minY, bounds.minimum.y)
            maxY = max(maxY, bounds.maximum.y)
            if let midpoint = annotation.curveMidpoint {
                minX = min(minX, midpoint.x)
                maxX = max(maxX, midpoint.x)
                minY = min(minY, midpoint.y)
                maxY = max(maxY, midpoint.y)
            }
        }
        guard minX.isFinite, maxX.isFinite, minY.isFinite, maxY.isFinite else {
            return annotations
        }
        let deltaX = min(max(current.x - start.x, -minX), 1 - maxX)
        let deltaY = min(max(current.y - start.y, -minY), 1 - maxY)

        func translated(_ point: AnalysisNormalizedPoint) -> AnalysisNormalizedPoint {
            AnalysisNormalizedPoint(x: point.x + deltaX, y: point.y + deltaY)
        }

        return annotations.map { annotation in
            var updated = annotation
            switch annotation.geometry {
            case .segment(let segmentStart, let segmentEnd):
                updated.geometry = .segment(
                    start: translated(segmentStart),
                    end: translated(segmentEnd)
                )
            case .bounds(let bounds):
                updated.geometry = .bounds(AnalysisNormalizedBounds(
                    minimum: translated(bounds.minimum),
                    maximum: translated(bounds.maximum)
                ))
            case .polygon(let points):
                updated.geometry = .polygon(points.map(translated))
            case .anchor(let point):
                updated.geometry = .anchor(translated(point))
            }
            if let midpoint = annotation.curveMidpoint {
                updated.curveMidpoint = translated(midpoint)
            }
            return updated
        }
    }

    /// Updates an annotation's geometry or arrow curve midpoint for a dragged control handle.
    static func resizingAnnotation(
        _ annotation: AnalysisAnnotation,
        controlPoint: AnalysisAnnotationControlPoint,
        to point: AnalysisNormalizedPoint
    ) -> AnalysisAnnotation? {
        guard point.isValid else { return nil }
        if controlPoint == .arrowMidpoint {
            guard annotation.kind == .arrow,
                  case .segment(let start, let end) = annotation.geometry else {
                return nil
            }
            var updated = annotation
            let straightMidX = (start.x + end.x) / 2
            let straightMidY = (start.y + end.y) / 2
            // Gently snap back to a crisp straight arrow when dragged right onto the chord midpoint.
            if hypot(point.x - straightMidX, point.y - straightMidY) < 0.004 {
                updated.curveMidpoint = nil
            } else {
                updated.curveMidpoint = point
            }
            return updated
        }
        guard let resized = resizing(annotation.geometry, controlPoint: controlPoint, to: point) else {
            return nil
        }
        var updated = annotation
        updated.geometry = resized
        return updated
    }

    static func moving(
        _ geometry: AnalysisAnnotationGeometry,
        from start: AnalysisNormalizedPoint,
        to current: AnalysisNormalizedPoint
    ) -> AnalysisAnnotationGeometry {
        let extent = extent(of: geometry)
        let deltaX = min(max(current.x - start.x, -extent.minimum.x), 1 - extent.maximum.x)
        let deltaY = min(max(current.y - start.y, -extent.minimum.y), 1 - extent.maximum.y)

        func translated(_ point: AnalysisNormalizedPoint) -> AnalysisNormalizedPoint {
            AnalysisNormalizedPoint(x: point.x + deltaX, y: point.y + deltaY)
        }

        switch geometry {
        case .segment(let segmentStart, let segmentEnd):
            return .segment(start: translated(segmentStart), end: translated(segmentEnd))
        case .bounds(let bounds):
            return .bounds(AnalysisNormalizedBounds(
                minimum: translated(bounds.minimum),
                maximum: translated(bounds.maximum)
            ))
        case .polygon(let points):
            return .polygon(points.map(translated))
        case .anchor(let point):
            return .anchor(translated(point))
        }
    }

    static func resizing(
        _ geometry: AnalysisAnnotationGeometry,
        controlPoint: AnalysisAnnotationControlPoint,
        to point: AnalysisNormalizedPoint
    ) -> AnalysisAnnotationGeometry? {
        switch (geometry, controlPoint) {
        case (.segment(_, let end), .segmentStart):
            guard point != end else { return nil }
            return .segment(start: point, end: end)
        case (.segment(let start, _), .segmentEnd):
            guard point != start else { return nil }
            return .segment(start: start, end: point)

        case (.bounds(let bounds), .boundsMinimum):
            return resizedBounds(from: point, to: bounds.maximum)
        case (.bounds(let bounds), .boundsMaximumXMinimumY):
            return resizedBounds(
                from: point,
                to: AnalysisNormalizedPoint(
                    x: bounds.minimum.x,
                    y: bounds.maximum.y
                )
            )
        case (.bounds(let bounds), .boundsMaximum):
            return resizedBounds(from: bounds.minimum, to: point)
        case (.bounds(let bounds), .boundsMinimumXMaximumY):
            return resizedBounds(
                from: AnalysisNormalizedPoint(
                    x: bounds.maximum.x,
                    y: bounds.minimum.y
                ),
                to: point
            )
        case (.polygon(let points), .polygonVertex(let index)):
            guard points.indices.contains(index) else { return nil }
            var updated = points
            updated[index] = point
            guard Set(updated.map { "\($0.x),\($0.y)" }).count >= 3 else { return nil }
            return .polygon(updated)
        default:
            return nil
        }
    }

    private static func extent(
        of geometry: AnalysisAnnotationGeometry
    ) -> AnalysisNormalizedBounds {
        switch geometry {
        case .segment(let start, let end):
            return normalizedBounds(from: start, to: end)
        case .bounds(let bounds):
            return bounds
        case .polygon(let points):
            return AnalysisNormalizedBounds(
                minimum: AnalysisNormalizedPoint(
                    x: points.map(\.x).min() ?? 0,
                    y: points.map(\.y).min() ?? 0
                ),
                maximum: AnalysisNormalizedPoint(
                    x: points.map(\.x).max() ?? 0,
                    y: points.map(\.y).max() ?? 0
                )
            )
        case .anchor(let point):
            return AnalysisNormalizedBounds(minimum: point, maximum: point)
        }
    }

    private static func resizedBounds(
        from first: AnalysisNormalizedPoint,
        to second: AnalysisNormalizedPoint
    ) -> AnalysisAnnotationGeometry? {
        let bounds = normalizedBounds(from: first, to: second)
        guard bounds.isValid else { return nil }
        return .bounds(bounds)
    }

    private static func normalizedBounds(
        from first: AnalysisNormalizedPoint,
        to second: AnalysisNormalizedPoint
    ) -> AnalysisNormalizedBounds {
        AnalysisNormalizedBounds(
            minimum: AnalysisNormalizedPoint(
                x: min(first.x, second.x),
                y: min(first.y, second.y)
            ),
            maximum: AnalysisNormalizedPoint(
                x: max(first.x, second.x),
                y: max(first.y, second.y)
            )
        )
    }
}

/// A distance annotation resolved in the original source's pixel-storage frame.
///
/// The persisted annotation remains normalized and display-oriented. Resolving both endpoints
/// through `DisplayImageTransform` prevents preview points, zoom, crop, or EXIF orientation from
/// being mistaken for source pixels.
nonisolated struct AnalysisSourcePixelMeasurement: Equatable, Sendable {
    let start: CGPoint
    let end: CGPoint

    var deltaX: CGFloat { end.x - start.x }
    var deltaY: CGFloat { end.y - start.y }
    var length: CGFloat { hypot(deltaX, deltaY) }

    var formattedLength: String {
        let formattedNumber: String
        switch length {
        case 100...:
            formattedNumber = Double(length).formatted(
                .number.precision(.fractionLength(0)).grouping(.automatic)
            )
        case 10..<100:
            formattedNumber = Double(length).formatted(
                .number.precision(.fractionLength(1)).grouping(.automatic)
            )
        default:
            formattedNumber = Double(length).formatted(
                .number.precision(.fractionLength(2)).grouping(.automatic)
            )
        }
        return formattedNumber + " px"
    }

    func formattedLength(calibratedBy scale: AnalysisMeasurementScale?) -> String {
        guard let scale else { return formattedLength }
        return scale.formattedLength(forPixelLength: length) + " · " + formattedLength
    }

    init?(
        annotation: AnalysisAnnotation,
        annotationTransform: DisplayImageTransform
    ) {
        guard annotation.kind == .distance,
              case .segment(let normalizedStart, let normalizedEnd) = annotation.geometry else {
            return nil
        }
        start = annotationTransform.sourcePixelPoint(
            fromDisplayNormalized: CGPoint(x: normalizedStart.x, y: normalizedStart.y)
        )
        end = annotationTransform.sourcePixelPoint(
            fromDisplayNormalized: CGPoint(x: normalizedEnd.x, y: normalizedEnd.y)
        )
        guard start.x.isFinite, start.y.isFinite,
              end.x.isFinite, end.y.isFinite,
              length.isFinite else {
            return nil
        }
    }
}

/// Resolves the case's single calibrated distance into a reusable physical scale.
nonisolated struct AnalysisMeasurementScale: Equatable, Sendable {
    let metersPerPixel: Double
    let preferredUnit: AnalysisMeasurementUnit

    init?(
        annotations: [AnalysisAnnotation],
        annotationTransform: DisplayImageTransform
    ) {
        let calibrationAnnotations = annotations.filter {
            $0.measurementCalibration != nil
        }
        guard calibrationAnnotations.count == 1,
        let calibrationAnnotation = calibrationAnnotations.first,
        let calibration = calibrationAnnotation.measurementCalibration,
        calibration.isValid,
        let pixelMeasurement = AnalysisSourcePixelMeasurement(
            annotation: calibrationAnnotation,
            annotationTransform: annotationTransform
        ),
        pixelMeasurement.length > 0 else {
            return nil
        }
        metersPerPixel = calibration.knownLength * calibration.unit.metersPerUnit
            / Double(pixelMeasurement.length)
        preferredUnit = calibration.unit
        guard metersPerPixel.isFinite, metersPerPixel > 0 else { return nil }
    }

    func length(
        forPixelLength pixelLength: CGFloat,
        in unit: AnalysisMeasurementUnit? = nil
    ) -> Double {
        let resolvedUnit = unit ?? preferredUnit
        return Double(pixelLength) * metersPerPixel / resolvedUnit.metersPerUnit
    }

    func formattedLength(
        forPixelLength pixelLength: CGFloat,
        in unit: AnalysisMeasurementUnit? = nil
    ) -> String {
        let resolvedUnit = unit ?? preferredUnit
        return AnalysisMeasurementCalibration.formatted(
            length(forPixelLength: pixelLength, in: resolvedUnit),
            unit: resolvedUnit
        )
    }
}

/// A bounded transaction history for the photo-annotation surface.
///
/// Transactions retain complete before/after collections so undo restores ordering as well as
/// content. The map surface will own a separate history when its distinct annotation model is
/// introduced; photo markup must not share the Develop workspace's global undo stack.
nonisolated struct AnalysisAnnotationUndoHistory: Sendable {
    nonisolated struct Transaction: Equatable, Sendable {
        let before: [AnalysisAnnotation]
        var after: [AnalysisAnnotation]
        let actionName: String
        var coalescingKey: String? = nil
        var recordedAt: Date = .distantPast
    }

    /// Edits sharing a key within this interval of the previous one fold into its undo step,
    /// so dragging across the colour wheel is one Undo instead of dozens.
    static let coalescingInterval: TimeInterval = 2

    private let maximumTransactionCount: Int
    private(set) var undoTransactions: [Transaction] = []
    private(set) var redoTransactions: [Transaction] = []

    init(maximumTransactionCount: Int = 100) {
        self.maximumTransactionCount = max(1, maximumTransactionCount)
    }

    var canUndo: Bool { !undoTransactions.isEmpty }
    var canRedo: Bool { !redoTransactions.isEmpty }
    var undoActionName: String? { undoTransactions.last?.actionName }
    var redoActionName: String? { redoTransactions.last?.actionName }

    mutating func record(
        before: [AnalysisAnnotation],
        after: [AnalysisAnnotation],
        actionName: String,
        coalescingKey: String? = nil,
        now: Date = Date()
    ) {
        guard before != after else { return }
        if let coalescingKey,
           redoTransactions.isEmpty,
           let last = undoTransactions.last,
           last.coalescingKey == coalescingKey,
           last.after == before,
           now.timeIntervalSince(last.recordedAt) < Self.coalescingInterval {
            if after == last.before {
                // Dragged back to where it started: nothing left to undo.
                undoTransactions.removeLast()
            } else {
                undoTransactions[undoTransactions.count - 1].after = after
                undoTransactions[undoTransactions.count - 1].recordedAt = now
            }
            return
        }
        undoTransactions.append(Transaction(
            before: before,
            after: after,
            actionName: actionName,
            coalescingKey: coalescingKey,
            recordedAt: now
        ))
        if undoTransactions.count > maximumTransactionCount {
            undoTransactions.removeFirst(undoTransactions.count - maximumTransactionCount)
        }
        redoTransactions.removeAll(keepingCapacity: true)
    }

    mutating func undo() -> [AnalysisAnnotation]? {
        guard var transaction = undoTransactions.popLast() else { return nil }
        // An undone or redone step never absorbs a later edit.
        transaction.recordedAt = .distantPast
        redoTransactions.append(transaction)
        return transaction.before
    }

    mutating func redo() -> [AnalysisAnnotation]? {
        guard var transaction = redoTransactions.popLast() else { return nil }
        transaction.recordedAt = .distantPast
        undoTransactions.append(transaction)
        return transaction.after
    }

    mutating func removeAll() {
        undoTransactions.removeAll(keepingCapacity: false)
        redoTransactions.removeAll(keepingCapacity: false)
    }
}

private extension AnalysisAnnotationGeometry {
    nonisolated func matches(_ kind: AnalysisAnnotationKind) -> Bool {
        switch (kind, self) {
        case (.line, .segment), (.arrow, .segment), (.distance, .segment),
             (.rectangle, .bounds), (.ellipse, .bounds), (.polygon, .polygon),
             (.label, .anchor), (.counter, .anchor):
            true
        default:
            false
        }
    }
}

extension AnalysisAnnotationColor {
    nonisolated var stableIdentifier: String {
        switch self {
        case .palette(let color): "palette-" + color.rawValue
        case .custom(let color):
            "custom-" + [color.red, color.green, color.blue, color.opacity]
                .map { String($0 == 0 ? 0.0 : $0) }.joined(separator: "-")
        }
    }

    nonisolated var displayName: String {
        switch self {
        case .palette(let color): color.localizedDisplayName
        case .custom(let color):
            Self.customDisplayName(color)
        }
    }

    private nonisolated static func customDisplayName(_ color: AnalysisAnnotationCustomColor) -> String {
        let hex = String(format: "%02X%02X%02X",
                         Int(min(1, max(0, color.red)) * 255),
                         Int(min(1, max(0, color.green)) * 255),
                         Int(min(1, max(0, color.blue)) * 255))
        let percent = String(format: "%.0f", color.opacity * 100)
        return String(localized: "Custom #\(hex) (\(percent)%)", comment: "Custom annotation colour: hex code and opacity")
    }
}

extension AnalysisAnnotationPaletteColor {
    /// Localized colour name for UI and reports (rawValue stays the persisted token).
    nonisolated var localizedDisplayName: String {
        switch self {
        case .yellow: String(localized: "Yellow")
        case .red: String(localized: "Red")
        case .green: String(localized: "Green")
        case .cyan: String(localized: "Cyan")
        case .blue: String(localized: "Blue")
        case .orange: String(localized: "Orange")
        case .purple: String(localized: "Purple")
        case .white: String(localized: "White")
        case .black: String(localized: "Black")
        }
    }
}

/// Investigator-authored counts derived from all markers, including hidden layers.
/// Marker numbers form a contiguous sequence within each color group.
nonisolated struct AnalysisCounterEvidence: Identifiable, Equatable, Sendable {
    let color: AnalysisAnnotationColor
    private(set) var annotationIDs: [UUID]
    var id: String { color.stableIdentifier }
    var count: Int { annotationIDs.count }

    static func summaries(for annotations: [AnalysisAnnotation]) -> [Self] {
        var summaries: [Self] = []
        var indices: [String: Int] = [:]
        for annotation in annotations where annotation.kind == .counter {
            let key = annotation.style.color.stableIdentifier
            if let index = indices[key] {
                summaries[index].annotationIDs.append(annotation.id)
            } else {
                indices[key] = summaries.count
                summaries.append(Self(color: annotation.style.color, annotationIDs: [annotation.id]))
            }
        }
        return summaries
    }
}
