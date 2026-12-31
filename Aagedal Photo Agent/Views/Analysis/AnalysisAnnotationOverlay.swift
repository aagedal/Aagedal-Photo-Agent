import AppKit
import SwiftUI

enum AnalysisAnnotationTool: String, CaseIterable, Identifiable {
    case select
    case hand
    case marker
    case counter
    case line
    case arrow
    case distance
    case rectangle
    case ellipse
    case shape
    case label

    var id: Self { self }

    var displayName: String {
        switch self {
        case .select: String(localized: "Select", comment: "Annotation tool")
        case .hand: String(localized: "Hand", comment: "Annotation tool (pan)")
        case .marker: String(localized: "Marker", comment: "Annotation tool")
        case .counter: String(localized: "Counter", comment: "Annotation tool")
        case .line: String(localized: "Line", comment: "Annotation tool")
        case .arrow: String(localized: "Arrow", comment: "Annotation tool")
        case .distance: String(localized: "Distance", comment: "Annotation tool")
        case .rectangle: String(localized: "Rectangle", comment: "Annotation tool")
        case .ellipse: String(localized: "Ellipse", comment: "Annotation tool")
        case .shape: String(localized: "Polygon", comment: "Annotation tool")
        case .label: String(localized: "Label", comment: "Annotation tool: a text label")
        }
    }

    var systemImage: String {
        switch self {
        case .select: "cursorarrow"
        case .hand: "hand.draw"
        case .marker: "mappin"
        case .counter: "number.circle"
        case .line: "line.diagonal"
        case .arrow: "arrow.up.right"
        case .distance: "ruler"
        case .rectangle: "rectangle"
        case .ellipse: "circle"
        case .shape: "pentagon"
        case .label: "character.cursor.ibeam"
        }
    }

    var annotationKind: AnalysisAnnotationKind? {
        switch self {
        case .select, .hand, .marker: nil
        case .counter: .counter
        case .line: .line
        case .arrow: .arrow
        case .distance: .distance
        case .rectangle: .rectangle
        case .ellipse: .ellipse
        case .shape: .polygon
        case .label: .label
        }
    }

    var photoShortcutKey: String? {
        switch self {
        case .select: "V"
        case .counter: "C"
        case .hand: "H"
        case .line: "L"
        case .arrow: "A"
        case .distance: "D"
        case .rectangle: "R"
        case .ellipse: "E"
        case .shape: "P"
        case .label: "T"
        case .marker: nil
        }
    }

    static func photoTool(forShortcut key: String) -> Self? {
        switch key.lowercased() {
        case "v": .select
        case "c": .counter
        case "h": .hand
        case "l": .line
        case "a": .arrow
        case "d": .distance
        case "r": .rectangle
        case "e": .ellipse
        case "p": .shape
        case "t": .label
        default: nil
        }
    }

    static let photoTools: [Self] = [
        .select, .hand, .counter, .line, .arrow, .distance, .rectangle, .ellipse, .shape, .label,
    ]

    static let mapTools: [Self] = [
        .select, .marker, .line, .distance, .shape, .label,
    ]

}

struct AnalysisAnnotationGestureDraft {
    let kind: AnalysisAnnotationKind
    let start: AnalysisNormalizedPoint
    let current: AnalysisNormalizedPoint
}

struct AnalysisAnnotationToolbar: View {
    @Binding var tool: AnalysisAnnotationTool
    @Binding var style: AnalysisAnnotationStyle
    let selectedAnnotationID: UUID?
    let isReadOnly: Bool
    let canUndo: Bool
    let canRedo: Bool
    let undoActionName: String?
    let redoActionName: String?
    let onUndo: () -> Void
    let onRedo: () -> Void
    let canCalibrate: Bool
    let selectedIsCalibration: Bool
    let onCalibrate: () -> Void
    let onDelete: () -> Void
    var tools: [AnalysisAnnotationTool] = AnalysisAnnotationTool.photoTools
    var contextLabel: String = String(localized: "Photo")
    var secondaryTool: Binding<AnalysisAnnotationTool>?
    var secondaryTools: [AnalysisAnnotationTool] = []
    var secondaryContextLabel = String(localized: "Map")
    var canEditLabel = false
    var selectedHasLabel = false
    var showsLabelActionTitle = false
    var photoFinishActionTitle: String?
    var photoDraftIsActive = false
    var onPhotoFinishAction: () -> Void = {}
    var onCancelPhotoDraft: () -> Void = {}
    var mapActionTitle: String?
    var mapFinishActionTitle: String?
    var mapDraftIsActive = false
    var onMapAction: () -> Void = {}
    var onMapFinishAction: () -> Void = {}
    var onCancelMapDraft: () -> Void = {}
    var onEditLabel: () -> Void = {}

    var body: some View {
        HStack(spacing: 10) {
            Text("MARKUP")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            if let secondaryTool {
                toolGroup(
                    contextLabel,
                    selection: $tool,
                    tools: tools
                )

                Divider()
                    .frame(height: 24)
                    .padding(.horizontal, 2)

                toolGroup(
                    secondaryContextLabel,
                    selection: secondaryTool,
                    tools: secondaryTools
                )

                if let mapActionTitle {
                    Button(mapActionTitle, action: onMapAction)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isReadOnly)
                }

                if let mapFinishActionTitle {
                    Button(mapFinishActionTitle, action: onMapFinishAction)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(isReadOnly)
                }

                if mapDraftIsActive {
                    Button(action: onCancelMapDraft) {
                        Label("Cancel Map Markup", systemImage: "xmark")
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless)
                    .disabled(isReadOnly)
                    .help("Cancel the in-progress map markup")
                }
            } else {
                toolPicker(selection: $tool, tools: tools)
            }

            if let photoFinishActionTitle {
                Button(photoFinishActionTitle, action: onPhotoFinishAction)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(isReadOnly)
            }

            if photoDraftIsActive {
                Button(action: onCancelPhotoDraft) {
                    Label("Cancel Photo Polygon", systemImage: "xmark")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .disabled(isReadOnly)
                .help("Cancel the in-progress photo polygon")
            }

            HStack(spacing: 5) {
                ForEach(Array(AnalysisAnnotationPaletteColor.allCases.enumerated()), id: \.element) { index, color in
                    Button {
                        style.color = .palette(color)
                    } label: {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(AnalysisAnnotationColor.palette(color).swiftUIColor)
                            .frame(width: 18, height: 18)
                            .overlay {
                                RoundedRectangle(cornerRadius: 4)
                                    .stroke(
                                        style.color == .palette(color)
                                            ? Color.accentColor
                                            : Color.primary.opacity(0.35),
                                        lineWidth: style.color == .palette(color) ? 3 : 1
                                    )
                            }
                            .overlay {
                                if style.color == .palette(color) {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(
                                            AnalysisAnnotationColor.palette(color).contrastColor
                                        )
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .help("\(color.displayName) (\(index + 1))")
                    .accessibilityLabel("\(color.displayName) annotation color")
                    .accessibilityAddTraits(
                        style.color == .palette(color) ? .isSelected : []
                    )
                }

                Divider()
                    .frame(height: 22)
                    .padding(.horizontal, 6)

                ColorPicker(
                    "Custom Color",
                    selection: Binding(
                        get: { style.color.swiftUIColor },
                        set: { style.color = .customColor(from: $0) }
                    ),
                    supportsOpacity: true
                )
                .labelsHidden()
                .frame(width: 22)
                .help("Custom annotation color")
            }
            .fixedSize()
            .disabled(isReadOnly)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Annotation colors")

            Spacer(minLength: 0)

            Button(action: onUndo) {
                Label("Undo", systemImage: "arrow.uturn.backward")
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            .disabled(isReadOnly || !canUndo)
            .help(undoActionName.map { String(localized: "Undo \($0) (⌘Z)") } ?? String(localized: "Undo (⌘Z)"))

            Button(action: onRedo) {
                Label("Redo", systemImage: "arrow.uturn.forward")
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            .disabled(isReadOnly || !canRedo)
            .help(redoActionName.map { String(localized: "Redo \($0) (⇧⌘Z)") } ?? String(localized: "Redo (⇧⌘Z)"))

            Button(action: onCalibrate) {
                Label(
                    selectedIsCalibration
                        ? String(localized: "Edit Measurement Calibration")
                        : String(localized: "Calibrate Distance"),
                    systemImage: selectedIsCalibration ? "ruler.fill" : "ruler"
                )
                .labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            .disabled(isReadOnly || !canCalibrate)
            .help(
                selectedIsCalibration
                    ? String(localized: "Edit the known real-world length for the selected distance")
                    : String(localized: "Use the selected distance as a real-world measurement calibration")
            )

            Button(action: onEditLabel) {
                HStack(spacing: 5) {
                    Image(systemName: selectedHasLabel ? "note.text" : "note.text.badge.plus")
                    if showsLabelActionTitle {
                        Text(selectedHasLabel ? String(localized: "Edit Details") : String(localized: "Label / Note"))
                    }
                }
            }
            .buttonStyle(.borderless)
            .disabled(isReadOnly || !canEditLabel)
            .help(selectedHasLabel
                ? String(localized: "Edit the selected annotation details")
                : String(localized: "Add a label or note"))
            .accessibilityLabel(selectedHasLabel
                ? String(localized: "Edit Details")
                : String(localized: "Add Label or Note"))

            Button(role: .destructive, action: onDelete) {
                Label("Delete Annotation", systemImage: "trash")
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            .disabled(isReadOnly || selectedAnnotationID == nil)
            .help("Delete the selected annotation")

            if isReadOnly {
                Label("Read-only: the file has changed", systemImage: "lock")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 2)
        .background {
            AnalysisColorShortcutView(isEnabled: !isReadOnly) { color in
                style.color = .palette(color)
            }
        }
        .background {
            UndoShortcutView(
                canUndo: !isReadOnly && canUndo,
                canRedo: !isReadOnly && canRedo,
                onUndo: onUndo,
                onRedo: onRedo
            )
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(contextLabel) markup tools")
    }

    private func toolGroup(
        _ title: String,
        selection: Binding<AnalysisAnnotationTool>,
        tools: [AnalysisAnnotationTool]
    ) -> some View {
        HStack(spacing: 6) {
            Text(title.uppercased())
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            toolPicker(selection: selection, tools: tools)
        }
        .fixedSize()
    }

    private func toolPicker(
        selection: Binding<AnalysisAnnotationTool>,
        tools: [AnalysisAnnotationTool]
    ) -> some View {
        Picker("\(contextLabel) Markup Tool", selection: selection) {
            ForEach(tools) { tool in
                let shortcutKey = tools == AnalysisAnnotationTool.photoTools
                    ? tool.photoShortcutKey
                    : nil
                Label(tool.displayName, systemImage: tool.systemImage)
                    .labelStyle(.iconOnly)
                    .tag(tool)
                    .help(
                        shortcutKey.map { String(localized: "\(tool.displayName) (\($0) while pointing at the photo)") }
                            ?? tool.displayName
                    )
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .disabled(isReadOnly)
    }
}

/// ⌘Z / ⇧⌘Z for a view's own history (markup, the jersey review queue) without a button key equivalent, which would take undo away from a focused
/// text field. While a text editor is first responder the event goes on to the standard Edit menu
/// Undo, so the field undoes its own typing.
struct UndoShortcutView: NSViewRepresentable {
    let canUndo: Bool
    let canRedo: Bool
    let onUndo: () -> Void
    let onRedo: () -> Void

    func makeNSView(context: Context) -> ShortcutView {
        ShortcutView()
    }

    func updateNSView(_ view: ShortcutView, context: Context) {
        view.canUndo = canUndo
        view.canRedo = canRedo
        view.onUndo = onUndo
        view.onRedo = onRedo
    }

    static func dismantleNSView(_ view: ShortcutView, coordinator: ()) {
        view.removeMonitor()
    }

    final class ShortcutView: NSView {
        var canUndo = false
        var canRedo = false
        var onUndo: (() -> Void)?
        var onRedo: (() -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitor()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                guard let self,
                      let window = self.window,
                      event.window === window, window.isKeyWindow,
                      window.attachedSheet == nil, NSApp.modalWindow == nil,
                      !self.isHiddenOrHasHiddenAncestor,
                      !NSResponder.isEditableTextInput(window.firstResponder),
                      event.charactersIgnoringModifiers?.lowercased() == "z",
                      modifiers.contains(.command),
                      modifiers.isDisjoint(with: [.control, .option]) else {
                    return event
                }
                let isRedo = modifiers.contains(.shift)
                guard isRedo ? self.canRedo : self.canUndo else { return event }
                if isRedo {
                    self.onRedo?()
                } else {
                    self.onUndo?()
                }
                return nil
            }
        }

        func removeMonitor() {
            guard let monitor else { return }
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }
}

/// Scope bare-number shortcuts to the window containing the visible markup toolbar.
private struct AnalysisColorShortcutView: NSViewRepresentable {
    let isEnabled: Bool
    let onSelect: (AnalysisAnnotationPaletteColor) -> Void

    func makeNSView(context: Context) -> ShortcutView {
        ShortcutView()
    }

    func updateNSView(_ view: ShortcutView, context: Context) {
        view.isEnabled = isEnabled
        view.onSelect = onSelect
    }

    static func dismantleNSView(_ view: ShortcutView, coordinator: ()) {
        view.removeMonitor()
    }

    final class ShortcutView: NSView {
        var isEnabled = false
        var onSelect: ((AnalysisAnnotationPaletteColor) -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitor()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.isEnabled,
                      let window = self.window,
                      event.window === window, window.isKeyWindow,
                      window.attachedSheet == nil, NSApp.modalWindow == nil,
                      !self.isHiddenOrHasHiddenAncestor,
                      !NSResponder.isEditableTextInput(window.firstResponder),
                      event.modifierFlags.isDisjoint(with: [.command, .control, .option, .shift]),
                      let key = event.charactersIgnoringModifiers, key.count == 1,
                      let number = Int(key),
                      (1...AnalysisAnnotationPaletteColor.allCases.count).contains(number) else {
                    return event
                }
                if !event.isARepeat {
                    self.onSelect?(AnalysisAnnotationPaletteColor.allCases[number - 1])
                }
                return nil
            }
        }

        func removeMonitor() {
            guard let monitor else { return }
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }
}

struct AnalysisAnnotationOverlay: View {
    let annotations: [AnalysisAnnotation]
    var drafts: [AnalysisAnnotation] = []
    let selectedAnnotationIDs: Set<UUID>
    let geometry: ImageInspectionGeometry
    let coordinateMapper: AnalysisAnnotationCoordinateMapper
    let measurementScale: AnalysisMeasurementScale?
    /// The canvas sits inside the photo's `scaleEffect`, so every size measured in
    /// view points is divided by the zoom to keep badges, strokes and labels at a
    /// constant on-screen size.
    var zoomScale: CGFloat = 1

    private var unit: CGFloat { 1 / max(zoomScale, 1) }

    var body: some View {
        Canvas { context, _ in
            let draftIDs = Set(drafts.map(\.id))
            let isMultiSelection = selectedAnnotationIDs.count > 1
            var renderedSelectedAnnotations: [AnalysisAnnotation] = []
            for annotation in annotations where !draftIDs.contains(annotation.id) {
                let isSelected = selectedAnnotationIDs.contains(annotation.id)
                draw(
                    annotation,
                    selected: isSelected,
                    isMultiSelection: isMultiSelection,
                    context: &context
                )
                if isSelected {
                    renderedSelectedAnnotations.append(annotation)
                }
            }
            for draft in drafts {
                let isSelected = selectedAnnotationIDs.contains(draft.id)
                draw(
                    draft,
                    selected: isSelected,
                    isMultiSelection: isMultiSelection,
                    isDraft: !isSelected,
                    context: &context
                )
                if isSelected {
                    renderedSelectedAnnotations.append(draft)
                }
            }
            if isMultiSelection,
               let groupBounds = AnalysisAnnotationHitTester.groupBoundingRect(
                   for: renderedSelectedAnnotations,
                   geometry: geometry,
                   coordinateMapper: coordinateMapper,
                   unit: unit
               ) {
                let padded = groupBounds.insetBy(dx: -6 * unit, dy: -6 * unit)
                let rectPath = Path(roundedRect: padded, cornerRadius: 4 * unit)
                context.stroke(
                    rectPath,
                    with: .color(.white.opacity(0.85)),
                    style: StrokeStyle(lineWidth: 2.5 * unit, dash: [6 * unit, 4 * unit])
                )
                context.stroke(
                    rectPath,
                    with: .color(.accentColor),
                    style: StrokeStyle(lineWidth: 1.5 * unit, dash: [6 * unit, 4 * unit])
                )
            }
        }
        .allowsHitTesting(false)
        .accessibilityElement()
        .accessibilityLabel("Photo annotations")
        .accessibilityValue(accessibilitySummary)
    }

    private var accessibilitySummary: String {
        let measurements = annotations.compactMap {
            AnalysisSourcePixelMeasurement(
                annotation: $0,
                annotationTransform: coordinateMapper.annotationTransform
            )?.formattedLength(calibratedBy: measurementScale)
                .replacingOccurrences(of: " px", with: " pixels")
        }
        var parts = [String(localized: "\(annotations.count) visible")]
        for group in AnalysisCounterEvidence.summaries(for: annotations) {
            parts.append(String(localized: "\(group.color.displayName) visible counters: \(group.count)"))
        }
        if !measurements.isEmpty {
            let distances = measurements.joined(separator: ", ")
            parts.append(String(localized: "source-pixel distances: \(distances)"))
        }
        return parts.joined(separator: "; ")
    }

    private func draw(
        _ annotation: AnalysisAnnotation,
        selected: Bool,
        isMultiSelection: Bool = false,
        isDraft: Bool = false,
        context: inout GraphicsContext
    ) {
        let path = AnalysisAnnotationViewGeometry.path(
            for: annotation,
            geometry: geometry,
            coordinateMapper: coordinateMapper,
            unit: unit
        )
        let color = annotation.style.color.swiftUIColor.opacity(isDraft ? 0.72 : 1)
        let contrast = annotation.style.color.contrastColor.opacity(isDraft ? 0.55 : 0.82)
        // A thick line-tool setting must not cover the number inside a counter badge.
        let width = CGFloat(annotation.kind == .counter
            ? min(3, annotation.style.lineWidthPoints) : annotation.style.lineWidthPoints) * unit

        if annotation.kind == .counter {
            context.fill(path, with: .color(color))
        }

        if annotation.geometry.supportsFill, annotation.style.fillOpacity > 0 {
            context.fill(
                path,
                with: .color(color.opacity(annotation.style.fillOpacity))
            )
        }

        context.stroke(
            path,
            with: .color(contrast),
            style: StrokeStyle(
                lineWidth: width + 2 * unit,
                lineCap: .round,
                lineJoin: .round
            )
        )

        if annotation.kind == .counter, case .anchor(let anchor) = annotation.geometry {
            let center = AnalysisAnnotationViewGeometry.viewPoint(
                anchor, geometry: geometry, coordinateMapper: coordinateMapper
            )
            let number = String(annotation.counterNumber ?? 1)
            let fontSize: CGFloat = number.count > 3 ? 8 : 11
            drawText(
                Text(number).font(.system(size: fontSize, weight: .bold, design: .rounded))
                    .foregroundColor(annotation.style.color.contrastColor),
                at: center,
                anchor: .center,
                context: context
            )
            if selected {
                let ring = Path(ellipseIn: CGRect(
                    x: center.x - 17 * unit, y: center.y - 17 * unit,
                    width: 34 * unit, height: 34 * unit
                ))
                context.stroke(ring, with: .color(.white), lineWidth: 4 * unit)
                context.stroke(ring, with: .color(.accentColor), lineWidth: 2 * unit)
            }
        }
        context.stroke(
            path,
            with: .color(color),
            style: StrokeStyle(
                lineWidth: width,
                lineCap: .round,
                lineJoin: .round
            )
        )

        if let text = annotation.text?.trimmingCharacters(in: .whitespacesAndNewlines),
           !text.isEmpty {
            let placement = AnalysisAnnotationViewGeometry.annotationLabelPlacement(
                for: annotation,
                geometry: geometry,
                coordinateMapper: coordinateMapper,
                unit: unit
            )
            drawLabelBadge(
                text,
                for: annotation,
                color: color,
                backdropColor: annotation.style.color.contrastColor.opacity(
                    isDraft ? 0.62 : (annotation.style.color.contrastColor == .white ? 0.88 : 0.76)
                ),
                selected: selected,
                at: placement.point,
                anchor: placement.anchor,
                context: context
            )
        }

        if let measurement = AnalysisSourcePixelMeasurement(
            annotation: annotation,
            annotationTransform: coordinateMapper.annotationTransform
        ), case .segment(let start, let end) = annotation.geometry {
            let first = AnalysisAnnotationViewGeometry.viewPoint(
                start,
                geometry: geometry,
                coordinateMapper: coordinateMapper
            )
            let last = AnalysisAnnotationViewGeometry.viewPoint(
                end,
                geometry: geometry,
                coordinateMapper: coordinateMapper
            )
            let labelPoint = AnalysisAnnotationViewGeometry.measurementLabelPoint(
                start: first,
                end: last,
                imageRect: geometry.imageRectInView,
                unit: unit
            )
            let label = Text(measurement.formattedLength(calibratedBy: measurementScale))
                .font(.caption2.monospacedDigit().weight(.semibold))
            drawText(
                label.foregroundColor(contrast),
                at: CGPoint(x: labelPoint.x + unit, y: labelPoint.y + unit),
                anchor: .center,
                context: context
            )
            drawText(
                label.foregroundColor(color),
                at: labelPoint,
                anchor: .center,
                context: context
            )
        }

        if isDraft, case .polygon = annotation.geometry {
            let vertices = AnalysisAnnotationViewGeometry.controlPoints(
                for: annotation,
                geometry: geometry,
                coordinateMapper: coordinateMapper
            )
            for (_, point) in vertices {
                let halo = Path(ellipseIn: CGRect(
                    x: point.x - 5 * unit,
                    y: point.y - 5 * unit,
                    width: 10 * unit,
                    height: 10 * unit
                ))
                let center = Path(ellipseIn: CGRect(
                    x: point.x - 2.5 * unit,
                    y: point.y - 2.5 * unit,
                    width: 5 * unit,
                    height: 5 * unit
                ))
                context.fill(halo, with: .color(.white.opacity(0.95)))
                context.stroke(halo, with: .color(color), lineWidth: 2 * unit)
                context.fill(center, with: .color(color))
            }
        }

        if selected, annotation.kind != .counter {
            if isMultiSelection {
                if annotation.kind != .label {
                    context.stroke(
                        path,
                        with: .color(.accentColor.opacity(0.85)),
                        style: StrokeStyle(
                            lineWidth: width + 4 * unit,
                            lineCap: .round,
                            lineJoin: .round
                        )
                    )
                    context.stroke(
                        path,
                        with: .color(color),
                        style: StrokeStyle(
                            lineWidth: width,
                            lineCap: .round,
                            lineJoin: .round
                        )
                    )
                }
            } else {
                let handles = AnalysisAnnotationViewGeometry.controlPoints(
                    for: annotation,
                    geometry: geometry,
                    coordinateMapper: coordinateMapper
                )
                for (controlPoint, point) in handles {
                    if controlPoint == .arrowMidpoint {
                        let r = 4.5 * unit
                        var diamond = Path()
                        diamond.move(to: CGPoint(x: point.x, y: point.y - r))
                        diamond.addLine(to: CGPoint(x: point.x + r, y: point.y))
                        diamond.addLine(to: CGPoint(x: point.x, y: point.y + r))
                        diamond.addLine(to: CGPoint(x: point.x - r, y: point.y))
                        diamond.closeSubpath()
                        context.fill(diamond, with: .color(.accentColor))
                        context.stroke(diamond, with: .color(.white), lineWidth: 1.5 * unit)
                    } else {
                        let handle = Path(ellipseIn: CGRect(
                            x: point.x - 4 * unit,
                            y: point.y - 4 * unit,
                            width: 8 * unit,
                            height: 8 * unit
                        ))
                        context.fill(handle, with: .color(.white))
                        context.stroke(handle, with: .color(.accentColor), lineWidth: 2 * unit)
                    }
                }
            }
        }
    }

    /// Draws an annotation label pill at its normal on-screen size regardless of zoom,
    /// keeping standalone text annotations comfortable to read over bright or dark regions.
    private func drawLabelBadge(
        _ text: String,
        for annotation: AnalysisAnnotation,
        color: Color,
        backdropColor: Color,
        selected: Bool,
        at point: CGPoint,
        anchor: UnitPoint,
        context: GraphicsContext
    ) {
        let style = AnalysisAnnotationViewGeometry.labelStyle(for: annotation.kind)
        var scaled = context
        scaled.translateBy(x: point.x, y: point.y)
        scaled.scaleBy(x: unit, y: unit)

        let resolved = scaled.resolve(
            Text(text)
                .font(.system(size: style.fontSize, weight: .semibold))
                .foregroundColor(color)
        )
        let measured = resolved.measure(
            in: CGSize(
                width: AnalysisAnnotationViewGeometry.labelMaxWidth,
                height: .greatestFiniteMagnitude
            )
        )
        let badgeWidth = ceil(measured.width) + style.horizontalPadding * 2
        let badgeHeight = ceil(measured.height) + style.verticalPadding * 2
        let badgeRect = CGRect(
            x: -anchor.x * badgeWidth,
            y: -anchor.y * badgeHeight,
            width: badgeWidth,
            height: badgeHeight
        )
        let pill = Path(roundedRect: badgeRect, cornerRadius: style.cornerRadius)
        scaled.fill(pill, with: .color(backdropColor))
        let highlightBorder = selected && annotation.kind == .label
        scaled.stroke(
            pill,
            with: .color(highlightBorder ? .accentColor : color.opacity(0.55)),
            lineWidth: highlightBorder ? 1.75 : 1
        )
        let textRect = badgeRect.insetBy(
            dx: style.horizontalPadding,
            dy: style.verticalPadding
        )
        scaled.draw(resolved, in: textRect)
    }

    /// Draws text at its normal on-screen size regardless of the zoom, by shrinking the
    /// context around the anchor point instead of the font.
    private func drawText(
        _ text: Text,
        at point: CGPoint,
        anchor: UnitPoint,
        context: GraphicsContext
    ) {
        var scaled = context
        scaled.translateBy(x: point.x, y: point.y)
        scaled.scaleBy(x: unit, y: unit)
        scaled.draw(text, at: .zero, anchor: anchor)
    }
}

private extension AnalysisAnnotationGeometry {
    var supportsFill: Bool {
        switch self {
        case .bounds, .polygon: true
        case .segment, .anchor: false
        }
    }
}

enum AnalysisAnnotationHitTester {
    static func groupBoundingRect(
        for annotations: [AnalysisAnnotation],
        geometry: ImageInspectionGeometry,
        coordinateMapper: AnalysisAnnotationCoordinateMapper,
        unit: CGFloat
    ) -> CGRect? {
        var combined = CGRect.null
        for annotation in annotations {
            let pathRect = AnalysisAnnotationViewGeometry.path(
                for: annotation,
                geometry: geometry,
                coordinateMapper: coordinateMapper,
                unit: unit
            ).boundingRect
            if !pathRect.isNull {
                combined = combined.union(pathRect)
            }
            if let badgeRect = AnalysisAnnotationViewGeometry.labelBadgeViewRect(
                for: annotation,
                geometry: geometry,
                coordinateMapper: coordinateMapper,
                unit: unit
            ) {
                combined = combined.union(badgeRect)
            }
        }
        return combined.isNull ? nil : combined
    }

    static func editTarget(
        at point: CGPoint,
        selectedAnnotationID: UUID?,
        annotations: [AnalysisAnnotation],
        geometry: ImageInspectionGeometry,
        coordinateMapper: AnalysisAnnotationCoordinateMapper,
        zoomScale: CGFloat = 1
    ) -> AnalysisAnnotationEditTarget? {
        let unit = 1 / max(zoomScale, 1)
        if let selectedAnnotationID,
           let selected = annotations.first(where: { $0.id == selectedAnnotationID }) {
            let handles = AnalysisAnnotationViewGeometry.controlPoints(
                for: selected,
                geometry: geometry,
                coordinateMapper: coordinateMapper
            )
            if let handle = handles.min(by: {
                hypot(point.x - $0.point.x, point.y - $0.point.y)
                    < hypot(point.x - $1.point.x, point.y - $1.point.y)
            }), hypot(point.x - handle.point.x, point.y - handle.point.y) <= 10 * unit {
                if let controlPoint = handle.controlPoint {
                    return .resize(annotationID: selected.id, controlPoint: controlPoint)
                }
                return .move(annotationID: selected.id)
            }
        }

        guard let annotation = annotations.reversed().first(where: {
            contains(
                point,
                annotation: $0,
                geometry: geometry,
                coordinateMapper: coordinateMapper,
                unit: unit
            )
        }) else { return nil }
        return .move(annotationID: annotation.id)
    }

    static func annotationID(
        at point: CGPoint,
        annotations: [AnalysisAnnotation],
        geometry: ImageInspectionGeometry,
        coordinateMapper: AnalysisAnnotationCoordinateMapper,
        zoomScale: CGFloat = 1
    ) -> UUID? {
        annotations.reversed().first {
            contains(
                point,
                annotation: $0,
                geometry: geometry,
                coordinateMapper: coordinateMapper,
                unit: 1 / max(zoomScale, 1)
            )
        }?.id
    }

    private static func contains(
        _ point: CGPoint,
        annotation: AnalysisAnnotation,
        geometry: ImageInspectionGeometry,
        coordinateMapper: AnalysisAnnotationCoordinateMapper,
        unit: CGFloat
    ) -> Bool {
        let tolerance = max(7, CGFloat(annotation.style.lineWidthPoints) + 4) * unit
        switch annotation.geometry {
        case .segment(let start, let end):
            let first = AnalysisAnnotationViewGeometry.viewPoint(
                start,
                geometry: geometry,
                coordinateMapper: coordinateMapper
            )
            let last = AnalysisAnnotationViewGeometry.viewPoint(
                end,
                geometry: geometry,
                coordinateMapper: coordinateMapper
            )
            if annotation.kind == .arrow, let curveMidpoint = annotation.curveMidpoint {
                let mid = AnalysisAnnotationViewGeometry.viewPoint(
                    curveMidpoint,
                    geometry: geometry,
                    coordinateMapper: coordinateMapper
                )
                let control = AnalysisAnnotation.quadraticControlPoint(start: first, midpoint: mid, end: last)
                let steps = 20
                var previous = first
                for step in 1...steps {
                    let t = CGFloat(step) / CGFloat(steps)
                    let current = AnalysisAnnotation.quadraticPoint(start: first, control: control, end: last, t: t)
                    if point.distance(toSegmentFrom: previous, to: current) <= tolerance {
                        return true
                    }
                    previous = current
                }
                return false
            }
            return point.distance(toSegmentFrom: first, to: last) <= tolerance

        case .bounds:
            let path = AnalysisAnnotationViewGeometry.path(
                for: annotation,
                geometry: geometry,
                coordinateMapper: coordinateMapper,
                unit: unit
            )
            if path.contains(point) { return true }
            let points = AnalysisAnnotationViewGeometry.outlinePoints(
                for: annotation,
                geometry: geometry,
                coordinateMapper: coordinateMapper
            )
            return zip(points, points.dropFirst() + points.prefix(1)).contains {
                point.distance(toSegmentFrom: $0.0, to: $0.1) <= tolerance
            }

        case .polygon:
            let path = AnalysisAnnotationViewGeometry.path(
                for: annotation,
                geometry: geometry,
                coordinateMapper: coordinateMapper,
                unit: unit
            )
            if path.contains(point) { return true }
            let points = AnalysisAnnotationViewGeometry.outlinePoints(
                for: annotation,
                geometry: geometry,
                coordinateMapper: coordinateMapper
            )
            return zip(points, points.dropFirst() + points.prefix(1)).contains {
                point.distance(toSegmentFrom: $0.0, to: $0.1) <= tolerance
            }

        case .anchor(let anchor):
            let location = AnalysisAnnotationViewGeometry.viewPoint(
                anchor,
                geometry: geometry,
                coordinateMapper: coordinateMapper
            )
            if hypot(point.x - location.x, point.y - location.y) <= 22 * unit {
                return true
            }
            if let badgeRect = AnalysisAnnotationViewGeometry.labelBadgeViewRect(
                for: annotation,
                geometry: geometry,
                coordinateMapper: coordinateMapper,
                unit: unit
            ) {
                return badgeRect.insetBy(dx: -4 * unit, dy: -4 * unit).contains(point)
            }
            return false
        }
    }
}

enum AnalysisAnnotationEditTarget: Equatable {
    case move(annotationID: UUID)
    case resize(annotationID: UUID, controlPoint: AnalysisAnnotationControlPoint)

    var annotationID: UUID {
        switch self {
        case .move(let annotationID), .resize(let annotationID, _): annotationID
        }
    }
}

private enum AnalysisAnnotationViewGeometry {
    static let labelMaxWidth: CGFloat = 420

    static func labelStyle(
        for kind: AnalysisAnnotationKind
    ) -> (fontSize: CGFloat, horizontalPadding: CGFloat, verticalPadding: CGFloat, cornerRadius: CGFloat) {
        if kind == .label {
            return (fontSize: 16, horizontalPadding: 8, verticalPadding: 4, cornerRadius: 6)
        }
        return (fontSize: 13, horizontalPadding: 6, verticalPadding: 3, cornerRadius: 4)
    }

    static func labelBadgeViewRect(
        for annotation: AnalysisAnnotation,
        geometry: ImageInspectionGeometry,
        coordinateMapper: AnalysisAnnotationCoordinateMapper,
        unit: CGFloat
    ) -> CGRect? {
        guard let text = annotation.text?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        let style = labelStyle(for: annotation.kind)
        let placement = annotationLabelPlacement(
            for: annotation,
            geometry: geometry,
            coordinateMapper: coordinateMapper,
            unit: unit
        )
        let font = NSFont.systemFont(ofSize: style.fontSize, weight: .semibold)
        let measured = (text as NSString).boundingRect(
            with: CGSize(width: labelMaxWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font]
        )
        let badgeWidth = (ceil(measured.width) + style.horizontalPadding * 2) * unit
        let badgeHeight = (ceil(measured.height) + style.verticalPadding * 2) * unit
        return CGRect(
            x: placement.point.x - placement.anchor.x * badgeWidth,
            y: placement.point.y - placement.anchor.y * badgeHeight,
            width: badgeWidth,
            height: badgeHeight
        )
    }

    static func annotationLabelPlacement(
        for annotation: AnalysisAnnotation,
        geometry: ImageInspectionGeometry,
        coordinateMapper: AnalysisAnnotationCoordinateMapper,
        unit: CGFloat
    ) -> (point: CGPoint, anchor: UnitPoint) {
        switch annotation.geometry {
        case .anchor(let anchor):
            let point = viewPoint(anchor, geometry: geometry, coordinateMapper: coordinateMapper)
            let offset: CGFloat = (annotation.kind == .counter ? 16 : 7) * unit
            return (CGPoint(x: point.x + offset, y: point.y - offset), .bottomLeading)
        case .segment(let start, let end):
            let first = viewPoint(start, geometry: geometry, coordinateMapper: coordinateMapper)
            let last = viewPoint(end, geometry: geometry, coordinateMapper: coordinateMapper)
            if annotation.kind == .arrow, let curveMidpoint = annotation.curveMidpoint {
                let mid = viewPoint(curveMidpoint, geometry: geometry, coordinateMapper: coordinateMapper)
                return (CGPoint(x: mid.x, y: mid.y - 9 * unit), .bottom)
            }
            return (
                CGPoint(x: (first.x + last.x) / 2, y: min(first.y, last.y) - 7 * unit),
                .bottom
            )
        case .bounds(let bounds):
            let point = viewPoint(
                bounds.minimum,
                geometry: geometry,
                coordinateMapper: coordinateMapper
            )
            return (CGPoint(x: point.x + 4 * unit, y: point.y - 5 * unit), .bottomLeading)
        case .polygon(let points):
            guard let first = points.first else { return (.zero, .center) }
            let point = viewPoint(first, geometry: geometry, coordinateMapper: coordinateMapper)
            return (CGPoint(x: point.x + 4 * unit, y: point.y - 5 * unit), .bottomLeading)
        }
    }

    static func path(
        for annotation: AnalysisAnnotation,
        geometry: ImageInspectionGeometry,
        coordinateMapper: AnalysisAnnotationCoordinateMapper,
        unit: CGFloat
    ) -> Path {
        switch annotation.geometry {
        case .segment(let start, let end):
            let first = viewPoint(start, geometry: geometry, coordinateMapper: coordinateMapper)
            let last = viewPoint(end, geometry: geometry, coordinateMapper: coordinateMapper)
            var path = Path()
            path.move(to: first)
            if annotation.kind == .arrow, let curveMidpoint = annotation.curveMidpoint {
                let mid = viewPoint(curveMidpoint, geometry: geometry, coordinateMapper: coordinateMapper)
                let control = AnalysisAnnotation.quadraticControlPoint(start: first, midpoint: mid, end: last)
                path.addQuadCurve(to: last, control: control)
                let tangentOrigin = hypot(last.x - control.x, last.y - control.y) > 0.001 ? control : first
                addArrowHead(to: &path, start: tangentOrigin, end: last, unit: unit)
            } else {
                path.addLine(to: last)
                if annotation.kind == .arrow {
                    addArrowHead(to: &path, start: first, end: last, unit: unit)
                } else if annotation.kind == .distance {
                    addDistanceCaps(to: &path, start: first, end: last, unit: unit)
                }
            }
            return path

        case .bounds, .polygon:
            let points = outlinePoints(
                for: annotation,
                geometry: geometry,
                coordinateMapper: coordinateMapper
            )
            var path = Path()
            guard let first = points.first else { return path }
            path.move(to: first)
            for point in points.dropFirst() {
                path.addLine(to: point)
            }
            path.closeSubpath()
            return path

        case .anchor(let anchor):
            let point = viewPoint(anchor, geometry: geometry, coordinateMapper: coordinateMapper)
            let radius: CGFloat = (annotation.kind == .counter ? 12 : 3) * unit
            return Path(ellipseIn: CGRect(
                x: point.x - radius, y: point.y - radius,
                width: radius * 2, height: radius * 2
            ))
        }
    }

    static func outlinePoints(
        for annotation: AnalysisAnnotation,
        geometry: ImageInspectionGeometry,
        coordinateMapper: AnalysisAnnotationCoordinateMapper
    ) -> [CGPoint] {
        if case .polygon(let points) = annotation.geometry {
            return points.map {
                viewPoint($0, geometry: geometry, coordinateMapper: coordinateMapper)
            }
        }
        guard case .bounds(let bounds) = annotation.geometry else { return [] }
        if annotation.kind == .rectangle {
            return [
                AnalysisNormalizedPoint(x: bounds.minimum.x, y: bounds.minimum.y),
                AnalysisNormalizedPoint(x: bounds.maximum.x, y: bounds.minimum.y),
                AnalysisNormalizedPoint(x: bounds.maximum.x, y: bounds.maximum.y),
                AnalysisNormalizedPoint(x: bounds.minimum.x, y: bounds.maximum.y),
            ].map { viewPoint($0, geometry: geometry, coordinateMapper: coordinateMapper) }
        }

        let centerX = (bounds.minimum.x + bounds.maximum.x) / 2
        let centerY = (bounds.minimum.y + bounds.maximum.y) / 2
        let radiusX = (bounds.maximum.x - bounds.minimum.x) / 2
        let radiusY = (bounds.maximum.y - bounds.minimum.y) / 2
        return (0..<48).map { index in
            let angle = Double(index) * 2 * .pi / 48
            return viewPoint(
                AnalysisNormalizedPoint(
                    x: centerX + cos(angle) * radiusX,
                    y: centerY + sin(angle) * radiusY
                ),
                geometry: geometry,
                coordinateMapper: coordinateMapper
            )
        }
    }

    static func controlPoints(
        for annotation: AnalysisAnnotation,
        geometry: ImageInspectionGeometry,
        coordinateMapper: AnalysisAnnotationCoordinateMapper
    ) -> [(controlPoint: AnalysisAnnotationControlPoint?, point: CGPoint)] {
        switch annotation.geometry {
        case .segment(let start, let end):
            let first = viewPoint(start, geometry: geometry, coordinateMapper: coordinateMapper)
            let last = viewPoint(end, geometry: geometry, coordinateMapper: coordinateMapper)
            if annotation.kind == .arrow {
                let midAnchor = annotation.curveMidpoint ?? AnalysisNormalizedPoint(
                    x: (start.x + end.x) / 2,
                    y: (start.y + end.y) / 2
                )
                let mid = viewPoint(midAnchor, geometry: geometry, coordinateMapper: coordinateMapper)
                return [
                    (.segmentStart, first),
                    (.arrowMidpoint, mid),
                    (.segmentEnd, last),
                ]
            }
            return [
                (.segmentStart, first),
                (.segmentEnd, last),
            ]
        case .bounds(let bounds):
            let maximumXMinimumY = AnalysisNormalizedPoint(
                x: bounds.maximum.x,
                y: bounds.minimum.y
            )
            let minimumXMaximumY = AnalysisNormalizedPoint(
                x: bounds.minimum.x,
                y: bounds.maximum.y
            )
            return [
                (
                    .boundsMinimum,
                    viewPoint(
                        bounds.minimum,
                        geometry: geometry,
                        coordinateMapper: coordinateMapper
                    )
                ),
                (
                    .boundsMaximumXMinimumY,
                    viewPoint(
                        maximumXMinimumY,
                        geometry: geometry,
                        coordinateMapper: coordinateMapper
                    )
                ),
                (
                    .boundsMaximum,
                    viewPoint(
                        bounds.maximum,
                        geometry: geometry,
                        coordinateMapper: coordinateMapper
                    )
                ),
                (
                    .boundsMinimumXMaximumY,
                    viewPoint(
                        minimumXMaximumY,
                        geometry: geometry,
                        coordinateMapper: coordinateMapper
                    )
                ),
            ]
        case .polygon(let points):
            return points.enumerated().map { index, point in
                (
                    .polygonVertex(index),
                    viewPoint(point, geometry: geometry, coordinateMapper: coordinateMapper)
                )
            }
        case .anchor(let point):
            return [(
                nil,
                viewPoint(point, geometry: geometry, coordinateMapper: coordinateMapper)
            )]
        }
    }

    static func viewPoint(
        _ point: AnalysisNormalizedPoint,
        geometry: ImageInspectionGeometry,
        coordinateMapper: AnalysisAnnotationCoordinateMapper
    ) -> CGPoint {
        geometry.viewPoint(fromNormalizedDisplay: coordinateMapper.displayPoint(from: point))
    }

    static func measurementLabelPoint(
        start: CGPoint,
        end: CGPoint,
        imageRect: CGRect,
        unit: CGFloat
    ) -> CGPoint {
        let midpoint = CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2)
        let length = hypot(end.x - start.x, end.y - start.y)
        guard length > 0 else { return midpoint }
        let offset: CGFloat = 13 * unit
        let candidate = CGPoint(
            x: midpoint.x - (end.y - start.y) / length * offset,
            y: midpoint.y + (end.x - start.x) / length * offset
        )
        return CGPoint(
            x: min(max(candidate.x, imageRect.minX + 28 * unit), imageRect.maxX - 28 * unit),
            y: min(max(candidate.y, imageRect.minY + 9 * unit), imageRect.maxY - 9 * unit)
        )
    }

    private static func addArrowHead(
        to path: inout Path, start: CGPoint, end: CGPoint, unit: CGFloat
    ) {
        let angle = atan2(end.y - start.y, end.x - start.x)
        let length: CGFloat = 12 * unit
        for offset in [-CGFloat.pi / 6, CGFloat.pi / 6] {
            path.move(to: end)
            path.addLine(to: CGPoint(
                x: end.x - cos(angle + offset) * length,
                y: end.y - sin(angle + offset) * length
            ))
        }
    }

    private static func addDistanceCaps(
        to path: inout Path, start: CGPoint, end: CGPoint, unit: CGFloat
    ) {
        let angle = atan2(end.y - start.y, end.x - start.x) + .pi / 2
        let radius: CGFloat = 5 * unit
        for point in [start, end] {
            path.move(to: CGPoint(
                x: point.x - cos(angle) * radius,
                y: point.y - sin(angle) * radius
            ))
            path.addLine(to: CGPoint(
                x: point.x + cos(angle) * radius,
                y: point.y + sin(angle) * radius
            ))
        }
    }
}

private extension CGPoint {
    func distance(toSegmentFrom start: CGPoint, to end: CGPoint) -> CGFloat {
        let deltaX = end.x - start.x
        let deltaY = end.y - start.y
        let lengthSquared = deltaX * deltaX + deltaY * deltaY
        guard lengthSquared > 0 else { return hypot(x - start.x, y - start.y) }
        let projection = min(
            1,
            max(0, ((x - start.x) * deltaX + (y - start.y) * deltaY) / lengthSquared)
        )
        return hypot(
            x - (start.x + projection * deltaX),
            y - (start.y + projection * deltaY)
        )
    }
}

private extension AnalysisAnnotationPaletteColor {
    var displayName: String { localizedDisplayName }
}

extension AnalysisAnnotationColor {
    var swiftUIColor: Color {
        switch self {
        case .palette(let color):
            switch color {
            case .yellow: Color(red: 1, green: 0.83, blue: 0.08)
            case .red: Color(red: 1, green: 0.20, blue: 0.18)
            case .green: Color(red: 0.20, green: 0.84, blue: 0.38)
            case .cyan: Color(red: 0.18, green: 0.88, blue: 1)
            case .blue: Color(red: 0.20, green: 0.68, blue: 1)
            case .orange: Color(red: 1, green: 0.43, blue: 0.12)
            case .purple: Color(red: 0.74, green: 0.48, blue: 1)
            case .white: .white
            case .black: .black
            }
        case .custom(let color):
            Color(
                red: color.red,
                green: color.green,
                blue: color.blue,
                opacity: color.opacity
            )
        }
    }

    var contrastColor: Color {
        switch self {
        case .palette(.black): .white
        case .custom(let color)
            where 0.2126 * color.red + 0.7152 * color.green + 0.0722 * color.blue < 0.25:
            .white
        default:
            .black
        }
    }

    static func customColor(from color: Color) -> AnalysisAnnotationColor {
        let converted = NSColor(color).usingColorSpace(.deviceRGB) ?? .systemYellow
        return .custom(AnalysisAnnotationCustomColor(
            red: Double(converted.redComponent),
            green: Double(converted.greenComponent),
            blue: Double(converted.blueComponent),
            opacity: Double(converted.alphaComponent)
        ))
    }
}
