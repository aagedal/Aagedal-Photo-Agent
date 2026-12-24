import AppKit
import Combine
import ImageIO
import Observation
import SwiftUI
import UniformTypeIdentifiers

enum AnalysisComparisonPane: Equatable {
    case primary
    case comparison
}

private struct AnalysisAnnotationEditSession {
    let pane: AnalysisComparisonPane
    let target: AnalysisAnnotationEditTarget
    let originals: [AnalysisAnnotation]
    let dragStart: AnalysisNormalizedPoint
    var updated: [AnalysisAnnotation]

    var primaryOriginal: AnalysisAnnotation { originals[0] }
    var isGroupMove: Bool { originals.count > 1 }
}

/// Interactive wipe and level-sweep controls scoped outside `AnalysisWorkspaceView.body`
/// so high-frequency drags only re-evaluate the slider bars and the preview canvas.
@MainActor
@Observable
final class AnalysisPixelOverlayControlsState {
    var levelSweepCenter: Double = 128.0
    var isLevelSweepEditing: Bool = false
    var wipePosition: CGFloat = 0.5
    var wipeAngle: CGFloat = 0
}

struct AnalysisWipeControlsBar: View {
    @Bindable var controls: AnalysisPixelOverlayControlsState

    var body: some View {
        Slider(value: $controls.wipePosition, in: 0...1)
            .frame(width: 110)
            .accessibilityLabel("Wipe position")
        Slider(value: $controls.wipeAngle, in: -180...180)
            .frame(width: 90)
            .accessibilityLabel("Wipe angle")
        Text("\(Int(controls.wipeAngle))°").font(.caption.monospacedDigit())
    }
}

struct AnalysisLevelSweepControlsBar: View {
    @Bindable var controls: AnalysisPixelOverlayControlsState

    var body: some View {
        let center = Int(controls.levelSweepCenter)
        let windowLow = max(0, center - 16)
        let windowHigh = min(255, center + 16)
        HStack(spacing: 8) {
            Text("Brightness window")
                .font(.caption)
            Slider(
                value: $controls.levelSweepCenter,
                in: 0...255,
                step: 1,
                onEditingChanged: { controls.isLevelSweepEditing = $0 }
            )
            .accessibilityLabel("Level sweep brightness center")
            Text("\(windowLow)–\(windowHigh) (\(center))")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 86, alignment: .trailing)
        }
    }
}

struct AnalysisSourceThumbnail: View {
    let url: URL?
    let representation: AnalysisSourceRepresentation
    let pixelViewMode: AnalysisPixelViewMode
    let pixelChannel: AnalysisPixelChannel
    let overlayControls: AnalysisPixelOverlayControlsState
    let comparisonPixelMode: AnalysisPixelViewMode?
    let comparisonPixelChannel: AnalysisPixelChannel
    let comparisonImageFile: ImageFile?
    let comparisonAnnotations: [AnalysisAnnotation]
    let comparisonLayout: ComparisonLayout
    let developSettings: CameraRawSettings?

    private var levelSweepCenter: Int { Int(overlayControls.levelSweepCenter) }
    private var isLevelSweepEditing: Bool { overlayControls.isLevelSweepEditing }
    private var wipePosition: CGFloat {
        get { overlayControls.wipePosition }
        nonmutating set { overlayControls.wipePosition = newValue }
    }
    private var wipeAngle: CGFloat { overlayControls.wipeAngle }
    let sourceOrientation: Int
    let displayTransform: DisplayImageTransform?
    let annotationTransform: DisplayImageTransform?
    let inspection: AnalysisPixelInspectionState
    /// `model.developedRenderToken`; computed once per settings change.
    let developedRenderToken: String?
    @Binding var isLoupeEnabled: Bool
    var useNearestNeighborScaling: Bool = true
    let allowsScopeSelection: Bool
    @Binding var selectedScopeRegion: CGRect?
    let annotations: [AnalysisAnnotation]
    @Binding var annotationTool: AnalysisAnnotationTool
    let annotationStyle: AnalysisAnnotationStyle
    @Binding var selectedAnnotationIDs: Set<UUID>
    @Binding var selectedComparisonAnnotationIDs: Set<UUID>
    let annotationsAreReadOnly: Bool
    let thumbnailService: ThumbnailService
    let polygonFinishRequestID: Int
    let polygonCancelRequestID: Int
    let onPolygonDraftCountChanged: (Int) -> Void
    let onImageLoaded: (CGImage?) -> Void
    let onSetAnnotation: (AnalysisAnnotation) -> Void
    let onSetAnnotations: ([AnalysisAnnotation], String) -> Void
    let onEditAnnotation: (UUID) -> Void
    let onRemoveAnnotations: (Set<UUID>) -> Void
    let onSetComparisonAnnotation: (AnalysisAnnotation) -> Void
    let onSetComparisonAnnotations: ([AnalysisAnnotation]) -> Void
    let onRemoveComparisonAnnotations: (Set<UUID>) -> Void
    @State private var loadedSourceIdentity: SourcePreviewIdentity?
    @State private var sourceCGImage: CGImage?
    @State private var sourceImage: NSImage?
    @State private var image: NSImage?
    @State private var previewFailed = false
    @State private var comparisonImage: NSImage?
    @State private var loadedComparisonKey: AnalysisDerivedViewCacheKey?
    @State private var failedComparisonKey: AnalysisDerivedViewCacheKey?
    @State private var externalComparisonSourceIdentity: SourcePreviewIdentity?
    @State private var externalComparisonSourceCGImage: CGImage?
    @State private var externalComparisonHeader: ExternalComparisonHeader?
    @State private var externalComparisonPreviewFailed = false
    @State private var externalComparisonLoupeIdentity: SourcePreviewIdentity?
    @State private var externalComparisonLoupeCGImage: CGImage?
    @State private var externalComparisonLoupeFailedIdentity: SourcePreviewIdentity?
    @State private var comparisonLoupeDerivedCGImage: CGImage?
    @State private var loadedComparisonLoupeKey: AnalysisDerivedViewCacheKey?
    @State private var failedComparisonLoupeKey: AnalysisDerivedViewCacheKey?
    @State private var activeEditPane: AnalysisComparisonPane = .primary
    @State private var loupeSourceIdentity: SourcePreviewIdentity?
    @State private var loupeSourceCGImage: CGImage?
    @State private var loupeLoadFailedIdentity: SourcePreviewIdentity?
    @State private var zoomedImage: NSImage?
    @State private var inspectionViewCGImage: CGImage?
    @State private var inspectionRenderFailedIdentity: PreviewIdentity?
    @State private var loadedZoomedPreviewIdentity: PreviewIdentity?
    @State private var selectionDragStart: CGPoint?
    @State private var selectionDraft: CGRect?
    @State private var annotationDraft: AnalysisAnnotationGestureDraft?
    @State private var annotationEditSession: AnalysisAnnotationEditSession?
    @State private var polygonDraftPoints: [AnalysisNormalizedPoint] = []
    @State private var pendingLabelAnchor: AnalysisNormalizedPoint?
    @State private var labelText = ""
    @State private var isLabelPromptPresented = false
    @State private var zoomScale: CGFloat = 1
    @State private var zoomGestureStartScale: CGFloat?
    @State private var panOffset: CGSize = .zero
    @State private var panDragStartOffset: CGSize?
    @State private var viewportSize: CGSize = .zero
    /// Read only by the event monitors, never by `body`; a reference box keeps per-move
    /// pointer updates from re-rendering this view.
    @State private var pointer = AnalysisPointerLocation()
    @State private var loupeCorner: ImageInspectionLoupePlacement.Corner = .topTrailing
    @State private var eventWindow = WorkspaceEventWindowReference()
    @State private var scrollEventMonitor: Any?
    @State private var keyEventMonitor: Any?
    @State private var contextClickMonitor: Any?
    @State private var middleMouseMonitor: Any?
    @State private var isSpaceHandToolActive = false

    private let loupeDisplaySize: CGFloat = 198

    var body: some View {
        // A plain (unobserved) reference: updating closures here re-renders nothing and
        // ensures long-lived AppKit event monitors always read current view props/state.
        let _ = {
            pointer.hitTestAnnotation = { [self] point in annotationTarget(atViewportPoint: point) }
            pointer.handleScrollEvent = { [self] event in handleScrollEvent(event) }
            pointer.handleKeyEvent = { [self] event in handleKeyEvent(event) }
            pointer.handleContextClick = { [self] event in handleContextClick(event) }
            pointer.handleMiddleMouseEvent = { [self] event in handleMiddleMouseEvent(event) }
        }()
        GeometryReader { geometry in
            ZStack {
                ZStack {
                    Color(nsColor: .windowBackgroundColor)
                    CheckerboardBackground(tileSize: 12)
                        .opacity(0.16)
                    ZStack {
                    if let image {
                    pixelImageContent(image)

                    } else if previewFailed {
                        ContentUnavailableView("Analysis Preview Unavailable", systemImage: "photo.badge.exclamationmark",
                                               description: Text("Try another analysis mode or source representation."))
                    } else {
                        ProgressView()
                            .tint(.white)
                    }
                    }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .local)
                        .onChanged { value in
                            if Self.isEditableTextResponder(eventWindow.window?.firstResponder) {
                                eventWindow.window?.makeFirstResponder(nil)
                            }
                            if handleAnnotationDragChanged(value, image: image, size: geometry.size) {
                                return
                            }
                            guard allowsScopeSelection,
                                  annotationTool == .select,
                                  let image,
                                  let inspectionGeometry = inspectionGeometry(
                                      containing: value.startLocation,
                                      image: image,
                                      containerSize: geometry.size
                                  ),
                                  let initial = selectionDragStart
                                      ?? inspectionGeometry.normalizedDisplayPoint(
                                          fromViewPoint: value.startLocation
                                      ) else {
                                return
                            }
                            let dragDistance = hypot(
                                value.location.x - value.startLocation.x,
                                value.location.y - value.startLocation.y
                            )
                            guard selectionDragStart != nil || dragDistance >= 3 * viewPointUnit else {
                                return
                            }
                            let current = inspectionGeometry.clampedNormalizedDisplayPoint(
                                fromViewPoint: value.location
                            )
                            selectionDragStart = initial
                            selectionDraft = AnalysisScopeSelection.normalizedRect(
                                from: initial,
                                to: current
                            )
                        }
                        .onEnded { value in
                            defer {
                                selectionDragStart = nil
                                selectionDraft = nil
                            }
                            if handleAnnotationDragEnded(value, image: image, size: geometry.size) {
                                return
                            }
                            guard allowsScopeSelection,
                                  annotationTool == .select,
                                  let image,
                                  let inspectionGeometry = inspectionGeometry(
                                      containing: value.startLocation,
                                      image: image,
                                      containerSize: geometry.size
                                  ),
                                  let start = selectionDragStart else {
                                return
                            }
                            let end = inspectionGeometry.clampedNormalizedDisplayPoint(
                                fromViewPoint: value.location
                            )
                            if let region = AnalysisScopeSelection.normalizedRect(
                                from: start,
                                to: end
                            ) {
                                selectedScopeRegion = region
                            }
                        }
                )
            .onContinuousHover(coordinateSpace: .local) { phase in
                switch phase {
                case .active(let location):
                    guard let image,
                          let displayTransform,
                          let inspectionGeometry = inspectionGeometry(
                              containing: location,
                              image: image,
                              containerSize: geometry.size
                          ),
                          let point = inspectionGeometry.normalizedDisplayPoint(
                              fromViewPoint: location
                          ) else {
                        inspection.update(nil)
                        return
                    }
                    inspection.update(makeInspectionSample(
                        at: point,
                        transform: displayTransform
                    ))
                case .ended:
                    inspection.update(nil)
                }
            }
            .accessibilityAction(named: "Inspect center pixel") {
                guard let displayTransform else { return }
                inspection.update(makeInspectionSample(
                    at: CGPoint(x: 0.5, y: 0.5),
                    transform: displayTransform
                ))
            }
            .accessibilityAction(named: "Select center region for scopes") {
                selectedScopeRegion = CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
            }
            .contextMenu {
                // Evaluated after the right-click monitor updates `pointer.contextMenuTarget`.
                if let target = pointer.contextMenuTarget {
                    switch target.pane {
                    case .primary:
                        if selectedAnnotationIDs.count > 1,
                           selectedAnnotationIDs.contains(target.id) {
                            Button(
                                "Delete \(selectedAnnotationIDs.count) Selected Annotations",
                                role: .destructive
                            ) {
                                onRemoveAnnotations(selectedAnnotationIDs)
                            }
                            .disabled(annotationsAreReadOnly)
                        } else {
                            Button("Rename / Add Note…") {
                                onEditAnnotation(target.id)
                            }
                            .disabled(annotationsAreReadOnly)

                            Divider()

                            Button("Delete Photo Annotation", role: .destructive) {
                                onRemoveAnnotations([target.id])
                            }
                            .disabled(annotationsAreReadOnly)
                        }
                    case .comparison:
                        if selectedComparisonAnnotationIDs.count > 1,
                           selectedComparisonAnnotationIDs.contains(target.id) {
                            Button(
                                "Delete \(selectedComparisonAnnotationIDs.count) Selected Annotations",
                                role: .destructive
                            ) {
                                onRemoveComparisonAnnotations(selectedComparisonAnnotationIDs)
                                selectedComparisonAnnotationIDs = []
                            }
                        } else {
                            Button("Delete Comparison Annotation", role: .destructive) {
                                onRemoveComparisonAnnotations([target.id])
                                selectedComparisonAnnotationIDs.remove(target.id)
                            }
                        }
                    }
                } else if !selectedAnnotationIDs.isEmpty {
                    if selectedAnnotationIDs.count > 1 {
                        Button(
                            "Delete \(selectedAnnotationIDs.count) Selected Annotations",
                            role: .destructive
                        ) {
                            onRemoveAnnotations(selectedAnnotationIDs)
                        }
                        .disabled(annotationsAreReadOnly)
                    } else if let target = selectedAnnotationIDs.first {
                        Button("Rename / Add Note…") {
                            onEditAnnotation(target)
                        }
                        .disabled(annotationsAreReadOnly)

                        Divider()

                        Button("Delete Photo Annotation", role: .destructive) {
                            onRemoveAnnotations([target])
                        }
                        .disabled(annotationsAreReadOnly)
                    }
                } else if !selectedComparisonAnnotationIDs.isEmpty, comparisonImageFile != nil {
                    Button(
                        selectedComparisonAnnotationIDs.count > 1
                            ? "Delete \(selectedComparisonAnnotationIDs.count) Selected Annotations"
                            : "Delete Comparison Annotation",
                        role: .destructive
                    ) {
                        onRemoveComparisonAnnotations(selectedComparisonAnnotationIDs)
                        selectedComparisonAnnotationIDs = []
                    }
                }
            }
                .scaleEffect(zoomScale)
                .offset(panOffset)

                // Render vector overlays (crosshair, scope selection, and annotations) in the
                // unscaled viewport coordinate space so Canvas rasterizes at full Retina
                // resolution at any zoom level instead of scaling up a 1x bitmap.
                if let image {
                    let viewportGeometries = viewportInspectionGeometries(
                        image: image,
                        viewportSize: geometry.size
                    )

                    if inspection.hasSample {
                        PixelInspectionCrosshairLayer(
                            inspection: inspection,
                            geometries: viewportGeometries
                        )
                    }

                    if let region = selectionDraft ?? selectedScopeRegion {
                        ForEach(
                            Array(viewportGeometries.enumerated()),
                            id: \.offset
                        ) { _, inspectionGeometry in
                            ScopeRegionOverlay(
                                rect: viewRect(
                                    for: region,
                                    geometry: inspectionGeometry
                                ),
                                isActive: true
                            )
                        }
                    }

                    if let coordinateMapper {
                        if comparisonImageFile != nil, comparisonLayout != .wipe {
                            if let primaryGeometry = viewportGeometries.first {
                                AnalysisAnnotationOverlay(
                                    annotations: visibleAnnotations,
                                    drafts: activeEditPane == .primary ? draftAnnotations : [],
                                    selectedAnnotationIDs: selectedAnnotationIDs,
                                    geometry: primaryGeometry,
                                    coordinateMapper: coordinateMapper,
                                    measurementScale: AnalysisMeasurementScale(
                                        annotations: annotations,
                                        annotationTransform: coordinateMapper.annotationTransform
                                    ),
                                    zoomScale: 1
                                )
                            }
                            if viewportGeometries.count > 1,
                               let comparisonMapper = comparisonCoordinateMapper {
                                AnalysisAnnotationOverlay(
                                    annotations: visibleComparisonAnnotations,
                                    drafts: activeEditPane == .comparison ? draftAnnotations : [],
                                    selectedAnnotationIDs: selectedComparisonAnnotationIDs,
                                    geometry: viewportGeometries[1],
                                    coordinateMapper: comparisonMapper,
                                    measurementScale: AnalysisMeasurementScale(
                                        annotations: comparisonAnnotations,
                                        annotationTransform: comparisonMapper.annotationTransform
                                    ),
                                    zoomScale: 1
                                )
                            }
                        } else {
                            ForEach(
                                Array(viewportGeometries.enumerated()),
                                id: \.offset
                            ) { _, inspectionGeometry in
                                AnalysisAnnotationOverlay(
                                    annotations: visibleAnnotations,
                                    drafts: draftAnnotations,
                                    selectedAnnotationIDs: selectedAnnotationIDs,
                                    geometry: inspectionGeometry,
                                    coordinateMapper: coordinateMapper,
                                    measurementScale: AnalysisMeasurementScale(
                                        annotations: annotations,
                                        annotationTransform: coordinateMapper.annotationTransform
                                    ),
                                    zoomScale: 1
                                )
                            }
                        }
                    }
                }

                if isLoupeEnabled, inspection.hasSample {
                    if let compMode = comparisonPixelMode {
                        AnalysisComparisonLoupeLayer(
                            inspection: inspection,
                            primaryTitle: comparisonImageFile != nil ? (url?.lastPathComponent ?? "Primary") : nil,
                            primarySourceImage: loupeViewImage,
                            primaryIsUnavailable: (loupeLoadFailedIdentity != nil
                                && loupeLoadFailedIdentity == loupeLoadIdentity)
                                || (inspectionRenderFailedIdentity != nil && inspectionRenderFailedIdentity == zoomedPreviewIdentity),
                            primaryViewLabel: pixelViewLabel(pixelViewMode, channel: pixelChannel),
                            primaryIsBoundedPreview: [.compressionResidual, .noiseResidual, .levelSweep, .cloneDetection].contains(pixelViewMode),
                            comparisonTitle: comparisonImageFile?.filename,
                            comparisonDisplayTransform: comparisonDisplayTransform,
                            comparisonSourceImage: comparisonLoupeViewImage,
                            comparisonIsUnavailable: comparisonLoupeIsUnavailable,
                            comparisonViewLabel: pixelViewLabel(compMode, channel: comparisonPixelChannel),
                            comparisonIsBoundedPreview: [.compressionResidual, .noiseResidual, .levelSweep, .cloneDetection].contains(compMode),
                            representation: representation,
                            displaySize: 152
                        )
                        .padding(12)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: loupeAlignment)
                        .allowsHitTesting(false)
                        .accessibilityHidden(false)
                    } else {
                        AnalysisTruePixelLoupeLayer(
                            inspection: inspection,
                            sourceImage: loupeViewImage,
                            isUnavailable: (loupeLoadFailedIdentity != nil
                                && loupeLoadFailedIdentity == loupeLoadIdentity)
                                || (inspectionRenderFailedIdentity != nil && inspectionRenderFailedIdentity == zoomedPreviewIdentity),
                            viewLabel: pixelViewLabel(pixelViewMode, channel: pixelChannel),
                            isBoundedPreview: [.compressionResidual, .noiseResidual, .levelSweep, .cloneDetection].contains(pixelViewMode),
                            representation: representation,
                            displaySize: loupeDisplaySize
                        )
                        .padding(12)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: loupeAlignment)
                        .allowsHitTesting(false)
                        .accessibilityHidden(false)
                    }
                }

                if annotationTool == .hand || isSpaceHandToolActive {
                    Color.clear
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 0, coordinateSpace: .local)
                                .onChanged { value in
                                    NSCursor.closedHand.set()
                                    updatePan(value.translation, in: geometry.size)
                                }
                                .onEnded { _ in
                                    panDragStartOffset = nil
                                    NSCursor.openHand.set()
                                }
                        )
                        .onContinuousHover { phase in
                            switch phase {
                            case .active:
                                NSCursor.openHand.set()
                            case .ended:
                                NSCursor.arrow.set()
                            }
                        }
                }
                }
                .simultaneousGesture(
                    MagnifyGesture()
                        .onChanged { value in
                            let start = zoomGestureStartScale ?? zoomScale
                            if zoomGestureStartScale == nil {
                                zoomGestureStartScale = start
                            }
                            setZoom(start * value.magnification, in: geometry.size)
                        }
                        .onEnded { _ in
                            zoomGestureStartScale = nil
                        }
                )
                // Keep keyboard focus on the fixed viewport. A focus effect attached
                // to the zoomed canvas scales into the large blue rectangle that can
                // escape the photo pane.
                .focusable()
                .focusEffectDisabled()
                .onDeleteCommand {
                    if !selectedComparisonAnnotationIDs.isEmpty, comparisonImageFile != nil {
                        onRemoveComparisonAnnotations(selectedComparisonAnnotationIDs)
                        selectedComparisonAnnotationIDs = []
                        return
                    }
                    guard !annotationsAreReadOnly, !selectedAnnotationIDs.isEmpty else { return }
                    onRemoveAnnotations(selectedAnnotationIDs)
                }
                .onContinuousHover(coordinateSpace: .local) { phase in
                    switch phase {
                    case .active(let location):
                        pointer.location = location
                        let corner = ImageInspectionLoupePlacement.corner(
                            avoiding: location, in: geometry.size, retaining: loupeCorner
                        )
                        // Only a corner change should re-render the source view.
                        if corner != loupeCorner { loupeCorner = corner }
                    case .ended:
                        pointer.location = nil
                    }
                }
                .onAppear {
                    viewportSize = geometry.size
                }
                .onChange(of: geometry.size) { _, newSize in
                    viewportSize = newSize
                    panOffset = clampedPanOffset(panOffset, in: newSize)
                }
            }
        }
        .overlay(alignment: .bottomTrailing) {
            // Zoom has no other visible control; this is the way back from a deep zoom.
            if zoomScale > 1 {
                Button {
                    resetZoom()
                } label: {
                    Label("\(Int((zoomScale * 100).rounded()))% · Fit", systemImage: "arrow.down.right.and.arrow.up.left")
                        .font(.caption.monospacedDigit())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.ultraThinMaterial, in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(10)
                .help("Fit the photo in the view (⌘0)")
                .accessibilityLabel("Zoom \(Int((zoomScale * 100).rounded())) percent. Fit the photo in the view")
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .background(WorkspaceEventWindowReader(reference: eventWindow))
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { notification in
            guard let owner = eventWindow.window,
                  let resigned = notification.object as? NSWindow, resigned === owner else { return }
            resetTransientInput()
        }
        .onAppear {
            installScrollEventMonitor()
            installKeyEventMonitor()
            installContextClickMonitor()
            installMiddleMouseMonitor()
        }
        .onDisappear {
            removeScrollEventMonitor()
            removeKeyEventMonitor()
            removeContextClickMonitor()
            removeMiddleMouseMonitor()
            pointer.clearHandlers()
            sourceCGImage = nil
            sourceImage = nil
            image = nil
            comparisonImage = nil
            externalComparisonSourceCGImage = nil
            externalComparisonHeader = nil
            externalComparisonLoupeCGImage = nil
            comparisonLoupeDerivedCGImage = nil
            loupeSourceCGImage = nil
            zoomedImage = nil
            inspectionViewCGImage = nil
        }
        .onChange(of: polygonFinishRequestID) {
            finishPolygonDraft()
        }
        .onChange(of: polygonCancelRequestID) {
            cancelPolygonDraft()
        }
        .onChange(of: annotationTool) {
            if annotationTool != .shape {
                cancelPolygonDraft()
            }
        }
        .onChange(of: comparisonImageFile?.url) {
            cancelPolygonDraft()
            selectedComparisonAnnotationIDs = []
            if activeEditPane == .comparison {
                annotationEditSession = nil
                annotationDraft = nil
                pendingLabelAnchor = nil
                activeEditPane = .primary
            }
        }
        .onChange(of: comparisonPixelMode == nil) { _, isClosed in
            if isClosed {
                cancelPolygonDraft()
                selectedComparisonAnnotationIDs = []
                if activeEditPane == .comparison {
                    annotationEditSession = nil
                    annotationDraft = nil
                    pendingLabelAnchor = nil
                    activeEditPane = .primary
                }
            }
        }
        .onChange(of: comparisonLayout) { _, newLayout in
            if newLayout == .wipe, activeEditPane == .comparison {
                cancelPolygonDraft()
                selectedComparisonAnnotationIDs = []
                annotationEditSession = nil
                annotationDraft = nil
                pendingLabelAnchor = nil
                activeEditPane = .primary
            }
        }
        .alert("New Label", isPresented: $isLabelPromptPresented) {
            TextField("Label", text: $labelText)
            Button("Cancel", role: .cancel) {
                pendingLabelAnchor = nil
                labelText = ""
            }
            Button("Create") {
                createPendingLabel()
            }
            .disabled(labelText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } message: {
            Text("Enter the text to place at this image position.")
        }
        .task(
            id: PreviewIdentity(
                url: url,
                representation: representation,
                pixelViewMode: pixelViewMode,
                pixelChannel: pixelChannel,
                levelSweepCenter: pixelViewMode == .levelSweep ? levelSweepCenter : 128,
                isLevelSweepEditing: pixelViewMode == .levelSweep && isLevelSweepEditing,
                sourceOrientation: sourceOrientation,
                renderToken: renderToken
            )
        ) {
            previewFailed = false
            guard let url else { image = nil; onImageLoaded(nil); return }
            let sourceIdentity = SourcePreviewIdentity(
                url: url,
                representation: representation,
                sourceOrientation: sourceOrientation,
                renderToken: renderToken
            )
            if loadedSourceIdentity != sourceIdentity {
                image = nil
                comparisonImage = nil
                // Switching Original/Developed (or a Develop change) shows the same photo, so
                // the zoom and an unfinished polygon (kept in annotation space) carry over.
                if loadedSourceIdentity?.url != sourceIdentity.url
                    || loadedSourceIdentity?.sourceOrientation != sourceIdentity.sourceOrientation {
                    resetZoom()
                    cancelPolygonDraft()
                }
                onImageLoaded(nil)
            }
            let loadedImage: NSImage
            let source: CGImage
            if loadedSourceIdentity == sourceIdentity,
               let cachedSourceImage = sourceImage,
               let cachedSourceCGImage = sourceCGImage {
                loadedImage = cachedSourceImage
                source = cachedSourceCGImage
            } else {
                sourceImage = nil
                sourceCGImage = nil
                loadedSourceIdentity = nil
                let settings = representation == .developed ? developSettings : nil
                if let decoded = await AnalysisSourcePreviewCache.shared.image(
                    for: sourceIdentity,
                    settings: settings
                ), !Task.isCancelled {
                    source = decoded
                    loadedImage = NSImage(
                        cgImage: decoded,
                        size: NSSize(width: decoded.width, height: decoded.height)
                    )
                } else {
                    let fallback: NSImage?
                    if representation == .developed, let developSettings {
                        fallback = await thumbnailService.renderEditedThumbnail(
                            for: url,
                            settings: developSettings,
                            exifOrientation: sourceOrientation
                        )
                    } else {
                        fallback = await thumbnailService.loadThumbnail(for: url)
                    }
                    guard !Task.isCancelled,
                          let fallback,
                          let fallbackCGImage = fallback.cgImage(
                              forProposedRect: nil,
                              context: nil,
                              hints: nil
                          ) else {
                        return
                    }
                    loadedImage = fallback
                    source = fallbackCGImage
                }
                loadedSourceIdentity = sourceIdentity
                sourceImage = loadedImage
                sourceCGImage = source
            }
            guard !Task.isCancelled else { return }
            let mode = pixelViewMode
            let cacheKey = AnalysisDerivedViewCacheKey(
                sourceIdentifier: sourceIdentity.derivedViewCacheIdentifier,
                mode: mode,
                source: source,
                levelSweepCenter: levelSweepCenter,
                channel: pixelChannel,
                isInteracting: isLevelSweepEditing
            )
            let rendered: CGImage?
            if mode == .levelSweep,
               let fast = AnalysisDerivedViewService.shared.fastLevelSweepImage(for: cacheKey) {
                rendered = fast
            } else {
                rendered = await AnalysisDerivedViewService.shared.image(
                    for: cacheKey,
                    source: source
                )
            }
            guard !Task.isCancelled else { return }
            guard let rendered else {
                previewFailed = true
                image = nil
                onImageLoaded(nil)
                return
            }
            image = mode == .normal && pixelChannel == .rgb
                ? loadedImage
                : NSImage(cgImage: rendered, size: loadedImage.size)
            if mode != .levelSweep || !isLevelSweepEditing { onImageLoaded(rendered) }
        }
        .onChange(of: levelSweepCenter) {
            applySynchronousLevelSweepIfCached()
        }
        .onChange(of: isLevelSweepEditing) {
            applySynchronousLevelSweepIfCached()
        }
        .task(id: externalComparisonSourceRequest) {
            await runExternalComparisonSourceTask()
        }
        .task(id: externalComparisonLoupeRequest) {
            await runExternalComparisonLoupeTask()
        }
        .task(id: comparisonLoupeKey) {
            await runComparisonLoupeDerivedTask()
        }
        .task(id: comparisonRenderKey) {
            await runComparisonRenderTask()
        }
        .onChange(of: url) {
            // The native-resolution decode can be hundreds of megabytes; never carry it to
            // another photo.
            releaseLoupeSource()
        }
        .task(id: loupeLoadIdentity) {
            await runLoupeLoadTask()
        }
        .task(id: zoomedPreviewIdentity) {
            await runZoomedPreviewTask()
        }
    }

    private func runExternalComparisonSourceTask() async {
        externalComparisonPreviewFailed = false
        selectedComparisonAnnotationIDs = []
        guard let identity = externalComparisonSourceRequest else {
            externalComparisonSourceIdentity = nil
            externalComparisonSourceCGImage = nil
            externalComparisonHeader = nil
            externalComparisonLoupeIdentity = nil
            externalComparisonLoupeCGImage = nil
            externalComparisonLoupeFailedIdentity = nil
            return
        }
        if externalComparisonSourceIdentity == identity,
           externalComparisonSourceCGImage != nil,
           externalComparisonHeader?.url == identity.url {
            return
        }
        if externalComparisonLoupeIdentity != identity {
            externalComparisonLoupeIdentity = nil
            externalComparisonLoupeCGImage = nil
            externalComparisonLoupeFailedIdentity = nil
        }
        externalComparisonSourceCGImage = nil
        externalComparisonSourceIdentity = nil
        if externalComparisonHeader?.url != identity.url {
            externalComparisonHeader = nil
        }
        let header = await Task.detached(priority: .userInitiated) {
            Self.readImageHeader(
                at: identity.url,
                fallbackOrientation: identity.sourceOrientation
            )
        }.value
        guard !Task.isCancelled else { return }
        if let header {
            externalComparisonHeader = ExternalComparisonHeader(
                url: identity.url,
                pixelWidth: header.width,
                pixelHeight: header.height,
                exifOrientation: header.orientation
            )
        }
        let effectiveIdentity = SourcePreviewIdentity(
            url: identity.url,
            representation: identity.representation,
            sourceOrientation: header?.orientation ?? identity.sourceOrientation,
            renderToken: identity.renderToken
        )
        if let decoded = await AnalysisSourcePreviewCache.shared.image(
            for: effectiveIdentity,
            settings: nil
        ), !Task.isCancelled {
            externalComparisonSourceIdentity = identity
            externalComparisonSourceCGImage = decoded
        } else if !Task.isCancelled {
            externalComparisonPreviewFailed = true
        }
    }

    private func runExternalComparisonLoupeTask() async {
        guard let identity = externalComparisonLoupeRequest else {
            if externalComparisonLoupeIdentity != nil,
               externalComparisonLoupeIdentity != externalComparisonSourceRequest {
                externalComparisonLoupeIdentity = nil
                externalComparisonLoupeCGImage = nil
                externalComparisonLoupeFailedIdentity = nil
            }
            return
        }
        if externalComparisonLoupeIdentity == identity, externalComparisonLoupeCGImage != nil {
            return
        }
        externalComparisonLoupeCGImage = nil
        externalComparisonLoupeIdentity = nil
        externalComparisonLoupeFailedIdentity = nil
        if zoomScale <= 1 {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
        }
        let orientation = (externalComparisonHeader?.url == identity.url)
            ? (externalComparisonHeader?.exifOrientation ?? identity.sourceOrientation)
            : identity.sourceOrientation
        let fullRes = await FullScreenImageCache.decodedEditedPreview(
            for: identity.url,
            settings: nil,
            orientation: orientation,
            screenMaxPx: 16_384
        )
        guard !Task.isCancelled else { return }
        guard let fullRes else {
            externalComparisonLoupeFailedIdentity = identity
            return
        }
        externalComparisonLoupeIdentity = identity
        externalComparisonLoupeCGImage = fullRes
    }

    private func runComparisonLoupeDerivedTask() async {
        guard let key = comparisonLoupeKey,
              let source = comparisonLoupeFullSource else {
            comparisonLoupeDerivedCGImage = nil
            loadedComparisonLoupeKey = nil
            failedComparisonLoupeKey = nil
            return
        }
        let isOnlyLevelSweep: Bool
        if let loaded = loadedComparisonLoupeKey,
           key.mode == .levelSweep,
           loaded.sourceIdentifier == key.sourceIdentifier,
           loaded.mode == key.mode,
           loaded.channel == key.channel,
           loaded.pixelWidth == key.pixelWidth,
           loaded.pixelHeight == key.pixelHeight {
            isOnlyLevelSweep = true
        } else {
            isOnlyLevelSweep = false
        }
        if !isOnlyLevelSweep {
            comparisonLoupeDerivedCGImage = nil
            loadedComparisonLoupeKey = nil
        }
        failedComparisonLoupeKey = nil
        if loadedComparisonLoupeKey == key, comparisonLoupeDerivedCGImage != nil {
            return
        }
        let rendered: CGImage?
        if key.mode == .normal && key.channel == .rgb {
            rendered = source
        } else if key.mode == .levelSweep,
                  let fast = AnalysisDerivedViewService.shared.fastLevelSweepImage(for: key) {
            rendered = fast
        } else {
            rendered = await AnalysisDerivedViewService.shared.image(for: key, source: source)
        }
        guard !Task.isCancelled else { return }
        guard let rendered else { failedComparisonLoupeKey = key; return }
        comparisonLoupeDerivedCGImage = rendered
        loadedComparisonLoupeKey = key
    }

    private func runComparisonRenderTask() async {
        failedComparisonKey = nil
        guard let key = comparisonRenderKey,
              let source = comparisonRenderSource else {
            comparisonImage = nil
            loadedComparisonKey = nil
            return
        }
        if loadedComparisonKey == key, comparisonImage != nil {
            return
        }
        let rendered: CGImage?
        if key.mode == .levelSweep,
           let fast = AnalysisDerivedViewService.shared.fastLevelSweepImage(for: key) {
            rendered = fast
        } else {
            rendered = await AnalysisDerivedViewService.shared.image(for: key, source: source)
        }
        guard !Task.isCancelled else { return }
        guard let rendered else { failedComparisonKey = key; return }
        comparisonImage = NSImage(cgImage: rendered, size: NSSize(width: rendered.width, height: rendered.height))
        loadedComparisonKey = key
    }

    private func runLoupeLoadTask() async {
        guard let identity = loupeLoadIdentity,
              let displayTransform else {
            if loupeSourceIdentity != nil, loupeSourceIdentity != currentSourceIdentity {
                releaseLoupeSource()
            }
            return
        }
        if loupeSourceIdentity == identity, loupeSourceCGImage != nil {
            return
        }
        // A pointer passing over the image must not start a full-resolution decode; wait
        // for it to dwell. Zoom needs the pixels immediately.
        if zoomScale <= 1 {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
        }

        loupeSourceCGImage = nil
        loupeSourceIdentity = nil
        loupeLoadFailedIdentity = nil
        let settings = identity.representation == .developed ? developSettings : nil
        let maximumPixelSize = ceil(max(
            displayTransform.displayedPixelSize.width,
            displayTransform.displayedPixelSize.height
        ))
        let fullResolutionImage = await FullScreenImageCache.decodedEditedPreview(
            for: identity.url,
            settings: settings,
            orientation: identity.sourceOrientation,
            screenMaxPx: maximumPixelSize
        )
        guard !Task.isCancelled else { return }
        guard let fullResolutionImage else {
            loupeLoadFailedIdentity = identity
            return
        }
        loupeSourceIdentity = identity
        loupeSourceCGImage = fullResolutionImage
    }

    private func runZoomedPreviewTask() async {
        guard let identity = zoomedPreviewIdentity,
              let sourceIdentity = loupeSourceIdentity,
              let source = loupeSourceCGImage else {
            zoomedImage = nil
            inspectionViewCGImage = nil
            inspectionRenderFailedIdentity = nil
            loadedZoomedPreviewIdentity = nil
            return
        }
        let isOnlyLevelSweepChange = loadedZoomedPreviewIdentity?.matchesExceptLevelSweep(identity) == true
        if !isOnlyLevelSweepChange {
            zoomedImage = nil
            inspectionViewCGImage = nil
            loadedZoomedPreviewIdentity = nil
        }
        inspectionRenderFailedIdentity = nil
        if loadedZoomedPreviewIdentity == identity, zoomedImage != nil {
            return
        }
        let key = AnalysisDerivedViewCacheKey(
            sourceIdentifier: sourceIdentity.derivedViewCacheIdentifier,
            mode: identity.pixelViewMode,
            source: source,
            levelSweepCenter: identity.levelSweepCenter,
            channel: identity.pixelChannel,
            isInteracting: identity.isLevelSweepEditing
        )
        let rendered: CGImage?
        if identity.pixelViewMode == .levelSweep,
           let fast = AnalysisDerivedViewService.shared.fastLevelSweepImage(for: key) {
            rendered = fast
        } else {
            rendered = await AnalysisDerivedViewService.shared.image(for: key, source: source)
        }
        guard !Task.isCancelled else { return }
        guard let rendered else { inspectionRenderFailedIdentity = identity; return }
        inspectionViewCGImage = rendered
        zoomedImage = NSImage(
            cgImage: rendered,
            size: NSSize(width: rendered.width, height: rendered.height)
        )
        loadedZoomedPreviewIdentity = identity
    }

    /// Updates Level Sweep previews synchronously on the exact frame the slider moves whenever
    /// the bounded 8-bit luminance plane is already cached, avoiding async cancellation stutter.
    private func applySynchronousLevelSweepIfCached() {
        if pixelViewMode == .levelSweep,
           let sourceIdentity = loadedSourceIdentity,
           sourceIdentity == currentSourceIdentity,
           let source = sourceCGImage,
           let loadedImage = sourceImage {
            let key = AnalysisDerivedViewCacheKey(
                sourceIdentifier: sourceIdentity.derivedViewCacheIdentifier,
                mode: .levelSweep,
                source: source,
                levelSweepCenter: levelSweepCenter,
                channel: pixelChannel,
                isInteracting: isLevelSweepEditing
            )
            if let fast = AnalysisDerivedViewService.shared.fastLevelSweepImage(for: key) {
                image = NSImage(cgImage: fast, size: loadedImage.size)
            }
        }
        if let identity = zoomedPreviewIdentity,
           identity.pixelViewMode == .levelSweep,
           let sourceIdentity = loupeSourceIdentity,
           let source = loupeSourceCGImage {
            let key = AnalysisDerivedViewCacheKey(
                sourceIdentifier: sourceIdentity.derivedViewCacheIdentifier,
                mode: .levelSweep,
                source: source,
                levelSweepCenter: identity.levelSweepCenter,
                channel: identity.pixelChannel,
                isInteracting: identity.isLevelSweepEditing
            )
            if let fast = AnalysisDerivedViewService.shared.fastLevelSweepImage(for: key) {
                inspectionViewCGImage = fast
                zoomedImage = NSImage(
                    cgImage: fast,
                    size: NSSize(width: fast.width, height: fast.height)
                )
                loadedZoomedPreviewIdentity = identity
            }
        }
        if let key = comparisonRenderKey,
           key.mode == .levelSweep,
           let fast = AnalysisDerivedViewService.shared.fastLevelSweepImage(for: key) {
            comparisonImage = NSImage(
                cgImage: fast,
                size: NSSize(width: fast.width, height: fast.height)
            )
            loadedComparisonKey = key
        }
        if let key = comparisonLoupeKey,
           key.mode == .levelSweep,
           let fast = AnalysisDerivedViewService.shared.fastLevelSweepImage(for: key) {
            comparisonLoupeDerivedCGImage = fast
            loadedComparisonLoupeKey = key
        }
    }

    /// Reads RGBA from the full-resolution decode once it is loaded for the displayed source;
    /// until then the bounded preview is sampled and the readout labels it as a preview value.
    private func makeInspectionSample(
        at point: CGPoint,
        transform: DisplayImageTransform
    ) -> ImageInspectionSample {
        let selected = ImageInspectionColorSource.select(
            fullResolution: loupeSourceCGImage,
            fullResolutionMatchesSource: loupeSourceIdentity != nil
                && loupeSourceIdentity == currentSourceIdentity,
            preview: sourceCGImage
        )
        return ImageInspectionSample(
            normalizedDisplayPoint: point,
            transform: transform,
            rgba16: selected.flatMap {
                SourcePixelSampler.rgba16(in: $0.image, atDisplayPoint: point)
            },
            rgbaSource: selected?.source
        )
    }

    private var currentSourceIdentity: SourcePreviewIdentity? {
        guard let url else { return nil }
        return SourcePreviewIdentity(
            url: url,
            representation: representation,
            sourceOrientation: sourceOrientation,
            renderToken: renderToken
        )
    }

    private var renderToken: String? {
        representation == .developed ? developedRenderToken : nil
    }

    private func releaseLoupeSource() {
        loupeSourceCGImage = nil
        loupeSourceIdentity = nil
        loupeLoadFailedIdentity = nil
        zoomedImage = nil
        inspectionViewCGImage = nil
        inspectionRenderFailedIdentity = nil
        loadedZoomedPreviewIdentity = nil
    }

    // Keep the bounded preview for initial display, scopes and the pixel readout, but use the
    // loupe's original-resolution decode for the zoomed canvas and the visible loupe. Hovering
    // with the loupe off reads preview pixels (labelled as such) and never decodes natively.
    // Zoom must request it even without a hover sample (for example with a trackpad pinch).
    private var loupeLoadIdentity: SourcePreviewIdentity? {
        guard (isLoupeEnabled && inspection.hasSample) || zoomScale > 1 else { return nil }
        return currentSourceIdentity
    }

    private var zoomedPreviewIdentity: PreviewIdentity? {
        guard zoomScale > 1 || (isLoupeEnabled && inspection.hasSample),
              let source = loupeSourceIdentity,
              source == loupeLoadIdentity,
              loupeSourceCGImage != nil else { return nil }
        return PreviewIdentity(
            url: source.url,
            representation: source.representation,
            pixelViewMode: pixelViewMode,
            pixelChannel: pixelChannel,
            levelSweepCenter: pixelViewMode == .levelSweep ? levelSweepCenter : 128,
            isLevelSweepEditing: pixelViewMode == .levelSweep && isLevelSweepEditing,
            sourceOrientation: source.sourceOrientation,
            renderToken: source.renderToken
        )
    }

    private var loupeViewImage: CGImage? {
        guard loupeSourceIdentity == loupeLoadIdentity else { return nil }
        if pixelViewMode == .normal && pixelChannel == .rgb { return loupeSourceCGImage }
        guard let identity = zoomedPreviewIdentity,
              let loaded = loadedZoomedPreviewIdentity,
              loaded == identity || (identity.pixelViewMode == .levelSweep && loaded.matchesExceptLevelSweep(identity)) else {
            return nil
        }
        return inspectionViewCGImage
    }

    private var displayedZoomedImage: NSImage? {
        guard zoomScale > 1,
              let identity = zoomedPreviewIdentity,
              let loaded = loadedZoomedPreviewIdentity,
              loaded == identity || (identity.pixelViewMode == .levelSweep && loaded.matchesExceptLevelSweep(identity)) else {
            return nil
        }
        return zoomedImage
    }

    private var externalComparisonSourceRequest: SourcePreviewIdentity? {
        guard comparisonPixelMode != nil, let file = comparisonImageFile else { return nil }
        return SourcePreviewIdentity(
            url: file.url,
            representation: .original,
            sourceOrientation: file.exifOrientation,
            renderToken: nil
        )
    }

    private var externalComparisonLoupeRequest: SourcePreviewIdentity? {
        guard (isLoupeEnabled && inspection.hasSample) || zoomScale > 1 else { return nil }
        return externalComparisonSourceRequest
    }

    private var comparisonLoupeFullSource: CGImage? {
        guard comparisonPixelMode != nil,
              (isLoupeEnabled && inspection.hasSample) || zoomScale > 1 else { return nil }
        if comparisonImageFile != nil {
            guard externalComparisonLoupeIdentity == externalComparisonLoupeRequest else { return nil }
            return externalComparisonLoupeCGImage
        }
        guard loupeSourceIdentity == loupeLoadIdentity else { return nil }
        return loupeSourceCGImage
    }

    private var comparisonLoupeKey: AnalysisDerivedViewCacheKey? {
        guard let mode = comparisonPixelMode,
              let source = comparisonLoupeFullSource else { return nil }
        let sourceID: String
        if let extIdentity = externalComparisonLoupeIdentity, comparisonImageFile != nil {
            sourceID = extIdentity.derivedViewCacheIdentifier
        } else if let primaryIdentity = loupeSourceIdentity {
            sourceID = primaryIdentity.derivedViewCacheIdentifier
        } else {
            return nil
        }
        return AnalysisDerivedViewCacheKey(
            sourceIdentifier: sourceID,
            mode: mode,
            source: source,
            levelSweepCenter: levelSweepCenter,
            channel: comparisonPixelChannel,
            isInteracting: isLevelSweepEditing
        )
    }

    private var comparisonLoupeViewImage: CGImage? {
        guard let mode = comparisonPixelMode else { return nil }
        if mode == .normal && comparisonPixelChannel == .rgb {
            return comparisonLoupeFullSource
        }
        guard let requested = comparisonLoupeKey,
              let loaded = loadedComparisonLoupeKey,
              loaded == requested || (
                  requested.mode == .levelSweep
                  && loaded.sourceIdentifier == requested.sourceIdentifier
                  && loaded.mode == requested.mode
                  && loaded.channel == requested.channel
                  && loaded.pixelWidth == requested.pixelWidth
                  && loaded.pixelHeight == requested.pixelHeight
              ) else {
            return nil
        }
        return comparisonLoupeDerivedCGImage
    }

    private var comparisonLoupeIsUnavailable: Bool {
        if comparisonImageFile != nil {
            if externalComparisonPreviewFailed { return true }
            if externalComparisonLoupeFailedIdentity != nil,
               externalComparisonLoupeFailedIdentity == externalComparisonLoupeRequest {
                return true
            }
        } else if loupeLoadFailedIdentity != nil, loupeLoadFailedIdentity == loupeLoadIdentity {
            return true
        }
        return failedComparisonLoupeKey != nil && failedComparisonLoupeKey == comparisonLoupeKey
    }

    private var comparisonRenderSource: CGImage? {
        if comparisonImageFile != nil {
            if zoomScale > 1,
               externalComparisonLoupeIdentity == externalComparisonLoupeRequest,
               let fullRes = externalComparisonLoupeCGImage {
                return fullRes
            }
            guard externalComparisonSourceIdentity == externalComparisonSourceRequest else { return nil }
            return externalComparisonSourceCGImage
        }
        if zoomScale > 1, loupeSourceIdentity == loupeLoadIdentity,
           let source = loupeSourceCGImage { return source }
        return sourceCGImage
    }

    private var comparisonRenderKey: AnalysisDerivedViewCacheKey? {
        guard let mode = comparisonPixelMode, let source = comparisonRenderSource else { return nil }
        let identity: SourcePreviewIdentity?
        if comparisonImageFile != nil {
            identity = externalComparisonLoupeIdentity ?? externalComparisonSourceIdentity
        } else {
            identity = loadedSourceIdentity
        }
        guard let identity else { return nil }
        return AnalysisDerivedViewCacheKey(
            sourceIdentifier: identity.derivedViewCacheIdentifier,
            mode: mode,
            source: source,
            levelSweepCenter: levelSweepCenter,
            channel: comparisonPixelChannel,
            isInteracting: isLevelSweepEditing
        )
    }

    private func pixelViewLabel(_ mode: AnalysisPixelViewMode, channel: AnalysisPixelChannel) -> String {
        mode == .alpha ? mode.displayName : "\(channel.displayName) · \(mode.displayName)"
    }

    private var primaryPaneLabel: String {
        let base = pixelViewLabel(pixelViewMode, channel: pixelChannel)
        guard comparisonImageFile != nil, let name = url?.lastPathComponent else { return base }
        return "\(name) · \(base)"
    }

    private func comparisonPaneLabel(_ mode: AnalysisPixelViewMode) -> String {
        let base = pixelViewLabel(mode, channel: comparisonPixelChannel)
        guard let name = comparisonImageFile?.filename else { return base }
        return "\(name) · \(base)"
    }

    @ViewBuilder
    private func pixelImageContent(_ primary: NSImage) -> some View {
        let primaryImage = displayedZoomedImage ?? primary
        if let mode = comparisonPixelMode {
            switch comparisonLayout {
            case .sideBySide:
                HStack(spacing: 8) {
                    analysisImagePane(primaryImage, label: primaryPaneLabel)
                    comparisonImagePane(mode)
                }
            case .stacked:
                VStack(spacing: 8) {
                    analysisImagePane(primaryImage, label: primaryPaneLabel)
                    comparisonImagePane(mode)
                }
            case .wipe:
                ZStack {
                    analysisImagePane(primaryImage, label: primaryPaneLabel, showsLabel: false)
                    comparisonImagePane(mode, showsLabel: false)
                        .mask(ComparisonWipeMask(position: wipePosition, angleDegrees: wipeAngle))
                    GeometryReader { geometry in
                        let rect = CGRect(origin: .zero, size: geometry.size)
                        ComparisonWipeDivider(position: wipePosition, angleDegrees: wipeAngle)
                            .stroke(.white, lineWidth: 2)
                            .overlay {
                                ComparisonWipeDivider(position: wipePosition, angleDegrees: wipeAngle)
                                    .stroke(.white.opacity(0.001), lineWidth: 24)
                                    .contentShape(ComparisonWipeDivider(position: wipePosition, angleDegrees: wipeAngle).stroke(lineWidth: 24))
                                    .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                                        wipePosition = ComparisonWipeGeometry.position(
                                            for: value.location, in: rect, angleDegrees: wipeAngle
                                        )
                                    })
                                    .help("Drag to move the wipe")
                            }
                    }
                    VStack {
                        HStack {
                            Text(comparisonPaneLabel(mode))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Text(primaryPaneLabel)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .font(.caption).padding(6).background(.ultraThinMaterial)
                        Spacer()
                    }
                    .allowsHitTesting(false)
                }
            }
        } else {
            analysisImagePane(primaryImage, label: pixelViewLabel(pixelViewMode, channel: pixelChannel), showsLabel: false)
        }
    }

    @ViewBuilder
    private func comparisonImagePane(_ mode: AnalysisPixelViewMode, showsLabel: Bool = true) -> some View {
        if externalComparisonPreviewFailed
            || (failedComparisonKey != nil && failedComparisonKey == comparisonRenderKey) {
            ContentUnavailableView("Analysis Preview Unavailable", systemImage: "photo.badge.exclamationmark")
        } else if let loaded = loadedComparisonKey, let requested = comparisonRenderKey,
           loaded.sourceIdentifier == requested.sourceIdentifier,
           loaded.mode == requested.mode, loaded.channel == requested.channel,
           let comparisonImage {
            analysisImagePane(comparisonImage, label: comparisonPaneLabel(mode), showsLabel: showsLabel)
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// Gesture locations are in the un-zoomed canvas space, so click radii and drag
    /// thresholds meant in screen points are divided by the zoom.
    private var viewPointUnit: CGFloat { 1 / max(zoomScale, 1) }

    private func setZoom(
        _ requestedScale: CGFloat,
        anchoredAt anchor: CGPoint? = nil,
        in viewportSize: CGSize
    ) {
        let oldScale = zoomScale
        let newScale = ImagePreviewZoomGeometry.clampedScale(requestedScale)
        let requestedOffset: CGSize
        if let anchor, newScale != oldScale {
            requestedOffset = ImagePreviewZoomGeometry.offset(
                anchoredAt: anchor,
                in: viewportSize,
                currentOffset: panOffset,
                oldScale: oldScale,
                newScale: newScale
            )
        } else {
            requestedOffset = panOffset
        }
        zoomScale = newScale
        panOffset = clampedPanOffset(requestedOffset, in: viewportSize)
        if zoomScale <= 1 {
            panOffset = .zero
            panDragStartOffset = nil
        }
    }

    private func updatePan(_ translation: CGSize, in viewportSize: CGSize) {
        let start = panDragStartOffset ?? panOffset
        if panDragStartOffset == nil {
            panDragStartOffset = start
        }
        panOffset = clampedPanOffset(
            CGSize(
                width: start.width + translation.width,
                height: start.height + translation.height
            ),
            in: viewportSize
        )
    }

    private func clampedPanOffset(_ offset: CGSize, in viewportSize: CGSize) -> CGSize {
        guard let image else { return .zero }
        return ImagePreviewZoomGeometry.clampedOffset(
            offset,
            zoomScale: zoomScale,
            viewportSize: viewportSize,
            imageRects: inspectionGeometries(
                image: image,
                containerSize: viewportSize
            ).map(\.imageRectInView)
        )
    }

    private func handleScrollEvent(_ event: NSEvent) -> NSEvent? {
        guard eventWindow.ownsEvent(in: event.window) else {
            resetTransientInput()
            return event
        }
        guard let pointerLocationInViewport = pointer.location,
              viewportSize.width > 0,
              viewportSize.height > 0 else {
            return event
        }
        // Ignore trackpad momentum so zoom stops when the user's fingers stop,
        // while still supporting ordinary mouse-wheel events without phases.
        guard event.phase != [] || event.momentumPhase == [] else { return event }
        let delta = event.scrollingDeltaY
        guard abs(delta) > 0.01 else { return event }

        let zoomFactor = max(0.1, 1 + delta * 0.005)
        setZoom(
            zoomScale * zoomFactor,
            anchoredAt: pointerLocationInViewport,
            in: viewportSize
        )
        return nil
    }

    private func installScrollEventMonitor() {
        guard scrollEventMonitor == nil else { return }
        let livePointer = pointer
        scrollEventMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            guard let handler = livePointer.handleScrollEvent else { return event }
            return handler(event)
        }
    }

    private func removeScrollEventMonitor() {
        guard let scrollEventMonitor else { return }
        NSEvent.removeMonitor(scrollEventMonitor)
        self.scrollEventMonitor = nil
    }

    private func installKeyEventMonitor() {
        guard keyEventMonitor == nil else { return }
        let livePointer = pointer
        keyEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { event in
            guard let handler = livePointer.handleKeyEvent else { return event }
            return handler(event)
        }
    }

    /// A right-click (or Control-click) selects the photo annotation under the pointer
    /// before the context menu opens, so Rename and Delete act on what was clicked.
    private func installContextClickMonitor() {
        guard contextClickMonitor == nil else { return }
        let livePointer = pointer
        contextClickMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.rightMouseDown, .leftMouseDown]
        ) { event in
            livePointer.handleContextClick?(event) ?? event
        }
    }

    private func handleContextClick(_ event: NSEvent) -> NSEvent? {
        guard event.type == .rightMouseDown || event.modifierFlags.contains(.control),
              eventWindow.ownsEvent(in: event.window) else { return event }
        guard let location = pointer.location else {
            pointer.contextMenuTarget = nil
            return event
        }
        let target = pointer.hitTestAnnotation?(location)
        pointer.contextMenuTarget = target
        // Right-clicking an annotation that is already part of a multi-selection keeps the
        // group selected so the context menu can delete all of them together.
        if let target {
            if !selectedIDs(for: target.pane).contains(target.id) {
                setSelectedIDs([target.id], for: target.pane)
            }
        } else {
            if !selectedAnnotationIDs.isEmpty { selectedAnnotationIDs = [] }
            if !selectedComparisonAnnotationIDs.isEmpty { selectedComparisonAnnotationIDs = [] }
        }
        return event
    }

    private func removeContextClickMonitor() {
        guard let contextClickMonitor else { return }
        NSEvent.removeMonitor(contextClickMonitor)
        self.contextClickMonitor = nil
    }

    private func installMiddleMouseMonitor() {
        guard middleMouseMonitor == nil else { return }
        let livePointer = pointer
        middleMouseMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.otherMouseDown, .otherMouseDragged, .otherMouseUp]
        ) { event in
            guard let handler = livePointer.handleMiddleMouseEvent else { return event }
            return handler(event)
        }
    }

    private func removeMiddleMouseMonitor() {
        guard let middleMouseMonitor else { return }
        NSEvent.removeMonitor(middleMouseMonitor)
        self.middleMouseMonitor = nil
        pointer.middleMousePanStartInWindow = nil
    }

    private func handleMiddleMouseEvent(_ event: NSEvent) -> NSEvent? {
        guard event.buttonNumber == 2 else { return event }
        guard eventWindow.ownsEvent(in: event.window) else {
            if pointer.middleMousePanStartInWindow != nil {
                pointer.middleMousePanStartInWindow = nil
                panDragStartOffset = nil
                NSCursor.arrow.set()
            }
            return event
        }

        switch event.type {
        case .otherMouseDown:
            guard pointer.location != nil,
                  viewportSize.width > 0,
                  viewportSize.height > 0 else {
                return event
            }
            pointer.middleMousePanStartInWindow = event.locationInWindow
            panDragStartOffset = panOffset
            NSCursor.closedHand.set()
            return nil

        case .otherMouseDragged:
            guard let start = pointer.middleMousePanStartInWindow else { return event }
            let translation = CGSize(
                width: event.locationInWindow.x - start.x,
                height: start.y - event.locationInWindow.y
            )
            updatePan(translation, in: viewportSize)
            NSCursor.closedHand.set()
            return nil

        case .otherMouseUp:
            guard pointer.middleMousePanStartInWindow != nil else { return event }
            pointer.middleMousePanStartInWindow = nil
            panDragStartOffset = nil
            if isSpaceHandToolActive || annotationTool == .hand {
                NSCursor.openHand.set()
            } else {
                NSCursor.arrow.set()
            }
            return nil

        default:
            return event
        }
    }

    /// Hit-tests a point in the fixed viewport (where hover is tracked) against the zoomed
    /// and panned canvas the annotations are drawn in.
    private func annotationTarget(
        atViewportPoint point: CGPoint
    ) -> (pane: AnalysisComparisonPane, id: UUID)? {
        guard let image, zoomScale > 0,
              viewportSize.width > 0, viewportSize.height > 0 else { return nil }
        let center = CGPoint(x: viewportSize.width / 2, y: viewportSize.height / 2)
        let canvasPoint = CGPoint(
            x: center.x + (point.x - panOffset.width - center.x) / zoomScale,
            y: center.y + (point.y - panOffset.height - center.y) / zoomScale
        )
        guard let hit = paneInspectionGeometry(
            containing: canvasPoint,
            image: image,
            containerSize: viewportSize
        ), let mapper = coordinateMapper(for: hit.pane) else { return nil }
        guard let id = AnalysisAnnotationHitTester.annotationID(
            at: canvasPoint,
            annotations: visibleAnnotations(for: hit.pane),
            geometry: hit.geometry,
            coordinateMapper: mapper,
            zoomScale: zoomScale
        ) else { return nil }
        return (hit.pane, id)
    }

    private func removeKeyEventMonitor() {
        guard let keyEventMonitor else { return }
        NSEvent.removeMonitor(keyEventMonitor)
        self.keyEventMonitor = nil
        resetTransientInput()
    }

    private func resetTransientInput() {
        let hadHandCursor = isSpaceHandToolActive || pointer.middleMousePanStartInWindow != nil
        isSpaceHandToolActive = false
        panDragStartOffset = nil
        zoomGestureStartScale = nil
        pointer.location = nil
        pointer.middleMousePanStartInWindow = nil
        if hadHandCursor {
            NSCursor.arrow.set()
        }
    }

    private static func isEditableTextResponder(_ responder: NSResponder?) -> Bool {
        (responder as? NSText)?.isEditable == true
            || (responder as? NSTextField)?.isEditable == true
    }

    private func handleKeyEvent(_ event: NSEvent) -> NSEvent? {
        // Reset a held gesture on ownership loss, but leave the foreign key-up
        // untouched so its real window can finish its own interaction.
        guard eventWindow.ownsEvent(in: event.window) else {
            resetTransientInput()
            return event
        }
        let isKeyDown = event.type == .keyDown
        let isKeyUp = event.type == .keyUp

        // Only treat *editable* text responders as owning text input. Read-only selectable
        // NSTextViews (`.textSelection(.enabled)` in the inspector) are NSTextView subclasses
        // with `isEditable == false`; letting Space fall through to them triggers NSBeep().
        let textEditorOwnsInput = Self.isEditableTextResponder(event.window?.firstResponder)
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        // Space is a momentary override: handle key-down (including repeats) and key-up
        // regardless of hover state so dragging or holding Space never triggers system beeps.
        if event.keyCode == 49 {
            if isKeyUp {
                guard isSpaceHandToolActive else { return event }
                isSpaceHandToolActive = false
                panDragStartOffset = nil
                if pointer.middleMousePanStartInWindow == nil {
                    NSCursor.arrow.set()
                }
                return nil
            }
            if isKeyDown, !textEditorOwnsInput,
               modifiers.isDisjoint(with: [.command, .control, .option]) {
                if !isSpaceHandToolActive {
                    isSpaceHandToolActive = true
                    if pointer.location != nil && pointer.middleMousePanStartInWindow == nil {
                        NSCursor.openHand.set()
                    }
                }
                return nil
            }
            return event
        }

        // ⌘0 fits the photo again, wherever the pointer is.
        if isKeyDown, !textEditorOwnsInput, zoomScale > 1,
           modifiers == .command,
           event.charactersIgnoringModifiers == "0" {
            resetZoom()
            return nil
        }

        guard pointer.location != nil, !textEditorOwnsInput else {
            return event
        }

        guard modifiers.isDisjoint(with: [.command, .control, .option]) else { return event }

        if isKeyDown, event.charactersIgnoringModifiers?.lowercased() == "z" {
            if !event.isARepeat { isLoupeEnabled.toggle() }
            return nil
        }

        guard isKeyDown,
              !annotationsAreReadOnly,
              let key = event.charactersIgnoringModifiers,
              let tool = AnalysisAnnotationTool.photoTool(forShortcut: key) else {
            return event
        }
        if !event.isARepeat {
            annotationTool = tool
        }
        return nil
    }

    private var loupeAlignment: Alignment {
        switch loupeCorner {
        case .topLeading: return .topLeading
        case .topTrailing: return .topTrailing
        case .bottomLeading: return .bottomLeading
        case .bottomTrailing: return .bottomTrailing
        }
    }

    private func resetZoom() {
        zoomScale = 1
        zoomGestureStartScale = nil
        panOffset = .zero
        panDragStartOffset = nil
    }

    private func analysisImagePane(
        _ image: NSImage,
        label: String,
        showsLabel: Bool = true
    ) -> some View {
        ZStack(alignment: .topLeading) {
            Image(nsImage: image)
                .resizable()
                .interpolation(useNearestNeighborScaling ? .none : .high)
                .scaledToFit()
                .accessibilityLabel(
                    "\(label): \(url?.lastPathComponent ?? "analyzed image")"
                )

            if showsLabel {
                Text(label)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(.black.opacity(0.72), in: Capsule())
                    .padding(8)
                    .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func inspectionGeometries(
        image: NSImage,
        containerSize: CGSize
    ) -> [ImageInspectionGeometry] {
        guard image.size.width > 0, image.size.height > 0 else { return [] }
        let rects = paneRects(in: containerSize)
        return rects.enumerated().compactMap { index, rect in
            let size: CGSize
            if index == 1,
               comparisonImageFile != nil,
               let comparisonSize = comparisonImage?.size,
               comparisonSize.width > 0, comparisonSize.height > 0 {
                size = comparisonSize
            } else {
                size = image.size
            }
            return try? ImageInspectionGeometry(
                imagePixelSize: size,
                containerRect: rect
            )
        }
    }

    private func viewportInspectionGeometries(
        image: NSImage,
        viewportSize: CGSize
    ) -> [ImageInspectionGeometry] {
        let centerX = viewportSize.width / 2
        let centerY = viewportSize.height / 2
        return inspectionGeometries(image: image, containerSize: viewportSize).compactMap { base in
            let scaledRect = CGRect(
                x: centerX + (base.imageRectInView.minX - centerX) * zoomScale + panOffset.width,
                y: centerY + (base.imageRectInView.minY - centerY) * zoomScale + panOffset.height,
                width: base.imageRectInView.width * zoomScale,
                height: base.imageRectInView.height * zoomScale
            )
            return try? ImageInspectionGeometry(
                imagePixelSize: base.imagePixelSize,
                containerRect: scaledRect
            )
        }
    }

    private func inspectionGeometry(
        containing point: CGPoint,
        image: NSImage,
        containerSize: CGSize
    ) -> ImageInspectionGeometry? {
        inspectionGeometries(image: image, containerSize: containerSize)
            .first { $0.imageRectInView.contains(point) }
    }

    private func paneInspectionGeometry(
        containing point: CGPoint,
        image: NSImage,
        containerSize: CGSize
    ) -> (pane: AnalysisComparisonPane, geometry: ImageInspectionGeometry)? {
        let geometries = inspectionGeometries(image: image, containerSize: containerSize)
        for (index, geometry) in geometries.enumerated() where geometry.imageRectInView.contains(point) {
            let pane: AnalysisComparisonPane = (index == 1 && comparisonImageFile != nil && comparisonLayout != .wipe)
                ? .comparison
                : .primary
            return (pane, geometry)
        }
        return nil
    }

    private func paneRects(in containerSize: CGSize) -> [CGRect] {
        let bounds = CGRect(origin: .zero, size: containerSize)
        guard comparisonPixelMode != nil, comparisonLayout != .wipe else { return [bounds] }
        if comparisonLayout == .stacked {
            let height = max(0, (containerSize.height - 8) / 2)
            return [CGRect(x: 0, y: 0, width: containerSize.width, height: height),
                    CGRect(x: 0, y: height + 8, width: containerSize.width, height: height)]
        }
        let gap: CGFloat = 8
        let paneWidth = max(0, (containerSize.width - gap) / 2)
        return [
            CGRect(x: 0, y: 0, width: paneWidth, height: containerSize.height),
            CGRect(
                x: paneWidth + gap,
                y: 0,
                width: paneWidth,
                height: containerSize.height
            )
        ]
    }

    private func viewRect(
        for normalizedRect: CGRect,
        geometry: ImageInspectionGeometry
    ) -> CGRect {
        CGRect(
            x: geometry.imageRectInView.minX
                + normalizedRect.minX * geometry.imageRectInView.width,
            y: geometry.imageRectInView.minY
                + normalizedRect.minY * geometry.imageRectInView.height,
            width: normalizedRect.width * geometry.imageRectInView.width,
            height: normalizedRect.height * geometry.imageRectInView.height
        )
    }

    private var coordinateMapper: AnalysisAnnotationCoordinateMapper? {
        guard let annotationTransform, let displayTransform else { return nil }
        return AnalysisAnnotationCoordinateMapper(
            annotationTransform: annotationTransform,
            displayTransform: displayTransform
        )
    }

    private var comparisonDisplayTransform: DisplayImageTransform? {
        guard comparisonImageFile != nil else { return displayTransform }
        if let header = externalComparisonHeader,
           header.url == comparisonImageFile?.url {
            return try? DisplayImageTransform(
                sourcePixelWidth: header.pixelWidth,
                sourcePixelHeight: header.pixelHeight,
                exifOrientation: header.exifOrientation
            )
        }
        let width: Int
        let height: Int
        if let cg = externalComparisonLoupeCGImage {
            width = cg.width
            height = cg.height
        } else if let cg = externalComparisonSourceCGImage {
            width = cg.width
            height = cg.height
        } else if let size = comparisonImage?.size, size.width > 0, size.height > 0 {
            width = Int(size.width.rounded())
            height = Int(size.height.rounded())
        } else {
            return nil
        }
        return try? DisplayImageTransform(
            sourcePixelWidth: width,
            sourcePixelHeight: height,
            exifOrientation: 1
        )
    }

    private var comparisonCoordinateMapper: AnalysisAnnotationCoordinateMapper? {
        guard comparisonImageFile != nil else { return coordinateMapper }
        guard let transform = comparisonDisplayTransform else { return nil }
        return AnalysisAnnotationCoordinateMapper(
            annotationTransform: transform,
            displayTransform: transform
        )
    }

    nonisolated private static func readImageHeader(
        at url: URL,
        fallbackOrientation: Int
    ) -> (width: Int, height: Int, orientation: Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else {
            return nil
        }
        let orientation: Int
        if let raw = props[kCGImagePropertyOrientation] as? Int, (1...8).contains(raw) {
            orientation = raw
        } else {
            orientation = fallbackOrientation
        }
        return (width, height, orientation)
    }

    private func coordinateMapper(for pane: AnalysisComparisonPane) -> AnalysisAnnotationCoordinateMapper? {
        pane == .comparison ? comparisonCoordinateMapper : coordinateMapper
    }

    private var visibleAnnotations: [AnalysisAnnotation] {
        annotations.filter(\.isVisible)
    }

    private var visibleComparisonAnnotations: [AnalysisAnnotation] {
        comparisonAnnotations.filter(\.isVisible)
    }

    private func visibleAnnotations(for pane: AnalysisComparisonPane) -> [AnalysisAnnotation] {
        pane == .comparison ? visibleComparisonAnnotations : visibleAnnotations
    }

    private func selectedIDs(for pane: AnalysisComparisonPane) -> Set<UUID> {
        pane == .comparison ? selectedComparisonAnnotationIDs : selectedAnnotationIDs
    }

    private func setSelectedIDs(_ ids: Set<UUID>, for pane: AnalysisComparisonPane) {
        if pane == .comparison {
            selectedComparisonAnnotationIDs = ids
            if !ids.isEmpty { selectedAnnotationIDs = [] }
        } else {
            selectedAnnotationIDs = ids
            if !ids.isEmpty { selectedComparisonAnnotationIDs = [] }
        }
    }

    private func saveAnnotation(_ annotation: AnalysisAnnotation, for pane: AnalysisComparisonPane) {
        if pane == .comparison {
            onSetComparisonAnnotation(annotation)
        } else {
            onSetAnnotation(annotation)
        }
    }

    private func saveAnnotations(
        _ annotations: [AnalysisAnnotation],
        actionName: String,
        for pane: AnalysisComparisonPane
    ) {
        if pane == .comparison {
            onSetComparisonAnnotations(annotations)
        } else {
            onSetAnnotations(annotations, actionName)
        }
    }

    private var draftAnnotations: [AnalysisAnnotation] {
        if let annotationEditSession {
            return annotationEditSession.updated
        }
        if !polygonDraftPoints.isEmpty {
            return [AnalysisAnnotation(
                kind: .polygon,
                geometry: .polygon(polygonDraftPoints),
                style: annotationStyle
            )]
        }
        guard let annotationDraft,
              let geometry = AnalysisAnnotationGeometryBuilder.geometry(
                  for: annotationDraft.kind,
                  start: annotationDraft.start,
                  end: annotationDraft.current
              ) else {
            return []
        }
        return [AnalysisAnnotation(
            kind: annotationDraft.kind,
            geometry: geometry,
            style: annotationStyle
        )]
    }

    private func handleAnnotationDragChanged(
        _ value: DragGesture.Value,
        image: NSImage?,
        size: CGSize
    ) -> Bool {
        guard !annotationsAreReadOnly else { return false }
        if annotationTool == .select {
            guard let image,
                  let hit = paneInspectionGeometry(
                      containing: value.startLocation,
                      image: image,
                      containerSize: size
                  ),
                  let mapper = coordinateMapper(for: hit.pane) else { return false }
            let pane = hit.pane
            let geometry = hit.geometry
            let paneAnnotations = visibleAnnotations(for: pane)
            let paneSelectedIDs = selectedIDs(for: pane)

            if annotationEditSession == nil {
                if NSEvent.modifierFlags.contains(.shift) || NSEvent.modifierFlags.contains(.command) {
                    return true
                }
                let singleSelectedID = paneSelectedIDs.count == 1
                    ? paneSelectedIDs.first
                    : nil
                let dragStart = mapper.annotationPoint(
                    from: geometry.clampedNormalizedDisplayPoint(
                        fromViewPoint: value.startLocation
                    )
                )
                if let target = AnalysisAnnotationHitTester.editTarget(
                    at: value.startLocation,
                    selectedAnnotationID: singleSelectedID,
                    annotations: paneAnnotations,
                    geometry: geometry,
                    coordinateMapper: mapper,
                    zoomScale: zoomScale
                ), let original = paneAnnotations.first(where: {
                    $0.id == target.annotationID
                }) {
                    activeEditPane = pane
                    if case .move = target,
                       paneSelectedIDs.count > 1,
                       paneSelectedIDs.contains(original.id) {
                        let groupOriginals = paneAnnotations.filter {
                            paneSelectedIDs.contains($0.id)
                        }
                        if !groupOriginals.isEmpty {
                            annotationEditSession = AnalysisAnnotationEditSession(
                                pane: pane,
                                target: target,
                                originals: groupOriginals,
                                dragStart: dragStart,
                                updated: groupOriginals
                            )
                        }
                    } else {
                        setSelectedIDs([original.id], for: pane)
                        annotationEditSession = AnalysisAnnotationEditSession(
                            pane: pane,
                            target: target,
                            originals: [original],
                            dragStart: dragStart,
                            updated: [original]
                        )
                    }
                } else if paneSelectedIDs.count > 1 {
                    let groupOriginals = paneAnnotations.filter {
                        paneSelectedIDs.contains($0.id)
                    }
                    let unit = 1 / max(zoomScale, 1)
                    if let groupBounds = AnalysisAnnotationHitTester.groupBoundingRect(
                        for: groupOriginals,
                        geometry: geometry,
                        coordinateMapper: mapper,
                        unit: unit
                    ),
                    groupBounds.insetBy(dx: -6 * unit, dy: -6 * unit).contains(value.startLocation),
                    let primary = groupOriginals.first {
                        activeEditPane = pane
                        annotationEditSession = AnalysisAnnotationEditSession(
                            pane: pane,
                            target: .move(annotationID: primary.id),
                            originals: groupOriginals,
                            dragStart: dragStart,
                            updated: groupOriginals
                        )
                    } else {
                        return false
                    }
                } else {
                    return false
                }
            }

            guard var session = annotationEditSession,
                  let sessionMapper = coordinateMapper(for: session.pane) else { return false }
            let current = sessionMapper.annotationPoint(
                from: geometry.clampedNormalizedDisplayPoint(fromViewPoint: value.location)
            )
            switch session.target {
            case .move:
                if session.isGroupMove {
                    session.updated = AnalysisAnnotationGeometryEditor.movingAnnotations(
                        session.originals,
                        from: session.dragStart,
                        to: current
                    )
                } else {
                    session.updated = [AnalysisAnnotationGeometryEditor.movingAnnotation(
                        session.primaryOriginal,
                        from: session.dragStart,
                        to: current
                    )]
                }
            case .resize(_, let controlPoint):
                let resized = AnalysisAnnotationGeometryEditor.resizingAnnotation(
                    session.primaryOriginal,
                    controlPoint: controlPoint,
                    to: current
                ) ?? session.primaryOriginal
                session.updated = [resized]
            }
            annotationEditSession = session
            return true
        }

        // Allow grabbing the midpoint bend handle (or endpoint handles) of the just-drawn
        // arrow directly while still on the Arrow tool without switching to Select first.
        if annotationTool == .arrow, annotationDraft == nil {
            if let image,
               let hit = paneInspectionGeometry(
                   containing: value.startLocation,
                   image: image,
                   containerSize: size
               ),
               let mapper = coordinateMapper(for: hit.pane) {
                let pane = hit.pane
                let geometry = hit.geometry
                let paneSelectedIDs = selectedIDs(for: pane)
                let paneAnnotations = visibleAnnotations(for: pane)
                if annotationEditSession == nil,
                   paneSelectedIDs.count == 1,
                   let selectedAnnotationID = paneSelectedIDs.first,
                   let selectedArrow = paneAnnotations.first(where: {
                       $0.id == selectedAnnotationID && $0.kind == .arrow
                   }),
                   case .resize(let targetID, let controlPoint) = AnalysisAnnotationHitTester.editTarget(
                       at: value.startLocation,
                       selectedAnnotationID: selectedAnnotationID,
                       annotations: [selectedArrow],
                       geometry: geometry,
                       coordinateMapper: mapper,
                       zoomScale: zoomScale
                   ),
                   targetID == selectedArrow.id {
                    activeEditPane = pane
                    let dragStart = mapper.annotationPoint(
                        from: geometry.clampedNormalizedDisplayPoint(fromViewPoint: value.startLocation)
                    )
                    annotationEditSession = AnalysisAnnotationEditSession(
                        pane: pane,
                        target: .resize(annotationID: selectedArrow.id, controlPoint: controlPoint),
                        originals: [selectedArrow],
                        dragStart: dragStart,
                        updated: [selectedArrow]
                    )
                }

                if var session = annotationEditSession,
                   case .resize(_, let controlPoint) = session.target,
                   let sessionMapper = coordinateMapper(for: session.pane) {
                    let current = sessionMapper.annotationPoint(
                        from: geometry.clampedNormalizedDisplayPoint(fromViewPoint: value.location)
                    )
                    let resized = AnalysisAnnotationGeometryEditor.resizingAnnotation(
                        session.primaryOriginal,
                        controlPoint: controlPoint,
                        to: current
                    ) ?? session.primaryOriginal
                    session.updated = [resized]
                    annotationEditSession = session
                    return true
                }
            }
        }

        guard let kind = annotationTool.annotationKind else {
            return false
        }
        if kind == .polygon { return true }
        guard kind != .label, kind != .counter else { return true }
        guard let image,
              let hit = paneInspectionGeometry(
                  containing: value.startLocation,
                  image: image,
                  containerSize: size
              ),
              let mapper = coordinateMapper(for: hit.pane) else {
            return true
        }
        activeEditPane = hit.pane
        let start = annotationDraft?.start ?? mapper.annotationPoint(
            from: hit.geometry.clampedNormalizedDisplayPoint(fromViewPoint: value.startLocation)
        )
        let current = mapper.annotationPoint(
            from: hit.geometry.clampedNormalizedDisplayPoint(fromViewPoint: value.location)
        )
        annotationDraft = AnalysisAnnotationGestureDraft(
            kind: kind,
            start: start,
            current: current
        )
        return true
    }

    private func handleAnnotationDragEnded(
        _ value: DragGesture.Value,
        image: NSImage?,
        size: CGSize
    ) -> Bool {
        guard let image,
              let hit = paneInspectionGeometry(
                  containing: value.startLocation,
                  image: image,
                  containerSize: size
              ),
              let mapper = coordinateMapper(for: hit.pane) else {
            annotationDraft = nil
            return annotationTool != .select
        }
        let pane = hit.pane
        let geometry = hit.geometry
        let paneAnnotations = visibleAnnotations(for: pane)

        if annotationTool == .select {
            let dragDistance = hypot(
                value.location.x - value.startLocation.x,
                value.location.y - value.startLocation.y
            )
            let isAdditiveClick = dragDistance < 3 * viewPointUnit
                && (NSEvent.modifierFlags.contains(.shift) || NSEvent.modifierFlags.contains(.command))

            if let annotationEditSession {
                defer { self.annotationEditSession = nil }
                let sessionPane = annotationEditSession.pane
                if isAdditiveClick {
                    let hitID = AnalysisAnnotationHitTester.annotationID(
                        at: value.location,
                        annotations: visibleAnnotations(for: sessionPane),
                        geometry: geometry,
                        coordinateMapper: mapper,
                        zoomScale: zoomScale
                    )
                    if let hitID {
                        var updatedSelection = selectedIDs(for: sessionPane)
                        if updatedSelection.contains(hitID) {
                            updatedSelection.remove(hitID)
                        } else {
                            updatedSelection.insert(hitID)
                        }
                        setSelectedIDs(updatedSelection, for: sessionPane)
                    }
                    return true
                }
                if annotationEditSession.isGroupMove {
                    if annotationEditSession.updated != annotationEditSession.originals {
                        saveAnnotations(annotationEditSession.updated, actionName: "Move Annotations", for: sessionPane)
                    }
                } else {
                    setSelectedIDs([annotationEditSession.primaryOriginal.id], for: sessionPane)
                    if annotationEditSession.updated[0] != annotationEditSession.primaryOriginal {
                        saveAnnotation(annotationEditSession.updated[0], for: sessionPane)
                    }
                }
                return true
            }
            if allowsScopeSelection, dragDistance >= 3 * viewPointUnit {
                return false
            }
            let hitID = AnalysisAnnotationHitTester.annotationID(
                at: value.location,
                annotations: paneAnnotations,
                geometry: geometry,
                coordinateMapper: mapper,
                zoomScale: zoomScale
            )
            if isAdditiveClick {
                if let hitID {
                    var updatedSelection = selectedIDs(for: pane)
                    if updatedSelection.contains(hitID) {
                        updatedSelection.remove(hitID)
                    } else {
                        updatedSelection.insert(hitID)
                    }
                    setSelectedIDs(updatedSelection, for: pane)
                }
            } else {
                setSelectedIDs(hitID.map { [$0] } ?? [], for: pane)
            }
            return true
        }

        if let annotationEditSession {
            defer { self.annotationEditSession = nil }
            let sessionPane = annotationEditSession.pane
            setSelectedIDs([annotationEditSession.primaryOriginal.id], for: sessionPane)
            if annotationEditSession.updated[0] != annotationEditSession.primaryOriginal {
                saveAnnotation(annotationEditSession.updated[0], for: sessionPane)
            }
            return true
        }

        guard !annotationsAreReadOnly, let kind = annotationTool.annotationKind else {
            annotationDraft = nil
            return true
        }

        if kind == .polygon {
            if polygonDraftPoints.isEmpty {
                activeEditPane = pane
            } else if activeEditPane != pane {
                return true
            }
            let point = mapper.annotationPoint(
                from: geometry.clampedNormalizedDisplayPoint(fromViewPoint: value.location)
            )
            let viewPoint = geometry.viewPoint(
                fromNormalizedDisplay: mapper.displayPoint(from: point)
            )
            if polygonDraftPoints.count >= 3,
               let first = polygonDraftPoints.first {
                let firstViewPoint = geometry.viewPoint(
                    fromNormalizedDisplay: mapper.displayPoint(from: first)
                )
                if hypot(viewPoint.x - firstViewPoint.x, viewPoint.y - firstViewPoint.y)
                    <= 12 * viewPointUnit {
                    finishPolygonDraft()
                    return true
                }
            }
            if let last = polygonDraftPoints.last {
                let lastViewPoint = geometry.viewPoint(
                    fromNormalizedDisplay: mapper.displayPoint(from: last)
                )
                guard hypot(viewPoint.x - lastViewPoint.x, viewPoint.y - lastViewPoint.y)
                        > 3 * viewPointUnit else {
                    return true
                }
            }
            guard polygonDraftPoints.count < 1_000 else { return true }
            polygonDraftPoints.append(point)
            onPolygonDraftCountChanged(polygonDraftPoints.count)
            return true
        }

        if kind == .counter {
            // A click adds one marker. Ignore drags so accidental movement does
            // not add counts while the user is navigating a crowded image.
            guard hypot(
                value.location.x - value.startLocation.x,
                value.location.y - value.startLocation.y
            ) < 3 * viewPointUnit,
            let point = geometry.normalizedDisplayPoint(fromViewPoint: value.location) else {
                return true
            }
            let annotation = AnalysisAnnotation(
                kind: .counter,
                geometry: .anchor(mapper.annotationPoint(from: point)),
                style: annotationStyle
            )
            saveAnnotation(annotation, for: pane)
            // Leave the new marker unselected so choosing another color starts
            // a separate counter instead of recoloring the marker just placed.
            setSelectedIDs([], for: pane)
            return true
        }

        if kind == .label {
            activeEditPane = pane
            pendingLabelAnchor = mapper.annotationPoint(
                from: geometry.clampedNormalizedDisplayPoint(fromViewPoint: value.location)
            )
            labelText = ""
            isLabelPromptPresented = true
            return true
        }

        defer { annotationDraft = nil }
        guard let annotationDraft,
              hypot(
                  value.location.x - value.startLocation.x,
                  value.location.y - value.startLocation.y
              ) >= 3 * viewPointUnit,
              let completedGeometry = AnalysisAnnotationGeometryBuilder.geometry(
                  for: kind,
                  start: annotationDraft.start,
                  end: annotationDraft.current
              ) else {
            return true
        }
        let annotation = AnalysisAnnotation(
            kind: kind,
            geometry: completedGeometry,
            style: annotationStyle
        )
        saveAnnotation(annotation, for: activeEditPane)
        setSelectedIDs([annotation.id], for: activeEditPane)
        return true
    }

    private func finishPolygonDraft() {
        guard !annotationsAreReadOnly, polygonDraftPoints.count >= 3 else { return }
        let annotation = AnalysisAnnotation(
            kind: .polygon,
            geometry: .polygon(polygonDraftPoints),
            style: annotationStyle
        )
        guard (try? annotation.validate()) != nil else { return }
        saveAnnotation(annotation, for: activeEditPane)
        setSelectedIDs([annotation.id], for: activeEditPane)
        polygonDraftPoints.removeAll(keepingCapacity: false)
        onPolygonDraftCountChanged(0)
    }

    private func cancelPolygonDraft() {
        guard !polygonDraftPoints.isEmpty else { return }
        polygonDraftPoints.removeAll(keepingCapacity: false)
        onPolygonDraftCountChanged(0)
    }

    private func createPendingLabel() {
        defer {
            pendingLabelAnchor = nil
            labelText = ""
        }
        let text = labelText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !annotationsAreReadOnly,
              !text.isEmpty,
              let pendingLabelAnchor else { return }
        let annotation = AnalysisAnnotation(
            kind: .label,
            geometry: .anchor(pendingLabelAnchor),
            text: text,
            style: annotationStyle
        )
        saveAnnotation(annotation, for: activeEditPane)
        setSelectedIDs([annotation.id], for: activeEditPane)
    }
}

private struct ExternalComparisonHeader: Equatable {
    let url: URL
    let pixelWidth: Int
    let pixelHeight: Int
    let exifOrientation: Int
}

private struct PreviewIdentity: Hashable {
    let url: URL?
    let representation: AnalysisSourceRepresentation
    let pixelViewMode: AnalysisPixelViewMode
    let pixelChannel: AnalysisPixelChannel
    let levelSweepCenter: Int
    let isLevelSweepEditing: Bool
    let sourceOrientation: Int
    let renderToken: String?

    func matchesExceptLevelSweep(_ other: Self) -> Bool {
        url == other.url
            && representation == other.representation
            && pixelViewMode == other.pixelViewMode
            && pixelChannel == other.pixelChannel
            && sourceOrientation == other.sourceOrientation
            && renderToken == other.renderToken
    }
}

struct SourcePreviewIdentity: Hashable {
    let url: URL
    let representation: AnalysisSourceRepresentation
    let sourceOrientation: Int
    let renderToken: String?

    var derivedViewCacheIdentifier: String {
        [
            url.standardizedFileURL.path,
            representation.rawValue,
            String(sourceOrientation),
            renderToken ?? "source"
        ].joined(separator: "|")
    }
}

/// The 2,048 px source previews of the last few photos, so returning to a photo or opening the
/// prefetched next one shows it at once. A decode that only cancelled waiters (and no prefetch)
/// still want is cancelled, so rapid navigation does not pile up decodes.
@MainActor
final class AnalysisSourcePreviewCache {
    static let shared = AnalysisSourcePreviewCache()

    /// 2,048 px previews are 16–64 MB each depending on bit depth; keep the set small.
    private let capacity = 4
    private let screenMaxPixelSize: CGFloat = 2_048
    private var entries: [(identity: SourcePreviewIdentity, image: CGImage)] = []
    private var inFlight: [SourcePreviewIdentity: Decode] = [:]
    private var prefetchIdentity: SourcePreviewIdentity?
    /// This fixed-size cache sits outside the proportional budget; it still yields on memory
    /// pressure (alongside the other derived analysis rasters, at the warning tier).
    private var pressureRegistration: ImageMemoryCoordinator.Registration?

    private init() {
        pressureRegistration = ImageMemoryCoordinator.shared.registerPressureEviction(
            level: .warning
        ) { [weak self] in
            Task { @MainActor in self?.evictForMemoryPressure() }
        }
    }

    /// Memory pressure: drop cached previews and the speculative prefetch, but keep decodes a
    /// visible view is still waiting for.
    private func evictForMemoryPressure() {
        entries.removeAll()
        if let prefetch = prefetchIdentity {
            prefetchIdentity = nil
            cancelIfUnwanted(prefetch)
        }
    }

    /// Drops every cached preview and the prefetch (an Analysis workspace closed). The cache is
    /// shared by every window, so decodes another Analysis window is still waiting for keep
    /// running; only decodes nobody waits for are cancelled.
    func removeAll() {
        entries.removeAll()
        prefetchIdentity = nil
        for identity in Array(inFlight.keys) {
            cancelIfUnwanted(identity)
        }
    }

    private final class Decode {
        let task: Task<CGImage?, Never>
        var waiters = 0

        init(task: Task<CGImage?, Never>) {
            self.task = task
        }
    }

    /// The preview for `identity`, from the cache, an in-flight decode, or a new decode.
    func image(
        for identity: SourcePreviewIdentity,
        settings: CameraRawSettings?
    ) async -> CGImage? {
        if let cached = cachedImage(for: identity) { return cached }
        let decode = inFlight[identity] ?? startDecode(identity, settings: settings, priority: .userInitiated)
        decode.waiters += 1
        let image = await withTaskCancellationHandler {
            await decode.task.value
        } onCancel: {
            Task { @MainActor [weak self] in self?.releaseWaiter(of: identity, decode: decode) }
        }
        if !Task.isCancelled {
            decode.waiters -= 1
        }
        return image
    }

    /// Decodes the photo the user is likely to open next. A newer prefetch replaces this one.
    func prefetch(_ identity: SourcePreviewIdentity, settings: CameraRawSettings?) {
        let previous = prefetchIdentity
        prefetchIdentity = identity
        if let previous, previous != identity { cancelIfUnwanted(previous) }
        guard cachedImage(for: identity) == nil, inFlight[identity] == nil else { return }
        _ = startDecode(identity, settings: settings, priority: .utility)
    }

    private func cachedImage(for identity: SourcePreviewIdentity) -> CGImage? {
        guard let index = entries.firstIndex(where: { $0.identity == identity }) else { return nil }
        let entry = entries.remove(at: index)
        entries.append(entry)
        return entry.image
    }

    private func insert(_ image: CGImage, for identity: SourcePreviewIdentity) {
        entries.removeAll { $0.identity == identity }
        entries.append((identity, image))
        if entries.count > capacity {
            entries.removeFirst(entries.count - capacity)
        }
    }

    private func startDecode(
        _ identity: SourcePreviewIdentity,
        settings: CameraRawSettings?,
        priority: TaskPriority
    ) -> Decode {
        let screenMaxPixelSize = screenMaxPixelSize
        let task = Task(priority: priority) {
            await FullScreenImageCache.decodedEditedPreview(
                for: identity.url,
                settings: settings,
                orientation: identity.sourceOrientation,
                screenMaxPx: screenMaxPixelSize
            )
        }
        let decode = Decode(task: task)
        inFlight[identity] = decode
        Task { [weak self] in
            let image = await task.value
            guard let self else { return }
            if self.inFlight[identity] === decode { self.inFlight[identity] = nil }
            if self.prefetchIdentity == identity { self.prefetchIdentity = nil }
            if let image, !task.isCancelled { self.insert(image, for: identity) }
        }
        return decode
    }

    private func releaseWaiter(of identity: SourcePreviewIdentity, decode: Decode) {
        decode.waiters -= 1
        if inFlight[identity] === decode { cancelIfUnwanted(identity) }
    }

    private func cancelIfUnwanted(_ identity: SourcePreviewIdentity) {
        guard identity != prefetchIdentity,
              let decode = inFlight[identity],
              decode.waiters <= 0 else { return }
        decode.task.cancel()
        inFlight[identity] = nil
    }
}

/// The pointer position inside the source viewport, for the scroll and key monitors.
private final class AnalysisPointerLocation {
    var location: CGPoint?
    /// Refreshed on every render so long-lived monitors read the current annotations,
    /// read-only state, and comparison layout rather than the initial `onAppear` copy.
    var hitTestAnnotation: ((CGPoint) -> (pane: AnalysisComparisonPane, id: UUID)?)?
    var handleScrollEvent: ((NSEvent) -> NSEvent?)?
    var handleKeyEvent: ((NSEvent) -> NSEvent?)?
    var handleContextClick: ((NSEvent) -> NSEvent?)?
    var handleMiddleMouseEvent: ((NSEvent) -> NSEvent?)?
    var middleMousePanStartInWindow: CGPoint?
    /// The annotation under the pointer when the context menu was opened; the menu's
    /// actions act on it rather than on whatever happened to be selected.
    var contextMenuTarget: (pane: AnalysisComparisonPane, id: UUID)?

    func clearHandlers() {
        hitTestAnnotation = nil
        handleScrollEvent = nil
        handleKeyEvent = nil
        handleContextClick = nil
        handleMiddleMouseEvent = nil
        location = nil
        middleMousePanStartInWindow = nil
        contextMenuTarget = nil
    }
}

/// Reads the per-move sample so only this layer re-renders while the pointer moves.
private struct PixelInspectionCrosshairLayer: View {
    let inspection: AnalysisPixelInspectionState
    let geometries: [ImageInspectionGeometry]

    var body: some View {
        if let sample = inspection.sample {
            ForEach(Array(geometries.enumerated()), id: \.offset) { _, inspectionGeometry in
                PixelInspectionCrosshair(
                    position: inspectionGeometry.viewPoint(
                        fromNormalizedDisplay: sample.normalizedDisplayPoint
                    ),
                    imageRect: inspectionGeometry.imageRectInView
                )
            }
        }
    }
}

/// Paired dual loupe shown during Compare mode so the user sees 100% and 400% true-pixel
/// detail for both the primary side and the comparison side simultaneously.
private struct AnalysisComparisonLoupeLayer: View {
    let inspection: AnalysisPixelInspectionState
    let primaryTitle: String?
    let primarySourceImage: CGImage?
    let primaryIsUnavailable: Bool
    let primaryViewLabel: String
    let primaryIsBoundedPreview: Bool
    let comparisonTitle: String?
    let comparisonDisplayTransform: DisplayImageTransform?
    let comparisonSourceImage: CGImage?
    let comparisonIsUnavailable: Bool
    let comparisonViewLabel: String
    let comparisonIsBoundedPreview: Bool
    let representation: AnalysisSourceRepresentation
    let displaySize: CGFloat

    var body: some View {
        if let sample = inspection.sample {
            AnalysisComparisonLoupe(
                normalizedDisplayPoint: sample.normalizedDisplayPoint,
                primarySourcePixel: sample.sourcePixel,
                primaryTitle: primaryTitle,
                primarySourceImage: primarySourceImage,
                primaryIsUnavailable: primaryIsUnavailable,
                primaryViewLabel: primaryViewLabel,
                primaryIsBoundedPreview: primaryIsBoundedPreview,
                comparisonTitle: comparisonTitle,
                comparisonDisplayTransform: comparisonDisplayTransform,
                comparisonSourceImage: comparisonSourceImage,
                comparisonIsUnavailable: comparisonIsUnavailable,
                comparisonViewLabel: comparisonViewLabel,
                comparisonIsBoundedPreview: comparisonIsBoundedPreview,
                representation: representation,
                displaySize: displaySize
            )
        }
    }
}

/// Computes the magnification factor needed so a lower-resolution loupe source (such as a
/// 2048 px bounded forensic view like Noise Residual) displays the exact same spatial field
/// of view as its full-resolution comparison peer.
nonisolated enum AnalysisComparisonLoupeScale {
    static func matchedScale(sourceSize: CGSize?, peerSize: CGSize?) -> CGFloat {
        guard let sourceSize, let peerSize else { return 1 }
        let sourceLongest = max(sourceSize.width, sourceSize.height)
        let peerLongest = max(peerSize.width, peerSize.height)
        guard sourceLongest > 0, peerLongest > sourceLongest else { return 1 }
        return peerLongest / sourceLongest
    }
}

private struct AnalysisComparisonLoupe: View {
    let normalizedDisplayPoint: CGPoint
    let primarySourcePixel: SourcePixelCoordinate
    let primaryTitle: String?
    let primarySourceImage: CGImage?
    let primaryIsUnavailable: Bool
    let primaryViewLabel: String
    let primaryIsBoundedPreview: Bool
    let comparisonTitle: String?
    let comparisonDisplayTransform: DisplayImageTransform?
    let comparisonSourceImage: CGImage?
    let comparisonIsUnavailable: Bool
    let comparisonViewLabel: String
    let comparisonIsBoundedPreview: Bool
    let representation: AnalysisSourceRepresentation
    let displaySize: CGFloat

    @Environment(\.displayScale) private var displayScale

    private var pixelSize: Int {
        max(1, Int((displaySize * displayScale).rounded()))
    }

    private var primaryResolutionScale: CGFloat {
        AnalysisComparisonLoupeScale.matchedScale(
            sourceSize: primarySourceImage.map { CGSize(width: $0.width, height: $0.height) },
            peerSize: comparisonSourceImage.map { CGSize(width: $0.width, height: $0.height) }
        )
    }

    private var comparisonResolutionScale: CGFloat {
        AnalysisComparisonLoupeScale.matchedScale(
            sourceSize: comparisonSourceImage.map { CGSize(width: $0.width, height: $0.height) },
            peerSize: primarySourceImage.map { CGSize(width: $0.width, height: $0.height) }
        )
    }

    private var primaryCrop: ImageInspectionLoupeCrop? {
        primarySourceImage.flatMap {
            ImageInspectionLoupeCrop.make(
                from: $0,
                normalizedDisplayPoint: normalizedDisplayPoint,
                pixelSize: pixelSize
            )
        }
    }

    private var comparisonCrop: ImageInspectionLoupeCrop? {
        comparisonSourceImage.flatMap {
            ImageInspectionLoupeCrop.make(
                from: $0,
                normalizedDisplayPoint: normalizedDisplayPoint,
                pixelSize: pixelSize
            )
        }
    }

    private var comparisonPixelCoordinate: String {
        if let comparisonDisplayTransform {
            let sample = ImageInspectionSample(
                normalizedDisplayPoint: normalizedDisplayPoint,
                transform: comparisonDisplayTransform
            )
            return "x \(sample.sourcePixel.x), y \(sample.sourcePixel.y)"
        }
        guard let comparisonSourceImage else {
            return "–"
        }
        let maxX = max(0, comparisonSourceImage.width - 1)
        let maxY = max(0, comparisonSourceImage.height - 1)
        let px = min(maxX, max(0, Int((normalizedDisplayPoint.x * CGFloat(comparisonSourceImage.width)).rounded(.down))))
        let py = min(maxY, max(0, Int((normalizedDisplayPoint.y * CGFloat(comparisonSourceImage.height)).rounded(.down))))
        return "x \(px), y \(py)"
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            loupeColumn(
                title: primaryTitle ?? "Primary",
                viewLabel: primaryViewLabel,
                pixelCoords: "x \(primarySourcePixel.x), y \(primarySourcePixel.y)",
                crop: primaryCrop,
                isUnavailable: primaryIsUnavailable,
                isBoundedPreview: primaryIsBoundedPreview,
                resolutionScale: primaryResolutionScale
            )

            Divider()

            loupeColumn(
                title: comparisonTitle ?? "Comparison",
                viewLabel: comparisonViewLabel,
                pixelCoords: comparisonTitle != nil
                    ? comparisonPixelCoordinate
                    : "x \(primarySourcePixel.x), y \(primarySourcePixel.y)",
                crop: comparisonCrop,
                isUnavailable: comparisonIsUnavailable,
                isBoundedPreview: comparisonIsBoundedPreview,
                resolutionScale: comparisonResolutionScale
            )
        }
        .fixedSize()
        .padding(10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
        .overlay {
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(.primary.opacity(0.2), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.22), radius: 8, y: 3)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "Comparison loupe: \(primaryTitle ?? primaryViewLabel) vs \(comparisonTitle ?? comparisonViewLabel)"
        )
    }

    private func loupeColumn(
        title: String,
        viewLabel: String,
        pixelCoords: String,
        crop: ImageInspectionLoupeCrop?,
        isUnavailable: Bool,
        isBoundedPreview: Bool,
        resolutionScale: CGFloat
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(title)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    Text(pixelCoords)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Text(viewLabel)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(width: displaySize)

            loupeSquare(
                title: isBoundedPreview ? "100% preview" : "100%",
                crop: crop,
                isUnavailable: isUnavailable,
                magnification: 1 * resolutionScale
            )

            loupeSquare(
                title: isBoundedPreview ? "400% preview" : "400%",
                crop: crop,
                isUnavailable: isUnavailable,
                magnification: 4 * resolutionScale
            )
        }
    }

    private func loupeSquare(
        title: String,
        crop: ImageInspectionLoupeCrop?,
        isUnavailable: Bool,
        magnification: CGFloat
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)

            ZStack {
                Color.black.opacity(0.94)
                if let crop {
                    Image(decorative: crop.image, scale: displayScale, orientation: .up)
                        .interpolation(.none)
                        .scaleEffect(magnification)
                        .offset(magnifiedImageOffset(for: crop, magnification: magnification))

                    PixelInspectionLoupeReticle()
                        .position(reticlePosition(for: crop, magnification: magnification))
                } else if isUnavailable {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                } else {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                }
            }
            .frame(width: displaySize, height: displaySize)
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
    }

    private func magnifiedImageOffset(
        for crop: ImageInspectionLoupeCrop,
        magnification: CGFloat
    ) -> CGSize {
        guard magnification > 1 else { return .zero }
        let nativeCenter = CGPoint(
            x: CGFloat(crop.image.width) / displayScale / 2,
            y: CGFloat(crop.image.height) / displayScale / 2
        )
        let focus = CGPoint(
            x: crop.focusPointInCrop.x / displayScale,
            y: crop.focusPointInCrop.y / displayScale
        )
        return CGSize(
            width: (nativeCenter.x - focus.x) * magnification,
            height: (nativeCenter.y - focus.y) * magnification
        )
    }

    private func reticlePosition(
        for crop: ImageInspectionLoupeCrop,
        magnification: CGFloat
    ) -> CGPoint {
        let center = CGPoint(x: displaySize / 2, y: displaySize / 2)
        guard magnification == 1 else { return center }
        let nativeCenter = CGPoint(
            x: CGFloat(crop.image.width) / displayScale / 2,
            y: CGFloat(crop.image.height) / displayScale / 2
        )
        return CGPoint(
            x: center.x + crop.focusPointInCrop.x / displayScale - nativeCenter.x,
            y: center.y + crop.focusPointInCrop.y / displayScale - nativeCenter.y
        )
    }
}

/// Reads the per-move sample so only the loupe re-renders while the pointer moves.
private struct AnalysisTruePixelLoupeLayer: View {
    let inspection: AnalysisPixelInspectionState
    let sourceImage: CGImage?
    let isUnavailable: Bool
    let viewLabel: String
    let isBoundedPreview: Bool
    let representation: AnalysisSourceRepresentation
    let displaySize: CGFloat

    var body: some View {
        if let sample = inspection.sample {
            AnalysisTruePixelLoupe(
                sourceImage: sourceImage,
                isUnavailable: isUnavailable,
                viewLabel: viewLabel,
                isBoundedPreview: isBoundedPreview,
                normalizedDisplayPoint: sample.normalizedDisplayPoint,
                sourcePixel: sample.sourcePixel,
                representation: representation,
                displaySize: displaySize
            )
        }
    }
}

private struct AnalysisTruePixelLoupe: View {
    let sourceImage: CGImage?
    let isUnavailable: Bool
    let viewLabel: String
    let isBoundedPreview: Bool
    let normalizedDisplayPoint: CGPoint
    let sourcePixel: SourcePixelCoordinate
    let representation: AnalysisSourceRepresentation
    let displaySize: CGFloat

    @Environment(\.displayScale) private var displayScale

    private var pixelSize: Int {
        max(1, Int((displaySize * displayScale).rounded()))
    }

    private var crop: ImageInspectionLoupeCrop? {
        sourceImage.flatMap {
            ImageInspectionLoupeCrop.make(
                from: $0,
                normalizedDisplayPoint: normalizedDisplayPoint,
                pixelSize: pixelSize
            )
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Label(isBoundedPreview ? "Pixel view detail" : "True-pixel detail", systemImage: "magnifyingglass")
                    .font(.caption.weight(.semibold))
                Spacer(minLength: 8)
                Text("x \(sourcePixel.x), y \(sourcePixel.y)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            HStack(alignment: .top, spacing: 8) {
                loupePane(title: isBoundedPreview ? "100% preview" : "100%", magnification: 1)
                loupePane(title: isBoundedPreview ? "400% preview" : "400%", magnification: 4)
            }

            Text(viewLabel)
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
            Text(caption)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        // Bound the header Spacer to the two pixel panes instead of the entire viewport.
        .frame(width: displaySize * 2 + 8)
        .padding(10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
        .overlay {
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(.primary.opacity(0.2), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.22), radius: 8, y: 3)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "\(viewLabel) detail for source pixel x \(sourcePixel.x), y \(sourcePixel.y)"
        )
        .accessibilityValue(caption)
    }

    private func loupePane(title: String, magnification: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)

            ZStack {
                Color.black.opacity(0.94)
                if let crop {
                    Image(decorative: crop.image, scale: displayScale, orientation: .up)
                        .interpolation(.none)
                        .scaleEffect(magnification)
                        .offset(magnifiedImageOffset(for: crop, magnification: magnification))

                    PixelInspectionLoupeReticle()
                        .position(reticlePosition(for: crop, magnification: magnification))
                } else if isUnavailable {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                } else {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                }
            }
            .frame(width: displaySize, height: displaySize)
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
    }

    private func magnifiedImageOffset(
        for crop: ImageInspectionLoupeCrop,
        magnification: CGFloat
    ) -> CGSize {
        guard magnification > 1 else { return .zero }
        let nativeCenter = CGPoint(
            x: CGFloat(crop.image.width) / displayScale / 2,
            y: CGFloat(crop.image.height) / displayScale / 2
        )
        let focus = CGPoint(
            x: crop.focusPointInCrop.x / displayScale,
            y: crop.focusPointInCrop.y / displayScale
        )
        return CGSize(
            width: (nativeCenter.x - focus.x) * magnification,
            height: (nativeCenter.y - focus.y) * magnification
        )
    }

    private func reticlePosition(
        for crop: ImageInspectionLoupeCrop,
        magnification: CGFloat
    ) -> CGPoint {
        let center = CGPoint(x: displaySize / 2, y: displaySize / 2)
        guard magnification == 1 else { return center }
        let nativeCenter = CGPoint(
            x: CGFloat(crop.image.width) / displayScale / 2,
            y: CGFloat(crop.image.height) / displayScale / 2
        )
        return CGPoint(
            x: center.x + crop.focusPointInCrop.x / displayScale - nativeCenter.x,
            y: center.y + crop.focusPointInCrop.y / displayScale - nativeCenter.y
        )
    }

    private var caption: String {
        guard let crop else {
            if isUnavailable {
                return "Selected pixel view could not be loaded"
            }
            return "Loading \(viewLabel.lowercased()) pixels…"
        }
        return "\(Int(crop.pixelRect.width)) × \(Int(crop.pixelRect.height)) px · nearest-neighbor magnification"
    }
}

private struct PixelInspectionLoupeReticle: View {
    var body: some View {
        ZStack {
            Rectangle()
                .fill(.white.opacity(0.75))
                .frame(width: 0.75, height: 7)
            Rectangle()
                .fill(.white.opacity(0.75))
                .frame(width: 7, height: 0.75)
        }
        .frame(width: 9, height: 9)
        .shadow(color: .black.opacity(0.25), radius: 0.5)
    }
}

private struct PixelInspectionCrosshair: View {
    let position: CGPoint
    let imageRect: CGRect

    var body: some View {
        ZStack {
            Path { path in
                path.move(to: CGPoint(x: imageRect.minX, y: position.y))
                path.addLine(to: CGPoint(x: imageRect.maxX, y: position.y))
                path.move(to: CGPoint(x: position.x, y: imageRect.minY))
                path.addLine(to: CGPoint(x: position.x, y: imageRect.maxY))
            }
            .stroke(.black.opacity(0.75), lineWidth: 3)

            Path { path in
                path.move(to: CGPoint(x: imageRect.minX, y: position.y))
                path.addLine(to: CGPoint(x: imageRect.maxX, y: position.y))
                path.move(to: CGPoint(x: position.x, y: imageRect.minY))
                path.addLine(to: CGPoint(x: position.x, y: imageRect.maxY))
            }
            .stroke(.yellow, lineWidth: 1)

            Circle()
                .strokeBorder(.black.opacity(0.8), lineWidth: 3)
                .overlay {
                    Circle().strokeBorder(.yellow, lineWidth: 1)
                }
                .frame(width: 13, height: 13)
                .position(position)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct ScopeRegionOverlay: View {
    let rect: CGRect
    let isActive: Bool

    var body: some View {
        Rectangle()
            .fill(Color.accentColor.opacity(isActive ? 0.12 : 0.06))
            .overlay {
                Rectangle()
                    .strokeBorder(
                        Color.accentColor.opacity(isActive ? 1 : 0.55),
                        style: StrokeStyle(lineWidth: 2, dash: [7, 4])
                    )
            }
            .frame(width: rect.width, height: rect.height)
            .position(x: rect.midX, y: rect.midY)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// The pointer's pixel sample. Only the readout, crosshair and loupe layers read `sample`; the
/// source view reads just `hasSample`, which changes when the pointer enters or leaves the image.
@Observable
final class AnalysisPixelInspectionState {
    private(set) var sample: ImageInspectionSample?
    private(set) var hasSample = false

    func update(_ newSample: ImageInspectionSample?) {
        if sample != newSample { sample = newSample }
        let present = newSample != nil
        if hasSample != present { hasSample = present }
    }
}

struct PixelInspectionReadout: View {
    let inspection: AnalysisPixelInspectionState

    private var sample: ImageInspectionSample? { inspection.sample }

    var body: some View {
        Color.clear
            .frame(height: 18)
            .overlay(alignment: .leading) {
                HStack(spacing: 8) {
                    Image(systemName: "scope")
                        .accessibilityHidden(true)
                    if let sample {
                        Text("Source pixel x: \(sample.sourcePixel.x), y: \(sample.sourcePixel.y)")
                        .monospacedDigit()
                        .textSelection(.enabled)
                        if let rgba = sample.rgba16 {
                            Divider()
                                .frame(height: 14)
                            if sample.rgbaSource == .preview {
                                Text("Preview pixel")
                                    .foregroundStyle(.secondary)
                                    .help("Values come from the downsampled preview; turn on the Loupe or zoom in to read full-resolution values")
                            }
                            Text(
                                "sRGB 16-bit  R: \(rgba.red)  |  G: \(rgba.green)  |  "
                                    + "B: \(rgba.blue)  |  A: \(rgba.alpha)"
                            )
                            .monospacedDigit()
                            .textSelection(.enabled)
                            .help("Values are converted to 16-bit sRGB, so wide-gamut and HDR files read differently from their stored numbers")
                        }
                        Spacer()
                        Text(
                            String(
                                format: "Display %.2f%%, %.2f%%",
                                sample.normalizedDisplayPoint.x * 100,
                                sample.normalizedDisplayPoint.y * 100
                            )
                        )
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                    } else {
                        Text("Hover over the image to inspect its source-pixel position")
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                }
                .font(.caption)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
    }

    private var accessibilityLabel: String {
        guard let sample else {
            return "Pixel inspector. Hover over the image to inspect a source pixel."
        }
        if let rgba = sample.rgba16 {
            let origin = sample.rgbaSource == .preview ? "Preview pixel " : ""
            return "Source pixel x \(sample.sourcePixel.x), y \(sample.sourcePixel.y). "
                + "\(origin)16-bit sRGB red \(rgba.red), green \(rgba.green), "
                + "blue \(rgba.blue), alpha \(rgba.alpha)"
        }
        return "Source pixel x \(sample.sourcePixel.x), y \(sample.sourcePixel.y)"
    }
}

private enum SourcePixelSampler {
    static func rgba16(
        in image: CGImage,
        atDisplayPoint point: CGPoint
    ) -> SourcePixelRGBA16? {
        guard image.width > 0, image.height > 0 else { return nil }
        let x = min(image.width - 1, max(0, Int(point.x * CGFloat(image.width))))
        let displayY = min(image.height - 1, max(0, Int(point.y * CGFloat(image.height))))
        var components = [UInt16](repeating: 0, count: 4)
        let bitmapInfo = CGBitmapInfo.byteOrder16Little.rawValue
            | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let context = CGContext(
            data: &components,
            width: 1,
            height: 1,
            bitsPerComponent: 16,
            bytesPerRow: MemoryLayout<UInt16>.size * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: bitmapInfo
        ) else { return nil }
        context.interpolationQuality = .none
        // Crop first (CGImage cropping uses a top-left origin and shares pixel storage) so a
        // full-resolution source costs one pixel per hover rather than a full-image draw.
        if let pixel = image.cropping(to: CGRect(x: x, y: displayY, width: 1, height: 1)) {
            context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        } else {
            context.translateBy(x: -CGFloat(x), y: -CGFloat(image.height - 1 - displayY))
            context.draw(
                image,
                in: CGRect(x: 0, y: 0, width: image.width, height: image.height)
            )
        }

        let alpha = components[3]
        guard alpha > 0, alpha < UInt16.max else {
            return SourcePixelRGBA16(
                red: components[0],
                green: components[1],
                blue: components[2],
                alpha: alpha
            )
        }
        func unpremultiply(_ value: UInt16) -> UInt16 {
            UInt16(min(UInt32(UInt16.max), UInt32(value) * UInt32(UInt16.max) / UInt32(alpha)))
        }
        return SourcePixelRGBA16(
            red: unpremultiply(components[0]),
            green: unpremultiply(components[1]),
            blue: unpremultiply(components[2]),
            alpha: alpha
        )
    }
}

/// Window-scoped Escape handling for the Analysis workspace. Escape is left alone while a text
/// field is editing, a sheet, alert, or modal panel is up, or the workspace is hidden.
enum AnalysisCaseItemDeletion: Equatable {
    case note(UUID)
    case timedObservation(UUID)

    var title: String {
        switch self {
        case .note: "Delete this note?"
        case .timedObservation: "Delete this timed observation?"
        }
    }
}

struct AnalysisExportConfirmation {
    let title: String
    let url: URL
}

struct AnalysisEscapeKeyMonitor: NSViewRepresentable {
    let onEscape: () -> Bool

    func makeNSView(context: Context) -> MonitorView {
        MonitorView()
    }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.onEscape = onEscape
    }

    static func dismantleNSView(_ view: MonitorView, coordinator: ()) {
        view.removeMonitor()
    }

    final class MonitorView: NSView {
        var onEscape: (() -> Bool)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitor()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self,
                      event.keyCode == 53, !event.isARepeat,
                      let window = self.window,
                      event.window === window, window.isKeyWindow,
                      window.attachedSheet == nil, NSApp.modalWindow == nil,
                      !self.isHiddenOrHasHiddenAncestor,
                      !Self.isEditableTextResponder(window.firstResponder),
                      event.modifierFlags.isDisjoint(with: [.command, .control, .option, .shift]),
                      self.onEscape?() == true else {
                    return event
                }
                return nil
            }
        }

        private static func isEditableTextResponder(_ responder: NSResponder?) -> Bool {
            (responder as? NSText)?.isEditable == true
                || (responder as? NSTextField)?.isEditable == true
        }

        func removeMonitor() {
            guard let monitor else { return }
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }
}
