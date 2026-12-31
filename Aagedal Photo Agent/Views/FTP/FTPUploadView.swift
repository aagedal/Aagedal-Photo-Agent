import SwiftUI
import AppKit
import SwiftMediaMetadata

/// Render-relevant facts about a queued upload file, resolved once the dialog opens.
struct UploadFileInfo: Equatable {
    var isRaw: Bool
    var hasDevelop: Bool
    var hasCrop: Bool
    /// The `.xmp` sidecar rotates the photo (its orientation differs from the embedded one).
    /// The sidecar doesn't travel with an as-is upload, so the original would arrive sideways.
    var hasSidecarRotation: Bool = false
    /// An active Anonymizer (redaction mask, global Anonymizer or Black Out) in any Develop
    /// carrier. The original holds the un-redacted pixels, so the file always renders.
    var isRedacted: Bool = false
    /// The file needs the sidecar overlay but carries Content Credentials, so its metadata
    /// can't be rewritten as-is without breaking them. Renders when C2PA signing is on (the
    /// render is re-signed with the app credential); otherwise uploads the signed original.
    var credentialedNeedsOverlay: Bool = false
    /// Any visible edit (develop adjustment, effective crop or sidecar-only rotation) that
    /// warrants a JPEG render.
    var hasAnyEdit: Bool { hasDevelop || hasCrop || hasSidecarRotation }
}

/// Per-file metadata-requirement evaluation for the upload list: which non-optional fields are
/// empty, split by severity. `error` (a missing Require field) blocks upload; `warn` does not.
struct UploadMetadataStatus: Equatable {
    var missingRequired: [String]
    var missingWarn: [String]

    enum Severity { case ok, warn, error }
    var severity: Severity {
        if !missingRequired.isEmpty { return .error }
        if !missingWarn.isEmpty { return .warn }
        return .ok
    }
}

/// Per-file face-scan facts used by the Person Shown requirement rule.
private struct FaceInfo {
    var scanned: Bool
    var faceCount: Int
}

/// Controls which files in an FTP upload batch are rendered to JPEG before upload.
enum FTPUploadRenderMode: String, CaseIterable, Identifiable, Equatable {
    /// Renders RAW files (when `ftpAlwaysRenderRAW` is on) and any edited, cropped, rotated, or
    /// redacted files to JPEG; uploads unedited non-RAW files as originals.
    case automatic
    /// Renders every file in the upload batch to JPEG, including unedited JPEGs and other formats.
    case renderAll
    /// Uploads edited files as originals instead of rendering them. RAW files still render when
    /// `ftpAlwaysRenderRAW` is on, and redacted photos always render.
    case skipEdited

    var id: String { rawValue }
}

/// Whether one queued upload file will render to JPEG or upload as its original, and why.
enum UploadRenderDecision: Equatable {
    case render(reasons: [String])
    case original(skippedEdits: Bool)

    var willRender: Bool {
        if case .render = self { return true }
        return false
    }
}

private struct FTPUploadInspectionRequestKey: Equatable {
    let files: [URL]
    let alwaysRenderRAW: Bool
    let renderMode: FTPUploadRenderMode
    let signsWithC2PA: Bool
    let revision: UUID
}

struct FTPUploadView: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var viewModel: FTPViewModel
    let files: [URL]
    let hasC2PASigningCertificate: Bool
    let readService: SwiftExifReadService
    let writeEngine: any MetadataWriteEngine
    let inMemoryCameraRaw: @MainActor (URL) -> CameraRawSettings?
    let thumbnailService: ThumbnailService
    let sidecarLoadService: FTPUploadSidecarLoadService
    var onStartUpload: (() -> Void)?

    @AppStorage(UserDefaultsKeys.ftpAlwaysRenderRAW) private var alwaysRenderRAW = true
    @AppStorage(UserDefaultsKeys.ftpProcessVariablesBeforeUpload) private var processVariablesBeforeUpload = true

    @State private var activeFiles: [URL]
    @State private var selectedServerID: UUID?
    @State private var renderMode: FTPUploadRenderMode = .automatic
    /// Per-file render-relevant facts (RAW?, edited?, cropped?), resolved once the dialog opens.
    @State private var fileInfo: [URL: UploadFileInfo] = [:]
    /// Per-file metadata-requirement evaluation (missing Require / Warn fields), resolved on open
    /// against the global config with the Person Shown face-scan rule applied.
    @State private var metadataStatus: [URL: UploadMetadataStatus] = [:]
    @State private var signWithC2PABeforeUpload = false
    @State private var isProcessingVariables = false
    @State private var variablesProcessProgress = ""
    @State private var expandedHistoryID: UUID?
    @State private var historyAvailabilityByEntryID: [UUID: FTPUploadHistoryAvailabilitySnapshot] = [:]
    @State private var preprocessErrors: [String] = []
    /// Files that will upload as-is and whose `.xmp` sidecar holds non-optional metadata the
    /// embedded file is missing — the row offers a one-click sync from sidecar into the file.
    @State private var sidecarMergeableURLs: Set<URL> = []
    /// As-is files whose sidecar descriptive metadata differs from the embedded copy; they
    /// upload as a staged copy with the export overlay applied (see FTPViewModel.uploadFiles).
    @State private var sidecarOverlayURLs: Set<URL> = []
    @State private var pendingInsecureUploadConnectionID: UUID?
    @State private var pendingInsecureUploadRenderURLs: Set<URL> = []
    @State private var inspectionRevision = UUID()
    @State private var inspectionRequestID: UUID?
    @State private var isInspectingFiles = true
    /// Set when render status couldn't be determined; blocks Upload rather than guessing "as-is".
    @State private var inspectionFailure: String?
    @State private var sidecarMergeRequestID: UUID?
    @State private var sidecarMergeTask: Task<Void, Never>?

    init(
        viewModel: FTPViewModel,
        files: [URL],
        hasC2PASigningCertificate: Bool,
        readService: SwiftExifReadService,
        writeEngine: any MetadataWriteEngine,
        inMemoryCameraRaw: @escaping @MainActor (URL) -> CameraRawSettings?,
        thumbnailService: ThumbnailService,
        sidecarLoadService: FTPUploadSidecarLoadService = .shared,
        onStartUpload: (() -> Void)? = nil
    ) {
        self.viewModel = viewModel
        self.files = files
        self.hasC2PASigningCertificate = hasC2PASigningCertificate
        self.readService = readService
        self.writeEngine = writeEngine
        self.inMemoryCameraRaw = inMemoryCameraRaw
        self.thumbnailService = thumbnailService
        self.sidecarLoadService = sidecarLoadService
        self.onStartUpload = onStartUpload
        self._activeFiles = State(initialValue: files)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Header
            HStack {
                Text("Upload Files")
                    .font(.headline)
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .font(.title2)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
                .help("Close")
            }

            // Current Upload section — two columns: file list (left) + options/action (right)
            GroupBox {
                HStack(alignment: .top, spacing: 16) {
                    fileListColumn
                    Divider()
                    VStack(alignment: .leading, spacing: 12) {
                        uploadOptions
                        Spacer(minLength: 0)
                        uploadActionBar
                    }
                    .frame(minWidth: 320, maxWidth: .infinity, alignment: .leading)
                }
            } label: {
                Label("Current Upload", systemImage: "arrow.up.circle")
                    .font(.subheadline.weight(.medium))
            }

            // Recent Uploads section
            if !viewModel.uploadHistory.entries.isEmpty {
                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(viewModel.uploadHistory.entries) { entry in
                            historyEntryView(entry)
                            if entry.id != viewModel.uploadHistory.entries.last?.id {
                                Divider()
                            }
                        }
                    }
                } label: {
                    Label("Recent Uploads", systemImage: "clock.arrow.circlepath")
                        .font(.subheadline.weight(.medium))
                }
            }
        }
        .padding()
        .frame(minWidth: 800)
        .onAppear {
            activeFiles = files
            // Don't carry a refused request into a fresh dialog. The last run's errorMessages are
            // left alone: they back its sidebar banner until the user dismisses it.
            viewModel.uploadAdmissionError = nil
            viewModel.loadConnections()
            viewModel.loadHistory()
            selectedServerID = viewModel.selectedConnectionID
        }
        .task(id: inspectionRequestKey) {
            await detectFileInfo(for: inspectionRequestKey)
        }
        .task(id: expandedHistoryID) {
            await refreshExpandedHistoryAvailability()
        }
        .onChange(of: inspectionRequestKey) {
            cancelSidecarMerge()
        }
        .onChange(of: files) { _, newFiles in
            activeFiles = newFiles
        }
        .onChange(of: viewModel.isShowingServerForm) { _, showing in
            // When the server form closes after adding a server from this dialog, the
            // freshly-saved connection is in editingConnection. Auto-select it so the
            // Upload button isn't left disabled (uploadDisabled requires a selection).
            guard !showing,
                  selectedServerID == nil,
                  viewModel.connections.contains(where: { $0.id == viewModel.editingConnection.id }) else { return }
            selectedServerID = viewModel.editingConnection.id
            viewModel.selectedConnectionID = selectedServerID
        }
        .sheet(isPresented: $viewModel.isShowingServerForm) {
            FTPServerForm(viewModel: viewModel)
        }
        .onDisappear {
            cancelSidecarMerge()
        }
        .confirmationDialog(
            "Upload using an insecure connection?",
            isPresented: Binding(
                get: { pendingInsecureUploadConnectionID != nil },
                set: { if !$0 { cancelPendingInsecureUpload() } }
            ),
            titleVisibility: .visible
        ) {
            Button("Upload with Insecure Connection", role: .destructive) {
                confirmPendingInsecureUpload()
            }
            Button("Cancel", role: .cancel) { cancelPendingInsecureUpload() }
        } message: {
            Text(firstInsecureUploadMessage)
        }
    }

    // MARK: - File List (left column)

    private var fileListColumn: some View {
        let renderCount = activeFiles.reduce(into: 0) { $0 += needsRender($1) ? 1 : 0 }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "photo.on.rectangle")
                    .foregroundStyle(.secondary)
                Text(activeFiles.count == 1 ? String(localized: "1 file") : String(localized: "\(activeFiles.count) files"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer()
                if !isInspectingFiles, !activeFiles.isEmpty {
                    fileListRenderSummary(renderCount: renderCount)
                }
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(activeFiles, id: \.self) { url in
                        UploadFileRow(
                            url: url,
                            info: fileInfo[url],
                            status: metadataStatus[url],
                            decision: renderDecision(for: url),
                            canMergeSidecar: sidecarMergeableURLs.contains(url),
                            onMergeSidecar: { mergeSidecar(for: url) },
                            thumbnailService: thumbnailService
                        )
                    }
                }
                .padding(6)
            }
            .frame(maxWidth: .infinity, maxHeight: 340, alignment: .leading)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
        }
        .frame(width: 400)
    }

    @ViewBuilder
    private func fileListRenderSummary(renderCount: Int) -> some View {
        let originalCount = activeFiles.count - renderCount
        HStack(spacing: 4) {
            if renderCount > 0 {
                Text("\(renderCount) to render")
                    .font(.system(size: 10, weight: .semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.green.opacity(0.16), in: Capsule())
                    .foregroundStyle(.green)
            }
            if originalCount > 0 {
                Text("\(originalCount) original")
                    .font(.system(size: 10, weight: .medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.secondary.opacity(0.14), in: Capsule())
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Options (right column)

    @ViewBuilder
    private var uploadOptions: some View {
        // Server selection
        if viewModel.connections.isEmpty {
            HStack {
                Text("No FTP servers configured")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Add Server") {
                    viewModel.startEditingConnection()
                }
            }
        } else {
            Picker("Server", selection: $selectedServerID) {
                Text("Select...").tag(nil as UUID?)
                ForEach(viewModel.connections) { conn in
                    Text("\(conn.name) — \(conn.transportSecurity.badgeTitle)")
                        .tag(conn.id as UUID?)
                }
            }
            .onChange(of: selectedServerID) { _, newValue in
                viewModel.selectedConnectionID = newValue
            }
            if let selectedConnection {
                Label(
                    selectedConnection.transportSecurity.evidenceDescription,
                    systemImage: selectedConnection.transportSecurity.isInsecure
                        ? "exclamationmark.shield.fill"
                        : "checkmark.shield.fill"
                )
                .font(.caption.weight(.semibold))
                .foregroundStyle(selectedConnection.transportSecurity.isInsecure ? .orange : .green)
                if selectedConnection.useSFTP {
                    Label(FTPConnection.sftpUnavailableMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }

        // Rendering mode
        VStack(alignment: .leading, spacing: 5) {
            Text("Render to JPEG")
                .font(.subheadline)
            Picker("Render to JPEG", selection: $renderMode) {
                Text(alwaysRenderRAW ? String(localized: "RAW & Edited") : String(localized: "Edited", comment: "Render mode: render edited photos")).tag(FTPUploadRenderMode.automatic)
                Text("All").tag(FTPUploadRenderMode.renderAll)
                Text("Skip Edited").tag(FTPUploadRenderMode.skipEdited)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityIdentifier("ftp.renderMode")

            Text(renderModeDescription)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }

        // Process metadata variables option
        Toggle("Process metadata variables before upload", isOn: $processVariablesBeforeUpload)
            .font(.subheadline)
            .help("Resolves metadata template variables such as {seq} and {filename} before uploading.")
        if isProcessingVariables {
            progressRow("Processing variables... \(variablesProcessProgress)")
        }

        // C2PA signing option (hidden if no certificate)
        if hasC2PASigningCertificate {
            Toggle("Sign with C2PA before upload", isOn: $signWithC2PABeforeUpload)
                .font(.subheadline)
                .help("Signs each uploaded file — a render, or a private copy of the original. Your original files are not changed.")
        }

        // Metadata-requirement rules are configured globally; the file list shows per-image
        // warnings and Upload is blocked while any Require field is empty.
        Label("Required-metadata rules are set in Settings ▸ Library & Metadata.", systemImage: "checkmark.seal")
            .font(.caption)
            .foregroundStyle(.secondary)

        if !preprocessErrors.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(preprocessErrors, id: \.self) { error in
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                }
            }
        }

        // Why Upload was refused before a run started. The last run's own errors stay with its
        // sidebar banner (viewModel.errorMessages) and are not cleared or shown here.
        if let admissionError = viewModel.uploadAdmissionError {
            Text(admissionError)
                .font(.caption)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var renderModeDescription: String {
        switch renderMode {
        case .automatic:
            if alwaysRenderRAW {
                return String(localized: "Renders all RAW files and edited photos to JPEG. Unedited non-RAW files upload as originals.")
            }
            return String(localized: "Renders edited photos to JPEG. Unedited files (including RAW) upload as originals.")
        case .renderAll:
            return String(localized: "Renders every file in this upload to JPEG, including unedited JPEGs and other formats.")
        case .skipEdited:
            if alwaysRenderRAW {
                return String(localized: "Uploads edited non-RAW files as originals. RAW files still render (Settings ▸ FTP) and redacted photos always render.")
            }
            return String(localized: "Uploads originals without rendering edits or RAW files. Redacted photos always render.")
        }
    }

    private func progressRow(_ text: LocalizedStringKey) -> some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Action

    private var uploadActionBar: some View {
        let renderCount = activeFiles.reduce(into: 0) { $0 += needsRender($1) ? 1 : 0 }
        let requiredMissing = metadataViolationCount(.error)
        let warnMissing = metadataViolationCount(.warn)
        return VStack(alignment: .trailing, spacing: 4) {
            if isInspectingFiles {
                Label("Checking render and metadata status…", systemImage: "hourglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            } else if let inspectionFailure {
                Label(inspectionFailure, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            } else if requiredMissing > 0 {
                Label(requiredMissing == 1 ? String(localized: "1 file missing required metadata") : String(localized: "\(requiredMissing) files missing required metadata"), systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            } else if warnMissing > 0 {
                Label(warnMissing == 1 ? String(localized: "1 file missing recommended metadata") : String(localized: "\(warnMissing) files missing recommended metadata"), systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            if !activeFiles.isEmpty {
                Text(uploadSummary(renderCount: renderCount))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            Button("Upload") {
                startUpload(renderURLs: Set(activeFiles.filter { needsRender($0) }))
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(uploadDisabled)
        }
    }

    private func metadataViolationCount(_ severity: UploadMetadataStatus.Severity) -> Int {
        activeFiles.reduce(into: 0) { $0 += (metadataStatus[$1]?.severity == severity ? 1 : 0) }
    }

    private func uploadSummary(renderCount: Int) -> String {
        let total = activeFiles.count
        if renderCount == 0 {
            return total == 1
                ? String(localized: "Upload 1 file as-is")
                : String(localized: "Upload \(total) files as-is")
        } else if renderCount == total {
            return total == 1
                ? String(localized: "Render 1 file to JPEG, then upload")
                : String(localized: "Render \(total) files to JPEG, then upload")
        } else {
            return String(localized: "Render \(renderCount) to JPEG, upload \(total - renderCount) as-is")
        }
    }

    // MARK: - Render Decision

    private var inspectionRequestKey: FTPUploadInspectionRequestKey {
        FTPUploadInspectionRequestKey(
            files: activeFiles,
            alwaysRenderRAW: alwaysRenderRAW,
            renderMode: renderMode,
            signsWithC2PA: hasC2PASigningCertificate && signWithC2PABeforeUpload,
            revision: inspectionRevision
        )
    }

    private func renderDecision(for url: URL) -> UploadRenderDecision? {
        guard let info = fileInfo[url] else { return nil }
        return Self.renderDecision(
            info: info,
            renderMode: renderMode,
            alwaysRenderRAW: alwaysRenderRAW,
            signsWithC2PA: inspectionRequestKey.signsWithC2PA
        )
    }

    /// A file is rendered to JPEG before upload when it's redacted (always), when Render All is
    /// selected, when it's a RAW (and the always-render-RAW setting is on), when it's a
    /// credentialed file that needs the sidecar overlay while signing, or when it carries visible
    /// develop/crop/rotation edits (unless Skip Edited is selected). Already-finished JPEGs with
    /// no edits upload untouched in automatic mode.
    private func needsRender(_ url: URL) -> Bool {
        let info = fileInfo[url] ?? UploadFileInfo(isRaw: SupportedImageFormats.isRaw(url: url), hasDevelop: false, hasCrop: false)
        return Self.willRender(info: info, renderMode: renderMode, alwaysRenderRAW: alwaysRenderRAW,
                               signsWithC2PA: inspectionRequestKey.signsWithC2PA)
    }

    /// Pure render-decision rule returning both the outcome and human-readable reasons, shared by
    /// `renderDecision(for:)`, `needsRender(_:)`, and `detectFileInfo` so badges, tooltips, and
    /// metadata warnings always agree.
    static func renderDecision(
        info: UploadFileInfo,
        renderMode: FTPUploadRenderMode,
        alwaysRenderRAW: Bool,
        signsWithC2PA: Bool
    ) -> UploadRenderDecision {
        var reasons: [String] = []
        // Never upload an anonymized photo's original pixels, whatever the render mode says.
        if info.isRedacted { reasons.append(String(localized: "Anonymizer active")) }
        if info.isRaw && (alwaysRenderRAW || renderMode == .renderAll) { reasons.append("RAW") }
        if signsWithC2PA && info.credentialedNeedsOverlay { reasons.append(String(localized: "C2PA metadata overlay")) }
        if renderMode != .skipEdited {
            if info.hasDevelop { reasons.append(String(localized: "develop edits")) }
            if info.hasCrop { reasons.append(String(localized: "crop")) }
            if info.hasSidecarRotation { reasons.append(String(localized: "sidecar rotation")) }
        }
        if renderMode == .renderAll && reasons.isEmpty {
            reasons.append(String(localized: "Render All selected"))
        }

        if !reasons.isEmpty {
            return .render(reasons: reasons)
        }
        return .original(skippedEdits: renderMode == .skipEdited && info.hasAnyEdit)
    }

    /// Convenience boolean wrapper over `renderDecision(info:renderMode:alwaysRenderRAW:signsWithC2PA:)`.
    static func willRender(info: UploadFileInfo, renderMode: FTPUploadRenderMode = .automatic,
                           alwaysRenderRAW: Bool, signsWithC2PA: Bool) -> Bool {
        renderDecision(
            info: info,
            renderMode: renderMode,
            alwaysRenderRAW: alwaysRenderRAW,
            signsWithC2PA: signsWithC2PA
        ).willRender
    }

    /// Resolves RAW/edit/crop facts for every queued file using the same camera-raw resolution
    /// the render pipeline uses (batch metadata read + in-memory override + RAW sidecar), so the
    /// dialog's badges and render decisions match exactly what an upload would produce.
    @MainActor
    private func detectFileInfo(for requestKey: FTPUploadInspectionRequestKey) async {
        // A replaced SwiftUI `.task(id:)` can enter after it has already been cancelled. Reject
        // that predecessor before it can claim the request ID or clear the replacement's state.
        guard !Task.isCancelled,
              inspectionRequestKey == requestKey else { return }

        let requestID = UUID()
        inspectionRequestID = requestID
        isInspectingFiles = true
        inspectionFailure = nil
        fileInfo = [:]
        metadataStatus = [:]
        sidecarMergeableURLs = []
        sidecarOverlayURLs = []

        let urls = requestKey.files
        // Per-file read failures only drop that file from the map (evaluated as missing metadata).
        var metadataMap = (try? await readService.readBatchFullMetadata(urls: urls)) ?? [:]
        // The file's own Develop record, before live/sidecar resolution: one of the carriers
        // the redaction check consults (see FTPUploadRedaction.isRedacted).
        let embeddedMap = metadataMap
        do {
            try await EditExportPipeline.resolveCameraRaw(
                into: &metadataMap,
                urls: urls,
                inMemory: inMemoryCameraRaw
            )
        } catch {
            // Without Develop settings an edited photo would be judged "upload as-is" and go out
            // unedited. Stop here instead of guessing.
            guard !Task.isCancelled,
                  inspectionRequestID == requestID,
                  inspectionRequestKey == requestKey else { return }
            inspectionFailure = String(localized: "Couldn't read Develop settings, so it's unknown which files need rendering. Close and reopen Upload to retry.")
            isInspectingFiles = false
            return
        }
        guard !Task.isCancelled,
              inspectionRequestID == requestID,
              inspectionRequestKey == requestKey else { return }

        var info: [URL: UploadFileInfo] = [:]
        info.reserveCapacity(urls.count)
        for url in urls {
            let settings = metadataMap[url]?.cameraRaw ?? inMemoryCameraRaw(url)
            let hasCrop = settings?.crop?.isEffectiveCrop ?? false
            var hasDevelop = false
            if var noCrop = settings {
                noCrop.crop = nil
                hasDevelop = !noCrop.isEmpty
            }
            info[url] = UploadFileInfo(isRaw: SupportedImageFormats.isRaw(url: url), hasDevelop: hasDevelop, hasCrop: hasCrop)
        }
        // Evaluate metadata requirements against the global config, with the Person Shown
        // face-scan rule. Face data and XMP sidecars are loaded off the main actor (file I/O).
        let levels = MetadataRequirements.load(from: AppDefaults.store)
        let minimumLengths = MetadataRequirements.loadMinimumLengths(from: AppDefaults.store)
        async let faceInfoRequest = Self.loadFaceInfo(for: urls)
        async let sidecarRequest = sidecarLoadService.load(
            imageURLs: urls,
            requestID: requestID
        )
        let (faceInfo, sidecarResult) = await (faceInfoRequest, sidecarRequest)
        guard !Task.isCancelled,
              inspectionRequestID == requestID,
              inspectionRequestKey == requestKey,
              case .complete(let sidecarSnapshot) = sidecarResult,
              sidecarSnapshot.requestID == requestID,
              sidecarSnapshot.requestedImageURLs == urls else { return }
        let sidecars = sidecarSnapshot.metadataByImageURL
        for url in urls {
            // Only compare against an orientation actually read from the file; a failed
            // embedded read must not turn into a rotation render.
            // A file with no Orientation tag displays as 1.
            if let sidecarOrientation = sidecars[url]?.exifOrientation,
               let embedded = metadataMap[url],
               sidecarOrientation != (embedded.exifOrientation ?? 1) {
                info[url]?.hasSidecarRotation = true
            }
            // Same carriers the upload run re-checks: rendered settings, live copy, embedded
            // record and the freshly read sidecar.
            if FTPUploadRedaction.isRedacted([
                metadataMap[url]?.cameraRaw,
                embeddedMap[url]?.cameraRaw,
                inMemoryCameraRaw(url),
                sidecars[url]?.cameraRaw,
            ]) {
                info[url]?.isRedacted = true
            }
        }
        var status: [URL: UploadMetadataStatus] = [:]
        status.reserveCapacity(urls.count)
        var mergeable: Set<URL> = []
        var overlay: Set<URL> = []
        for url in urls {
            let embedded = metadataMap[url]
            let sidecar = sidecars[url]
            // Render-aware: a rendered file inherits the sidecar's descriptive metadata via
            // the export overlay (SidecarIPTCOverlay), so evaluate against embedded ∪ sidecar.
            // A file uploaded as-is carries only its embedded metadata over FTP (the sidecar
            // doesn't travel), so evaluate against embedded alone.
            let renders = Self.willRender(
                info: info[url] ?? UploadFileInfo(
                    isRaw: SupportedImageFormats.isRaw(url: url),
                    hasDevelop: false,
                    hasCrop: false
                ),
                renderMode: requestKey.renderMode,
                alwaysRenderRAW: requestKey.alwaysRenderRAW,
                signsWithC2PA: requestKey.signsWithC2PA
            )
            status[url] = Self.evaluateRequirements(url: url, embedded: embedded, sidecar: sidecar, willRender: renders, levels: levels, minimumLengths: minimumLengths, face: faceInfo[url])
            // Offer a sidecar→file sync for as-is files whose sidecar holds non-optional
            // fields the embedded copy is missing (the JXL/JPEG drift case).
            if !renders, let sidecar, Self.sidecarFillsMissing(embedded: embedded, sidecar: sidecar, levels: levels, face: faceInfo[url]) {
                mergeable.insert(url)
            }
            // An as-is upload would otherwise carry stale embedded metadata.
            if !renders, let sidecar, Self.sidecarDiffersFromEmbedded(embedded: embedded, sidecar: sidecar) {
                overlay.insert(url)
            }
        }
        // Files with Content Credentials upload as their signed original: rewriting a copy's
        // metadata would break the credential (they're the sidecar-mode files by design).
        let overlayCandidates = overlay
        overlay = await Self.excludingCredentialed(overlay) { await Self.mayCarryC2PA($0) }
        guard !Task.isCancelled,
              inspectionRequestID == requestID,
              inspectionRequestKey == requestKey else { return }
        // With C2PA signing on, a credentialed file that needs the overlay renders instead: the
        // render carries the sidecar metadata and is signed with the app credential.
        for url in overlayCandidates.subtracting(overlay) {
            info[url]?.credentialedNeedsOverlay = true
            guard requestKey.signsWithC2PA else { continue }
            status[url] = Self.evaluateRequirements(url: url, embedded: metadataMap[url], sidecar: sidecars[url],
                                                    willRender: true, levels: levels, minimumLengths: minimumLengths, face: faceInfo[url])
            mergeable.remove(url)
        }
        fileInfo = info
        metadataStatus = status
        sidecarMergeableURLs = mergeable
        sidecarOverlayURLs = overlay
        isInspectingFiles = false
    }

    static func excludingCredentialed(_ urls: Set<URL>, isCredentialed: (URL) async -> Bool) async -> Set<URL> {
        var result = urls
        for url in urls {
            if await isCredentialed(url) { result.remove(url) }
        }
        return result
    }

    /// Conservative: a file that can't be read or parsed counts as possibly credentialed.
    /// One container parse under the photo's I/O lock, off the main actor.
    @concurrent
    nonisolated static func mayCarryC2PA(_ url: URL) async -> Bool {
        await MetadataIOCoordinator.shared.withLock(MetadataIOKey.key(for: url)) {
            guard let metadata = try? ImageMetadata.read(from: url) else { return true }
            return SwiftExifReadService.hasContentCredentials(metadata)
        }
    }

    /// True when applying the sidecar overlay (descriptive record, rating, label, GPS) to the
    /// uploaded copy would change what the server receives.
    nonisolated static func sidecarDiffersFromEmbedded(embedded: IPTCMetadata?, sidecar: IPTCMetadata) -> Bool {
        let base = embedded ?? IPTCMetadata()
        if sidecar.hasDescriptiveContent, SidecarReconciliation.descriptiveFieldsDiffer(base, sidecar) { return true }
        if let rating = sidecar.rating, rating != base.rating { return true }
        if let label = sidecar.label, label != (base.label ?? "") { return true }
        if let lat = sidecar.latitude, let lon = sidecar.longitude {
            guard let baseLat = base.latitude, let baseLon = base.longitude else { return true }
            if abs(lat - baseLat) > 0.000001 || abs(lon - baseLon) > 0.000001 { return true }
        }
        return false
    }

    /// True when the sidecar carries a value for a non-optional field that the embedded
    /// file is missing — i.e. syncing the sidecar into the file would reduce the warnings.
    nonisolated private static func sidecarFillsMissing(embedded: IPTCMetadata?, sidecar: IPTCMetadata, levels: MetadataRequirements.Levels, face: FaceInfo?) -> Bool {
        for field in MetadataFieldID.userSelectable {
            guard let level = levels[field], level != .optional else { continue }
            if field == .personShown, let face, face.scanned, face.faceCount == 0 { continue }
            let embeddedEmpty = embedded.map { field.isEmpty(in: $0) } ?? true
            if embeddedEmpty && !field.isEmpty(in: sidecar) { return true }
        }
        return false
    }

    /// Writes the `.xmp` sidecar's authoritative descriptive metadata into the image file so an
    /// as-is upload carries what the metadata panel shows. Uses the same overwrite semantics as
    /// the export overlay (`toOverwriteFields` + rating/label), so the file ends up consistent
    /// with the sidecar rather than just gap-filled. Re-evaluates afterward.
    private func mergeSidecar(for url: URL) {
        cancelSidecarMerge()
        let requestID = UUID()
        let originatingInspectionKey = inspectionRequestKey
        sidecarMergeRequestID = requestID
        sidecarMergeTask = Task {
            let result = await sidecarLoadService.load(
                imageURLs: [url],
                requestID: requestID
            )
            guard !Task.isCancelled,
                  sidecarMergeRequestID == requestID,
                  inspectionRequestKey == originatingInspectionKey,
                  activeFiles.contains(url),
                  case .complete(let sidecarSnapshot) = result,
                  sidecarSnapshot.requestID == requestID,
                  let sidecar = sidecarSnapshot.metadataByImageURL[url],
                  sidecar.hasDescriptiveContent || sidecar.rating != nil || sidecar.label != nil else { return }
            let fields = SidecarIPTCOverlay.authoritativeFields(from: sidecar)
            // A RAW's sidecar already is its metadata; there is nothing to merge into the file.
            guard !fields.isEmpty, !SupportedImageFormats.isRaw(url: url) else { return }
            do {
                try await MetadataSidecarService().requireNoPendingOrientation(
                    for: url, in: url.deletingLastPathComponent())
                guard !Task.isCancelled, sidecarMergeRequestID == requestID,
                      inspectionRequestKey == originatingInspectionKey, activeFiles.contains(url) else { return }
                try await writeEngine.writeFields(
                    fields,
                    to: [url],
                    structuredData: SidecarIPTCOverlay.authoritativeStructuredData(from: sidecar)
                )
            } catch {
                guard sidecarMergeRequestID == requestID,
                      inspectionRequestKey == originatingInspectionKey else { return }
                preprocessErrors.append(String(localized: "Failed to sync sidecar metadata into \(url.lastPathComponent): \(error.localizedDescription)"))
            }
            guard sidecarMergeRequestID == requestID,
                  inspectionRequestKey == originatingInspectionKey else { return }
            sidecarMergeRequestID = nil
            sidecarMergeTask = nil
            inspectionRevision = UUID()
        }
    }

    /// Cancels only work that has not crossed into the write engine yet. Once an atomic metadata
    /// write has started, that engine owns its normal completion/rollback semantics; stale UI
    /// completion is still rejected by the request identity and originating inspection key.
    private func cancelSidecarMerge() {
        sidecarMergeRequestID = nil
        sidecarMergeTask?.cancel()
        sidecarMergeTask = nil
    }

    /// Loads per-file face-scan facts (was it scanned, how many faces) for the Person Shown rule.
    /// Groups by parent folder so each folder's `.face_data/face_data.json` is read once.
    nonisolated private static func loadFaceInfo(for urls: [URL]) async -> [URL: FaceInfo] {
        var byFolder: [URL: FolderFaceData?] = [:]
        var result: [URL: FaceInfo] = [:]
        for url in urls {
            let folder = url.deletingLastPathComponent()
            let data: FolderFaceData?
            if let cached = byFolder[folder] {
                data = cached
            } else {
                let loadResult = await FaceDataFolderLoadService.shared.loadDocument(
                    folderURL: folder
                )
                if case .complete(let evidence) = loadResult {
                    data = evidence.faceData
                } else {
                    data = nil
                }
                byFolder[folder] = data
            }
            guard let data else { result[url] = FaceInfo(scanned: false, faceCount: 0); continue }
            let count = data.faces.reduce(into: 0) { $0 += ($1.imageURL.path == url.path ? 1 : 0) }
            // A scannedFiles entry marks "examined" even when zero faces were found; legacy data may
            // only carry faces, so treat any detected face as proof the file was scanned too.
            let scanned = data.scannedFiles[url.path] != nil || count > 0
            result[url] = FaceInfo(scanned: scanned, faceCount: count)
        }
        return result
    }

    /// Computes which non-optional fields are empty for one file. Person Shown is suppressed when the
    /// image was scanned and has no faces — requiring a name on a faceless photo is meaningless and
    /// would otherwise permanently block its upload.
    nonisolated private static func evaluateRequirements(url: URL, embedded: IPTCMetadata?, sidecar: IPTCMetadata?, willRender: Bool, levels: MetadataRequirements.Levels, minimumLengths: MetadataRequirements.MinimumLengths, face: FaceInfo?) -> UploadMetadataStatus {
        var missingRequired: [String] = []
        var missingWarn: [String] = []
        for field in MetadataFieldID.userSelectable {
            guard let level = levels[field], level != .optional else { continue }
            let embeddedEmpty = embedded.map { MetadataRequirements.fieldFails(field, in: $0, levels: levels, minimumLengths: minimumLengths) } ?? true
            // For a rendered upload the sidecar's value reaches the output, so the field is
            // satisfied if either source has it. For an as-is upload only the embedded value
            // ships, so the sidecar can't satisfy the requirement.
            let empty: Bool
            if willRender, let sidecar {
                empty = embeddedEmpty && MetadataRequirements.fieldFails(field, in: sidecar, levels: levels, minimumLengths: minimumLengths)
            } else {
                empty = embeddedEmpty
            }
            guard empty else { continue }
            if field == .personShown, let face, face.scanned, face.faceCount == 0 { continue }
            switch level {
            case .require: missingRequired.append(field.displayName)
            case .warnOnEmpty: missingWarn.append(field.displayName)
            case .optional: break
            }
        }
        return UploadMetadataStatus(missingRequired: missingRequired, missingWarn: missingWarn)
    }

    // MARK: - History Entry

    @ViewBuilder
    private func historyEntryView(_ entry: FTPUploadHistoryEntry) -> some View {
        DisclosureGroup(isExpanded: Binding(
            get: { expandedHistoryID == entry.id },
            set: {
                if $0 {
                    historyAvailabilityByEntryID[entry.id] = nil
                    expandedHistoryID = entry.id
                } else if expandedHistoryID == entry.id {
                    expandedHistoryID = nil
                }
            }
        )) {
            historyDetailView(entry)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(entry.fileCount == 1 ? String(localized: "1 file") : String(localized: "\(entry.fileCount) files"))
                    Image(systemName: "arrow.right")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    Text(entry.serverName)
                    if entry.didRenderJPEG {
                        Text("(JPEG)")
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.subheadline)

                HStack(spacing: 4) {
                    Text(entry.startedAt.formatted(date: .abbreviated, time: .shortened))
                    if let completed = entry.completedAt {
                        Text("–")
                        Text(completed.formatted(date: .omitted, time: .shortened))
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func historyDetailView(_ entry: FTPUploadHistoryEntry) -> some View {
        if let snapshot = historyAvailabilityByEntryID[entry.id] {
            let availabilityByPath = snapshot.files.reduce(into: [String: Bool]()) { result, item in
                result[item.filePath] = item.isAvailable
            }
            let missingFiles = entry.files.filter { availabilityByPath[$0.filePath] != true }
            let availableURLs = entry.files
                .filter { availabilityByPath[$0.filePath] == true }
                .map { URL(fileURLWithPath: $0.filePath) }

            VStack(alignment: .leading, spacing: 8) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(entry.files) { file in
                            let isMissing = availabilityByPath[file.filePath] != true
                            HStack {
                                Text(file.fileName)
                                    .strikethrough(isMissing)
                                    .foregroundStyle(isMissing ? .secondary : .primary)
                                Spacer()
                                if isMissing {
                                    Text("missing")
                                        .foregroundStyle(.secondary)
                                } else {
                                    Text(ByteCountFormatter.string(fromByteCount: file.fileSize, countStyle: .file))
                                        .foregroundStyle(.secondary)
                                    Text(file.modifiedDate.formatted(date: .abbreviated, time: .omitted))
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .font(.caption)
                        }
                    }
                }
                .frame(maxHeight: 150)

                if !missingFiles.isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.yellow)
                            .font(.caption)
                        Text(missingFiles.count == 1
                             ? String(localized: "1 file no longer available")
                             : String(localized: "\(missingFiles.count) files no longer available"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if !availableURLs.isEmpty {
                    Button("Upload these files again") {
                        activeFiles = availableURLs
                    }
                    .font(.caption)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isProcessingVariables || viewModel.isUploading || viewModel.isRendering)
                }
            }
            .padding(.top, 4)
        } else {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Checking local files…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8)
        }
    }

    private func refreshExpandedHistoryAvailability() async {
        guard let entryID = expandedHistoryID,
              let entry = viewModel.uploadHistory.entries.first(where: { $0.id == entryID }) else {
            return
        }

        let snapshot = await viewModel.historyAvailability(for: entry)

        guard !Task.isCancelled,
              expandedHistoryID == entryID,
              snapshot.completion == .complete else {
            return
        }
        historyAvailabilityByEntryID[entryID] = snapshot
    }

    // MARK: - Upload Logic

    private var uploadDisabled: Bool {
        selectedServerID == nil || viewModel.isUploading || viewModel.isRendering
            || isProcessingVariables || activeFiles.isEmpty
            || isInspectingFiles || inspectionFailure != nil
            || metadataViolationCount(.error) > 0
            || selectedConnection?.useSFTP == true
    }

    private func startUpload(renderURLs: Set<URL>) {
        // Settings may have edited the server since this sheet opened; use the stored profile.
        viewModel.loadConnections()
        guard let id = selectedServerID,
              let connection = viewModel.connections.first(where: { $0.id == id }) else { return }

        if connection.requiresFirstInsecureUploadAcknowledgement {
            pendingInsecureUploadConnectionID = connection.id
            pendingInsecureUploadRenderURLs = renderURLs
            return
        }

        startAcknowledgedUpload(renderURLs: renderURLs, connection: connection)
    }

    private var selectedConnection: FTPConnection? {
        guard let selectedServerID else { return nil }
        return viewModel.connections.first { $0.id == selectedServerID }
    }

    private var firstInsecureUploadMessage: String {
        guard let id = pendingInsecureUploadConnectionID,
              let connection = viewModel.connections.first(where: { $0.id == id }) else {
            return String(localized: "Verified FTPS is recommended.")
        }
        switch connection.transportSecurity.protocolKind {
        case .ftp:
            return String(localized: "This profile uses plain FTP. Credentials and files are not encrypted in transit. This acknowledgement is required before its first upload.")
        case .sftp:
            return String(localized: "This SFTP profile does not verify the server host. This acknowledgement is required before its first upload.")
        case .explicitFTPS:
            return String(localized: "This FTPS profile does not verify the server certificate. This acknowledgement is required before its first upload.")
        }
    }

    private func confirmPendingInsecureUpload() {
        guard let id = pendingInsecureUploadConnectionID,
              let connection = viewModel.acknowledgeFirstInsecureUpload(connectionID: id) else {
            cancelPendingInsecureUpload()
            return
        }
        let renderURLs = pendingInsecureUploadRenderURLs
        pendingInsecureUploadConnectionID = nil
        pendingInsecureUploadRenderURLs = []
        startAcknowledgedUpload(renderURLs: renderURLs, connection: connection)
    }

    private func cancelPendingInsecureUpload() {
        pendingInsecureUploadConnectionID = nil
        pendingInsecureUploadRenderURLs = []
    }

    private func startAcknowledgedUpload(renderURLs: Set<URL>, connection: FTPConnection) {

        viewModel.saveLastUsedConnectionID(connection.id)

        Task {
            preprocessErrors = []
            viewModel.uploadAdmissionError = nil
            await continueUpload(renderURLs: renderURLs, connection: connection)
        }
    }

    private func continueUpload(renderURLs: Set<URL>, connection: FTPConnection) async {
        let filesAtAdmission = activeFiles
        let inspectionAtAdmission = inspectionRequestKey
        do {
            for url in filesAtAdmission {
                try await MetadataSidecarService().requireNoPendingOrientation(
                    for: url, in: url.deletingLastPathComponent())
            }
        } catch {
            preprocessErrors.append(error.localizedDescription)
            return
        }
        guard !Task.isCancelled, activeFiles == filesAtAdmission,
              inspectionRequestKey == inspectionAtAdmission else { return }
        var effectiveRenderURLs = renderURLs
        var effectiveSidecarOverlayURLs = sidecarOverlayURLs
        if processVariablesBeforeUpload {
            isProcessingVariables = true
            variablesProcessProgress = "0/\(filesAtAdmission.count)"
            let sidecarOnlyOutcomes = await processVariables(for: filesAtAdmission)
            isProcessingVariables = false
            variablesProcessProgress = ""
            guard !Task.isCancelled, activeFiles == filesAtAdmission,
                  inspectionRequestKey == inspectionAtAdmission else { return }
            let signsWithC2PA = hasC2PASigningCertificate && signWithC2PABeforeUpload
            for outcome in sidecarOnlyOutcomes {
                if outcome.isCredentialed {
                    if signsWithC2PA {
                        effectiveRenderURLs.insert(outcome.url)
                    }
                } else if !effectiveRenderURLs.contains(outcome.url) {
                    effectiveSidecarOverlayURLs.insert(outcome.url)
                }
            }
        }

        var signingConfiguration: C2PAUploadSigningConfiguration?
        if hasC2PASigningCertificate && signWithC2PABeforeUpload {
            guard let configuration = makeC2PAUploadSigningConfiguration() else { return }
            // The upload run signs what it sends — each render, or a staged copy of an as-is
            // file after its metadata overlay. The user's originals are never signed in place.
            signingConfiguration = configuration
        }

        guard !Task.isCancelled, activeFiles == filesAtAdmission,
              inspectionRequestKey == inspectionAtAdmission else { return }
        beginUpload(
            files: filesAtAdmission,
            connection: connection,
            renderURLs: effectiveRenderURLs,
            sidecarOverlayURLs: effectiveSidecarOverlayURLs,
            signingConfiguration: signingConfiguration
        )
    }

    private func makeC2PAUploadSigningConfiguration() -> C2PAUploadSigningConfiguration? {
        let certPath = AppDefaults.store.string(forKey: UserDefaultsKeys.c2paCertificatePath) ?? ""
        let author = AppDefaults.store.string(forKey: UserDefaultsKeys.c2paDefaultAuthor)
        let usesTestCertificate = AppDefaults.store.bool(forKey: UserDefaultsKeys.c2paUseTestCertificate)
        guard C2PASigningService.isAvailable else {
            preprocessErrors.append(String(localized: "C2PA signing is unavailable; no files were uploaded."))
            return nil
        }
        guard usesTestCertificate || !certPath.isEmpty else {
            preprocessErrors.append(String(localized: "No C2PA certificate is configured; no files were uploaded."))
            return nil
        }
        let privateKeyPEM: String
        if usesTestCertificate {
            privateKeyPEM = ""
        } else if let storedKey = KeychainService.load(forKey: "c2pa_private_key"), !storedKey.isEmpty {
            privateKeyPEM = storedKey
        } else {
            preprocessErrors.append(String(localized: "The C2PA private key is unavailable; no files were uploaded."))
            return nil
        }

        return C2PAUploadSigningConfiguration(
            certificatePath: certPath,
            privateKeyPEM: privateKeyPEM,
            author: author,
            usesTestCertificate: usesTestCertificate
        )
    }

    private func beginUpload(
        files: [URL],
        connection: FTPConnection,
        renderURLs: Set<URL>,
        sidecarOverlayURLs: Set<URL>,
        signingConfiguration: C2PAUploadSigningConfiguration?
    ) {
        // The view model renders only the files in renderURLs and uploads the rest as-is
        // (and short-circuits to the plain upload path when nothing needs rendering).
        // A refused request (e.g. the password is missing from this Mac's Keychain) starts no run:
        // keep the sheet open so uploadAdmissionError is visible instead of closing silently.
        guard viewModel.uploadFiles(
            files,
            renderURLs: renderURLs,
            sidecarOverlayURLs: sidecarOverlayURLs,
            to: connection,
            readService: readService,
            writeEngine: writeEngine,
            inMemoryCameraRaw: inMemoryCameraRaw,
            signingConfiguration: signingConfiguration
        ) else { return }
        onStartUpload?()
    }

    nonisolated struct VariableResolutionResult: Equatable, Sendable {
        let resolved: IPTCMetadata
        /// Only the fields that changed compared to the unresolved input metadata, ready for
        /// `.merge` writes through `DescriptiveMetadataWriteBoundary`. `nil` when unchanged.
        let changedDelta: IPTCMetadata?
    }

    private struct SidecarOnlyVariableWriteOutcome: Equatable {
        let url: URL
        let isCredentialed: Bool
    }

    private func processVariables(for files: [URL]) async -> [SidecarOnlyVariableWriteOutcome] {
        let interpolator = PresetVariableInterpolator(
            personTitles: StructuredKeywordService.personShown.allTitlesByNormalizedName(),
            listSeparators: VariableListSeparatorSettingsStore.load()
        )
        let writeModes = ImportMetadataWriteModes.current
        let boundary = DescriptiveMetadataWriteBoundary(writeEngine: writeEngine)
        let initials = AppDefaults.store.string(forKey: UserDefaultsKeys.creatorInitials) ?? ""
        let sidecars: [URL: IPTCMetadata]
        let sidecarResult = await sidecarLoadService.load(
            imageURLs: files,
            requestID: UUID()
        )
        if case .complete(let snapshot) = sidecarResult {
            sidecars = snapshot.metadataByImageURL
        } else {
            sidecars = [:]
        }

        var sidecarOnlyOutcomes: [SidecarOnlyVariableWriteOutcome] = []
        var processed = 0
        var sequenceNumber = 1

        for url in files {
            guard !Task.isCancelled else { break }
            do {
                let embeddedMeta = try await readService.readFullMetadata(url: url)
                let sidecarMeta = sidecars[url]
                let unresolvedMeta = sidecarMeta.map { embeddedMeta.merged(preferring: $0) } ?? embeddedMeta
                let resolution = await Self.resolveVariables(
                    in: unresolvedMeta,
                    filename: url.lastPathComponent,
                    sequenceIndex: sequenceNumber,
                    initials: initials,
                    interpolator: interpolator
                )

                if let delta = resolution.changedDelta {
                    let isRaw = SupportedImageFormats.isRaw(url: url)
                    let isCredentialed = isRaw ? false : await Self.mayCarryC2PA(url)
                    var mode = await writeModes.mode(for: url, hasC2PA: { _ in isCredentialed })
                    if !isRaw, mode == .writeToFile, sidecarMeta != nil {
                        // Keep an existing XMP sidecar in sync so stale unresolved tokens in
                        // the sidecar cannot shadow the resolved embedded metadata on upload.
                        mode = .writeToFileAndXMPSidecar
                    }
                    let writeResult = try await boundary.write(
                        metadata: delta,
                        for: url,
                        requestedMode: mode,
                        semantics: .merge
                    )
                    if !isRaw, writeResult.target == .xmpSidecar {
                        sidecarOnlyOutcomes.append(
                            SidecarOnlyVariableWriteOutcome(url: url, isCredentialed: isCredentialed)
                        )
                    }
                }
            } catch {
                preprocessErrors.append(String(localized: "Variable processing failed for \(url.lastPathComponent): \(error.localizedDescription)"))
            }

            processed += 1
            sequenceNumber += 1
            variablesProcessProgress = "\(processed)/\(files.count)"
        }
        return sidecarOnlyOutcomes
    }

    static func resolveVariables(
        in unresolvedMeta: IPTCMetadata,
        filename: String,
        sequenceIndex: Int = 1,
        initials: String = "",
        interpolator: PresetVariableInterpolator = PresetVariableInterpolator(),
        placeLookup: PresetVariableInterpolator.PlaceLookup? = nil
    ) async -> VariableResolutionResult {
        let meta = await interpolator.resolvingGPSPlaceVariables(
            in: unresolvedMeta,
            placeLookup: placeLookup
        )
        let snapshot = meta
        var resolved = meta

        resolved.title = resolveScalar(meta.title, interpolator: interpolator, filename: filename, ref: snapshot, sequenceIndex: sequenceIndex, initials: initials)
        if let localizedTitles = meta.localizedTitles {
            resolved.localizedTitles = localizedTitles.map { title in
                LocalizedMetadataText(
                    languageTag: title.languageTag,
                    value: interpolator.resolve(
                        title.value,
                        filename: filename,
                        existingMetadata: snapshot,
                        sequenceIndex: sequenceIndex,
                        initials: initials
                    )
                )
            }
        }
        resolved.description = resolveScalar(meta.description, interpolator: interpolator, filename: filename, ref: snapshot, sequenceIndex: sequenceIndex, initials: initials)
        resolved.extendedDescription = resolveScalar(meta.extendedDescription, interpolator: interpolator, filename: filename, ref: snapshot, sequenceIndex: sequenceIndex, initials: initials)
        resolved.creators = IPTCMetadata.normalizedCreators(meta.creators.compactMap {
            resolveScalar($0, interpolator: interpolator, filename: filename, ref: snapshot, sequenceIndex: sequenceIndex, initials: initials)
        })
        resolved.creatorJobTitle = resolveScalar(meta.creatorJobTitle, interpolator: interpolator, filename: filename, ref: snapshot, sequenceIndex: sequenceIndex, initials: initials)
        resolved.descriptionWriter = resolveScalar(meta.descriptionWriter, interpolator: interpolator, filename: filename, ref: snapshot, sequenceIndex: sequenceIndex, initials: initials)
        resolved.credit = resolveScalar(meta.credit, interpolator: interpolator, filename: filename, ref: snapshot, sequenceIndex: sequenceIndex, initials: initials)
        resolved.copyright = resolveScalar(meta.copyright, interpolator: interpolator, filename: filename, ref: snapshot, sequenceIndex: sequenceIndex, initials: initials)
        resolved.rightsUsageTerms = resolveScalar(meta.rightsUsageTerms, interpolator: interpolator, filename: filename, ref: snapshot, sequenceIndex: sequenceIndex, initials: initials)
        resolved.webStatementOfRights = resolveScalar(meta.webStatementOfRights, interpolator: interpolator, filename: filename, ref: snapshot, sequenceIndex: sequenceIndex, initials: initials)
        resolved.digitalImageGUID = resolveScalar(meta.digitalImageGUID, interpolator: interpolator, filename: filename, ref: snapshot, sequenceIndex: sequenceIndex, initials: initials)
        resolved.imageSupplierImageID = resolveScalar(meta.imageSupplierImageID, interpolator: interpolator, filename: filename, ref: snapshot, sequenceIndex: sequenceIndex, initials: initials)
        resolved.imageSuppliers = EditorialImageSupplier.normalizedValues(
            meta.imageSuppliers.map { supplier in
                EditorialImageSupplier(
                    identifier: resolveScalar(supplier.identifier, interpolator: interpolator, filename: filename, ref: snapshot, sequenceIndex: sequenceIndex, initials: initials),
                    name: resolveScalar(supplier.name, interpolator: interpolator, filename: filename, ref: snapshot, sequenceIndex: sequenceIndex, initials: initials)
                )
            }
        )
        resolved.jobId = resolveScalar(meta.jobId, interpolator: interpolator, filename: filename, ref: snapshot, sequenceIndex: sequenceIndex, initials: initials)
        resolved.dateCreated = resolveScalar(meta.dateCreated, interpolator: interpolator, filename: filename, ref: snapshot, sequenceIndex: sequenceIndex, initials: initials)
        resolved.city = resolveScalar(meta.city, interpolator: interpolator, filename: filename, ref: snapshot, sequenceIndex: sequenceIndex, initials: initials)
        resolved.sublocation = resolveScalar(meta.sublocation, interpolator: interpolator, filename: filename, ref: snapshot, sequenceIndex: sequenceIndex, initials: initials)
        resolved.provinceState = resolveScalar(meta.provinceState, interpolator: interpolator, filename: filename, ref: snapshot, sequenceIndex: sequenceIndex, initials: initials)
        resolved.country = resolveScalar(meta.country, interpolator: interpolator, filename: filename, ref: snapshot, sequenceIndex: sequenceIndex, initials: initials)
        resolved.countryCode = ISO3166Country.normalizedAlpha3(meta.countryCode)
        resolved.event = resolveScalar(meta.event, interpolator: interpolator, filename: filename, ref: snapshot, sequenceIndex: sequenceIndex, initials: initials)
        resolved.instructions = resolveScalar(meta.instructions, interpolator: interpolator, filename: filename, ref: snapshot, sequenceIndex: sequenceIndex, initials: initials)
        resolved.source = resolveScalar(meta.source, interpolator: interpolator, filename: filename, ref: snapshot, sequenceIndex: sequenceIndex, initials: initials)

        resolved.keywords = resolveList(meta.keywords, interpolator: interpolator, filename: filename, ref: snapshot, sequenceIndex: sequenceIndex, initials: initials, keepsLiteralTokens: true)
        resolved.personShown = resolveList(meta.personShown, interpolator: interpolator, filename: filename, ref: snapshot, sequenceIndex: sequenceIndex, initials: initials, keepsLiteralTokens: true)
        resolved.organisationsShownNames = resolveList(meta.organisationsShownNames, interpolator: interpolator, filename: filename, ref: snapshot, sequenceIndex: sequenceIndex, initials: initials, keepsLiteralTokens: true)
        resolved.organisationsShownCodes = resolveList(meta.organisationsShownCodes, interpolator: interpolator, filename: filename, ref: snapshot, sequenceIndex: sequenceIndex, initials: initials, keepsLiteralTokens: true)
        resolved.sceneCodes = IPTCSceneCode.normalizedValues(
            resolveList(meta.sceneCodes, interpolator: interpolator, filename: filename, ref: snapshot, sequenceIndex: sequenceIndex, initials: initials)
        )
        resolved.subjectCodes = IPTCSubjectCode.normalizedValues(
            resolveList(meta.subjectCodes, interpolator: interpolator, filename: filename, ref: snapshot, sequenceIndex: sequenceIndex, initials: initials)
        )

        var delta = IPTCMetadata()
        var hasChanges = false
        if resolved.title != unresolvedMeta.title { delta.title = resolved.title; hasChanges = true }
        if resolved.localizedTitles != unresolvedMeta.localizedTitles { delta.localizedTitles = resolved.localizedTitles; hasChanges = true }
        if resolved.description != unresolvedMeta.description { delta.description = resolved.description; hasChanges = true }
        if resolved.extendedDescription != unresolvedMeta.extendedDescription { delta.extendedDescription = resolved.extendedDescription; hasChanges = true }
        if resolved.creators != unresolvedMeta.creators { delta.creators = resolved.creators; hasChanges = true }
        if resolved.creatorJobTitle != unresolvedMeta.creatorJobTitle { delta.creatorJobTitle = resolved.creatorJobTitle; hasChanges = true }
        if resolved.descriptionWriter != unresolvedMeta.descriptionWriter { delta.descriptionWriter = resolved.descriptionWriter; hasChanges = true }
        if resolved.credit != unresolvedMeta.credit { delta.credit = resolved.credit; hasChanges = true }
        if resolved.copyright != unresolvedMeta.copyright { delta.copyright = resolved.copyright; hasChanges = true }
        if resolved.rightsUsageTerms != unresolvedMeta.rightsUsageTerms { delta.rightsUsageTerms = resolved.rightsUsageTerms; hasChanges = true }
        if resolved.webStatementOfRights != unresolvedMeta.webStatementOfRights { delta.webStatementOfRights = resolved.webStatementOfRights; hasChanges = true }
        if resolved.digitalImageGUID != unresolvedMeta.digitalImageGUID { delta.digitalImageGUID = resolved.digitalImageGUID; hasChanges = true }
        if resolved.imageSupplierImageID != unresolvedMeta.imageSupplierImageID { delta.imageSupplierImageID = resolved.imageSupplierImageID; hasChanges = true }
        if resolved.imageSuppliers != unresolvedMeta.imageSuppliers { delta.imageSuppliers = resolved.imageSuppliers; hasChanges = true }
        if resolved.jobId != unresolvedMeta.jobId { delta.jobId = resolved.jobId; hasChanges = true }
        if resolved.dateCreated != unresolvedMeta.dateCreated { delta.dateCreated = resolved.dateCreated; hasChanges = true }
        if resolved.city != unresolvedMeta.city { delta.city = resolved.city; hasChanges = true }
        if resolved.sublocation != unresolvedMeta.sublocation { delta.sublocation = resolved.sublocation; hasChanges = true }
        if resolved.provinceState != unresolvedMeta.provinceState { delta.provinceState = resolved.provinceState; hasChanges = true }
        if resolved.country != unresolvedMeta.country { delta.country = resolved.country; hasChanges = true }
        if resolved.countryCode != unresolvedMeta.countryCode { delta.countryCode = resolved.countryCode; hasChanges = true }
        if resolved.event != unresolvedMeta.event { delta.event = resolved.event; hasChanges = true }
        if resolved.instructions != unresolvedMeta.instructions { delta.instructions = resolved.instructions; hasChanges = true }
        if resolved.source != unresolvedMeta.source { delta.source = resolved.source; hasChanges = true }
        if resolved.keywords != unresolvedMeta.keywords { delta.keywords = resolved.keywords; hasChanges = true }
        if resolved.personShown != unresolvedMeta.personShown { delta.personShown = resolved.personShown; hasChanges = true }
        if resolved.organisationsShownNames != unresolvedMeta.organisationsShownNames { delta.organisationsShownNames = resolved.organisationsShownNames; hasChanges = true }
        if resolved.organisationsShownCodes != unresolvedMeta.organisationsShownCodes { delta.organisationsShownCodes = resolved.organisationsShownCodes; hasChanges = true }
        if resolved.sceneCodes != unresolvedMeta.sceneCodes { delta.sceneCodes = resolved.sceneCodes; hasChanges = true }
        if resolved.subjectCodes != unresolvedMeta.subjectCodes { delta.subjectCodes = resolved.subjectCodes; hasChanges = true }

        let writableDelta = (hasChanges && (delta.hasDescriptiveContent || delta.localizedTitles != nil)) ? delta : nil
        return VariableResolutionResult(resolved: resolved, changedDelta: writableDelta)
    }

    private static func resolveScalar(
        _ value: String?,
        interpolator: PresetVariableInterpolator,
        filename: String,
        ref: IPTCMetadata,
        sequenceIndex: Int = 1,
        initials: String = ""
    ) -> String? {
        guard let value, !value.isEmpty else { return value }
        let resolved = interpolator.resolve(
            value,
            filename: filename,
            existingMetadata: ref,
            sequenceIndex: sequenceIndex,
            initials: initials
        )
        return resolved.isEmpty ? nil : resolved
    }

    private static func resolveList(
        _ values: [String],
        interpolator: PresetVariableInterpolator,
        filename: String,
        ref: IPTCMetadata,
        sequenceIndex: Int,
        initials: String = "",
        keepsLiteralTokens: Bool = false
    ) -> [String] {
        values.flatMap { value -> [String] in
            let expanded = interpolator.resolve(
                value,
                filename: filename,
                existingMetadata: ref,
                sequenceIndex: sequenceIndex,
                initials: initials,
                listSeparators: .default
            )
            if keepsLiteralTokens, expanded == value {
                return value.isEmpty ? [] : [value]
            }
            return expanded
                .components(separatedBy: CharacterSet(charactersIn: ",;"))
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }.uniqued()
    }
}

// MARK: - Upload File Row

/// One row in the upload file list: a square thumbnail, filename + RAW/edit/redaction traits,
/// metadata warning icon, and a clear right-aligned pill showing whether the file will render
/// to JPEG or upload as its original.
private struct UploadFileRow: View {
    let url: URL
    let info: UploadFileInfo?
    let status: UploadMetadataStatus?
    let decision: UploadRenderDecision?
    let canMergeSidecar: Bool
    let onMergeSidecar: () -> Void
    let thumbnailService: ThumbnailService

    @State private var thumbnail: NSImage?

    private var hasSecondaryLine: Bool {
        guard let info else { return canMergeSidecar }
        return info.isRaw || info.hasDevelop || info.hasCrop || info.hasSidecarRotation
            || info.isRedacted || canMergeSidecar
    }

    private var editsAreSkipped: Bool {
        if case .original(let skippedEdits) = decision { return skippedEdits }
        return false
    }

    var body: some View {
        HStack(spacing: 8) {
            thumbView
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    metadataIcon
                    Text(url.lastPathComponent)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if hasSecondaryLine {
                    traitBadges
                }
            }
            Spacer(minLength: 6)
            renderOutcomeBadge
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 6)
        .task(id: url) {
            thumbnail = await thumbnailService.loadThumbnail(for: url)
        }
    }

    @ViewBuilder
    private var metadataIcon: some View {
        switch status?.severity {
        case .error:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.red)
                .help("Missing required metadata: \(status?.missingRequired.joined(separator: ", ") ?? "")")
        case .warn:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.orange)
                .help("Missing recommended metadata: \(status?.missingWarn.joined(separator: ", ") ?? "")")
        case .ok, .none:
            EmptyView()
        }
    }

    private var thumbView: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 4)
                .fill(.quaternary)
            if let thumbnail {
                Image(nsImage: thumbnail)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "photo")
                    .font(.system(size: 12))
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(width: 34, height: 34)
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }

    @ViewBuilder
    private var traitBadges: some View {
        HStack(spacing: 6) {
            if info?.isRaw == true {
                Text("RAW")
                    .font(.system(size: 8.5, weight: .semibold))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(.secondary.opacity(0.18), in: Capsule())
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            if info?.hasDevelop == true {
                traitTag(
                    "Edited",
                    systemImage: "slider.horizontal.3",
                    color: editsAreSkipped ? .secondary : .orange,
                    help: editsAreSkipped
                        ? String(localized: "Has develop edits (not rendered while Skip Edited is selected)")
                        : String(localized: "Has develop edits")
                )
            }
            if info?.hasCrop == true {
                traitTag(
                    "Cropped",
                    systemImage: "crop",
                    color: editsAreSkipped ? .secondary : .blue,
                    help: editsAreSkipped
                        ? String(localized: "Cropped (not rendered while Skip Edited is selected)")
                        : String(localized: "Cropped")
                )
            }
            if info?.hasSidecarRotation == true {
                traitTag(
                    "Rotated",
                    systemImage: "rotate.right",
                    color: editsAreSkipped ? .secondary : .blue,
                    help: editsAreSkipped
                        ? String(localized: "Rotated in XMP sidecar (not rendered while Skip Edited is selected)")
                        : String(localized: "Rotated in the XMP sidecar")
                )
            }
            if info?.isRedacted == true {
                Text("Redacted")
                    .font(.system(size: 8.5, weight: .semibold))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(.purple.opacity(0.18), in: Capsule())
                    .foregroundStyle(.purple)
                    .fixedSize()
                    .help("This photo has an Anonymizer. It is always rendered so the original's un-redacted pixels are never uploaded.")
            }
            if canMergeSidecar {
                Button(action: onMergeSidecar) {
                    HStack(spacing: 2) {
                        Image(systemName: "arrow.down.doc")
                            .font(.system(size: 9))
                        Text("Sync sidecar")
                            .font(.system(size: 9.5))
                    }
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .fixedSize()
                .help("Write the .xmp sidecar's metadata (shown in the panel) into this file, so an as-is upload carries it.")
            }
        }
    }

    private func traitTag(_ title: LocalizedStringKey, systemImage: String, color: Color, help: String) -> some View {
        HStack(spacing: 2) {
            Image(systemName: systemImage)
                .font(.system(size: 9))
            Text(title)
                .font(.system(size: 9.5))
        }
        .foregroundStyle(color)
        .fixedSize()
        .help(help)
    }

    @ViewBuilder
    private var renderOutcomeBadge: some View {
        switch decision {
        case .render(let reasons):
            let tint: Color = info?.isRedacted == true ? .purple : .green
            HStack(spacing: 3) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 8.5, weight: .semibold))
                Text("Render JPEG")
                    .font(.system(size: 9.5, weight: .semibold))
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 2.5)
            .background(tint.opacity(0.16), in: Capsule())
            .overlay(Capsule().stroke(tint.opacity(0.32), lineWidth: 0.75))
            .foregroundStyle(tint)
            .fixedSize()
            .help("Will render to JPEG before upload (\(reasons.joined(separator: ", "))).")
        case .original(let skippedEdits):
            let tint: Color = skippedEdits ? .orange : .secondary
            Text("Original")
                .font(.system(size: 9.5, weight: .medium))
                .padding(.horizontal, 6)
                .padding(.vertical, 2.5)
                .background(tint.opacity(0.14), in: Capsule())
                .overlay(Capsule().stroke(tint.opacity(skippedEdits ? 0.32 : 0.2), lineWidth: 0.75))
                .foregroundStyle(tint)
                .fixedSize()
                .help(skippedEdits
                    ? String(localized: "Will upload original file without rendering edits (Skip Edited is selected).")
                    : String(localized: "Will upload original file as-is."))
        case .none:
            Text("Checking…")
                .font(.system(size: 9.5))
                .foregroundStyle(.tertiary)
                .fixedSize()
        }
    }
}
