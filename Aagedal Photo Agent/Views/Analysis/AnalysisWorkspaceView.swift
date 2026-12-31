import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

private enum AnalysisLayersInspectorMode: String, CaseIterable {
    case list
    case closeUps

    var label: String {
        switch self {
        case .list: String(localized: "Layers")
        case .closeUps: String(localized: "Close-Ups")
        }
    }
}

private enum AnalysisPixelInspectorSection: String, CaseIterable {
    case evidence
    case scopes
    case layers
    case metadata

    var label: String {
        switch self {
        case .evidence: String(localized: "Evidence")
        case .scopes: String(localized: "Scopes")
        case .layers: String(localized: "Layers")
        case .metadata: String(localized: "Metadata")
        }
    }
}

struct AnalysisWorkspaceView: View {
    private static let metaContentSealCheckURL = URL(
        string: "https://www.meta.ai/identification/"
    )!
    private static let googleSynthIDCheckURL = URL(
        string: "https://synthid.com/"
    )!
    private static let imageWhispererURL = URL(
        string: "https://imagewhisperer.org/"
    )!

    @Bindable var model: AnalysisWorkspaceModel
    let folderImages: [ImageFile]
    let thumbnailService: ThumbnailService
    let onSelectImage: (ImageFile) -> Void
    /// The photo on screen changed (after any unsaved-changes prompt); the Browser follows it.
    var onShownImageChanged: (URL) -> Void = { _ in }
    let onOpenImportedProject: (URL) -> Void
    let onClose: () -> Void
    @State private var metadataNoteRequest: AnalysisMetadataNoteRequest?
    @State private var isVerificationToolsPresented = false
    @State private var selectedFindingID: String?
    @State private var isLoupeEnabled = true
    @AppStorage("analysisNearestNeighborScaling") private var useNearestNeighborScaling = true
    /// Hover sample, read only by the readout and the loupe/crosshair layers so pointer moves
    /// do not re-evaluate the whole workspace body.
    @State private var pixelInspection = AnalysisPixelInspectionState()
    @State private var displayedScopeImage: CGImage?
    @State private var selectedScopeRegion: CGRect?
    @State private var analysisDetachedScopeSource = AnalysisDetachedScopeSource()
    @State private var pixelViewMode: AnalysisPixelViewMode = .normal
    @State private var pixelChannel: AnalysisPixelChannel = .rgb
    /// Interactive wipe & level-sweep controls boxed out of `AnalysisWorkspaceView.body` so
    /// high-frequency drags only re-evaluate the compact slider bar and the preview canvas.
    @State private var pixelOverlayControls = AnalysisPixelOverlayControlsState()
    @State private var comparisonPixelMode: AnalysisPixelViewMode?
    @State private var comparisonPixelChannel: AnalysisPixelChannel = .rgb
    @State private var comparisonImageFile: ImageFile?
    @State private var pendingSwapComparisonImage: (targetPrimaryURL: URL, replacementComparison: ImageFile)?
    @State private var pixelComparisonLayout: ComparisonLayout = .sideBySide
    @State private var pixelInspectorSection: AnalysisPixelInspectorSection = .evidence
    @State private var layersInspectorMode: AnalysisLayersInspectorMode = .list
    @State private var photoAnnotationTool: AnalysisAnnotationTool = .select
    @State private var mapAnnotationTool: AnalysisAnnotationTool = .select
    @State private var annotationStyle = AnalysisAnnotationStyle.default
    @State private var selectedAnnotationIDs: Set<UUID> = []
    @State private var selectedComparisonAnnotationIDs: Set<UUID> = []
    @State private var selectedMapAnnotationID: UUID?
    @State private var activeMarkupSurface: AnalysisMarkupSurface = .photo
    @State private var calibrationEditorRequest: AnalysisCalibrationEditorRequest?
    @State private var annotationLabelEditorRequest: AnalysisAnnotationLabelEditorRequest?
    @State private var photoPolygonDraftCount = 0
    @State private var photoPolygonFinishRequestID = 0
    @State private var photoPolygonCancelRequestID = 0
    @State private var isTimestampEditorPresented = false
    @State private var isObservationEditorPresented = false
    @State private var mapDraftCoordinateCount = 0
    @State private var mapPrimaryActionRequestID = 0
    @State private var mapFinishShapeRequestID = 0
    @State private var mapCancelDraftRequestID = 0
    @State private var isReportOptionsPresented = false
    @State private var reportExportProgress: Double?
    @State private var reportExportError: String?
    @State private var reportExportTask: Task<Void, Never>?
    /// Notes and timed observations have no undo, so deleting one asks first.
    @State private var pendingCaseItemDeletion: AnalysisCaseItemDeletion?
    /// The Annotated Map JPEG asks before contacting OpenStreetMap, like the PDF sheet.
    @State private var isChoosingMapJPEGBasemap = false
    @State private var evidenceExportTask: Task<Void, Never>?
    @State private var reportExportRequestID: UUID?
    @State private var evidenceExportRequestID: UUID?
    @State private var projectArchiveTask: Task<Void, Never>?
    @State private var projectArchiveStatus: String?
    @State private var exportConfirmation: AnalysisExportConfirmation?
    @State private var copiedPhotoAnnotations: [AnalysisAnnotation] = []
    @State private var copiedAnnotationSourceName: String?
    @State private var annotationPasteError: String?

    var body: some View {
        workspaceWithStateObservers
        .sheet(item: $calibrationEditorRequest) { request in
            AnalysisCalibrationEditor(
                request: request,
                onSave: { calibration in
                    model.setPhotoMeasurementCalibration(
                        annotationID: request.annotationID,
                        calibration: calibration
                    )
                    calibrationEditorRequest = nil
                },
                onRemove: {
                    model.setPhotoMeasurementCalibration(
                        annotationID: request.annotationID,
                        calibration: nil
                    )
                    calibrationEditorRequest = nil
                },
                onCancel: { calibrationEditorRequest = nil }
            )
        }
        .sheet(isPresented: $isTimestampEditorPresented) {
            AnalysisTimestampEditor(
                onSave: { evidence in
                    model.setTimestampEvidence(evidence)
                    isTimestampEditorPresented = false
                },
                onCancel: { isTimestampEditorPresented = false }
            )
        }
        .sheet(item: $metadataNoteRequest) { request in
            AnalysisMetadataNoteEditor(
                request: request,
                onSave: { observation in
                    guard model.analysisCase?.id == request.caseID, !model.sourceChanged else { return }
                    model.setObservation(observation)
                    metadataNoteRequest = nil
                },
                onCancel: { metadataNoteRequest = nil }
            )
        }
        .sheet(isPresented: $isObservationEditorPresented) {
            AnalysisObservationEditor(
                onSave: { observation in
                    model.setObservation(observation)
                    isObservationEditorPresented = false
                },
                onCancel: { isObservationEditorPresented = false }
            )
        }
        .sheet(item: $annotationLabelEditorRequest) { request in
            AnalysisAnnotationLabelEditor(
                request: request,
                onSave: { label, note in
                    setSelectedAnnotationDetails(label: label, note: note)
                    annotationLabelEditorRequest = nil
                },
                onCancel: { annotationLabelEditorRequest = nil }
            )
        }
        .sheet(isPresented: $isReportOptionsPresented) {
            AnalysisReportExportSheet(
                hasSelectedEvidenceCrop: reportEvidenceCropRect != nil,
                regionAnnotationCount: model.annotations.filter { $0.isVisible && $0.isRegionShape }.count,
                onExport: { options in
                    isReportOptionsPresented = false
                    Task { @MainActor in
                        await Task.yield()
                        chooseReportDestinationAndExport(options: options)
                    }
                },
                onCancel: { isReportOptionsPresented = false }
            )
        }
        .alert(
            "Analysis Operation Failed",
            isPresented: Binding(
                get: { reportExportError != nil },
                set: { if !$0 { reportExportError = nil } }
            )
        ) {
            Button("OK") { reportExportError = nil }
        } message: {
            Text(reportExportError ?? String(localized: "The export could not be completed."))
        }
        .alert(
            exportConfirmation?.title ?? String(localized: "Exported"),
            isPresented: Binding(
                get: { exportConfirmation != nil },
                set: { if !$0 { exportConfirmation = nil } }
            ),
            presenting: exportConfirmation
        ) { confirmation in
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([confirmation.url])
                exportConfirmation = nil
            }
            Button("OK", role: .cancel) { exportConfirmation = nil }
        } message: { confirmation in
            Text("Saved “\(confirmation.url.lastPathComponent)”.")
        }
        .alert(
            "Analysis Changes Not Saved",
            isPresented: Binding(
                get: { model.pendingUnsavedChangesExit != nil },
                set: { if !$0 { model.dismissUnsavedChangesPrompt() } }
            ),
            presenting: model.pendingUnsavedChangesExit
        ) { exit in
            Button("Retry Save") { completeUnsavedChangesExit(exit, retryingSave: true) }
            Button("Discard Changes", role: .destructive) {
                completeUnsavedChangesExit(exit, retryingSave: false)
            }
            Button("Cancel", role: .cancel) {
                pendingSwapComparisonImage = nil
                model.cancelUnsavedChangesExit()
            }
        } message: { _ in
            Text("The latest case or map edits could not be saved. Retry the save before leaving this photo, or discard the unsaved edits.")
        }
        .confirmationDialog(
            pendingCaseItemDeletion?.title ?? "",
            isPresented: Binding(
                get: { pendingCaseItemDeletion != nil },
                set: { if !$0 { pendingCaseItemDeletion = nil } }
            ),
            presenting: pendingCaseItemDeletion
        ) { deletion in
            Button("Delete", role: .destructive) {
                switch deletion {
                case .note(let id): model.removeObservation(id: id)
                case .timedObservation(let id): model.removeTimestampEvidence(id: id)
                }
                pendingCaseItemDeletion = nil
            }
            Button("Cancel", role: .cancel) { pendingCaseItemDeletion = nil }
        } message: { _ in
            Text("This can't be undone.")
        }
        .confirmationDialog(
            "Map Background for the JPEG",
            isPresented: $isChoosingMapJPEGBasemap
        ) {
            Button("OpenStreetMap") {
                chooseAnnotatedMapDestinationAndExport(usesOpenStreetMap: true)
            }
            Button("Plain Grid") {
                chooseAnnotatedMapDestinationAndExport(usesOpenStreetMap: false)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("OpenStreetMap sends the visible map region as tile coordinates to OpenStreetMap. A plain grid keeps the export offline. Apple Maps imagery can't be embedded.")
        }
        .alert(
            "Cancel the Running Export?",
            isPresented: Binding(
                get: { model.isConfirmingExportCancellation },
                set: { if !$0 && model.isConfirmingExportCancellation { model.keepExportRunning() } }
            )
        ) {
            Button("Cancel Export and Close", role: .destructive) { cancelExportsAndClose() }
            Button("Keep Exporting", role: .cancel) { model.keepExportRunning() }
        } message: {
            Text("Leaving Image Analysis stops the export or project operation that is still running.")
        }
        .alert(
            "Annotations Could Not Be Pasted",
            isPresented: Binding(
                get: { annotationPasteError != nil },
                set: { if !$0 { annotationPasteError = nil } }
            )
        ) {
            Button("OK") { annotationPasteError = nil }
        } message: {
            Text(annotationPasteError ?? String(localized: "The annotations could not be pasted."))
        }
        .onChange(of: isExportRunning, initial: true) { _, running in
            model.isExportRunning = running
        }
        .onDisappear {
            DetachedScopeWindowManager.shared.closeAll(in: .analysisFullImage)
            DetachedScopeWindowManager.shared.closeAll(in: .analysisSelection)
            analysisDetachedScopeSource.clear()
            model.isExportRunning = false
            model.keepExportRunning()
            reportExportTask?.cancel()
            evidenceExportTask?.cancel()
            projectArchiveTask?.cancel()
            // Up to four 2,048 px RGBAh previews (~256 MB) are only useful inside Analysis.
            AnalysisSourcePreviewCache.shared.removeAll()
        }
    }

    private var workspaceWithStateObservers: some View {
        workspaceWithSourceObservers
        .onChange(of: photoAnnotationTool) {
            if photoAnnotationTool == .counter {
                pixelInspectorSection = .layers
            }
        }
        .onChange(of: selectedAnnotationIDs) {
            guard !selectedAnnotationIDs.isEmpty else { return }
            activeMarkupSurface = .photo
            selectedMapAnnotationID = nil
            if let singleID = singleSelectedAnnotationID,
               let annotation = model.annotations.first(where: { $0.id == singleID }) {
                annotationStyle = annotation.style
            }
        }
        .onChange(of: selectedMapAnnotationID) {
            guard selectedMapAnnotationID != nil,
                  let annotation = selectedMapAnnotation else { return }
            activeMarkupSurface = .map
            selectedAnnotationIDs = []
            annotationStyle = AnalysisAnnotationStyle(
                color: annotation.style.color,
                lineWidthPoints: annotation.style.lineWidthPoints,
                fillOpacity: annotation.style.fillOpacity
            )
        }
        .onChange(of: annotationStyle) {
            updateSelectedAnnotationStyle()
        }
        .onChange(of: model.annotations) {
            guard !selectedAnnotationIDs.isEmpty else { return }
            let validIDs = Set(model.annotations.map(\.id))
            let pruned = selectedAnnotationIDs.intersection(validIDs)
            if pruned != selectedAnnotationIDs {
                selectedAnnotationIDs = pruned
            }
            if let singleID = singleSelectedAnnotationID,
               let annotation = model.annotations.first(where: { $0.id == singleID }),
               annotationStyle != annotation.style {
                annotationStyle = annotation.style
            }
        }
    }

    private var workspaceWithSourceObservers: some View {
        workspaceContent
        .onChange(of: model.sourceURL) { oldURL, newURL in
            resetForSourceChange()
            prefetchNextPreview(leaving: oldURL, opening: newURL)
            if let newURL { onShownImageChanged(newURL) }
        }
        .task(id: comparisonImageFile?.url) {
            guard let comparisonImageFile else { return }
            await model.loadComparisonAnnotations(for: comparisonImageFile)
        }
        .onChange(of: model.analysisCase?.id) {
            metadataNoteRequest = nil
            selectedAnnotationIDs = []
            selectedMapAnnotationID = nil
        }
        .onChange(of: model.displayPreference) {
            pixelInspection.update(nil)
            displayedScopeImage = nil
            selectedScopeRegion = nil
            selectedAnnotationIDs = []
            selectedMapAnnotationID = nil
        }
        .onChange(of: displayedScopeImage.map(ObjectIdentifier.init), initial: true) {
            analysisDetachedScopeSource.update(
                fullImage: displayedScopeImage,
                selectedRegion: selectedScopeRegion
            )
        }
        .onChange(of: selectedScopeRegion) { _, newRegion in
            analysisDetachedScopeSource.update(
                fullImage: displayedScopeImage,
                selectedRegion: newRegion
            )
            if newRegion == nil {
                DetachedScopeWindowManager.shared.closeAll(in: .analysisSelection)
            }
        }
    }

    private var workspaceContent: some View {
        VStack(spacing: 0) {
            workspaceHeader
            Divider()

            if let warning = model.storagePortabilityWarning {
                storagePortabilityBanner(warning)
                Divider()
            }

            if model.sourceChanged {
                sourceChangedBanner
                Divider()
            }

            if let saveError = model.saveError {
                saveErrorBanner(saveError)
                Divider()
            }

            workspaceBody
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background {
            AnalysisEscapeKeyMonitor(onEscape: handleEscapeKey)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Image Analysis workspace")
        .accessibilityIdentifier("analysis.workspace")
    }

    /// Running PDF/JPEG exports captured their case, source, and annotations when they started,
    /// so selecting another photo must not abort them; only Cancel or closing the workspace does.
    private func resetForSourceChange() {
        pixelInspection.update(nil)
        displayedScopeImage = nil
        selectedScopeRegion = nil
        pixelViewMode = .normal
        pixelChannel = .rgb
        if let pending = pendingSwapComparisonImage {
            pendingSwapComparisonImage = nil
            if model.sourceURL?.standardizedFileURL == pending.targetPrimaryURL {
                comparisonImageFile = pending.replacementComparison
            }
        }
        if let comparisonImageFile,
           comparisonImageFile.url.standardizedFileURL == model.sourceURL?.standardizedFileURL {
            self.comparisonImageFile = nil
        }
        if comparisonImageFile == nil {
            comparisonPixelMode = nil
            comparisonPixelChannel = .rgb
            selectedComparisonAnnotationIDs = []
        }
        selectedAnnotationIDs = []
        selectedMapAnnotationID = nil
        mapDraftCoordinateCount = 0
        photoPolygonDraftCount = 0
        photoPolygonCancelRequestID += 1
    }

    /// Decodes the original preview of the next rail photo in the direction of travel, so
    /// stepping through the rail shows each photo at once. A later navigation replaces it.
    private func prefetchNextPreview(leaving oldURL: URL?, opening newURL: URL?) {
        guard let newURL,
              let newIndex = folderImages.firstIndex(where: { $0.url == newURL }) else { return }
        let oldIndex = oldURL.flatMap { old in folderImages.firstIndex { $0.url == old } }
        let step = (oldIndex.map { $0 > newIndex } ?? false) ? -1 : 1
        let nextIndex = newIndex + step
        guard folderImages.indices.contains(nextIndex) else { return }
        let next = folderImages[nextIndex]
        guard SupportedImageFormats.isSupported(url: next.url) else { return }
        // A newly opened photo shows its original until its case says otherwise.
        AnalysisSourcePreviewCache.shared.prefetch(
            SourcePreviewIdentity(
                url: next.url,
                representation: .original,
                sourceOrientation: next.exifOrientation,
                renderToken: nil
            ),
            settings: nil
        )
    }

    /// Escape cancels the narrowest active state first: an in-progress draft, then a
    /// non-select markup tool, then the annotation selection; with nothing left to cancel it
    /// closes the workspace (asking first after a failed save). Returns false while an export
    /// is running so the event continues normally.
    private func handleEscapeKey() -> Bool {
        if photoPolygonDraftCount > 0 {
            photoPolygonCancelRequestID += 1
            return true
        }
        let showsMapMarkup = model.workspaceMode == .osint
        if showsMapMarkup, mapDraftCoordinateCount > 0 {
            mapCancelDraftRequestID += 1
            return true
        }
        if photoAnnotationTool != .select {
            photoAnnotationTool = .select
            return true
        }
        if showsMapMarkup, mapAnnotationTool != .select {
            mapAnnotationTool = .select
            return true
        }
        if !selectedAnnotationIDs.isEmpty
            || !selectedComparisonAnnotationIDs.isEmpty
            || selectedMapAnnotationID != nil {
            selectedAnnotationIDs = []
            selectedComparisonAnnotationIDs = []
            selectedMapAnnotationID = nil
            return true
        }
        if selectedScopeRegion != nil {
            selectedScopeRegion = nil
            return true
        }
        // Closing cancels running exports, so Escape only closes an otherwise idle workspace.
        guard reportExportTask == nil, evidenceExportTask == nil, projectArchiveTask == nil else {
            return false
        }
        requestClose()
        return true
    }

    private var isExportRunning: Bool {
        reportExportTask != nil || evidenceExportTask != nil || projectArchiveTask != nil
    }

    private func requestClose() {
        guard !isExportRunning else {
            model.confirmExportCancellationBeforeClosing(then: nil)
            return
        }
        closeThroughUnsavedChangesGate()
    }

    private func closeThroughUnsavedChangesGate() {
        if model.requestClose() { onClose() }
    }

    private func cancelExportsAndClose() {
        let transition = model.takeExportCancellationClose()
        reportExportTask?.cancel()
        evidenceExportTask?.cancel()
        projectArchiveTask?.cancel()
        if let transition {
            model.requestClose(thenPerform: transition)
        } else {
            closeThroughUnsavedChangesGate()
        }
    }

    private func completeUnsavedChangesExit(
        _ exit: AnalysisUnsavedChangesExit,
        retryingSave: Bool
    ) {
        Task { @MainActor in
            let shouldClose = await model.completeUnsavedChangesExit(exit, retryingSave: retryingSave)
            if let pending = pendingSwapComparisonImage,
               model.sourceURL?.standardizedFileURL != pending.targetPrimaryURL {
                pendingSwapComparisonImage = nil
            }
            if shouldClose {
                onClose()
            }
        }
    }

    private func updateSelectedAnnotationStyle() {
        switch activeMarkupSurface {
        case .photo:
            guard !selectedAnnotationIDs.isEmpty else { return }
            if let singleID = singleSelectedAnnotationID {
                guard var annotation = model.annotations.first(where: { $0.id == singleID }),
                      annotation.style != annotationStyle else { return }
                annotation.style = annotationStyle
                model.setAnnotationStyle(annotation)
            } else {
                model.setAnnotationsStyle(ids: selectedAnnotationIDs, style: annotationStyle)
            }
        case .map:
            guard selectedMapAnnotationID != nil,
                  var annotation = selectedMapAnnotation else { return }
            let style = AnalysisMapAnnotationStyle(
                color: annotationStyle.color,
                lineWidthPoints: annotationStyle.lineWidthPoints,
                fillOpacity: annotationStyle.fillOpacity
            )
            guard annotation.style != style else { return }
            annotation.style = style
            model.setGlobalMapAnnotation(annotation)
        }
    }

    private var workspaceHeader: some View {
        HStack(spacing: 14) {
            Picker(
                "Analysis Mode",
                selection: Binding(
                    get: { model.workspaceMode },
                    set: { model.selectWorkspaceMode($0) }
                )
            ) {
                ForEach(AnalysisWorkspaceMode.allCases, id: \.self) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityLabel("Analysis Mode")
            .fixedSize(horizontal: true, vertical: false)
            .disabled(model.analysisCase == nil)

            if model.workspaceMode == .pixelAnalysis {
                Picker("Channel", selection: $pixelChannel) {
                    ForEach(AnalysisPixelChannel.allCases, id: \.self) { channel in
                        Text(channel.displayName).tag(channel)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .accessibilityLabel("Channel")
                .fixedSize()
                .disabled(model.analysisCase == nil || pixelViewMode == .alpha)
                .help("Analyze RGB or an individual channel; Alpha shows source coverage")

                Picker("View", selection: $pixelViewMode) {
                    ForEach(AnalysisPixelViewMode.analysisModes, id: \.self) { mode in
                        Text(mode.displayName)
                            .tag(mode)
                    }
                }
                .pickerStyle(.menu)
                .fixedSize()
                .disabled(model.analysisCase == nil)
                .help(
                    "Choose an alpha, edge, compression, noise, level sweep, or clone view"
                )
            }

            if model.workspaceMode == .pixelAnalysis {
                Toggle(isOn: Binding(
                    get: { comparisonPixelMode != nil },
                    set: { isEnabled in
                        if isEnabled {
                            comparisonPixelMode = .normal
                        } else {
                            comparisonPixelMode = nil
                            comparisonImageFile = nil
                            pendingSwapComparisonImage = nil
                            selectedComparisonAnnotationIDs = []
                        }
                    }
                )) {
                    Label("Compare", systemImage: "rectangle.split.2x1")
                }
                .toggleStyle(.button)
                .disabled(model.analysisCase == nil)
                .help("Compare two pixel view modes with linked zoom and pan")
            }

            Toggle(isOn: $useNearestNeighborScaling) {
                Label("Nearest", systemImage: "square.grid.3x3")
            }
            .toggleStyle(.button)
            .disabled(model.analysisCase == nil)
            .help(
                useNearestNeighborScaling
                    ? "Nearest-neighbor scaling is on (sharp individual pixels when zoomed). Click for smooth scaling."
                    : "Smooth scaling is on. Click for nearest-neighbor pixel scaling."
            )
            .accessibilityLabel("Nearest-neighbor scaling")
            .accessibilityValue(useNearestNeighborScaling ? "On" : "Off")

            Toggle(isOn: $isLoupeEnabled) {
                Label("Loupe", systemImage: "magnifyingglass")
            }
            .toggleStyle(.button)
            .help("Show or hide true-pixel detail (Z while the pointer is over the image)")
            .accessibilityHint("Press Z while pointing at the image to toggle the loupe")

            Spacer()

            externalVerificationLinks

            if evidenceExportTask != nil {
                backgroundJobIndicator(
                    String(localized: "Exporting JPEG…"),
                    cancelHelp: String(localized: "Cancel the annotated JPEG export")
                ) {
                    evidenceExportTask?.cancel()
                }
            }

            if let projectArchiveStatus {
                backgroundJobIndicator(
                    projectArchiveStatus,
                    cancelHelp: String(localized: "Cancel the Image Analysis Project operation")
                ) {
                    projectArchiveTask?.cancel()
                }
            }

            if let reportExportProgress {
                ProgressView(value: reportExportProgress)
                    .frame(width: 90)
                    .accessibilityLabel("Exporting analysis report")
                Button("Cancel", role: .cancel) {
                    reportExportTask?.cancel()
                }
                .buttonStyle(.borderless)
            } else {
                Menu {
                    Button("PDF Report…", systemImage: "doc.richtext") {
                        isReportOptionsPresented = true
                    }
                    .disabled(model.analysisCase == nil || model.sourceChanged)

                    Divider()

                    Button("Annotated Image (JPEG)…", systemImage: "photo") {
                        chooseAnnotatedImageDestinationAndExport()
                    }
                    .disabled(model.analysisCase == nil || model.sourceChanged || evidenceExportTask != nil)

                    Button(
                        model.mapState.viewport == nil
                            ? "Annotated Map (JPEG) — Show the OSINT Map First"
                            : "Annotated Map (JPEG)…",
                        systemImage: "map"
                    ) {
                        isChoosingMapJPEGBasemap = true
                    }
                    .disabled(model.mapState.viewport == nil || evidenceExportTask != nil)
                    .help(model.mapState.viewport == nil
                        ? "Show this photo's map in the OSINT tab once to choose the area to export"
                        : "Export the annotated OSINT map as a JPEG")

                    Divider()

                    Button("Image Analysis Project (.pint)…", systemImage: "archivebox") {
                        chooseProjectDestinationAndExport()
                    }
                    .disabled(model.sourceURL == nil || projectArchiveTask != nil)

                    Button("Import Image Analysis Project…", systemImage: "square.and.arrow.down") {
                        chooseProjectArchiveAndImport()
                    }
                    .disabled(projectArchiveTask != nil)
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                        .labelStyle(.iconOnly)
                }
                .fixedSize()
                .accessibilityLabel("Export")
                .help("Export evidence, or export and import a portable Image Analysis Project")
            }

            // Only photos with a Develop edit have a second version to choose.
            if model.hasDevelopedRepresentation {
                Picker(
                    "Version",
                    selection: Binding(
                        get: { model.displayPreference },
                        set: { model.selectDisplayPreference($0) }
                    )
                ) {
                    Text(AnalysisSourceRepresentation.original.displayName)
                        .tag(AnalysisSourceRepresentation.original)
                    Text(AnalysisSourceRepresentation.developed.displayName)
                        .tag(AnalysisSourceRepresentation.developed)
                }
                .pickerStyle(.menu)
                .fixedSize()
                .disabled(model.analysisCase == nil)
                .help("Choose which version is displayed; findings based on the source file remain tied to the original")
            }

            // Escape cancels the current draft, tool, or selection first and closes only when
            // nothing is left to cancel (see handleEscapeKey).
            Button("Close", action: requestClose)
                .help("Return to the browser workspace (Esc when nothing is selected or being drawn)")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    // Keep the rail outside loading and tab branches so navigation retains its scroll view.
    private var workspaceBody: some View {
        VStack(spacing: 0) {
            if model.workspaceMode == .osint {
                osintMarkupToolbar
                    .disabled(model.loadState != .ready)
                Divider()
            }
            HStack(spacing: 0) {
                imageRail
                Divider()
                workspaceDetail
            }
        }
    }

    @ViewBuilder
    private var workspaceDetail: some View {
        switch model.loadState {
        case .idle:
            // Reached when opened with no photo in the folder or when the open case was
            // invalidated (for example by a failed rename); offer clear actions instead of a spinner.
            ContentUnavailableView {
                Label("No Photo Selected", systemImage: "photo")
            } description: {
                Text(
                    folderImages.isEmpty
                        ? "Open a folder with photos in Organize, or import an Image Analysis Project (.pint)."
                        : "Choose a photo in the rail to analyze it, or close Image Analysis."
                )
            } actions: {
                if folderImages.isEmpty {
                    Button("Import Project…") {
                        chooseProjectArchiveAndImport()
                    }
                    .disabled(projectArchiveTask != nil)
                }
                Button("Close", action: requestClose)
            }

        case .failed(let message):
            ContentUnavailableView {
                Label("Analysis Case Unavailable", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Try Again") { model.retry() }
            }

        // One branch for loading and ready keeps the source preview mounted across photo
        // changes: it decodes while the case is resolved and keeps its decoded image. Only the
        // case-dependent panels show the loading placeholder and are rebuilt when ready.
        case .loading, .ready:
            if model.workspaceMode == .pixelAnalysis {
                pixelAnalysisBody
            } else {
                osintBody
            }
        }
    }

    private var isCaseReady: Bool { model.loadState == .ready }

    /// The preview decodes while the case loads. A photo with develop edits waits for its case,
    /// which decides between the original and developed version, so it never flashes the wrong one.
    private var previewSourceURL: URL? {
        guard isCaseReady || !model.hasDevelopedRepresentation else { return nil }
        return model.sourceURL
    }

    private var analysisLoadingPlaceholder: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text("Checking the file…")
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Checking the file")
    }

    private func backgroundJobIndicator(
        _ status: String,
        cancelHelp: String,
        cancel: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 6) {
            ProgressView()
                .controlSize(.small)
            Text(status)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize()
            Button("Cancel", role: .cancel, action: cancel)
                .buttonStyle(.borderless)
                .help(cancelHelp)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(status)
    }

    private var sourceChangedBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("The file has changed since this analysis")
                    .font(.headline)
                Text("This analysis stays with the earlier version of the file and is read-only. Start a new analysis to examine the file as it is now.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Start New Analysis") {
                model.createCaseForCurrentRevision()
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.orange.opacity(0.10))
        .accessibilityElement(children: .combine)
    }

    private func storagePortabilityBanner(_ warning: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "externaldrive.badge.exclamationmark")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Analysis stored on this Mac")
                    .font(.headline)
                Text(warning)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.orange.opacity(0.10))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("analysis.storage-portability-warning")
    }

    private func saveErrorBanner(_ message: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Analysis changes not saved")
                    .font(.headline)
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Discard Changes", role: .destructive) {
                model.discardFailedSaves()
            }
            .help("Forget the unsaved Analysis changes; nothing is written")
            Button("Retry Save") {
                model.retryFailedSave()
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.red.opacity(0.10))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("analysis.save-error")
    }

    /// Whether the photo under analysis has Anonymizer redactions (in-memory copy, or its
    /// sidecar defensively). Analysis exports embed the original pixels by forensic design.
    private func sourcePhotoRedacts(_ sourceURL: URL) -> Bool {
        if let image = folderImages.first(where: { $0.url == sourceURL }) {
            return RedactionPrivacyGuard.redactsIncludingSidecar(image)
        }
        return XMPSidecarService().loadDevelopSettings(for: sourceURL)?.hasActiveRedaction == true
    }

    private func chooseReportDestinationAndExport(options: AnalysisReportExportOptions) {
        guard let analysisCase = model.analysisCase,
              let sourceURL = model.sourceURL,
              reportExportTask == nil else { return }
        guard RedactionPrivacyPrompt.confirmAnalysisExport(
            containsRedactedPhoto: sourcePhotoRedacts(sourceURL)
        ) else { return }

        let panel = NSSavePanel()
        panel.title = String(localized: "Export Analysis Report")
        panel.prompt = String(localized: "Export")
        panel.allowedContentTypes = [.pdf]
        panel.canCreateDirectories = true
        let baseName = analysisCase.title.trimmingCharacters(in: .whitespacesAndNewlines)
        panel.nameFieldStringValue = "\(baseName.isEmpty ? "Analysis" : baseName) Report.pdf"
        guard panel.runModal() == .OK, let outputURL = panel.url else { return }

        let appVersion = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString"
        ) as? String ?? "unknown"
        let appBuild = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleVersion"
        ) as? String ?? "unknown"
        let evidenceCropRect = options.includeSelectedEvidenceCrop
            ? reportEvidenceCropRect
            : nil
        let folderMapAnnotations = model.globalMapAnnotations.map(\.annotation)
        let requestID = UUID()
        reportExportRequestID = requestID
        reportExportProgress = 0
        reportExportTask = Task { @MainActor in
            defer {
                if reportExportRequestID == requestID {
                    reportExportProgress = nil
                    reportExportTask = nil
                    reportExportRequestID = nil
                }
            }
            do {
                let snapshot = try await AnalysisReportSnapshot.capture(
                    from: analysisCase,
                    sourceURL: sourceURL,
                    appVersion: appVersion,
                    appBuild: appBuild,
                    originalDisplayEvidenceCrop: evidenceCropRect,
                    folderMapAnnotations: folderMapAnnotations
                )
                try Task.checkCancellation()
                reportExportProgress = 0.08
                let data = try await AnalysisPDFReportRenderer.makePDF(
                    snapshot: snapshot,
                    options: options,
                    progress: {
                        guard reportExportRequestID == requestID else { return }
                        reportExportProgress = 0.08 + $0 * 0.90
                    }
                )
                try Task.checkCancellation()
                let result = try await AnalysisExportFileService.shared.write(
                    data,
                    to: outputURL,
                    requestID: requestID
                )
                guard reportExportRequestID == requestID else { return }
                guard case .committed = result else { return }
                reportExportProgress = 1
                exportConfirmation = AnalysisExportConfirmation(
                    title: String(localized: "Analysis Report Exported"),
                    url: outputURL
                )
            } catch is CancellationError {
                return
            } catch AnalysisPDFReportError.cancelled {
                return
            } catch {
                guard reportExportRequestID == requestID else { return }
                reportExportError = error.localizedDescription.isEmpty
                    ? String(localized: "The report could not be exported.")
                    : error.localizedDescription
            }
        }
    }

    /// The scope selection is relative to the currently displayed representation. A true-pixel
    /// crop is offered only for the original representation, where every selected displayed pixel
    /// maps directly to one source pixel without a developed crop/straighten resample.
    private var reportEvidenceCropRect: CGRect? {
        guard model.displayPreference == .original,
              let selectedScopeRegion,
              let displayTransform = model.displayTransform,
              let annotationTransform = model.annotationTransform else {
            return nil
        }
        let sourceRect = displayTransform.sourceNormalizedRect(
            fromDisplayNormalized: selectedScopeRegion
        )
        let originalDisplayRect = annotationTransform.displayNormalizedRect(
            fromSourceNormalized: sourceRect
        ).standardized.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !originalDisplayRect.isNull,
              originalDisplayRect.width >= AnalysisScopeSelection.minimumNormalizedDimension,
              originalDisplayRect.height >= AnalysisScopeSelection.minimumNormalizedDimension else {
            return nil
        }
        return originalDisplayRect
    }

    private func chooseAnnotatedImageDestinationAndExport() {
        guard let analysisCase = model.analysisCase,
              let sourceURL = model.sourceURL,
              evidenceExportTask == nil else { return }
        guard RedactionPrivacyPrompt.confirmAnalysisExport(
            containsRedactedPhoto: sourcePhotoRedacts(sourceURL)
        ) else { return }
        guard let outputURL = chooseJPEGDestination(
            title: String(localized: "Export Annotated Image"),
            suggestedName: "\(analysisCase.title) Annotated.jpg"
        ) else { return }

        let requestID = UUID()
        evidenceExportRequestID = requestID
        evidenceExportTask = Task { @MainActor in
            defer {
                if evidenceExportRequestID == requestID {
                    evidenceExportTask = nil
                    evidenceExportRequestID = nil
                }
            }
            do {
                let data = try await AnalysisEvidenceJPEGRenderer.photoJPEG(
                    sourceURL: sourceURL,
                    annotations: analysisCase.annotations
                )
                try Task.checkCancellation()
                let result = try await AnalysisExportFileService.shared.write(
                    data,
                    to: outputURL,
                    requestID: requestID
                )
                if case .committed = result, evidenceExportRequestID == requestID {
                    exportConfirmation = AnalysisExportConfirmation(
                        title: String(localized: "Annotated Image Exported"),
                        url: outputURL
                    )
                }
            } catch is CancellationError {
                return
            } catch {
                guard evidenceExportRequestID == requestID else { return }
                reportExportError = error.localizedDescription.isEmpty
                    ? String(localized: "The annotated image could not be exported.")
                    : error.localizedDescription
            }
        }
    }

    private func chooseAnnotatedMapDestinationAndExport(usesOpenStreetMap: Bool) {
        guard let analysisCase = model.analysisCase,
              let evidence = AnalysisReportMapEvidence(
                  state: analysisCase.mapState,
                  folderMapAnnotations: model.globalMapAnnotations.map(\.annotation),
                  // The JPEG shows the Sun and shadow rays the map shows; an overlay that can't
                  // be computed is left out rather than blocking the export.
                  solarEvidence: (try? AnalysisReportSolarEvidence.capture(
                      from: analysisCase.mapState,
                      timestampEvidence: model.timestampEvidence
                  )) ?? nil,
                  capturedAt: Date()
              ), evidenceExportTask == nil else { return }
        guard let outputURL = chooseJPEGDestination(
            title: String(localized: "Export Annotated Map"),
            suggestedName: "\(analysisCase.title) Map.jpg"
        ) else { return }

        let requestID = UUID()
        evidenceExportRequestID = requestID
        evidenceExportTask = Task { @MainActor in
            defer {
                if evidenceExportRequestID == requestID {
                    evidenceExportTask = nil
                    evidenceExportRequestID = nil
                }
            }
            do {
                let data = try await AnalysisEvidenceJPEGRenderer.mapJPEG(
                    evidence: evidence,
                    usesOpenStreetMap: usesOpenStreetMap
                )
                try Task.checkCancellation()
                let result = try await AnalysisExportFileService.shared.write(
                    data,
                    to: outputURL,
                    requestID: requestID
                )
                if case .committed = result, evidenceExportRequestID == requestID {
                    exportConfirmation = AnalysisExportConfirmation(
                        title: String(localized: "Annotated Map Exported"),
                        url: outputURL
                    )
                }
            } catch is CancellationError {
                return
            } catch {
                guard evidenceExportRequestID == requestID else { return }
                reportExportError = error.localizedDescription.isEmpty
                    ? String(localized: "The annotated map could not be exported.")
                    : error.localizedDescription
            }
        }
    }

    private func chooseJPEGDestination(title: String, suggestedName: String) -> URL? {
        let panel = NSSavePanel()
        panel.title = title
        panel.prompt = String(localized: "Export")
        panel.allowedContentTypes = [.jpeg]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = suggestedName
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    private func chooseProjectDestinationAndExport() {
        guard let sourceURL = model.sourceURL, projectArchiveTask == nil else { return }
        // The project archive carries every photo in the folder as its original file.
        let folderRedacts = folderImages.contains { RedactionPrivacyGuard.knowledge(for: $0) == .redacts }
        guard RedactionPrivacyPrompt.confirmAnalysisExport(
            containsRedactedPhoto: folderRedacts || sourcePhotoRedacts(sourceURL)
        ) else { return }
        let sourceFolder = sourceURL.deletingLastPathComponent()
        let panel = NSSavePanel()
        panel.title = String(localized: "Export Image Analysis Project")
        panel.prompt = String(localized: "Export")
        panel.allowedContentTypes = [.photoIntelligenceProject]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "\(sourceFolder.lastPathComponent).pint"
        guard panel.runModal() == .OK, let destination = panel.url else { return }

        let appVersion = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString"
        ) as? String ?? "unknown"
        let appBuild = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleVersion"
        ) as? String ?? "unknown"
        projectArchiveStatus = String(localized: "Exporting project…")
        projectArchiveTask = Task { @MainActor in
            defer {
                projectArchiveTask = nil
                projectArchiveStatus = nil
            }
            do {
                // A failed save would leave stale case data on disk: retry it, and refuse to
                // export anything older than what the workspace shows.
                guard await model.savePendingChanges() else {
                    reportExportError = String(localized: "The project was not exported because the latest Analysis changes could not be saved. \(model.saveError ?? "")")
                    return
                }
                try Task.checkCancellation()
                // Read-only folders keep their cases and folder map in Application Support, so
                // export what the repository holds rather than only the folder's own files.
                let analysisDocuments = await model.persistedDocumentsForProjectExport()
                try Task.checkCancellation()
                _ = try await ImageAnalysisProjectArchive.export(
                    sourceFolderURL: sourceFolder,
                    imageURLs: folderImages.map(\.url),
                    title: sourceFolder.lastPathComponent,
                    destinationURL: destination,
                    appVersion: appVersion,
                    appBuild: appBuild,
                    analysisCases: analysisDocuments.cases,
                    folderMapDocument: analysisDocuments.folderMap
                )
                // The archive is committed; report it even if Cancel arrived during the final move.
                exportConfirmation = AnalysisExportConfirmation(
                    title: String(localized: "Image Analysis Project Exported"),
                    url: destination
                )
            } catch is CancellationError {
                return
            } catch {
                reportExportError = error.localizedDescription.isEmpty
                    ? String(localized: "The Image Analysis Project could not be exported.")
                    : error.localizedDescription
            }
        }
    }

    private func chooseProjectArchiveAndImport() {
        guard projectArchiveTask == nil else { return }
        let openPanel = NSOpenPanel()
        openPanel.title = String(localized: "Import Image Analysis Project")
        openPanel.prompt = String(localized: "Open")
        openPanel.allowedContentTypes = [.photoIntelligenceProject, .zip]
        openPanel.canChooseFiles = true
        openPanel.canChooseDirectories = false
        openPanel.allowsMultipleSelection = false
        guard openPanel.runModal() == .OK, let archiveURL = openPanel.url else { return }

        projectArchiveStatus = String(localized: "Reading project…")
        projectArchiveTask = Task { @MainActor in
            defer {
                projectArchiveTask = nil
                projectArchiveStatus = nil
            }
            do {
                let preview = try await ImageAnalysisProjectArchive.inspect(archiveURL)
                try Task.checkCancellation()
                projectArchiveStatus = nil

                let savePanel = NSSavePanel()
                savePanel.title = String(localized: "Choose Imported Project Folder")
                savePanel.prompt = String(localized: "Import")
                savePanel.canCreateDirectories = true
                savePanel.allowedContentTypes = [.folder]
                savePanel.nameFieldStringValue = sanitizedProjectFolderName(preview.title)
                guard savePanel.runModal() == .OK, let destination = savePanel.url else { return }

                projectArchiveStatus = String(localized: "Importing project…")
                _ = try await ImageAnalysisProjectArchive.importProject(
                    from: archiveURL,
                    to: destination
                )
                // The project is installed; open it even if Cancel arrived during the final move.
                // The import is over, so leaving Analysis must not ask to cancel it.
                projectArchiveTask = nil
                projectArchiveStatus = nil
                model.isExportRunning = isExportRunning
                onOpenImportedProject(destination)
            } catch is CancellationError {
                return
            } catch {
                reportExportError = error.localizedDescription.isEmpty
                    ? String(localized: "The Image Analysis Project could not be imported.")
                    : error.localizedDescription
            }
        }
    }

    private func sanitizedProjectFolderName(_ proposedName: String) -> String {
        let invalid = CharacterSet(charactersIn: "/:")
        let components = proposedName.components(separatedBy: invalid)
        let cleaned = components.joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Imported Photo Intelligence Project" : cleaned
    }

    private var imageRail: some View {
        AnalysisImageRail(
            images: folderImages,
            selectedURL: model.sourceURL,
            comparisonURL: comparisonPixelMode != nil ? comparisonImageFile?.url : nil,
            thumbnailService: thumbnailService,
            copiedAnnotationCount: copiedPhotoAnnotations.count,
            copiedAnnotationSourceName: copiedAnnotationSourceName,
            annotationCount: { model.photoAnnotations(for: $0).count },
            canPasteAnnotations: { image in
                // The open photo's case isn't known until it loads; pasting earlier would
                // write a second case for it behind the loading one.
                image.url != model.sourceURL
                    || (model.loadState == .ready && !model.sourceChanged)
            },
            onSelect: onSelectImage,
            onCompareWith: { image in
                guard image.url != model.sourceURL else { return }
                if comparisonPixelMode == nil {
                    comparisonPixelMode = .normal
                }
                comparisonImageFile = image
            },
            onCopyAnnotations: copyAnnotations,
            onPasteAnnotations: pasteAnnotations
        )
        .frame(width: 76)
    }

    private var pixelAnalysisBody: some View {
        HSplitView {
            sourcePreview(showMarkupToolbar: true)
                .frame(minWidth: 520, minHeight: 360)
                .layoutPriority(1)

            Group {
                if isCaseReady {
                    pixelAnalysisInspector
                } else {
                    analysisLoadingPlaceholder
                }
            }
            .frame(minWidth: 350, idealWidth: 410, maxWidth: .infinity)
        }
    }

    private var pixelAnalysisInspector: some View {
        VStack(spacing: 0) {
            Picker("Pixel Analysis Inspector", selection: $pixelInspectorSection) {
                ForEach(AnalysisPixelInspectorSection.allCases, id: \.self) { section in
                    Text(section.label).tag(section)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(10)

            Divider()

            switch pixelInspectorSection {
            case .evidence:
                VSplitView {
                    caseSidebar
                        .frame(minHeight: 190, idealHeight: 300)
                    analysisDetail
                        .frame(minHeight: 210, idealHeight: 340)
                }
            case .metadata:
                sourceFactsDetail
            case .scopes:
                AnalysisScopeWorkspace(
                    sourceImage: displayedScopeImage,
                    selectedRegion: $selectedScopeRegion,
                    detachedSource: analysisDetachedScopeSource
                )
                .frame(minHeight: 300)
            case .layers:
                let regionCount = model.annotations.filter(\.isRegionShape).count
                VStack(alignment: .leading, spacing: 10) {
                    Picker("Layers View", selection: $layersInspectorMode) {
                        Text("Layers").tag(AnalysisLayersInspectorMode.list)
                        Text(regionCount > 0 ? "Close-Ups (\(regionCount))" : "Close-Ups")
                            .tag(AnalysisLayersInspectorMode.closeUps)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .accessibilityLabel("Layers View Mode")

                    switch layersInspectorMode {
                    case .list:
                        AnalysisCounterEvidenceView(annotations: model.annotations)
                        AnalysisAnnotationList(
                            annotations: model.annotations,
                            selectedAnnotationIDs: $selectedAnnotationIDs,
                            isReadOnly: model.sourceChanged,
                            onSetVisible: model.setPhotoAnnotationVisible,
                            onSetAllVisible: model.setAllPhotoAnnotationsVisible,
                            onSetGroupVisible: { model.setPhotoAnnotationsVisible(ids: $0, isVisible: $1) },
                            onEdit: presentPhotoAnnotationEditor,
                            onDelete: { ids in
                                model.removeAnnotations(ids: ids)
                                selectedAnnotationIDs.subtract(ids)
                            },
                            expandsToFill: true
                        )
                        // Layer filters belong to the photo they were set on.
                        .id(model.sourceURL)

                    case .closeUps:
                        AnalysisRegionCloseUpsView(
                            annotations: model.annotations,
                            sourceURL: model.sourceURL,
                            displayedImage: displayedScopeImage,
                            representation: model.displayPreference,
                            pixelViewMode: pixelViewMode,
                            pixelChannel: pixelChannel,
                            displayTransform: model.displayTransform,
                            annotationTransform: model.annotationTransform,
                            useNearestNeighborScaling: useNearestNeighborScaling,
                            selectedAnnotationIDs: $selectedAnnotationIDs,
                            isReadOnly: model.sourceChanged,
                            onSetVisible: model.setPhotoAnnotationVisible,
                            onEdit: presentPhotoAnnotationEditor
                        )
                    }
                }
                .padding(14)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Pixel Analysis inspector")
    }

    private var osintBody: some View {
        HSplitView {
            VSplitView {
                sourcePreview(showMarkupToolbar: false)
                    .frame(minHeight: 260)

                if isCaseReady {
                    AnalysisTimelineView(
                        evidence: model.timestampEvidence,
                        observations: model.observations,
                        conflicts: model.timestampConflicts,
                        isReadOnly: model.sourceChanged,
                        onAddTimed: { isTimestampEditorPresented = true },
                        onAddNote: { isObservationEditorPresented = true },
                        onDeleteTimestamp: { pendingCaseItemDeletion = .timedObservation($0) },
                        onDeleteObservation: { pendingCaseItemDeletion = .note($0) }
                    )
                    .frame(minHeight: 170, idealHeight: 280)
                } else {
                    analysisLoadingPlaceholder
                        .frame(minHeight: 170, idealHeight: 280)
                }
            }
            .frame(minWidth: 400, idealWidth: 620, maxWidth: 760)

            if isCaseReady {
                VSplitView {
                    AnalysisMapEvidenceView(
                        mapState: model.mapState,
                        embeddedLocation: model.embeddedLocation,
                        photoAnnotationToLocate: selectedPhotoAnnotation,
                        currentSourceURL: model.sourceURL,
                        folderAnnotations: model.workingFolderMapAnnotations,
                        globalAnnotations: model.globalMapAnnotations,
                        isReadOnly: model.sourceChanged,
                        onSetStyle: model.setMapStyle,
                        onSetTrafficVisible: model.setMapTrafficVisible,
                        onSet3DContentVisible: model.setMap3DContentVisible,
                        onSetViewport: model.setMapViewport,
                        onSetInvestigationLocation: { model.setInvestigationLocation($0) },
                        caseID: model.analysisCase?.id,
                        onSetLookedUpInvestigationLocation: {
                            model.setInvestigationLocation($0, requestedForCaseID: $1)
                        },
                        onApplyReverseGeocodedPlaceName: {
                            model.applyReverseGeocodedPlaceName($0, at: $1, requestedForCaseID: $2)
                        },
                        timestampEvidence: model.timestampEvidence,
                        onSetSolarOverlay: model.setSolarOverlay,
                        onClearSolarOverlay: model.clearSolarOverlay,
                        onSetAnnotation: model.setGlobalMapAnnotation,
                        onSetLocalAnnotation: model.setMapAnnotation,
                        onDeleteAnnotation: model.removeGlobalMapAnnotation,
                        annotationTool: $mapAnnotationTool,
                        sharedAnnotationStyle: $annotationStyle,
                        selectedAnnotationID: $selectedMapAnnotationID,
                        primaryActionRequestID: mapPrimaryActionRequestID,
                        finishShapeRequestID: mapFinishShapeRequestID,
                        cancelDraftRequestID: mapCancelDraftRequestID,
                        onDraftCountChanged: { mapDraftCoordinateCount = $0 }
                    )
                    .frame(minWidth: 520, maxWidth: .infinity, minHeight: 340, maxHeight: .infinity)

                    AnalysisMapLayersView(
                        globalAnnotations: model.globalMapAnnotations,
                        photoAnnotations: model.annotations,
                        folderAnnotations: model.workingFolderMapAnnotations,
                        currentCaseID: model.analysisCase?.id,
                        selectedPhotoAnnotationIDs: $selectedAnnotationIDs,
                        selectedAnnotationID: $selectedMapAnnotationID,
                        isReadOnly: model.sourceChanged,
                        onSetPhotoVisible: model.setPhotoAnnotationVisible,
                        onSetAllPhotosVisible: model.setAllPhotoAnnotationsVisible,
                        onSetPhotoGroupVisible: { model.setPhotoAnnotationsVisible(ids: $0, isVisible: $1) },
                        onEditPhotoAnnotation: presentPhotoAnnotationEditor,
                        onDeletePhotoAnnotations: { ids in
                            model.removeAnnotations(ids: ids)
                            selectedAnnotationIDs.subtract(ids)
                        },
                        onSetGlobalVisible: model.setGlobalMapAnnotationVisible,
                        onSetAllGlobalsVisible: model.setAllGlobalMapAnnotationsVisible,
                        onEditGlobalAnnotation: presentMapAnnotationEditor,
                        onDeleteGlobalAnnotation: model.removeGlobalMapAnnotation,
                        onSetGlobalPhotoAnnotationLink: model.setGlobalMapAnnotationPhotoLink
                    )
                    // Layer filters belong to the photo they were set on.
                    .id(model.sourceURL)
                    .frame(minHeight: 160, idealHeight: 360, maxHeight: .infinity)
                }
                .frame(minWidth: 520, maxWidth: .infinity)
            } else {
                analysisLoadingPlaceholder
                    .frame(minWidth: 520, maxWidth: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: photoAnnotationTool) {
            activeMarkupSurface = .photo
        }
        .onChange(of: mapAnnotationTool) {
            activeMarkupSurface = .map
        }
    }

    private func copyAnnotations(from image: ImageFile) {
        copiedPhotoAnnotations = model.photoAnnotations(for: image)
        copiedAnnotationSourceName = image.filename
    }

    private func pasteAnnotations(to image: ImageFile) {
        let annotations = copiedPhotoAnnotations
        guard !annotations.isEmpty else { return }
        Task { @MainActor in
            do {
                try await model.pastePhotoAnnotations(annotations, to: image)
            } catch {
                annotationPasteError = error.localizedDescription.isEmpty
                    ? String(localized: "The annotations could not be pasted to \(image.filename).")
                    : error.localizedDescription
            }
        }
    }

    private var osintMarkupToolbar: some View {
        AnalysisAnnotationToolbar(
            tool: $photoAnnotationTool,
            style: $annotationStyle,
            selectedAnnotationID: activeMarkupSurface == .photo
                ? selectedAnnotationIDs.first
                : selectedMapAnnotationID,
            isReadOnly: model.sourceChanged,
            canUndo: activeMarkupSurface == .photo
                ? model.canUndoPhotoAnnotation
                : model.canUndoGlobalMapAnnotation,
            canRedo: activeMarkupSurface == .photo
                ? model.canRedoPhotoAnnotation
                : model.canRedoGlobalMapAnnotation,
            undoActionName: activeMarkupSurface == .photo
                ? model.photoAnnotationUndoActionName
                : model.globalMapAnnotationUndoActionName,
            redoActionName: activeMarkupSurface == .photo
                ? model.photoAnnotationRedoActionName
                : model.globalMapAnnotationRedoActionName,
            onUndo: activeMarkupSurface == .photo
                ? model.undoPhotoAnnotation
                : model.undoGlobalMapAnnotation,
            onRedo: activeMarkupSurface == .photo
                ? model.redoPhotoAnnotation
                : model.redoGlobalMapAnnotation,
            canCalibrate: activeMarkupSurface == .photo && selectedDistanceAnnotation != nil,
            selectedIsCalibration: selectedDistanceAnnotation?.measurementCalibration != nil,
            onCalibrate: presentCalibrationEditor,
            onDelete: deleteActiveAnnotation,
            tools: AnalysisAnnotationTool.photoTools,
            contextLabel: String(localized: "Photo", comment: "Annotation toolbar context: the photo surface"),
            secondaryTool: $mapAnnotationTool,
            secondaryTools: AnalysisAnnotationTool.mapTools,
            secondaryContextLabel: String(localized: "Map", comment: "Annotation toolbar context: the map surface"),
            canEditLabel: activeSelectedAnnotationID != nil,
            selectedHasLabel: activeSelectedAnnotationHasDetails,
            showsLabelActionTitle: true,
            photoFinishActionTitle: photoPolygonDraftCount >= 3 ? String(localized: "Finish Polygon") : nil,
            photoDraftIsActive: photoPolygonDraftCount > 0,
            onPhotoFinishAction: { photoPolygonFinishRequestID += 1 },
            onCancelPhotoDraft: { photoPolygonCancelRequestID += 1 },
            mapActionTitle: mapToolbarActionTitle,
            mapFinishActionTitle: mapToolbarFinishActionTitle,
            mapDraftIsActive: mapDraftCoordinateCount > 0,
            onMapAction: { mapPrimaryActionRequestID += 1 },
            onMapFinishAction: { mapFinishShapeRequestID += 1 },
            onCancelMapDraft: { mapCancelDraftRequestID += 1 },
            onEditLabel: presentAnnotationLabelEditor
        )
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var mapToolbarActionTitle: String? {
        switch mapAnnotationTool {
        case .select, .hand: nil
        case .marker: String(localized: "Add Marker")
        case .line: mapDraftCoordinateCount == 0 ? String(localized: "Set Start") : String(localized: "Set End")
        case .distance: mapDraftCoordinateCount == 0 ? String(localized: "Set Start") : String(localized: "Set End")
        case .shape: String(localized: "Add Vertex")
        case .label: String(localized: "Add Label")
        case .arrow, .rectangle, .ellipse, .counter: nil
        }
    }

    private var mapToolbarFinishActionTitle: String? {
        mapAnnotationTool == .shape && mapDraftCoordinateCount >= 3 ? String(localized: "Finish Shape") : nil
    }

    private var caseSidebar: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("CASE")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            if let analysisCase = model.analysisCase {
                VStack(alignment: .leading, spacing: 5) {
                    Text(analysisCase.title)
                        .font(.headline)
                        .lineLimit(2)
                }

                Divider()

                Button {
                    selectedFindingID = nil
                    if model.workspaceMode == .pixelAnalysis { pixelInspectorSection = .metadata }
                } label: {
                    HStack {
                        Label("Source Facts", systemImage: "checkmark.shield")
                        Spacer()
                        analyzerStatusAccessory
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.vertical, 4)
                .accessibilityLabel(sourceFactsAccessibilityLabel)

                if sourceFactsFoundNothing {
                    Text("No indicator was detected by the enabled analyzers.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !model.findings.isEmpty {
                    Text("FINDINGS")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.top, 6)

                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            ForEach(model.findings) { finding in
                                Button {
                                    selectedFindingID = finding.id
                                } label: {
                                    HStack(alignment: .top, spacing: 7) {
                                        Image(systemName: severityIcon(finding.severity))
                                            .foregroundStyle(severityColor(finding.severity))
                                            .frame(width: 14)
                                        Text(finding.title)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.leading)
                                        Spacer(minLength: 0)
                                        let linkedCount = model.annotations.count(where: {
                                            $0.findingIDs.contains(finding.id)
                                        })
                                        if linkedCount > 0 {
                                            Label("\(linkedCount)", systemImage: "link")
                                                .font(.caption2.monospacedDigit())
                                                .foregroundStyle(.secondary)
                                                .labelStyle(.titleAndIcon)
                                                .accessibilityLabel(
                                                    linkedCount == 1
                                                        ? String(localized: "1 linked annotation")
                                                        : String(localized: "\(linkedCount) linked annotations")
                                                )
                                        }
                                    }
                                    .contentShape(Rectangle())
                                    .padding(.vertical, 4)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(
                                    "\(finding.severity.rawValue) finding: \(finding.title)"
                                )
                            }
                        }
                    }
                    .frame(maxHeight: 260)
                }

                AnalysisCounterEvidenceView(annotations: model.annotations)

                if !model.annotations.isEmpty {
                    Button("Manage Annotation Layers…") { pixelInspectorSection = .layers }
                        .font(.caption)
                }

                Divider()

                AnalysisCaseNotesView(
                    observations: model.observations,
                    isReadOnly: model.sourceChanged,
                    onAdd: { isObservationEditorPresented = true },
                    onDelete: { pendingCaseItemDeletion = .note($0) }
                )
            }
            Spacer()
        }
        .padding(14)
    }

    private var externalVerificationLinks: some View {
        Button {
            isVerificationToolsPresented = true
        } label: {
            Image(systemName: "checkmark.shield")
        }
        .accessibilityLabel("External Verification Tools")
        .help("External verification tools: source search, provenance, and image forensics")
        .popover(isPresented: $isVerificationToolsPresented, arrowEdge: .trailing) {
            verificationToolsPopover
        }
    }

    private var verificationToolsPopover: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("External Verification Tools")
                        .font(.headline)
                    Spacer()
                    Button {
                        isVerificationToolsPresented = false
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close verification tools")
                }

                verificationToolsHeading("Source and context")
                verificationToolLink("TinEye", url: URL(string: "https://tineye.com/")!,
                                     description: "Find matching images and earlier uses online.")
                verificationToolLink("Google Lens", url: URL(string: "https://lens.google/")!,
                                     description: "Find related images, objects, and location clues.")

                Divider()
                verificationToolsHeading("Provenance and watermarks")
                verificationToolLink("Content Credentials Verify",
                                     url: URL(string: "https://verify.contentauthenticity.org/")!,
                                     description: "Inspect signed C2PA provenance and editing history when available.")
                verificationToolLink("Check Meta Content Seal", url: Self.metaContentSealCheckURL,
                                     description: "Open Meta’s official identification page.")
                verificationToolLink("SynthID Detector", url: Self.googleSynthIDCheckURL,
                                     description: "Open Google’s dedicated SynthID checking site.")

                Divider()
                verificationToolsHeading("Manipulation analysis")
                verificationToolLink("ImageWhisperer", url: Self.imageWhispererURL,
                                     description: "Investigate possible AI generation or image manipulation.")
                verificationToolLink("Forensically", url: URL(string: "https://29a.ch/photo-forensics/")!,
                                     description: "Inspect clone patterns, noise, compression, and metadata in your browser.")

                Divider()
                Text("Results are supporting evidence, not proof of authenticity. Missing credentials or watermarks do not establish manipulation.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("Links open the provider’s site. Photo Agent does not upload the image; you choose what to share there.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(20)
        }
        .frame(width: 380, height: 580)
    }

    private func verificationToolsHeading(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .accessibilityAddTraits(.isHeader)
    }

    private func verificationToolLink(_ title: LocalizedStringKey, url: URL, description: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Link(destination: url) {
                Label(title, systemImage: "arrow.up.right.square")
            }
            .help(description)
            Text(description)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func sourcePreview(showMarkupToolbar: Bool) -> some View {
        // Pixel View and Channel have controls only in Pixel Analysis; OSINT always shows
        // the plain photo instead of a filter it can't switch off.
        let isPixelAnalysis = model.workspaceMode == .pixelAnalysis
        let pixelViewMode = isPixelAnalysis ? self.pixelViewMode : .normal
        let pixelChannel = isPixelAnalysis ? self.pixelChannel : .rgb
        return VStack(spacing: 10) {
            if model.workspaceMode == .pixelAnalysis, comparisonPixelMode != nil {
                HStack(spacing: 10) {
                    Text("Compare").font(.caption)
                        .fixedSize()
                    AnalysisComparisonImagePickerBar(
                        folderImages: folderImages,
                        sourceURL: model.sourceURL,
                        comparisonImageFile: $comparisonImageFile,
                        onChooseFile: chooseComparisonImageFile,
                        onSwap: { matchingFolderImage, currentImage in
                            pendingSwapComparisonImage = (
                                targetPrimaryURL: matchingFolderImage.url.standardizedFileURL,
                                replacementComparison: currentImage
                            )
                            onSelectImage(matchingFolderImage)
                        }
                    )

                    Picker("Comparison pixel view", selection: Binding(
                        get: { comparisonPixelMode ?? .normal },
                        set: { comparisonPixelMode = $0 }
                    )) {
                        ForEach(AnalysisPixelViewMode.analysisModes, id: \.self) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 180)
                    Picker("Comparison channel", selection: $comparisonPixelChannel) {
                        ForEach(AnalysisPixelChannel.allCases, id: \.self) { channel in
                            Text(channel.displayName).tag(channel)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 110)
                    .disabled(comparisonPixelMode == .alpha)
                    Picker("Comparison layout", selection: $pixelComparisonLayout) {
                        Text("Side by Side").tag(ComparisonLayout.sideBySide)
                        Text("Stacked").tag(ComparisonLayout.stacked)
                        Text("Wipe").tag(ComparisonLayout.wipe)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    if pixelComparisonLayout == .wipe {
                        AnalysisWipeControlsBar(controls: pixelOverlayControls)
                    }
                }
                .padding(.horizontal, 10)
                if let comparisonPixelMode, comparisonPixelMode != .normal || comparisonPixelChannel != .rgb {
                    Text("Comparison: \(comparisonPixelChannel.displayName) · \(comparisonPixelMode.methodLabel)")
                        .font(.caption2).foregroundStyle(.secondary)
                    if let limitation = comparisonPixelMode.limitationLabel {
                        Text(limitation).font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            if pixelViewMode != .normal || pixelChannel != .rgb {
                Text("\(pixelChannel.displayName) · \(pixelViewMode.methodLabel)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .accessibilityLabel("Pixel view method: \(pixelViewMode.methodLabel)")
            }

            if pixelViewMode == .levelSweep || comparisonPixelMode == .levelSweep {
                AnalysisLevelSweepControlsBar(controls: pixelOverlayControls)
            }

            if let limitation = pixelViewMode.limitationLabel {
                Label(limitation, systemImage: "info.circle")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel("Pixel view limitation: \(limitation)")
            }

            AnalysisSourceThumbnail(
                url: previewSourceURL,
                representation: model.displayPreference,
                pixelViewMode: pixelViewMode,
                pixelChannel: pixelChannel,
                overlayControls: pixelOverlayControls,
                comparisonPixelMode: model.workspaceMode == .pixelAnalysis ? comparisonPixelMode : nil,
                comparisonPixelChannel: comparisonPixelChannel,
                comparisonImageFile: model.workspaceMode == .pixelAnalysis ? comparisonImageFile : nil,
                comparisonAnnotations: (model.workspaceMode == .pixelAnalysis ? comparisonImageFile : nil)
                    .map { model.comparisonAnnotations(for: $0) } ?? [],
                comparisonLayout: pixelComparisonLayout,
                developSettings: model.developSettings,
                sourceOrientation: model.sourceOrientation,
                displayTransform: model.displayTransform,
                annotationTransform: model.annotationTransform,
                inspection: pixelInspection,
                developedRenderToken: model.developedRenderToken,
                isLoupeEnabled: $isLoupeEnabled,
                useNearestNeighborScaling: useNearestNeighborScaling,
                allowsScopeSelection: model.workspaceMode == .pixelAnalysis,
                selectedScopeRegion: $selectedScopeRegion,
                annotations: model.annotations,
                annotationTool: $photoAnnotationTool,
                annotationStyle: annotationStyle,
                selectedAnnotationIDs: $selectedAnnotationIDs,
                selectedComparisonAnnotationIDs: $selectedComparisonAnnotationIDs,
                annotationsAreReadOnly: model.sourceChanged,
                thumbnailService: thumbnailService,
                polygonFinishRequestID: photoPolygonFinishRequestID,
                polygonCancelRequestID: photoPolygonCancelRequestID,
                onPolygonDraftCountChanged: { photoPolygonDraftCount = $0 },
                onImageLoaded: { displayedScopeImage = $0 },
                onSetAnnotation: model.setAnnotation,
                onSetAnnotations: model.setAnnotations,
                onEditAnnotation: presentPhotoAnnotationEditor,
                onRemoveAnnotations: { ids in
                    model.removeAnnotations(ids: ids)
                    selectedAnnotationIDs.subtract(ids)
                },
                onSetComparisonAnnotation: { annotation in
                    guard let comparisonImageFile else { return }
                    model.setComparisonAnnotation(annotation, for: comparisonImageFile)
                },
                onSetComparisonAnnotations: { annotations in
                    guard let comparisonImageFile else { return }
                    model.setComparisonAnnotations(annotations, for: comparisonImageFile)
                },
                onRemoveComparisonAnnotations: { ids in
                    guard let comparisonImageFile else { return }
                    model.removeComparisonAnnotations(ids: ids, for: comparisonImageFile)
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if showMarkupToolbar {
                AnalysisAnnotationToolbar(
                    tool: $photoAnnotationTool,
                    style: $annotationStyle,
                    selectedAnnotationID: selectedAnnotationIDs.first,
                    isReadOnly: model.sourceChanged,
                    canUndo: model.canUndoPhotoAnnotation,
                    canRedo: model.canRedoPhotoAnnotation,
                    undoActionName: model.photoAnnotationUndoActionName,
                    redoActionName: model.photoAnnotationRedoActionName,
                    onUndo: model.undoPhotoAnnotation,
                    onRedo: model.redoPhotoAnnotation,
                    canCalibrate: selectedDistanceAnnotation != nil,
                    selectedIsCalibration: selectedDistanceAnnotation?.measurementCalibration != nil,
                    onCalibrate: presentCalibrationEditor,
                    onDelete: {
                        guard !selectedAnnotationIDs.isEmpty else { return }
                        model.removeAnnotations(ids: selectedAnnotationIDs)
                        selectedAnnotationIDs = []
                    },
                    canEditLabel: singleSelectedAnnotationID != nil,
                    selectedHasLabel: selectedPhotoAnnotation?.text?
                        .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
                    photoFinishActionTitle: photoPolygonDraftCount >= 3
                        ? String(localized: "Finish Polygon")
                        : nil,
                    photoDraftIsActive: photoPolygonDraftCount > 0,
                    onPhotoFinishAction: { photoPolygonFinishRequestID += 1 },
                    onCancelPhotoDraft: { photoPolygonCancelRequestID += 1 },
                    onEditLabel: presentAnnotationLabelEditor
                )
            }

            PixelInspectionReadout(inspection: pixelInspection)
        }
        .padding(14)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func chooseComparisonImageFile() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Choose Comparison Image")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.image]
        if let currentFolder = model.sourceURL?.deletingLastPathComponent() {
            panel.directoryURL = currentFolder
        }
        guard panel.runModal() == .OK, let chosenURL = panel.url else { return }
        if chosenURL.standardizedFileURL == model.sourceURL?.standardizedFileURL {
            comparisonImageFile = nil
            return
        }
        if let folderMatch = folderImages.first(where: {
            $0.url.standardizedFileURL == chosenURL.standardizedFileURL
        }) {
            comparisonImageFile = folderMatch
            return
        }
        var file = ImageFile(url: chosenURL)
        if let source = CGImageSourceCreateWithURL(chosenURL as CFURL, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let orientation = props[kCGImagePropertyOrientation] as? Int,
           (1...8).contains(orientation) {
            file.exifOrientation = orientation
        }
        comparisonImageFile = file
    }

    private var singleSelectedAnnotationID: UUID? {
        selectedAnnotationIDs.count == 1 ? selectedAnnotationIDs.first : nil
    }

    private var selectedDistanceAnnotation: AnalysisAnnotation? {
        guard let singleID = singleSelectedAnnotationID else { return nil }
        return model.annotations.first {
            $0.id == singleID && $0.kind == .distance
        }
    }

    private var selectedPhotoAnnotation: AnalysisAnnotation? {
        guard let singleID = singleSelectedAnnotationID else { return nil }
        return model.annotations.first { $0.id == singleID }
    }

    private var selectedMapAnnotation: AnalysisMapAnnotation? {
        guard let selectedMapAnnotationID else { return nil }
        return model.globalMapAnnotations.first {
            $0.id == selectedMapAnnotationID
        }?.annotation
    }

    private var activeSelectedAnnotationID: UUID? {
        switch activeMarkupSurface {
        case .photo: selectedPhotoAnnotation?.id
        case .map: selectedMapAnnotation?.id
        }
    }

    private var activeSelectedAnnotationHasDetails: Bool {
        switch activeMarkupSurface {
        case .photo:
            let label = selectedPhotoAnnotation?.text?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let note = selectedPhotoAnnotation?.note?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return label?.isEmpty == false || note?.isEmpty == false
        case .map:
            return selectedMapAnnotation?.text?
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        }
    }

    private func presentCalibrationEditor() {
        guard let annotation = selectedDistanceAnnotation else { return }
        let pixelLength = model.annotationTransform.flatMap {
            AnalysisSourcePixelMeasurement(
                annotation: annotation,
                annotationTransform: $0
            )?.formattedLength
        }
        calibrationEditorRequest = AnalysisCalibrationEditorRequest(
            annotationID: annotation.id,
            existingCalibration: annotation.measurementCalibration,
            sourcePixelLength: pixelLength
        )
    }

    private func deleteActiveAnnotation() {
        switch activeMarkupSurface {
        case .photo:
            guard !selectedAnnotationIDs.isEmpty else { return }
            model.removeAnnotations(ids: selectedAnnotationIDs)
            selectedAnnotationIDs = []
        case .map:
            guard let selectedMapAnnotationID else { return }
            model.removeGlobalMapAnnotation(id: selectedMapAnnotationID)
            self.selectedMapAnnotationID = nil
        }
    }

    private func presentAnnotationLabelEditor() {
        switch activeMarkupSurface {
        case .photo:
            guard let annotation = selectedPhotoAnnotation else { return }
            annotationLabelEditorRequest = AnalysisAnnotationLabelEditorRequest(
                surface: .photo,
                annotationID: annotation.id,
                annotationName: annotation.kind.displayName,
                existingLabel: annotation.text,
                existingNote: annotation.note,
                allowsRemoval: annotation.kind != .label
            )
        case .map:
            guard let annotation = selectedMapAnnotation else { return }
            annotationLabelEditorRequest = AnalysisAnnotationLabelEditorRequest(
                surface: .map,
                annotationID: annotation.id,
                annotationName: annotation.kind.displayName,
                existingLabel: annotation.text,
                existingNote: nil,
                allowsRemoval: annotation.kind != .label
            )
        }
    }

    private func presentPhotoAnnotationEditor(_ annotationID: UUID) {
        guard let annotation = model.annotations.first(where: { $0.id == annotationID }) else {
            return
        }
        activeMarkupSurface = .photo
        selectedAnnotationIDs = [annotation.id]
        selectedMapAnnotationID = nil
        annotationLabelEditorRequest = AnalysisAnnotationLabelEditorRequest(
            surface: .photo,
            annotationID: annotation.id,
            annotationName: annotation.kind.displayName,
            existingLabel: annotation.text,
            existingNote: annotation.note,
            allowsRemoval: annotation.kind != .label
        )
    }

    private func presentMapAnnotationEditor(_ annotationID: UUID) {
        let annotation = model.globalMapAnnotations.first {
            $0.id == annotationID
        }?.annotation
        guard let annotation else {
            return
        }
        activeMarkupSurface = .map
        selectedMapAnnotationID = annotation.id
        selectedAnnotationIDs = []
        annotationLabelEditorRequest = AnalysisAnnotationLabelEditorRequest(
            surface: .map,
            annotationID: annotation.id,
            annotationName: annotation.kind.displayName,
            existingLabel: annotation.text,
            existingNote: nil,
            allowsRemoval: annotation.kind != .label
        )
    }

    private func setSelectedAnnotationDetails(label: String?, note: String?) {
        guard let request = annotationLabelEditorRequest else { return }
        let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines)
        let storedLabel = trimmed?.isEmpty == false ? trimmed : nil
        let trimmedNote = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        let storedNote = trimmedNote?.isEmpty == false ? trimmedNote : nil
        guard request.allowsRemoval || storedLabel != nil else { return }

        switch request.surface {
        case .photo:
            guard var annotation = model.annotations.first(where: {
                $0.id == request.annotationID
            }) else { return }
            annotation.text = storedLabel
            annotation.note = storedNote
            model.setAnnotation(annotation)
        case .map:
            let existing = model.globalMapAnnotations.first {
                $0.id == request.annotationID
            }?.annotation
            guard var annotation = existing else { return }
            annotation.text = storedLabel
            model.setGlobalMapAnnotation(annotation)
        }
    }

    @ViewBuilder
    private var sourceFactsDetail: some View {
        SourceFactsDetailView(
            facts: model.sourceFacts,
            rawMetadata: model.rawMetadata,
            run: model.sourceFactsRun,
            isReadOnly: model.sourceChanged || model.analysisCase == nil,
            onAddMetadataNote: { field, value in
                guard let analysisCase = model.analysisCase, !model.sourceChanged else { return }
                metadataNoteRequest = AnalysisMetadataNoteRequest(
                    caseID: analysisCase.id,
                    sourceName: model.sourceFacts?.filename ?? model.sourceURL?.lastPathComponent ?? String(localized: "Source", comment: "Fallback name for the analysed source photo"),
                    field: field,
                    value: value
                )
            },
            onCancel: {
                if let id = model.sourceFactsRun?.analyzerID { model.cancelAnalyzer(id) }
            },
            onRetry: {
                if let id = model.sourceFactsRun?.analyzerID { model.retryAnalyzer(id) }
            }
        )
    }

    private var analysisDetail: some View {
        VStack(spacing: 0) {
            Group {
                if let selectedFindingID,
                   let finding = model.findings.first(where: { $0.id == selectedFindingID }) {
                    FindingDetailView(
                        finding: finding,
                        annotations: model.annotations,
                        isReadOnly: model.sourceChanged,
                        onReportInclusionChanged: { included in
                            model.setFindingIncluded(finding.id, included: included)
                        },
                        onAnnotationLinkChanged: { annotationID, isLinked in
                            model.setFindingLink(
                                findingID: finding.id,
                                annotationID: annotationID,
                                isLinked: isLinked
                            )
                        },
                        onSelectAnnotation: { annotationID in
                            photoAnnotationTool = .select
                            selectedAnnotationIDs = [annotationID]
                        }
                    )
                } else {
                    if model.workspaceMode == .pixelAnalysis {
                        if sourceFactsFoundNothing {
                            ContentUnavailableView(
                                "No Findings",
                                systemImage: "checkmark.shield",
                                description: Text("No indicator was detected by the enabled analyzers. That does not show the photo is unaltered. Open the Metadata tab for source facts.")
                            )
                        } else {
                            ContentUnavailableView(
                                "Select a Finding",
                                systemImage: "doc.text.magnifyingglass",
                                description: Text("Select a finding to inspect its evidence, or open the Metadata tab for source facts.")
                            )
                        }
                    } else {
                        sourceFactsDetail
                    }
                }
            }
            .frame(maxHeight: .infinity)

            if let hash = model.analysisCase?.source.sha256 {
                Divider()
                VStack(alignment: .leading, spacing: 5) {
                    Text("SOURCE SHA-256")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(hash)
                        .font(.system(.caption2, design: .monospaced))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel("Source SHA-256 \(hash)")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
            }
        }
    }

    private var sourceFactsFoundNothing: Bool {
        model.findings.isEmpty && model.sourceFactsRun?.status == .completed
    }

    /// The status icon beside Source Facts is otherwise silent to VoiceOver.
    private var sourceFactsAccessibilityLabel: String {
        switch model.sourceFactsRun?.status {
        case .queued, .running: String(localized: "Source Facts, analyzing")
        case .completed: String(localized: "Source Facts, complete")
        case .cancelled: String(localized: "Source Facts, cancelled")
        case .failed: String(localized: "Source Facts, failed")
        case nil: String(localized: "Source Facts")
        }
    }

    @ViewBuilder
    private var analyzerStatusAccessory: some View {
        if let run = model.sourceFactsRun {
            switch run.status {
            case .queued, .running:
                ProgressView(value: run.progress)
                    .controlSize(.small)
                    .frame(width: 42)
            case .completed:
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            case .cancelled:
                Image(systemName: "stop.circle")
                    .foregroundStyle(.secondary)
            case .failed:
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
        }
    }

    private func severityIcon(_ severity: AnalysisFindingSeverity) -> String {
        switch severity {
        case .informational: "info.circle"
        case .notable: "exclamationmark.circle"
        case .caution: "exclamationmark.triangle.fill"
        }
    }

    private func severityColor(_ severity: AnalysisFindingSeverity) -> Color {
        switch severity {
        case .informational: .secondary
        case .notable: .yellow
        case .caution: .orange
        }
    }
}

/// Isolated comparison photo selector bar so unrelated Analysis state updates (annotations,
/// tools, scopes, wipe/channel controls) never re-filter and diff thousands of folder items.
private struct AnalysisComparisonImagePickerBar: View {
    let folderImages: [ImageFile]
    let sourceURL: URL?
    @Binding var comparisonImageFile: ImageFile?
    let onChooseFile: () -> Void
    let onSwap: (ImageFile, ImageFile) -> Void

    var body: some View {
        let imageByURL = Dictionary(folderImages.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
        Menu {
            Button {
                comparisonImageFile = nil
            } label: {
                if comparisonImageFile == nil {
                    Label("Same image", systemImage: "checkmark")
                } else {
                    Text("Same image")
                }
            }
            let otherImages = folderImages.filter { $0.url != sourceURL }
            if !otherImages.isEmpty {
                Divider()
                ForEach(otherImages) { image in
                    Button {
                        comparisonImageFile = image
                    } label: {
                        if comparisonImageFile?.url == image.url {
                            Label(image.filename, systemImage: "checkmark")
                        } else {
                            Text(image.filename)
                        }
                    }
                }
            }
            Divider()
            Button("Choose File…", systemImage: "folder") {
                onChooseFile()
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: comparisonImageFile == nil ? "photo" : "photo.on.rectangle")
                    .font(.caption)
                Text(comparisonImageFile?.filename ?? String(localized: "Same image"))
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: 165, alignment: .leading)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Choose the same image or another photo to compare side by side")
        .accessibilityLabel("Comparison image source")

        if let comparisonImageFile,
           let sourceURL,
           let matchingFolderImage = imageByURL[comparisonImageFile.url],
           let currentImage = imageByURL[sourceURL] {
            Button {
                onSwap(matchingFolderImage, currentImage)
            } label: {
                Image(systemName: "arrow.left.arrow.right")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .help("Swap primary and comparison photos")
            .accessibilityLabel("Swap primary and comparison photos")
        }
    }
}
