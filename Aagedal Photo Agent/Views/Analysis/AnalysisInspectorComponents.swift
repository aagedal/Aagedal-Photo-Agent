import AppKit
import Combine
import Observation
import SwiftUI
import UniformTypeIdentifiers

struct AnalysisReportExportSheet: View {
    let hasSelectedEvidenceCrop: Bool
    let regionAnnotationCount: Int
    let onExport: (AnalysisReportExportOptions) -> Void
    let onCancel: () -> Void

    @State private var pageFormat: AnalysisReportPageFormat = .a4
    @State private var includeSelectedEvidenceCrop = true
    @State private var includeAnnotationRegionCrops = true
    @State private var includeAnalyticalScopes = true
    @State private var includeCanonicalPath = false
    @State private var includeCameraSerialNumber = false
    @State private var includeLocationCoordinates = false
    @State private var includeRawMetadata = false
    @State private var mapBasemap: AnalysisReportMapBasemap = .schematic

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Label("Export Analysis Report", systemImage: "doc.richtext")
                    .font(.title2.weight(.semibold))
                Text("The source will be re-hashed before a frozen report snapshot is rendered.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Form {
                Picker("Paper size", selection: $pageFormat) {
                    ForEach(AnalysisReportPageFormat.allCases, id: \.self) { format in
                        Text(format.displayName).tag(format)
                    }
                }

                Picker("Map background", selection: $mapBasemap) {
                    ForEach(AnalysisReportMapBasemap.allCases, id: \.self) { basemap in
                        Text(basemap.displayName).tag(basemap)
                    }
                }
                if mapBasemap == .openStreetMap {
                    Text("This sends the visible map region as tile coordinates to OpenStreetMap. Tiles are used only for this export and are not stored in the URL cache.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                Section("Pixel evidence") {
                    Toggle(
                        "Include full-image analytical scopes",
                        isOn: $includeAnalyticalScopes
                    )
                    Text("Adds Waveform, RGBY Parade, Vectorscope, and Chromaticity from the validated original source. Image previews and selection-only scopes are excluded.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Toggle(
                        "Include selected source-pixel region",
                        isOn: $includeSelectedEvidenceCrop
                    )
                    .disabled(!hasSelectedEvidenceCrop)
                    if hasSelectedEvidenceCrop {
                        Text("The selected region is embedded at 1:1 source-pixel extraction with no interpolation and captioned with its exact bounds.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Choose Original, switch Scopes to Selection, and drag a region to include a true-pixel crop.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Toggle(
                        regionAnnotationCount > 0
                            ? "Include annotated region close-ups (\(regionAnnotationCount))"
                            : "Include annotated region close-ups",
                        isOn: $includeAnnotationRegionCrops
                    )
                    .disabled(regionAnnotationCount == 0)
                    if regionAnnotationCount > 0 {
                        Text("Extracts each visible rectangle, ellipse, and polygon annotation at 1:1 source pixels with no interpolation.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Draw a Rectangle, Ellipse, or Polygon annotation to include zoomed close-ups in the report.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Sensitive fields") {
                    Toggle("Canonical source path", isOn: $includeCanonicalPath)
                    Toggle("Camera serial number", isOn: $includeCameraSerialNumber)
                    Toggle("Exact location coordinates and live map link", isOn: $includeLocationCoordinates)
                    Toggle("Raw metadata appendix", isOn: $includeRawMetadata)
                }
            }
            .formStyle(.grouped)

            Label(
                "Review the selected fields before sharing. Paths, serial numbers, coordinates, and raw metadata can identify a person, device, or location.",
                systemImage: "exclamationmark.shield"
            )
            .font(.caption)
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Choose Destination…") {
                    onExport(AnalysisReportExportOptions(
                        pageFormat: pageFormat,
                        includeSelectedEvidenceCrop: includeSelectedEvidenceCrop
                            && hasSelectedEvidenceCrop,
                        includeAnnotationRegionCrops: includeAnnotationRegionCrops
                            && regionAnnotationCount > 0,
                        includeAnalyticalScopes: includeAnalyticalScopes,
                        includeCanonicalPath: includeCanonicalPath,
                        includeCameraSerialNumber: includeCameraSerialNumber,
                        includeLocationCoordinates: includeLocationCoordinates,
                        includeRawMetadata: includeRawMetadata,
                        mapBasemap: mapBasemap
                    ))
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 520)
    }
}

struct AnalysisCounterEvidenceView: View {
    let annotations: [AnalysisAnnotation]

    private var groups: [AnalysisAnnotationLayerGroup] {
        AnalysisAnnotationLayerGroup.groups(in: annotations.filter { $0.kind == .counter })
    }

    var body: some View {
        if !groups.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Label("Counter Evidence", systemImage: "number.circle")
                    .font(.caption.weight(.semibold))
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(groups) { group in
                            HStack {
                                Circle().fill(group.color.swiftUIColor)
                                    .overlay(Circle().stroke(Color.secondary, lineWidth: 1))
                                    .frame(width: 10, height: 10)
                                    .accessibilityHidden(true)
                                Text(group.color.displayName)
                                Spacer()
                                Text("\(group.annotationIDs.count)").monospacedDigit().bold()
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                }
                .frame(height: min(CGFloat(groups.count) * 22, 100))
                Text("Manual counts · includes hidden markers · included in reports")
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.caption)
        }
    }
}

/// Group visibility edits are persisted once and undo together; filters only narrow this list.
struct AnalysisAnnotationLayerControls: View {
    let annotations: [AnalysisAnnotation]
    @Binding var filter: AnalysisAnnotationLayerFilter
    let isReadOnly: Bool
    let onSetVisible: (Set<UUID>, Bool) -> Void
    @State private var showsGroups = false

    private var groups: [AnalysisAnnotationLayerGroup] {
        AnalysisAnnotationLayerGroup.groups(in: annotations)
    }

    private var colors: [AnalysisAnnotationColor] {
        var seen = Set<String>()
        return annotations.compactMap {
            seen.insert($0.style.color.stableIdentifier).inserted ? $0.style.color : nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Picker("Type", selection: $filter.kind) {
                    Text("All Types").tag(AnalysisAnnotationKind?.none)
                    ForEach(AnalysisAnnotationKind.allCases, id: \.self) { kind in
                        Text(kind.displayName).tag(Optional(kind))
                    }
                }
                Picker("Color", selection: $filter.colorID) {
                    Text("All Colors").tag(String?.none)
                    ForEach(colors, id: \.stableIdentifier) { color in
                        Text(color.displayName).tag(Optional(color.stableIdentifier))
                    }
                }
            }
            .labelsHidden()
            .controlSize(.small)

            HStack(spacing: 8) {
                let ids = filter.matchingIDs(in: annotations)
                Text("\(ids.count) of \(annotations.count) layers")
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if filter.kind != nil || filter.colorID != nil {
                    Button("Reset") { filter = AnalysisAnnotationLayerFilter() }
                }
                Button { onSetVisible(ids, true) } label: {
                    Image(systemName: "eye")
                }
                .help("Show all layers matching these filters")
                .accessibilityLabel("Show matching layers")
                .disabled(isReadOnly || ids.isEmpty)
                Button { onSetVisible(ids, false) } label: {
                    Image(systemName: "eye.slash")
                }
                .help("Hide all layers matching these filters")
                .accessibilityLabel("Hide matching layers")
                .disabled(isReadOnly || ids.isEmpty)
            }
            .buttonStyle(.borderless)
            .font(.caption)

            DisclosureGroup("Groups by Type and Color", isExpanded: $showsGroups) {
                ScrollView {
                    LazyVStack(spacing: 5) {
                        ForEach(groups) { group in
                            HStack {
                                Image(systemName: group.kind.systemImage)
                                    .foregroundStyle(group.color.swiftUIColor)
                                Button {
                                    filter.kind = group.kind
                                    filter.colorID = group.color.stableIdentifier
                                } label: {
                                    Text("\(group.color.displayName) \(group.kind.displayName)")
                                        .lineLimit(1)
                                }
                                .buttonStyle(.plain)
                                .help("Filter the layer list to this group")
                                Spacer(minLength: 3)
                                Text("\(group.visibleCount)/\(group.annotationIDs.count)")
                                    .monospacedDigit().foregroundStyle(.secondary)
                                    .accessibilityLabel("\(group.visibleCount) visible of \(group.annotationIDs.count)")
                                Button {
                                    onSetVisible(group.annotationIDs, group.visibleCount == 0)
                                } label: {
                                    Image(systemName: group.visibleCount == 0 ? "eye.slash" : "eye")
                                }
                                .buttonStyle(.borderless)
                                .disabled(isReadOnly)
                                .accessibilityLabel(group.visibleCount == 0
                                    ? String(localized: "Show \(group.color.displayName) \(group.kind.displayName) layers")
                                    : String(localized: "Hide \(group.color.displayName) \(group.kind.displayName) layers"))
                            }
                        }
                    }
                    .padding(.top, 5)
                }
                .frame(maxHeight: 150)
            }
            .font(.caption)
        }
    }
}

struct AnalysisAnnotationList: View {
    let annotations: [AnalysisAnnotation]
    @Binding var selectedAnnotationIDs: Set<UUID>
    let isReadOnly: Bool
    let onSetVisible: (UUID, Bool) -> Void
    let onSetAllVisible: (Bool) -> Void
    let onSetGroupVisible: (Set<UUID>, Bool) -> Void
    let onEdit: (UUID) -> Void
    let onDelete: (Set<UUID>) -> Void
    var expandsToFill = false
    @State private var filter = AnalysisAnnotationLayerFilter()

    private var selectedAnnotations: [AnalysisAnnotation] {
        annotations.filter { selectedAnnotationIDs.contains($0.id) }
    }

    private var anySelectedVisible: Bool {
        selectedAnnotations.contains(where: \.isVisible)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("PHOTO LAYERS")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                Spacer()

                Menu {
                    Button("Show All") { onSetAllVisible(true) }
                        .disabled(isReadOnly || annotations.allSatisfy(\.isVisible))
                    Button("Hide All") { onSetAllVisible(false) }
                        .disabled(isReadOnly || annotations.allSatisfy({ !$0.isVisible }))
                } label: {
                    Label("Layer Visibility", systemImage: "eye")
                        .labelStyle(.iconOnly)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(isReadOnly)
                .help("Show or hide all photo-annotation layers")
            }

            AnalysisAnnotationLayerControls(
                annotations: annotations, filter: $filter,
                isReadOnly: isReadOnly, onSetVisible: onSetGroupVisible
            )

            if selectedAnnotations.count > 1 {
                HStack(spacing: 8) {
                    Text("\(selectedAnnotations.count) selected")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)

                    Spacer(minLength: 4)

                    Button {
                        onSetGroupVisible(selectedAnnotationIDs, !anySelectedVisible)
                    } label: {
                        Label(
                            anySelectedVisible ? "Hide" : "Show",
                            systemImage: anySelectedVisible ? "eye.slash" : "eye"
                        )
                        .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .disabled(isReadOnly)
                    .help(
                        anySelectedVisible
                            ? "Hide all \(selectedAnnotations.count) selected layers"
                            : "Show all \(selectedAnnotations.count) selected layers"
                    )

                    Button(role: .destructive) {
                        onDelete(selectedAnnotationIDs)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .disabled(isReadOnly)
                    .help("Delete all \(selectedAnnotations.count) selected layers")
                    .accessibilityLabel("Delete \(selectedAnnotations.count) selected layers")

                    Button {
                        selectedAnnotationIDs = []
                    } label: {
                        Image(systemName: "xmark.circle")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help("Clear layer selection")
                    .accessibilityLabel("Clear layer selection")
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.accentColor.opacity(0.12))
                )
            }

            List(selection: $selectedAnnotationIDs) {
                ForEach(Array(annotations.enumerated()).filter { filter.includes($0.element) }, id: \.element.id) { index, annotation in
                    let isMultiSelectedRow = selectedAnnotationIDs.count > 1
                        && selectedAnnotationIDs.contains(annotation.id)
                    HStack(spacing: 7) {
                        Image(systemName: annotation.kind.systemImage)
                            .frame(width: 14)
                            .foregroundStyle(annotation.style.color.swiftUIColor)
                            .accessibilityHidden(true)

                        Text(annotation.listName(index: index))
                            .lineLimit(1)

                        if let calibration = annotation.measurementCalibration {
                            Text("CAL \(calibration.formattedKnownLength)")
                                .font(.caption2.monospacedDigit().weight(.semibold))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .accessibilityLabel(
                                    "Measurement calibration, \(calibration.formattedKnownLength)"
                                )
                        }

                        if !annotation.findingIDs.isEmpty {
                            Label("\(annotation.findingIDs.count)", systemImage: "link")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .labelStyle(.titleAndIcon)
                                .accessibilityLabel(
                                    annotation.findingIDs.count == 1
                                        ? String(localized: "\(annotation.findingIDs.count) linked finding")
                                        : String(localized: "\(annotation.findingIDs.count) linked findings")
                                )
                        }

                        Spacer(minLength: 2)

                        Button {
                            if isMultiSelectedRow {
                                onSetGroupVisible(selectedAnnotationIDs, !annotation.isVisible)
                            } else {
                                onSetVisible(annotation.id, !annotation.isVisible)
                            }
                        } label: {
                            Image(systemName: annotation.isVisible ? "eye" : "eye.slash")
                                .foregroundStyle(annotation.isVisible ? .secondary : .tertiary)
                        }
                        .buttonStyle(.borderless)
                        .disabled(isReadOnly)
                        .help(
                            isMultiSelectedRow
                                ? (annotation.isVisible
                                    ? "Hide all \(selectedAnnotationIDs.count) selected annotations"
                                    : "Show all \(selectedAnnotationIDs.count) selected annotations")
                                : (annotation.isVisible ? "Hide annotation" : "Show annotation")
                        )
                        .accessibilityLabel(
                            annotation.isVisible
                                ? "Hide \(annotation.listName(index: index))"
                                : "Show \(annotation.listName(index: index))"
                        )
                    }
                    .tag(annotation.id)
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(
                        annotation.isVisible
                            ? String(localized: "\(annotation.listName(index: index)), visible")
                            : String(localized: "\(annotation.listName(index: index)), hidden")
                    )
                    .contextMenu {
                        if isMultiSelectedRow {
                            Button(
                                anySelectedVisible
                                    ? "Hide \(selectedAnnotationIDs.count) Selected Layers"
                                    : "Show \(selectedAnnotationIDs.count) Selected Layers"
                            ) {
                                onSetGroupVisible(selectedAnnotationIDs, !anySelectedVisible)
                            }
                            .disabled(isReadOnly)

                            Divider()

                            Button(
                                "Delete \(selectedAnnotationIDs.count) Selected Layers",
                                role: .destructive
                            ) {
                                onDelete(selectedAnnotationIDs)
                            }
                            .disabled(isReadOnly)
                        } else {
                            Button("Rename / Add Note…") {
                                onEdit(annotation.id)
                            }
                            .disabled(isReadOnly)

                            Button(annotation.isVisible ? "Hide Layer" : "Show Layer") {
                                onSetVisible(annotation.id, !annotation.isVisible)
                            }
                            .disabled(isReadOnly)

                            Divider()

                            Button("Delete Photo Annotation", role: .destructive) {
                                onDelete([annotation.id])
                            }
                            .disabled(isReadOnly)
                        }
                    }
                }
            }
            .listStyle(.inset)
            .frame(minHeight: 90, idealHeight: 150, maxHeight: expandsToFill ? .infinity : 210)
            .onDeleteCommand {
                guard !isReadOnly, !selectedAnnotationIDs.isEmpty else { return }
                onDelete(selectedAnnotationIDs)
            }
            .accessibilityLabel("Photo annotation layers")
        }
    }
}

/// Shows zoomed-in close-ups of every Rectangle, Ellipse, and Polygon annotation side by side
/// so the investigator can inspect multiple areas of the photo simultaneously.
struct AnalysisRegionCloseUpsView: View {
    let annotations: [AnalysisAnnotation]
    let sourceURL: URL?
    let displayedImage: CGImage?
    let representation: AnalysisSourceRepresentation
    let pixelViewMode: AnalysisPixelViewMode
    let pixelChannel: AnalysisPixelChannel
    let displayTransform: DisplayImageTransform?
    let annotationTransform: DisplayImageTransform?
    let useNearestNeighborScaling: Bool
    @Binding var selectedAnnotationIDs: Set<UUID>
    let isReadOnly: Bool
    let onSetVisible: (UUID, Bool) -> Void
    let onEdit: (UUID) -> Void

    @State private var showVisibleOnly = true
    @AppStorage("analysisRegionCloseUpsColumns") private var columnCount = 1
    @State private var fullResSourceURL: URL?
    @State private var fullResSourceImage: CGImage?

    private var prefersFullResolutionSource: Bool {
        representation == .original && pixelViewMode == .normal && pixelChannel == .rgb
    }

    /// Uses full-resolution pixels for Original Normal RGB (when loaded), and live `displayedImage`
    /// for derived pixel views (ELA, Noise, Edges, Level Sweep, Channel) or Developed mode.
    private var activeCropSource: CGImage? {
        if prefersFullResolutionSource,
           fullResSourceURL == sourceURL,
           let fullResSourceImage {
            return fullResSourceImage
        }
        return displayedImage
    }

    private var coordinateMapper: AnalysisAnnotationCoordinateMapper? {
        guard let annotationTransform, let displayTransform else { return nil }
        return AnalysisAnnotationCoordinateMapper(
            annotationTransform: annotationTransform,
            displayTransform: displayTransform
        )
    }

    private var regionEntries: [(index: Int, annotation: AnalysisAnnotation)] {
        annotations.enumerated().compactMap { index, annotation in
            guard annotation.isRegionShape else { return nil }
            if showVisibleOnly && !annotation.isVisible { return nil }
            return (index, annotation)
        }
    }

    private var totalRegionCount: Int {
        annotations.filter(\.isRegionShape).count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("ANNOTATED REGIONS")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                Spacer()

                Toggle("Visible only", isOn: $showVisibleOnly)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .font(.caption)

                Picker("Columns", selection: $columnCount) {
                    Image(systemName: "rectangle.grid.1x2").tag(1)
                    Image(systemName: "square.grid.2x2").tag(2)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 62)
                .controlSize(.small)
                .help("Switch between 1-column and 2-column close-up layout")
                .accessibilityLabel("Close-up layout columns")
            }

            if totalRegionCount == 0 {
                ContentUnavailableView {
                    Label("No Region Annotations", systemImage: "viewfinder")
                } description: {
                    Text("Draw a Rectangle, Ellipse, or Polygon on the photo to inspect zoomed close-up details side by side.")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if regionEntries.isEmpty {
                ContentUnavailableView {
                    Label("All Regions Hidden", systemImage: "eye.slash")
                } description: {
                    Text("Unhide a region annotation or uncheck \"Visible only\" to inspect hidden regions.")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let columns = Array(
                    repeating: GridItem(.flexible(minimum: 120), spacing: 10, alignment: .top),
                    count: max(1, min(2, columnCount))
                )
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 10) {
                        ForEach(regionEntries, id: \.annotation.id) { entry in
                            AnalysisRegionCloseUpCard(
                                annotation: entry.annotation,
                                title: entry.annotation.listName(index: entry.index),
                                cropSource: activeCropSource,
                                coordinateMapper: prefersFullResolutionSource ? nil : coordinateMapper,
                                useNearestNeighborScaling: useNearestNeighborScaling,
                                isSelected: selectedAnnotationIDs.contains(entry.annotation.id),
                                isCompact: columnCount == 2,
                                isReadOnly: isReadOnly,
                                onSelect: {
                                    let flags = NSEvent.modifierFlags
                                    if flags.contains(.shift) || flags.contains(.command) {
                                        if selectedAnnotationIDs.contains(entry.annotation.id) {
                                            selectedAnnotationIDs.remove(entry.annotation.id)
                                        } else {
                                            selectedAnnotationIDs.insert(entry.annotation.id)
                                        }
                                    } else {
                                        selectedAnnotationIDs = [entry.annotation.id]
                                    }
                                },
                                onToggleVisible: { onSetVisible(entry.annotation.id, !entry.annotation.isVisible) },
                                onEdit: { onEdit(entry.annotation.id) }
                            )
                        }
                    }
                    .padding(.vertical, 2)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: FullResLoadKey(
            sourceURL: sourceURL,
            prefersFullResolution: prefersFullResolutionSource
        )) {
            guard prefersFullResolutionSource, let sourceURL else {
                fullResSourceImage = nil
                fullResSourceURL = nil
                return
            }
            if fullResSourceURL == sourceURL, fullResSourceImage != nil {
                return
            }
            fullResSourceImage = nil
            fullResSourceURL = sourceURL
            let loaded = await FullScreenImageCache.loadFullResolutionOffPool(from: sourceURL)
            guard !Task.isCancelled,
                  fullResSourceURL == sourceURL,
                  prefersFullResolutionSource else { return }
            fullResSourceImage = loaded
        }
    }

    private struct FullResLoadKey: Equatable {
        let sourceURL: URL?
        let prefersFullResolution: Bool
    }
}

struct AnalysisRegionCloseUpCard: View {
    let annotation: AnalysisAnnotation
    let title: String
    let cropSource: CGImage?
    let coordinateMapper: AnalysisAnnotationCoordinateMapper?
    let useNearestNeighborScaling: Bool
    let isSelected: Bool
    let isCompact: Bool
    let isReadOnly: Bool
    let onSelect: () -> Void
    let onToggleVisible: () -> Void
    let onEdit: () -> Void

    private var mappedNormalizedRect: CGRect? {
        if let coordinateMapper {
            let points: [CGPoint]
            switch annotation.geometry {
            case .bounds(let bounds):
                if annotation.kind == .ellipse {
                    points = Self.ellipsePerimeterPoints(in: bounds)
                        .map { coordinateMapper.displayPoint(from: $0) }
                } else {
                    let corners = [
                        bounds.minimum,
                        AnalysisNormalizedPoint(x: bounds.maximum.x, y: bounds.minimum.y),
                        bounds.maximum,
                        AnalysisNormalizedPoint(x: bounds.minimum.x, y: bounds.maximum.y),
                    ]
                    points = corners.map { coordinateMapper.displayPoint(from: $0) }
                }
            case .polygon(let vertices):
                points = vertices.map { coordinateMapper.displayPoint(from: $0) }
            case .segment, .anchor:
                return nil
            }
            guard let minX = points.map(\.x).min(),
                  let maxX = points.map(\.x).max(),
                  let minY = points.map(\.y).min(),
                  let maxY = points.map(\.y).max() else {
                return nil
            }
            let clamped = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
                .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            guard !clamped.isNull, clamped.width > 0, clamped.height > 0 else { return nil }
            return clamped
        }
        return annotation.regionNormalizedRect
    }

    private static func ellipsePerimeterPoints(
        in bounds: AnalysisNormalizedBounds
    ) -> [AnalysisNormalizedPoint] {
        let centerX = (bounds.minimum.x + bounds.maximum.x) / 2
        let centerY = (bounds.minimum.y + bounds.maximum.y) / 2
        let radiusX = (bounds.maximum.x - bounds.minimum.x) / 2
        let radiusY = (bounds.maximum.y - bounds.minimum.y) / 2
        return (0..<48).map { index in
            let angle = Double(index) * 2 * .pi / 48
            return AnalysisNormalizedPoint(
                x: centerX + cos(angle) * radiusX,
                y: centerY + sin(angle) * radiusY
            )
        }
    }

    private var croppedResult: (image: NSImage, pixelRect: CGRect, normalizedRect: CGRect)? {
        guard let cropSource,
              let normalizedRect = mappedNormalizedRect,
              let pixelRect = AnalysisReportEvidenceCrop.pixelRect(
                  for: normalizedRect,
                  imageWidth: cropSource.width,
                  imageHeight: cropSource.height
              ),
              let cropped = cropSource.cropping(to: pixelRect) else {
            return nil
        }
        let actualNormalized = CGRect(
            x: pixelRect.minX / CGFloat(cropSource.width),
            y: pixelRect.minY / CGFloat(cropSource.height),
            width: pixelRect.width / CGFloat(cropSource.width),
            height: pixelRect.height / CGFloat(cropSource.height)
        )
        return (
            NSImage(cgImage: cropped, size: NSSize(width: cropped.width, height: cropped.height)),
            pixelRect,
            actualNormalized
        )
    }

    private var relativeEllipsePoints: [CGPoint] {
        guard annotation.kind == .ellipse,
              case .bounds(let bounds) = annotation.geometry,
              let coordinateMapper,
              let cropRect = croppedResult?.normalizedRect,
              cropRect.width > 0, cropRect.height > 0 else { return [] }
        return Self.ellipsePerimeterPoints(in: bounds).map { sample in
            let p = coordinateMapper.displayPoint(from: sample)
            return CGPoint(
                x: (p.x - cropRect.minX) / cropRect.width,
                y: (p.y - cropRect.minY) / cropRect.height
            )
        }
    }

    private var relativePolygonPoints: [CGPoint] {
        guard annotation.kind == .polygon,
              case .polygon(let vertices) = annotation.geometry,
              let cropRect = croppedResult?.normalizedRect,
              cropRect.width > 0, cropRect.height > 0 else { return [] }
        return vertices.map { vertex in
            let p = coordinateMapper?.displayPoint(from: vertex) ?? CGPoint(x: vertex.x, y: vertex.y)
            return CGPoint(
                x: (p.x - cropRect.minX) / cropRect.width,
                y: (p.y - cropRect.minY) / cropRect.height
            )
        }
    }

    var body: some View {
        let result = croppedResult
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: annotation.kind.systemImage)
                    .font(.caption)
                    .foregroundStyle(annotation.style.color.swiftUIColor)
                Text(title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 2)
                if let rect = result?.pixelRect {
                    Text("\(Int(rect.width))×\(Int(rect.height))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Button(action: onToggleVisible) {
                    Image(systemName: annotation.isVisible ? "eye" : "eye.slash")
                        .font(.caption2)
                        .foregroundStyle(annotation.isVisible ? .secondary : .tertiary)
                }
                .buttonStyle(.plain)
                .disabled(isReadOnly)
                .help(annotation.isVisible ? "Hide annotation" : "Show annotation")
            }

            ZStack {
                CheckerboardBackground(tileSize: 8)
                    .opacity(0.14)

                if let result {
                    Image(nsImage: result.image)
                        .resizable()
                        .interpolation(useNearestNeighborScaling ? .none : .high)
                        .scaledToFit()
                        .overlay {
                            shapeBoundaryOverlay
                        }
                } else {
                    Text("Preview unavailable")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(minHeight: isCompact ? 96 : 130, maxHeight: isCompact ? 150 : 220)
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .overlay(
                RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
            )

            if let note = annotation.note?.trimmingCharacters(in: .whitespacesAndNewlines),
               !note.isEmpty {
                Text(note)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isSelected ? Color.accentColor.opacity(0.10) : Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(
                    isSelected ? Color.accentColor : Color.primary.opacity(0.10),
                    lineWidth: isSelected ? 1.5 : 1
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: 8))
        .onTapGesture(perform: onSelect)
        .contextMenu {
            Button("Rename / Add Note…", action: onEdit)
                .disabled(isReadOnly)
            Button(annotation.isVisible ? "Hide Annotation" : "Show Annotation", action: onToggleVisible)
                .disabled(isReadOnly)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title) close-up")
    }

    @ViewBuilder
    private var shapeBoundaryOverlay: some View {
        let strokeColor = annotation.style.color.swiftUIColor
        switch annotation.kind {
        case .ellipse:
            if coordinateMapper != nil {
                let points = relativeEllipsePoints
                if points.count >= 3 {
                    Canvas { context, size in
                        var path = Path()
                        let first = CGPoint(x: points[0].x * size.width, y: points[0].y * size.height)
                        path.move(to: first)
                        for point in points.dropFirst() {
                            path.addLine(to: CGPoint(x: point.x * size.width, y: point.y * size.height))
                        }
                        path.closeSubpath()
                        context.stroke(path, with: .color(strokeColor), lineWidth: 1.5)
                    }
                    .allowsHitTesting(false)
                }
            } else {
                Ellipse()
                    .strokeBorder(strokeColor, lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        case .polygon:
            let points = relativePolygonPoints
            if points.count >= 3 {
                Canvas { context, size in
                    var path = Path()
                    let first = CGPoint(x: points[0].x * size.width, y: points[0].y * size.height)
                    path.move(to: first)
                    for point in points.dropFirst() {
                        path.addLine(to: CGPoint(x: point.x * size.width, y: point.y * size.height))
                    }
                    path.closeSubpath()
                    context.stroke(path, with: .color(strokeColor), lineWidth: 1.5)
                }
                .allowsHitTesting(false)
            }
        default:
            EmptyView()
        }
    }
}

struct AnalysisCaseNotesView: View {
    let observations: [AnalysisObservation]
    let isReadOnly: Bool
    let onAdd: () -> Void
    let onDelete: (UUID) -> Void
    @State private var expandedIDs: Set<UUID> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("CASE NOTES")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Add Note", systemImage: "plus", action: onAdd)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .disabled(isReadOnly)
                    .help("Add a case-only note; IPTC metadata is not changed")
            }

            if observations.isEmpty {
                Text("Add general analysis notes here. Notes remain in the case and do not alter IPTC metadata.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(observations) { observation in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(observation.title)
                                    .font(.caption.weight(.semibold))
                                Text(observation.note)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(expandedIDs.contains(observation.id) ? nil : 3)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                            // Long notes are clipped to three lines; a click shows the rest.
                            .onTapGesture {
                                if expandedIDs.remove(observation.id) == nil {
                                    expandedIDs.insert(observation.id)
                                }
                            }
                            .accessibilityAddTraits(.isButton)
                            .accessibilityHint(expandedIDs.contains(observation.id)
                                ? "Shows the first lines only" : "Shows the whole note")
                            .padding(7)
                            .background(
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(Color.secondary.opacity(0.08))
                            )
                            .contextMenu {
                                Button("Delete Note", role: .destructive) {
                                    onDelete(observation.id)
                                }
                                .disabled(isReadOnly)
                            }
                        }
                    }
                }
                .frame(minHeight: 55, idealHeight: 110, maxHeight: 150)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("General case notes")
    }
}

struct AnalysisTimelineView: View {
    let evidence: [AnalysisTimestampEvidence]
    let observations: [AnalysisObservation]
    let conflicts: [AnalysisTimestampConflict]
    let isReadOnly: Bool
    let onAddTimed: () -> Void
    let onAddNote: () -> Void
    let onDeleteTimestamp: (UUID) -> Void
    let onDeleteObservation: (UUID) -> Void
    @State private var expandedEvidenceIDs: Set<UUID> = []
    @State private var expandedObservationIDs: Set<UUID> = []

    private var conflictedIDs: Set<UUID> {
        conflicts.reduce(into: Set<UUID>()) { result, conflict in
            result.formUnion(conflict.evidenceIDs)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Evidence & Observations", systemImage: "clock.arrow.trianglehead.counterclockwise.rotate.90")
                    .font(.headline)
                Spacer()
                Menu {
                    Button("Timed Observation", systemImage: "clock.badge", action: onAddTimed)
                    Button("Note Without Time", systemImage: "note.text.badge.plus", action: onAddNote)
                } label: {
                    Label("Add Observation", systemImage: "plus")
                }
                .disabled(isReadOnly)
                .help("Add a case-only timed observation or note")
            }

            if !conflicts.isEmpty {
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(conflicts) { conflict in
                            Label(conflict.explanation, systemImage: "exclamationmark.triangle")
                                .font(.caption)
                        }
                    }
                    .padding(.top, 5)
                } label: {
                    Text("\(conflicts.count) timestamp \(conflicts.count == 1 ? "conflict" : "conflicts")")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.orange)
                }
                .accessibilityLabel("Timestamp conflicts")
            }

            if evidence.isEmpty, observations.isEmpty {
                ContentUnavailableView(
                    "No Evidence or Observations",
                    systemImage: "note.text",
                    description: Text("Add a timed observation or a note without time.")
                )
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(evidence) { item in
                            timestampRow(item)
                        }
                        ForEach(observations) { observation in
                            observationRow(observation)
                        }
                    }
                    .padding(.trailing, 4)
                }
            }

            Text("Case observations never write IPTC metadata. Expand a row for provenance and details.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(14)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Evidence and observations")
    }

    private func timestampRow(_ item: AnalysisTimestampEvidence) -> some View {
        let conflicted = conflictedIDs.contains(item.id)
        return DisclosureGroup(
            isExpanded: expansionBinding(for: item.id, in: $expandedEvidenceIDs)
        ) {
            VStack(alignment: .leading, spacing: 5) {
                LabeledContent("Source", value: item.source.displayName)
                LabeledContent("Precision", value: item.value.precision.displayName)
                LabeledContent(
                    "Timezone",
                    value: item.value.timezoneKnown
                        ? String(localized: "Known", comment: "Timezone of a timestamp is known")
                        : String(localized: "Unknown", comment: "Timezone of a timestamp is unknown")
                )
                Text(item.sourceDetail)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                if item.source == .userEntered {
                    Button("Delete Timed Observation", role: .destructive) {
                        onDeleteTimestamp(item.id)
                    }
                    .disabled(isReadOnly)
                }
            }
            .font(.caption)
            .padding(.top, 5)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: icon(for: item.kind))
                    .frame(width: 15)
                    .foregroundStyle(conflicted ? Color.orange : Color.secondary)
                Text(item.title)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 6)
                Text(item.value.formatted)
                    .font(.caption.monospacedDigit())
                    .lineLimit(1)
                if conflicted {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .accessibilityLabel("Conflicting timestamp")
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(conflicted ? Color.orange.opacity(0.10) : Color.secondary.opacity(0.08))
        )
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .stroke(conflicted ? Color.orange.opacity(0.65) : Color.clear, lineWidth: 1)
        }
    }

    private func observationRow(_ observation: AnalysisObservation) -> some View {
        DisclosureGroup(
            isExpanded: expansionBinding(for: observation.id, in: $expandedObservationIDs)
        ) {
            VStack(alignment: .leading, spacing: 7) {
                Text(observation.note)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                LabeledContent(
                    "Added",
                    value: observation.createdAt.formatted(date: .abbreviated, time: .shortened)
                )
                Button("Delete Note", role: .destructive) {
                    onDeleteObservation(observation.id)
                }
                .disabled(isReadOnly)
            }
            .font(.caption)
            .padding(.top, 5)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "note.text")
                    .frame(width: 15)
                    .foregroundStyle(.secondary)
                Text(observation.title)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 6)
                Text("No time")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))
    }

    private func expansionBinding(
        for id: UUID,
        in ids: Binding<Set<UUID>>
    ) -> Binding<Bool> {
        Binding(
            get: { ids.wrappedValue.contains(id) },
            set: { isExpanded in
                if isExpanded {
                    ids.wrappedValue.insert(id)
                } else {
                    ids.wrappedValue.remove(id)
                }
            }
        )
    }

    private func icon(for kind: AnalysisTimestampKind) -> String {
        switch kind {
        case .capture: "camera"
        case .gps: "location"
        case .fileCreation: "doc.badge.plus"
        case .fileModification: "doc.badge.clock"
        case .sidecarModification: "doc.text"
        case .observation: "person.crop.circle.badge.clock"
        }
    }
}

struct AnalysisMapLayersView: View {
    let globalAnnotations: [AnalysisGlobalMapAnnotation]
    let photoAnnotations: [AnalysisAnnotation]
    let folderAnnotations: [AnalysisImageMapAnnotation]
    let currentCaseID: UUID?
    @Binding var selectedPhotoAnnotationIDs: Set<UUID>
    @Binding var selectedAnnotationID: UUID?
    let isReadOnly: Bool
    let onSetPhotoVisible: (UUID, Bool) -> Void
    let onSetAllPhotosVisible: (Bool) -> Void
    let onSetPhotoGroupVisible: (Set<UUID>, Bool) -> Void
    let onEditPhotoAnnotation: (UUID) -> Void
    let onDeletePhotoAnnotations: (Set<UUID>) -> Void
    let onSetGlobalVisible: (UUID, Bool) -> Void
    let onSetAllGlobalsVisible: (Bool) -> Void
    let onEditGlobalAnnotation: (UUID) -> Void
    let onDeleteGlobalAnnotation: (UUID) -> Void
    let onSetGlobalPhotoAnnotationLink: (UUID, UUID, Bool) -> Void
    @State private var photoFilter = AnalysisAnnotationLayerFilter()
    @State private var photoSelectionAnchorID: UUID?

    private var displayedPhotoRows: [(offset: Int, element: AnalysisAnnotation)] {
        Array(photoAnnotations.enumerated().reversed()).filter { photoFilter.includes($0.element) }
    }

    private var selectedPhotoAnnotations: [AnalysisAnnotation] {
        photoAnnotations.filter { selectedPhotoAnnotationIDs.contains($0.id) }
    }

    private var anySelectedPhotoVisible: Bool {
        selectedPhotoAnnotations.contains(where: \.isVisible)
    }

    var body: some View {
        HSplitView {
            photoAnnotationsPane
                .frame(minWidth: 240)
            mapAnnotationsPane
                .frame(minWidth: 300)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Photo and map annotations")
    }

    private var photoAnnotationsPane: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Photo Annotations", systemImage: "photo.on.rectangle.angled")
                    .font(.headline)
                Spacer()
                Button("Show All") { onSetAllPhotosVisible(true) }
                    .disabled(isReadOnly || photoAnnotations.allSatisfy(\.isVisible))
                Button("Hide All") { onSetAllPhotosVisible(false) }
                    .disabled(isReadOnly || photoAnnotations.allSatisfy({ !$0.isVisible }))
            }

            AnalysisCounterEvidenceView(annotations: photoAnnotations)
            AnalysisAnnotationLayerControls(
                annotations: photoAnnotations, filter: $photoFilter,
                isReadOnly: isReadOnly, onSetVisible: onSetPhotoGroupVisible
            )

            if selectedPhotoAnnotations.count > 1 {
                HStack(spacing: 8) {
                    Text("\(selectedPhotoAnnotations.count) selected")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Button {
                        onSetPhotoGroupVisible(selectedPhotoAnnotationIDs, !anySelectedPhotoVisible)
                    } label: {
                        Label(
                            anySelectedPhotoVisible ? "Hide" : "Show",
                            systemImage: anySelectedPhotoVisible ? "eye.slash" : "eye"
                        )
                        .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .disabled(isReadOnly)
                    Button(role: .destructive) {
                        onDeletePhotoAnnotations(selectedPhotoAnnotationIDs)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .disabled(isReadOnly)
                    Button {
                        selectedPhotoAnnotationIDs = []
                    } label: {
                        Image(systemName: "xmark.circle")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.accentColor.opacity(0.12))
                )
            }

            if photoAnnotations.isEmpty {
                ContentUnavailableView(
                    "No Photo Annotations",
                    systemImage: "photo.badge.plus",
                    description: Text("Use the Photo tools above to mark visible evidence.")
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 5) {
                        ForEach(displayedPhotoRows, id: \.element.id) {
                            index, annotation in
                            photoLayerRow(annotation, index: index)
                        }
                    }
                    .padding(.trailing, 4)
                }
            }
        }
        .padding(14)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Photo annotations")
    }

    private func handlePhotoRowClick(_ annotationID: UUID) {
        let flags = NSEvent.modifierFlags
        let orderedIDs = displayedPhotoRows.map(\.element.id)
        if flags.contains(.shift),
           let anchorID = photoSelectionAnchorID ?? selectedPhotoAnnotationIDs.first,
           let anchorIndex = orderedIDs.firstIndex(of: anchorID),
           let clickedIndex = orderedIDs.firstIndex(of: annotationID) {
            let range = min(anchorIndex, clickedIndex)...max(anchorIndex, clickedIndex)
            let rangeIDs = Set(orderedIDs[range])
            if flags.contains(.command) {
                selectedPhotoAnnotationIDs.formUnion(rangeIDs)
            } else {
                selectedPhotoAnnotationIDs = rangeIDs
            }
        } else if flags.contains(.command) {
            if selectedPhotoAnnotationIDs.contains(annotationID) {
                selectedPhotoAnnotationIDs.remove(annotationID)
            } else {
                selectedPhotoAnnotationIDs.insert(annotationID)
            }
            photoSelectionAnchorID = annotationID
        } else {
            selectedPhotoAnnotationIDs = [annotationID]
            photoSelectionAnchorID = annotationID
        }
    }

    private var mapAnnotationsPane: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("Map Annotations", systemImage: "square.3.layers.3d")
                        .font(.headline)
                        .fixedSize(horizontal: true, vertical: false)
                    Spacer()

                    Button("Show All") { onSetAllGlobalsVisible(true) }
                    .disabled(isReadOnly || displayedMapAnnotations.allSatisfy(\.isVisible))
                    Button("Hide All") { onSetAllGlobalsVisible(false) }
                    .disabled(isReadOnly || displayedMapAnnotations.allSatisfy({ !$0.isVisible }))
                }
            }

            if displayedAnnotationsAreEmpty {
                ContentUnavailableView(
                    "No Map Markup",
                    systemImage: "map",
                    description: Text(
                        "Use the Map tools above to add a map layer shared by this working folder."
                    )
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 5) {
                        ForEach(Array(globalAnnotations.enumerated().reversed()), id: \.element.id) {
                            index, globalAnnotation in
                            globalMapLayerRow(globalAnnotation, index: index)
                        }
                        if !folderAnnotations.isEmpty {
                            Text("PHOTO-LOCAL CONTEXT")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.top, 8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            ForEach(Array(folderAnnotations.reversed())) { item in
                                folderLayerRow(item)
                            }
                        }
                    }
                    .padding(.trailing, 4)
                }
            }
        }
        .padding(14)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Map annotations")
    }

    private func photoLayerRow(_ annotation: AnalysisAnnotation, index: Int) -> some View {
        let linkedMapAnnotations = globalMapAnnotationsLinked(to: annotation.id)
        let isSelected = selectedPhotoAnnotationIDs.contains(annotation.id)
        let isMultiSelectedRow = isSelected && selectedPhotoAnnotationIDs.count > 1
        return HStack(spacing: 8) {
            Button {
                handlePhotoRowClick(annotation.id)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: annotation.kind.systemImage)
                        .frame(width: 15)
                        .foregroundStyle(annotation.style.color.swiftUIColor)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(annotation.listName(index: index))
                            .font(.callout.weight(.semibold))
                            .lineLimit(1)
                        if let note = annotation.note {
                            Text(note)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        if !linkedMapAnnotations.isEmpty {
                            Label(
                                linkedMapAnnotations.count == 1
                                    ? String(localized: "\(linkedMapAnnotations.count) linked map annotation")
                                    : String(localized: "\(linkedMapAnnotations.count) linked map annotations"),
                                systemImage: "link"
                            )
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Menu {
                if globalAnnotations.isEmpty {
                    Text("Add an annotation to the working-folder map first")
                } else {
                    ForEach(Array(globalAnnotations.enumerated()), id: \.element.id) {
                        mapIndex, globalAnnotation in
                        let isLinked = linkedMapAnnotations.contains {
                            $0.id == globalAnnotation.id
                        }
                        Toggle(
                            layerName(globalAnnotation.annotation, index: mapIndex),
                            isOn: Binding(
                                get: { isLinked },
                                set: { linked in
                                    onSetGlobalPhotoAnnotationLink(
                                        globalAnnotation.id,
                                        annotation.id,
                                        linked
                                    )
                                }
                            )
                        )
                    }
                }
            } label: {
                Image(systemName: linkedMapAnnotations.isEmpty
                    ? "link.badge.plus"
                    : "link")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(isReadOnly || currentCaseID == nil)
            .help("Connect this photo annotation to working-folder map annotations")
            .accessibilityLabel("Link photo annotation to map annotations")

            Button {
                onEditPhotoAnnotation(annotation.id)
            } label: {
                Image(systemName: annotation.note == nil && annotation.text == nil ? "note.text.badge.plus" : "note.text")
            }
            .buttonStyle(.borderless)
            .disabled(isReadOnly)
            .help("Edit this photo annotation's label and note")
            .accessibilityLabel("Edit photo annotation label and note")

            Button {
                if isMultiSelectedRow {
                    onSetPhotoGroupVisible(selectedPhotoAnnotationIDs, !annotation.isVisible)
                } else {
                    onSetPhotoVisible(annotation.id, !annotation.isVisible)
                }
            } label: {
                Image(systemName: annotation.isVisible ? "eye" : "eye.slash")
            }
            .buttonStyle(.borderless)
            .disabled(isReadOnly)
            .help(annotation.isVisible ? "Hide photo annotation" : "Show photo annotation")
            .accessibilityLabel(annotation.isVisible ? "Hide photo annotation" : "Show photo annotation")
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(
                    isSelected
                        ? Color.accentColor.opacity(0.16)
                        : Color.secondary.opacity(0.08)
                )
        )
        .contextMenu {
            if isMultiSelectedRow {
                Button(
                    anySelectedPhotoVisible
                        ? "Hide \(selectedPhotoAnnotationIDs.count) Selected Layers"
                        : "Show \(selectedPhotoAnnotationIDs.count) Selected Layers"
                ) {
                    onSetPhotoGroupVisible(selectedPhotoAnnotationIDs, !anySelectedPhotoVisible)
                }
                .disabled(isReadOnly)
                Divider()
                Button(
                    "Delete \(selectedPhotoAnnotationIDs.count) Selected Layers",
                    role: .destructive
                ) {
                    onDeletePhotoAnnotations(selectedPhotoAnnotationIDs)
                }
                .disabled(isReadOnly)
            } else {
                Button("Rename / Add Note…") {
                    onEditPhotoAnnotation(annotation.id)
                }
                .disabled(isReadOnly)
                Divider()
                Button("Delete Photo Annotation", role: .destructive) {
                    onDeletePhotoAnnotations([annotation.id])
                }
                .disabled(isReadOnly)
            }
        }
    }

    private func globalMapAnnotationsLinked(
        to photoAnnotationID: UUID
    ) -> [AnalysisGlobalMapAnnotation] {
        guard let currentCaseID else { return [] }
        let reference = AnalysisPhotoAnnotationReference(
            caseID: currentCaseID,
            annotationID: photoAnnotationID
        )
        return globalAnnotations.filter {
            $0.isLinked(to: reference)
        }
    }

    private var displayedAnnotationsAreEmpty: Bool {
        globalAnnotations.isEmpty && folderAnnotations.isEmpty
    }

    private var displayedMapAnnotations: [AnalysisMapAnnotation] {
        globalAnnotations.map(\.annotation)
    }

    private func folderLayerRow(_ item: AnalysisImageMapAnnotation) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon(for: item.annotation.kind))
                .frame(width: 15)
                .foregroundStyle(item.annotation.style.color.swiftUIColor)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.annotation.text ?? item.annotation.kind.displayName)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                Label(item.sourceName, systemImage: "photo")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Image(systemName: item.annotation.isVisible ? "eye" : "eye.slash")
                .foregroundStyle(.secondary)
                .accessibilityLabel(item.annotation.isVisible ? "Visible" : "Hidden")
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))
        .help("From \(item.sourceName). Select that photo in the photo strip to edit this layer.")
    }

    private func globalMapLayerRow(
        _ globalAnnotation: AnalysisGlobalMapAnnotation,
        index: Int
    ) -> some View {
        let annotation = globalAnnotation.annotation
        return HStack(spacing: 8) {
            Button {
                selectedAnnotationID = annotation.id
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: icon(for: annotation.kind))
                        .frame(width: 15)
                        .foregroundStyle(annotation.style.color.swiftUIColor)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(layerName(annotation, index: index))
                            .font(.callout.weight(.semibold))
                            .lineLimit(1)
                        Label(
                            globalAnnotation.photoAnnotationReferences.count == 1
                                ? String(localized: "\(globalAnnotation.photoAnnotationReferences.count) linked photo annotation")
                                : String(localized: "\(globalAnnotation.photoAnnotationReferences.count) linked photo annotations"),
                            systemImage: "link"
                        )
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Menu {
                if photoAnnotations.isEmpty {
                    Text("Annotate an object in this photo first")
                } else {
                    ForEach(Array(photoAnnotations.enumerated()), id: \.element.id) {
                        photoIndex, photoAnnotation in
                        let isLinked = isCurrentPhotoAnnotationLinked(
                            photoAnnotation.id,
                            to: globalAnnotation
                        )
                        Toggle(
                            photoAnnotation.listName(index: photoIndex),
                            isOn: Binding(
                                get: { isLinked },
                                set: { linked in
                                    onSetGlobalPhotoAnnotationLink(
                                        annotation.id,
                                        photoAnnotation.id,
                                        linked
                                    )
                                }
                            )
                        )
                    }
                }
            } label: {
                Image(systemName: globalAnnotation.photoAnnotationReferences.isEmpty
                    ? "link.badge.plus"
                    : "link")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(isReadOnly)
            .help("Connect this folder map annotation to one or more objects in this photo")
            .accessibilityLabel("Link folder map annotation to photo annotations")

            Button {
                onSetGlobalVisible(annotation.id, !annotation.isVisible)
            } label: {
                Image(systemName: annotation.isVisible ? "eye" : "eye.slash")
            }
            .buttonStyle(.borderless)
            .disabled(isReadOnly)
            .help(annotation.isVisible ? "Hide folder map annotation" : "Show folder map annotation")
            .accessibilityLabel(annotation.isVisible ? "Hide folder map annotation" : "Show folder map annotation")
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(
                    selectedAnnotationID == annotation.id
                        ? Color.accentColor.opacity(0.16)
                        : Color.secondary.opacity(0.08)
                )
        )
        .contextMenu {
            Button("Rename…") { onEditGlobalAnnotation(annotation.id) }
                .disabled(isReadOnly)
            Divider()
            Button("Delete Folder Map Layer", role: .destructive) {
                onDeleteGlobalAnnotation(annotation.id)
                if selectedAnnotationID == annotation.id {
                    selectedAnnotationID = nil
                }
            }
            .disabled(isReadOnly)
        }
    }

    private func isCurrentPhotoAnnotationLinked(
        _ photoAnnotationID: UUID,
        to globalAnnotation: AnalysisGlobalMapAnnotation
    ) -> Bool {
        guard let currentCaseID else { return false }
        return globalAnnotation.isLinked(
            to: AnalysisPhotoAnnotationReference(
                caseID: currentCaseID,
                annotationID: photoAnnotationID
            )
        )
    }

    private func layerName(_ annotation: AnalysisMapAnnotation, index: Int) -> String {
        if let text = annotation.text?.trimmingCharacters(in: .whitespacesAndNewlines),
           !text.isEmpty {
            return text
        }
        return String(localized: "\(annotation.kind.displayName) \(index + 1)", comment: "Default layer name: annotation kind and its position")
    }

    private func icon(for kind: AnalysisMapAnnotationKind) -> String {
        switch kind {
        case .marker: "mappin"
        case .line: "line.diagonal"
        case .shape: "pentagon"
        case .distance: "ruler"
        case .label: "character.cursor.ibeam"
        }
    }
}

struct AnalysisTimestampEditor: View {
    let onSave: (AnalysisTimestampEvidence) -> Void
    let onCancel: () -> Void
    @State private var title = String(localized: "Observed time")
    @State private var selectedDate = Date()
    @State private var precision: AnalysisTimestampPrecision = .minute
    /// The UTC offset the observed time was stated in; nil while it isn't established.
    @State private var utcOffsetMinutes: Int?

    private static let macOffsetMinutes = TimeZone.current.secondsFromGMT() / 60
    private static let offsetChoices = Array(stride(from: -12 * 60, through: 14 * 60, by: 15))

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Add Time Observation")
                .font(.headline)

            Text("Record an investigator-supplied time separately from embedded and file-system evidence.")
                .font(.callout)
                .foregroundStyle(.secondary)

            TextField("Observation label", text: $title)
                .textFieldStyle(.roundedBorder)

            DatePicker(
                "Observed date and time",
                selection: $selectedDate,
                displayedComponents: precision == .day ? [.date] : [.date, .hourAndMinute]
            )

            Picker("Precision", selection: $precision) {
                Text(AnalysisTimestampPrecision.day.displayName)
                    .tag(AnalysisTimestampPrecision.day)
                Text(AnalysisTimestampPrecision.minute.displayName)
                    .tag(AnalysisTimestampPrecision.minute)
            }
            .pickerStyle(.segmented)

            Picker("Timezone", selection: $utcOffsetMinutes) {
                Text("Not established").tag(Int?.none)
                Divider()
                ForEach(Self.offsetChoices, id: \.self) { offset in
                    Text(Self.offsetLabel(offset)).tag(Int?.some(offset))
                }
            }
            .help("The UTC offset the time above was stated in, for example a witness giving Kyiv time. Leave Not established when it is unknown.")

            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Add") {
                    onSave(makeEvidence())
                }
                .keyboardShortcut(.defaultAction)
                .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 430)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Add time observation")
    }

    private func makeEvidence() -> AnalysisTimestampEvidence {
        var value = AnalysisTimestampValue(
            date: selectedDate,
            precision: precision,
            timeZone: .current
        )
        if precision == .day {
            value.hour = 0
            value.minute = 0
            value.second = 0
            value.nanosecond = 0
        } else {
            value.second = 0
            value.nanosecond = 0
        }
        // The picker shows wall-clock time; keep those digits and attach the chosen offset.
        value.utcOffsetMinutes = utcOffsetMinutes
        return AnalysisTimestampEvidence(
            kind: .observation,
            title: title.trimmingCharacters(in: .whitespacesAndNewlines),
            value: value,
            source: .userEntered,
            sourceDetail: String(localized: "Entered in this analysis case")
        )
    }

    private static func offsetLabel(_ minutes: Int) -> String {
        let sign = minutes < 0 ? "−" : "+"
        let label = String(format: "UTC%@%02d:%02d", sign, abs(minutes) / 60, abs(minutes) % 60)
        return minutes == macOffsetMinutes ? String(localized: "\(label) (this Mac)", comment: "UTC offset choice that matches this computer's time zone") : label
    }
}

struct AnalysisMetadataNoteRequest: Identifiable {
    let id = UUID()
    let caseID: UUID
    let sourceName: String
    let field: String
    let value: String
}

struct AnalysisMetadataNoteEditor: View {
    let request: AnalysisMetadataNoteRequest
    let onSave: (AnalysisObservation) -> Void
    let onCancel: () -> Void
    @State private var comment = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Add Metadata to Case Note")
                .font(.headline)
            Text(request.sourceName)
                .font(.caption)
                .foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    Text(request.field).font(.subheadline.weight(.semibold))
                    Text(request.value).textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 160)
            Text("Comment (optional)").font(.subheadline)
            TextEditor(text: $comment)
                .frame(height: 120)
                .border(Color.secondary.opacity(0.3))
                .accessibilityLabel("Metadata case note comment")
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Add Note") {
                    let trimmed = comment.trimmingCharacters(in: .whitespacesAndNewlines)
                    let evidence = String(localized: "Source: \(request.sourceName)\n\(request.field): \(request.value)")
                    onSave(AnalysisObservation(
                        title: String(localized: "Metadata: \(request.field)"),
                        note: trimmed.isEmpty
                            ? evidence
                            : String(localized: "\(evidence)\n\nComment: \(trimmed)")
                    ))
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}

struct AnalysisObservationEditor: View {
    let onSave: (AnalysisObservation) -> Void
    let onCancel: () -> Void
    @State private var title = String(localized: "Observation", comment: "Default title of an investigator note")
    @State private var note = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Add Note Without Time")
                .font(.headline)

            Text("Record a case-only observation when no date or time can be established.")
                .font(.callout)
                .foregroundStyle(.secondary)

            TextField("Observation title", text: $title)
                .textFieldStyle(.roundedBorder)

            TextEditor(text: $note)
                .font(.body)
                .frame(minHeight: 130)
                .padding(5)
                .background(
                    RoundedRectangle(cornerRadius: 7)
                        .stroke(Color.secondary.opacity(0.35), lineWidth: 1)
                )
                .accessibilityLabel("Observation note")

            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Add") {
                    onSave(AnalysisObservation(
                        title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                        note: note.trimmingCharacters(in: .whitespacesAndNewlines)
                    ))
                }
                .keyboardShortcut(.defaultAction)
                .disabled(
                    title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )
            }
        }
        .padding(20)
        .frame(width: 460)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Add note without time")
    }
}

struct AnalysisImageRail: View {
    let images: [ImageFile]
    let selectedURL: URL?
    let comparisonURL: URL?
    let thumbnailService: ThumbnailService
    let copiedAnnotationCount: Int
    let copiedAnnotationSourceName: String?
    let annotationCount: (ImageFile) -> Int
    let canPasteAnnotations: (ImageFile) -> Bool
    let onSelect: (ImageFile) -> Void
    let onCompareWith: (ImageFile) -> Void
    let onCopyAnnotations: (ImageFile) -> Void
    let onPasteAnnotations: (ImageFile) -> Void

    var body: some View {
        VStack(spacing: 6) {
            Label("Photos", systemImage: "photo.stack")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .labelStyle(.iconOnly)
                .padding(.top, 8)
                .help("Photos in the working folder")

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 7) {
                        ForEach(images) { image in
                            Button {
                                guard image.url != selectedURL else { return }
                                onSelect(image)
                            } label: {
                                AnalysisRailThumbnail(
                                    image: image,
                                    isSelected: image.url == selectedURL,
                                    isComparisonTarget: image.url == comparisonURL,
                                    thumbnailService: thumbnailService
                                )
                            }
                            .id(image.url)
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button("Compare with This Photo", systemImage: "rectangle.split.2x1") {
                                    onCompareWith(image)
                                }
                                .disabled(image.url == selectedURL)

                                Divider()

                                let count = annotationCount(image)
                                Button("Copy All Photo Annotations", systemImage: "doc.on.doc") {
                                    onCopyAnnotations(image)
                                }
                                .disabled(count == 0)

                                Button(
                                    copiedAnnotationCount == 1
                                        ? "Paste 1 Photo Annotation"
                                        : "Paste \(copiedAnnotationCount) Photo Annotations",
                                    systemImage: "doc.on.clipboard"
                                ) {
                                    onPasteAnnotations(image)
                                }
                                .disabled(
                                    copiedAnnotationCount == 0 || !canPasteAnnotations(image)
                                )

                                if let copiedAnnotationSourceName, copiedAnnotationCount > 0 {
                                    Text("Copied from \(copiedAnnotationSourceName)")
                                }
                            }
                            .help(image.filename)
                            .accessibilityLabel(
                                image.url == selectedURL
                                    ? "\(image.filename), current photo"
                                    : "Open \(image.filename) in analysis"
                            )
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
                }
                .onChange(of: selectedURL) { _, target in
                    guard let target else { return }
                    // With no anchor, an already visible thumbnail stays in place.
                    proxy.scrollTo(target)
                }
                .onAppear {
                    // Wait for the lazy stack's first layout before revealing an initial selection.
                    DispatchQueue.main.async {
                        guard let selectedURL else { return }
                        proxy.scrollTo(selectedURL)
                    }
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Working folder photos")
    }
}

struct AnalysisRailThumbnail: View {
    let image: ImageFile
    let isSelected: Bool
    var isComparisonTarget = false
    let thumbnailService: ThumbnailService
    @State private var thumbnail: NSImage?
    @State private var thumbnailUnavailable = false

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7)
                .fill(Color.secondary.opacity(0.10))

            if let thumbnail {
                Image(nsImage: thumbnail)
                    .resizable()
                    .scaledToFill()
            } else if thumbnailUnavailable {
                Image(systemName: "photo")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            } else {
                ProgressView()
                    .controlSize(.small)
            }
        }
        .frame(width: 58, height: 58)
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .overlay(alignment: .topTrailing) {
            if isComparisonTarget {
                Text("B")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color.orange, in: RoundedRectangle(cornerRadius: 4))
                    .padding(3)
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 7)
                .stroke(
                    isSelected
                        ? Color.accentColor
                        : (isComparisonTarget ? Color.orange : Color.secondary.opacity(0.25)),
                    lineWidth: (isSelected || isComparisonTarget) ? 3 : 0.5
                )
        }
        .task(id: image.url) {
            thumbnailUnavailable = false
            if let cached = thumbnailService.thumbnail(for: image.url) {
                thumbnail = cached
            } else {
                thumbnail = await thumbnailService.loadThumbnail(for: image.url)
                // A failed load shows a placeholder instead of spinning forever.
                thumbnailUnavailable = thumbnail == nil && !Task.isCancelled
            }
        }
    }
}

enum AnalysisMarkupSurface: String {
    case photo
    case map

    var displayName: String {
        switch self {
        case .photo: String(localized: "Photo", comment: "Analysis markup surface")
        case .map: String(localized: "Map", comment: "Analysis markup surface")
        }
    }
}

struct AnalysisAnnotationLabelEditorRequest: Identifiable {
    let surface: AnalysisMarkupSurface
    let annotationID: UUID
    let annotationName: String
    let existingLabel: String?
    let existingNote: String?
    let allowsRemoval: Bool

    var id: String { "\(surface.rawValue)-\(annotationID.uuidString)" }
}

struct AnalysisAnnotationLabelEditor: View {
    let request: AnalysisAnnotationLabelEditorRequest
    let onSave: (String?, String?) -> Void
    let onCancel: () -> Void
    @State private var label: String
    @State private var note: String

    init(
        request: AnalysisAnnotationLabelEditorRequest,
        onSave: @escaping (String?, String?) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.request = request
        self.onSave = onSave
        self.onCancel = onCancel
        _label = State(initialValue: request.existingLabel ?? "")
        _note = State(initialValue: request.existingNote ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Annotation Details")
                .font(.headline)

            Text(
                request.surface == .photo
                    ? String(localized: "Give this \(request.annotationName.lowercased()) a name so it can be identified and connected to map evidence.")
                    : String(localized: "Give this \(request.annotationName.lowercased()) a name so it can be identified in the map layers and the report.")
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            TextField("Annotation label", text: $label)
                .textFieldStyle(.roundedBorder)

            if request.surface == .photo {
                Text("Note")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                TextEditor(text: $note)
                    .font(.body)
                    .frame(minHeight: 90)
                    .padding(5)
                    .background(
                        RoundedRectangle(cornerRadius: 7)
                            .stroke(Color.secondary.opacity(0.35), lineWidth: 1)
                    )
                    .accessibilityLabel("Photo annotation note")
            }

            HStack {
                if request.allowsRemoval, request.existingLabel != nil {
                    Button("Remove Label", role: .destructive) {
                        onSave(nil, trimmedNote)
                    }
                }
                Spacer()
                Button("Cancel", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    onSave(
                        label.trimmingCharacters(in: .whitespacesAndNewlines),
                        trimmedNote
                    )
                }
                .keyboardShortcut(.defaultAction)
                .disabled(
                    !request.allowsRemoval
                        && label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )
            }
        }
        .padding(20)
        .frame(width: 440)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Annotation details editor")
    }

    private var trimmedNote: String? {
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

struct AnalysisCalibrationEditorRequest: Identifiable {
    let annotationID: UUID
    let existingCalibration: AnalysisMeasurementCalibration?
    let sourcePixelLength: String?

    var id: UUID { annotationID }
}

struct AnalysisCalibrationEditor: View {
    let request: AnalysisCalibrationEditorRequest
    let onSave: (AnalysisMeasurementCalibration) -> Void
    let onRemove: () -> Void
    let onCancel: () -> Void

    @State private var lengthText: String
    @State private var unit: AnalysisMeasurementUnit

    init(
        request: AnalysisCalibrationEditorRequest,
        onSave: @escaping (AnalysisMeasurementCalibration) -> Void,
        onRemove: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.request = request
        self.onSave = onSave
        self.onRemove = onRemove
        self.onCancel = onCancel
        _lengthText = State(initialValue: request.existingCalibration.map {
            String($0.knownLength)
        } ?? "")
        _unit = State(initialValue: request.existingCalibration?.unit ?? .centimeters)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(request.existingCalibration == nil ? "Calibrate Distance" : "Edit Calibration")
                .font(.headline)

            Text(
                "Enter the real-world length represented by this distance segment. Other distance annotations will use the same scale."
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            if let sourcePixelLength = request.sourcePixelLength {
                LabeledContent("Segment length", value: sourcePixelLength)
                    .font(.callout.monospacedDigit())
            }

            HStack {
                TextField("Known length", text: $lengthText)
                    .textFieldStyle(.roundedBorder)
                    .frame(minWidth: 150)
                    .accessibilityLabel("Known real-world length")

                Picker("Unit", selection: $unit) {
                    ForEach(AnalysisMeasurementUnit.allCases) { unit in
                        Text(unit.displayName).tag(unit)
                    }
                }
                .pickerStyle(.menu)
                .fixedSize()
            }

            HStack {
                if request.existingCalibration != nil {
                    Button("Remove Calibration", role: .destructive, action: onRemove)
                }
                Spacer()
                Button("Cancel", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    guard let knownLength else { return }
                    onSave(AnalysisMeasurementCalibration(
                        knownLength: knownLength,
                        unit: unit
                    ))
                }
                .keyboardShortcut(.defaultAction)
                .disabled(knownLength == nil)
            }
        }
        .padding(20)
        .frame(width: 420)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Measurement calibration editor")
    }

    private static let decimalNumberFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = .current
        return formatter
    }()

    private var knownLength: Double? {
        let trimmed = lengthText.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsed = Self.decimalNumberFormatter.number(from: trimmed)?.doubleValue
            ?? Double(trimmed.replacingOccurrences(of: ",", with: "."))
        guard let parsed, parsed.isFinite, parsed > 0 else { return nil }
        return parsed
    }
}

extension AnalysisAnnotation {
    func listName(index: Int) -> String {
        if kind == .counter {
            let number = counterNumber.map(String.init) ?? "?"
            let label = text.map { " · " + $0 } ?? ""
            return String(localized: "\(style.color.displayName) Counter \(number)\(label)", comment: "Counter annotation name: colour, \"Counter\", number, optional label")
        }
        if let text = text?.trimmingCharacters(in: .whitespacesAndNewlines),
           !text.isEmpty {
            return text
        }
        return String(localized: "\(kind.displayName) \(index + 1)", comment: "Default layer name: annotation kind and its position")
    }
}

extension AnalysisAnnotationKind {
    var displayName: String {
        switch self {
        case .line: String(localized: "Line")
        case .arrow: String(localized: "Arrow")
        case .distance: String(localized: "Distance")
        case .rectangle: String(localized: "Rectangle")
        case .ellipse: String(localized: "Ellipse")
        case .polygon: String(localized: "Polygon")
        case .label: String(localized: "Label", comment: "Photo annotation kind: a text label")
        case .counter: String(localized: "Counter")
        }
    }

    var systemImage: String {
        switch self {
        case .line: "line.diagonal"
        case .arrow: "arrow.up.right"
        case .distance: "ruler"
        case .rectangle: "rectangle"
        case .ellipse: "circle"
        case .polygon: "pentagon"
        case .label: "character.cursor.ibeam"
        case .counter: "number.circle"
        }
    }
}

struct SourceFactsDetailView: View {
    let facts: AnalysisSourceFacts?
    let rawMetadata: [AnalysisRawMetadataEntry]
    let run: AnalysisAnalyzerRun?
    let isReadOnly: Bool
    let onAddMetadataNote: (String, String) -> Void
    let onCancel: () -> Void
    let onRetry: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Label("Source Facts", systemImage: "checkmark.shield")
                    .font(.headline)

                if let run, run.status == .queued || run.status == .running {
                    VStack(alignment: .leading, spacing: 8) {
                        ProgressView(value: run.progress)
                        HStack {
                            Text("Reading source evidence…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Cancel", action: onCancel)
                        }
                    }
                } else if let run, run.status == .failed || run.status == .cancelled {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(run.errorMessage ?? String(localized: "Analysis was cancelled."))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Button("Run Again", action: onRetry)
                    }
                }

                if let facts {
                    factSection("FILE") {
                        factRow(String(localized: "Name"), facts.filename)
                        factRow(String(localized: "Bytes"), ByteCountFormatter.string(
                            fromByteCount: facts.byteCount,
                            countStyle: .file
                        ))
                        factRow(String(localized: "Container"), facts.detectedMIMEType ?? facts.detectedTypeIdentifier ?? String(localized: "Unknown"))
                        factRow(
                            String(localized: "Dimensions"),
                            dimensions(width: facts.pixelWidth, height: facts.pixelHeight)
                        )
                        factRow(String(localized: "Bit depth"), facts.bitDepth.map(String.init))
                        factRow(String(localized: "Color"), facts.colorProfile)
                        factRow(String(localized: "Frames"), String(facts.frameCount))
                        factRow(String(localized: "HDR"), facts.isHDR ? String(localized: "Detected") : String(localized: "Not detected"))
                    }

                    factSection("CAPTURE") {
                        factRow(String(localized: "Camera"), facts.camera)
                        factRow(String(localized: "Lens"), facts.lens)
                        factRow(String(localized: "Capture time"), facts.captureDate)
                        factRow(String(localized: "Exposure"), exposureSummary(facts))
                        factRow(String(localized: "Software"), facts.software)
                        if let latitude = facts.latitude, let longitude = facts.longitude {
                            factRow(
                                String(localized: "GPS"),
                                String(format: "%.6f, %.6f", latitude, longitude)
                            )
                        }
                    }

                    factSection("PROVENANCE") {
                        factRow(String(localized: "C2PA present"), facts.c2pa.isPresent ? String(localized: "Yes") : String(localized: "No"))
                        factRow(String(localized: "C2PA validity"), displayValidity(facts.c2pa.validity))
                        factRow(String(localized: "Signer trust"), displayTrust(facts.c2pa.trust))
                        factRow(String(localized: "Digital source"), facts.digitalSourceType?.displayName)
                        factRow(String(localized: "XMP sidecar"), facts.sidecarPath)
                    }

                    DisclosureGroup("Raw metadata (\(rawMetadata.count))") {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(rawMetadata) { entry in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(entry.namespace) · \(entry.key)")
                                        .font(.caption.weight(.semibold))
                                    Text(entry.value)
                                        .font(.system(.caption2, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                                .contextMenu {
                                    Button("Add to Case Note…", systemImage: "note.text.badge.plus") {
                                        onAddMetadataNote("\(entry.namespace) · \(entry.key)", entry.value)
                                    }
                                    .disabled(isReadOnly)
                                }
                            }
                        }
                        .padding(.top, 8)
                    }
                } else if run == nil {
                    ContentUnavailableView(
                        "Source Facts Unavailable",
                        systemImage: "doc.text.magnifyingglass"
                    )
                }
            }
            .padding(14)
        }
        .accessibilityLabel("Source facts and raw metadata")
    }

    private func factSection<Content: View>(
        _ title: LocalizedStringKey,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            content()
        }
    }

    @ViewBuilder
    private func factRow(_ label: String, _ value: String?) -> some View {
        if let value, !value.isEmpty {
            HStack(alignment: .firstTextBaseline) {
                Text(label)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Text(value)
                    .multilineTextAlignment(.trailing)
                    .textSelection(.enabled)
            }
            .font(.caption)
            .contentShape(Rectangle())
            .contextMenu {
                Button("Add to Case Note…", systemImage: "note.text.badge.plus") {
                    onAddMetadataNote(label, value)
                }
                .disabled(isReadOnly)
            }
        }
    }

    private func dimensions(width: Int?, height: Int?) -> String? {
        guard let width, let height else { return nil }
        return "\(width) × \(height)"
    }

    private func exposureSummary(_ facts: AnalysisSourceFacts) -> String? {
        let values = [facts.focalLength, facts.aperture, facts.shutterSpeed, facts.iso.map { "ISO \($0)" }]
            .compactMap { $0 }
        return values.isEmpty ? nil : values.joined(separator: " · ")
    }

    private func displayValidity(_ validity: C2PAValidityState) -> String {
        switch validity {
        case .absent: String(localized: "Absent", comment: "C2PA validity: no manifest")
        case .valid: String(localized: "Valid", comment: "C2PA validity")
        case .invalid: String(localized: "Invalid", comment: "C2PA validity")
        case .unknown: String(localized: "Unknown")
        }
    }

    private func displayTrust(_ trust: C2PATrustState) -> String {
        switch trust {
        case .trusted: String(localized: "Trusted")
        case .untrusted: String(localized: "Not trusted")
        case .notConfigured: String(localized: "Trust list unavailable")
        case .notApplicable: String(localized: "Not applicable")
        case .unknown: String(localized: "Unknown")
        }
    }
}

struct FindingDetailView: View {
    let finding: AnalysisFinding
    let annotations: [AnalysisAnnotation]
    let isReadOnly: Bool
    let onReportInclusionChanged: (Bool) -> Void
    let onAnnotationLinkChanged: (UUID, Bool) -> Void
    let onSelectAnnotation: (UUID) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(finding.title)
                    .font(.headline)

                HStack {
                    Label(Self.severityLabel(finding.severity), systemImage: "circle.fill")
                    Text(Self.evidenceClassLabel(finding.evidenceClass))
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                detailSection("WHAT WAS OBSERVED", finding.explanation)
                detailSection("TECHNICAL DETAIL", finding.technicalDetail, monospaced: true)

                if !finding.alternatives.isEmpty {
                    VStack(alignment: .leading, spacing: 7) {
                        Text("ALTERNATIVES AND LIMITATIONS")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(finding.alternatives, id: \.self) { alternative in
                            Label(alternative, systemImage: "arrow.turn.down.right")
                                .font(.callout)
                        }
                    }
                }

                linkedAnnotationsSection

                Divider()
                Toggle(
                    "Include in report",
                    isOn: Binding(
                        get: { finding.includeInReport },
                        set: { included in
                            onReportInclusionChanged(included)
                        }
                    )
                )
                .help("Controls this finding's inclusion in a future analysis report")

                Text("Analyzer \(finding.analyzerID) v\(finding.analyzerVersion) · \(Self.inputRepresentationLabel(finding.sourceRepresentation))")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .textSelection(.enabled)
            }
            .padding(14)
        }
        .accessibilityLabel("Finding detail: \(finding.title)")
    }

    private var linkedAnnotations: [(offset: Int, element: AnalysisAnnotation)] {
        Array(annotations.enumerated()).filter {
            $0.element.findingIDs.contains(finding.id)
        }
    }

    private var linkedAnnotationsSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("LINKED ANNOTATIONS")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                Spacer()

                if !annotations.isEmpty {
                    Menu {
                        ForEach(Array(annotations.enumerated()), id: \.element.id) {
                            index, annotation in
                            let isLinked = annotation.findingIDs.contains(finding.id)
                            Toggle(
                                annotation.listName(index: index),
                                isOn: Binding(
                                    get: { isLinked },
                                    set: { linked in
                                        onAnnotationLinkChanged(annotation.id, linked)
                                    }
                                )
                            )
                        }
                    } label: {
                        Label("Manage Links", systemImage: "link.badge.plus")
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .disabled(isReadOnly)
                    .help("Link or unlink photo annotations from this finding")
                }
            }

            if annotations.isEmpty {
                Text("Add a photo annotation before linking visual evidence to this finding.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if linkedAnnotations.isEmpty {
                Text("No photo annotations are linked to this finding.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(linkedAnnotations, id: \.element.id) { index, annotation in
                    Button {
                        onSelectAnnotation(annotation.id)
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: annotation.kind.systemImage)
                                .foregroundStyle(annotation.style.color.swiftUIColor)
                                .frame(width: 14)
                            Text(annotation.listName(index: index))
                                .lineLimit(1)
                            Spacer()
                            Image(systemName: "scope")
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(
                        "Select linked annotation \(annotation.listName(index: index))"
                    )
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Linked photo annotations")
    }

    private static func severityLabel(_ severity: AnalysisFindingSeverity) -> String {
        switch severity {
        case .informational: String(localized: "Informational", comment: "Analysis finding severity")
        case .notable: String(localized: "Notable", comment: "Analysis finding severity")
        case .caution: String(localized: "Caution", comment: "Analysis finding severity")
        }
    }

    private static func evidenceClassLabel(_ evidenceClass: AnalysisEvidenceClass) -> String {
        switch evidenceClass {
        case .fact: String(localized: "Fact", comment: "Analysis evidence class")
        case .derivedObservation: String(localized: "Derived Observation", comment: "Analysis evidence class")
        case .heuristic: String(localized: "Heuristic", comment: "Analysis evidence class")
        case .userAssertion: String(localized: "User Assertion", comment: "Analysis evidence class")
        case .unavailable: String(localized: "Unavailable", comment: "Analysis evidence class")
        }
    }

    private static func inputRepresentationLabel(_ representation: AnalysisInputRepresentation) -> String {
        switch representation {
        case .originalBytes: String(localized: "Original Bytes", comment: "Analysis input: the file's raw bytes")
        case .decodedOriginal: String(localized: "Decoded Original", comment: "Analysis input")
        case .developedRendering: String(localized: "Developed Rendering", comment: "Analysis input")
        }
    }

    private func detailSection(
        _ title: LocalizedStringKey,
        _ value: String,
        monospaced: Bool = false
    ) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(monospaced ? .system(.callout, design: .monospaced) : .callout)
                .textSelection(.enabled)
        }
    }
}

extension String {
    var displayCase: String {
        unicodeScalars.reduce(into: "") { result, scalar in
            if CharacterSet.uppercaseLetters.contains(scalar), !result.isEmpty {
                result.append(" ")
            }
            result.unicodeScalars.append(scalar)
        }
        .replacingOccurrences(of: "_", with: " ")
        .capitalized
    }
}
