import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// A compact button + popover surfacing active work and recent background-operation history.
/// Layer 1 lists each operation (count + time); expanding a row reveals
/// Layer 2: the per-file list with destinations and a verification column.
struct ActivityHistoryButton: View {
    var history: ActivityHistoryStore
    var faceViewModel: FaceRecognitionViewModel
    var transcriptionModel: CaptionVoiceMemoBatchTranscriptionModel
    var panes: BrowserPanesModel? = nil
    var receiptLibrary: DeliveryReceiptLibraryModel
    var workflowActivity: DeliveryWorkflowActivityModel
    let onResumeWorkflow: @MainActor (UUID) async -> Bool
    var onOpenFolder: ((URL) -> Void)? = nil
    var isWorking = false
    var overallProgress: Double? = nil
    @State private var isShowingHistory = false

    private var activeAutoDraftPanes: [BrowserViewModel] {
        panes?.panes.filter(\.isRunningAutoDevelopBatch) ?? []
    }

    private var activeTaskSummaries: [String] {
        var summaries: [String] = []
        if faceViewModel.isScanning {
            let title = faceViewModel.scanningOnlyJerseyNumbers ? String(localized: "Jersey Scan") : faceViewModel.scanningIncludesJerseyNumbers ? String(localized: "Face & Jersey Scan") : String(localized: "Face Scan")
            summaries.append("\(title) \(faceViewModel.scanProgress)")
        }
        if transcriptionModel.isRunning {
            summaries.append(String(localized: "Transcribing \(transcriptionModel.savedDraftImageURLs.count)/\(transcriptionModel.activeImageURLs.count)"))
        }
        for pane in activeAutoDraftPanes {
            if let progress = pane.autoDevelopBatchProgress {
                summaries.append("\(progress.actionName) \(progress.completed)/\(progress.total)")
            }
        }
        if let summary = contentSearchDownloadSummary {
            summaries.append(summary)
        }
        return summaries
    }

    private var contentSearchModels: ContentSearchModelManager { .shared }

    /// "Content Search Model 42 % · 3.4 MB/s" while the model downloads.
    private var contentSearchDownloadSummary: String? {
        let models = contentSearchModels
        guard models.isDownloading else { return nil }
        if models.isPreparingModel { return String(localized: "Preparing Content Search Model…") }
        let fraction = Double(models.downloadedByteCount) / Double(max(models.totalByteCount, 1))
        var summary = String(localized: "Content Search Model \(DownloadProgressText.percent(fraction))")
        if let rate = models.bytesPerSecond {
            summary += " · " + DownloadProgressText.rate(rate)
        }
        return summary
    }

    var body: some View {
        let summaries = activeTaskSummaries
        Button {
            isShowingHistory = true
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Group {
                    if summaries.count > 1 {
                        Label("\(summaries.count) Active Tasks", systemImage: "arrow.trianglehead.2.clockwise.rotate.90")
                    } else if faceViewModel.isScanning {
                        let title = faceViewModel.scanningOnlyJerseyNumbers ? String(localized: "Jersey Scan") : faceViewModel.scanningIncludesJerseyNumbers ? String(localized: "Face & Jersey Scan") : String(localized: "Face Scan")
                        Label("\(title) \(faceViewModel.scanProgress)", systemImage: "viewfinder")
                    } else if transcriptionModel.isRunning {
                        Label("Transcribing \(transcriptionModel.savedDraftImageURLs.count)/\(transcriptionModel.activeImageURLs.count)", systemImage: "waveform")
                    } else if let firstAutoDraft = activeAutoDraftPanes.first?.autoDevelopBatchProgress {
                        Label("\(firstAutoDraft.actionName) \(firstAutoDraft.completed)/\(firstAutoDraft.total)", systemImage: "wand.and.stars")
                    } else if let download = contentSearchDownloadSummary {
                        Label(download, systemImage: "arrow.down.circle")
                    } else {
                        Label("Activity", systemImage: "clock.arrow.circlepath")
                    }
                }
                .font(.callout.weight(.medium))
                .monospacedDigit()
                if summaries.count > 1 {
                    Text(summaries.joined(separator: " · "))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .monospacedDigit()
                }
                if isWorking {
                    if let overallProgress {
                        ProgressView(value: overallProgress)
                    } else {
                        ProgressView().progressViewStyle(.linear)
                    }
                }
            }
            .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .popover(isPresented: $isShowingHistory, arrowEdge: .bottom) {
            ActivityHistoryView(
                history: history,
                faceViewModel: faceViewModel,
                transcriptionModel: transcriptionModel,
                panes: panes,
                receiptLibrary: receiptLibrary,
                workflowActivity: workflowActivity,
                onResumeWorkflow: onResumeWorkflow,
                onOpenFolder: onOpenFolder.map { openFolder in
                    { url in
                        isShowingHistory = false
                        openFolder(url)
                    }
                }
            )
        }
    }
}

/// Owns a single Activity resume from evidence validation through awaited navigation. Closing
/// Activity cancels navigation while the callback's durability barrier finishes admitted writes.
@MainActor
@Observable
final class ActivityWorkflowResumeRequest {
    private(set) var pendingIdentifier: UUID?
    @ObservationIgnored private var task: Task<Void, Never>?

    @discardableResult
    func begin(
        _ identifier: UUID,
        model: DeliveryWorkflowActivityModel,
        resume: @escaping @MainActor (UUID) async -> Bool
    ) -> Task<Void, Never>? {
        guard pendingIdentifier == nil else { return nil }
        pendingIdentifier = identifier
        let task = Task { @MainActor in
            defer {
                pendingIdentifier = nil
                self.task = nil
            }
            guard !Task.isCancelled else { return }
            guard await model.requestResume(identifier) else { return }
            guard !Task.isCancelled else {
                await model.abandonResume(identifier)
                return
            }
            // Success transfers ownership to Deadline. Its dismissal of Activity may cancel
            // this task before the callback returns; cancellation cannot undo that handoff.
            if !(await resume(identifier)) {
                await model.abandonResume(identifier)
            }
        }
        self.task = task
        return task
    }

    func cancel() {
        task?.cancel()
    }
}

struct ActivityHistoryView: View {
    var history: ActivityHistoryStore
    var faceViewModel: FaceRecognitionViewModel
    var transcriptionModel: CaptionVoiceMemoBatchTranscriptionModel
    var panes: BrowserPanesModel? = nil
    @Bindable var receiptLibrary: DeliveryReceiptLibraryModel
    @Bindable var workflowActivity: DeliveryWorkflowActivityModel
    let onResumeWorkflow: @MainActor (UUID) async -> Bool
    var onOpenFolder: ((URL) -> Void)? = nil

    enum Filter: String, CaseIterable, Identifiable {
        case all = "All"
        case imports = "Imports"
        case uploads = "Uploads"
        case faceScans = "Face Scans"
        case autoDrafts = "Auto Draft"
        case transcriptions = "Transcriptions"
        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .all: String(localized: "All", comment: "Activity history filter: show every kind of activity")
            case .imports: String(localized: "Imports")
            case .uploads: String(localized: "Uploads")
            case .faceScans: String(localized: "Face Scans")
            case .autoDrafts: String(localized: "Auto Draft")
            case .transcriptions: String(localized: "Transcriptions")
            }
        }
    }
    @State private var filter: Filter = .all
    @State private var expanded: Set<UUID> = []
    @State private var expandedReceipts: Set<UUID> = []
    @State private var pendingReceiptDeletion: DeliveryReceiptActivitySummary?
    @State private var pendingWorkflowDeletion: DeliveryWorkflowActivitySummary?
    @State private var isConfirmingClearHistory = false
    @State private var resumeRequest = ActivityWorkflowResumeRequest()
    @State private var existingFolderPaths: Set<String> = []

    private var activeAutoDraftPanes: [BrowserViewModel] {
        panes?.panes.filter(\.isRunningAutoDevelopBatch) ?? []
    }

    private var hasActiveTasks: Bool {
        faceViewModel.isScanning || transcriptionModel.isRunning || !activeAutoDraftPanes.isEmpty
            || ContentSearchModelManager.shared.isDownloading
    }

    private var allImportedFolderCandidates: [URL] {
        var seen = Set<String>()
        var folders: [URL] = []
        for entry in history.entries where entry.kind == .importJob {
            for url in entry.resolvedImportedFolderURLs {
                let path = url.standardizedFileURL.path
                if seen.insert(path).inserted {
                    folders.append(url.standardizedFileURL)
                }
            }
        }
        return folders
    }

    private var recentImportedFolders: [URL] {
        Array(
            allImportedFolderCandidates
                .filter { existingFolderPaths.contains($0.path) }
                .prefix(8)
        )
    }

    private var filteredEntries: [ActivityEntry] {
        switch filter {
        case .all: return history.entries
        case .imports: return history.entries.filter { $0.kind == .importJob }
        case .uploads: return history.entries.filter { $0.kind == .upload }
        case .faceScans: return history.entries.filter { $0.kind == .faceScan }
        case .autoDrafts: return history.entries.filter { $0.kind == .autoDraft }
        case .transcriptions: return history.entries.filter { $0.kind == .transcription }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Activity History")
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Clear History…") {
                    isConfirmingClearHistory = true
                }
                .controlSize(.small)
                .disabled(history.entries.isEmpty)
                .help("Remove all import, upload, face scan and transcription records")
            }
            Picker("", selection: $filter) {
                ForEach(Filter.allCases) { Text($0.displayName).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityLabel("Activity filter")

            Divider()

            if faceViewModel.isScanning {
                ActiveFaceScanRow(viewModel: faceViewModel)
                Divider()
            }

            ForEach(activeAutoDraftPanes.map { (id: ObjectIdentifier($0), pane: $0) }, id: \.id) { entry in
                if let progress = entry.pane.autoDevelopBatchProgress {
                    ActiveAutoDraftRow(pane: entry.pane, progress: progress)
                    Divider()
                }
            }

            if transcriptionModel.isRunning {
                ActiveTranscriptionRow(model: transcriptionModel)
                Divider()
            }

            if ContentSearchModelManager.shared.isDownloading {
                ActiveContentSearchDownloadRow(models: .shared)
                Divider()
            }

            if (filter == .all || filter == .imports),
               let onOpenFolder,
               !recentImportedFolders.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text("RECENT IMPORTED FOLDERS")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(recentImportedFolders, id: \.path) { folderURL in
                                Button {
                                    onOpenFolder(folderURL)
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: "folder.fill")
                                            .font(.caption2)
                                            .foregroundStyle(Color.accentColor)
                                        Text(folderURL.lastPathComponent)
                                            .font(.caption.weight(.medium))
                                            .lineLimit(1)
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 6))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6)
                                            .stroke(Color.accentColor.opacity(0.24), lineWidth: 1)
                                    )
                                }
                                .buttonStyle(.plain)
                                .help("Open in tab: \(folderURL.path)")
                            }
                        }
                    }
                }
                Divider()
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if filteredEntries.isEmpty {
                        Text(hasActiveTasks ? "No completed activity." : "No recent activity.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 16)
                    } else {
                        ForEach(filteredEntries) { entry in
                            ActivityEntryRow(
                                entry: entry,
                                isExpanded: expanded.contains(entry.id),
                                toggle: { toggle(entry.id) },
                                existingFolderPaths: existingFolderPaths,
                                onOpenFolder: onOpenFolder
                            )
                            Divider()
                        }
                    }

                    // Deadline delivery is deferred to 3.1: only show its sections when
                    // there is something to act on.
                    if !receiptLibrary.receipts.isEmpty {
                        DeliveryReceiptSection(
                            model: receiptLibrary,
                            expanded: $expandedReceipts,
                            pendingDeletion: $pendingReceiptDeletion,
                            export: exportReceiptSummary
                        )
                    }

                    if !workflowActivity.workflows.isEmpty {
                        DeliveryWorkflowSection(
                            model: workflowActivity,
                            pendingDeletion: $pendingWorkflowDeletion,
                            resume: { workflowIdentifier in
                                resumeRequest.begin(
                                    workflowIdentifier,
                                    model: workflowActivity,
                                    resume: onResumeWorkflow
                                )
                            }
                        )
                        .disabled(resumeRequest.pendingIdentifier != nil)
                    }
                }
            }
            .frame(maxHeight: 600)
        }
        .padding(12)
        .frame(minWidth: 420, idealWidth: 680, maxWidth: 900)
        .task(id: allImportedFolderCandidates.map(\.path)) {
            let paths = allImportedFolderCandidates.map(\.path)
            guard !paths.isEmpty else {
                existingFolderPaths = []
                return
            }
            let existing = await Task.detached(priority: .utility) { () -> Set<String> in
                var found = Set<String>()
                for path in paths {
                    if Task.isCancelled { return found }
                    var isDir: ObjCBool = false
                    if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
                        found.insert(path)
                    }
                }
                return found
            }.value
            guard !Task.isCancelled else { return }
            existingFolderPaths = existing
        }
        .accessibilityIdentifier("activity.history")
        .onDisappear { resumeRequest.cancel() }
        .task {
            await receiptLibrary.reload()
            await workflowActivity.reload()
        }
        .confirmationDialog(
            "Clear activity history?",
            isPresented: $isConfirmingClearHistory,
            titleVisibility: .visible
        ) {
            Button("Clear History", role: .destructive) {
                history.clear()
                expanded = []
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the list of past imports, uploads, face scans and transcriptions. Your photos and uploaded files are not changed.")
        }
        .confirmationDialog(
            "Delete this delivery receipt?",
            isPresented: Binding(
                get: { pendingReceiptDeletion != nil },
                set: { if !$0 { pendingReceiptDeletion = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete Receipt", role: .destructive) {
                guard let receipt = pendingReceiptDeletion else { return }
                pendingReceiptDeletion = nil
                Task {
                    if await receiptLibrary.delete(id: receipt.id) {
                        expandedReceipts.remove(receipt.id)
                    }
                }
            }
            Button("Cancel", role: .cancel) { pendingReceiptDeletion = nil }
        } message: {
            Text("This permanently removes the local audit receipt. Delivered files are not changed.")
        }
        .confirmationDialog(
            "Remove this retained delivery workflow?",
            isPresented: Binding(
                get: { pendingWorkflowDeletion != nil },
                set: { if !$0 { pendingWorkflowDeletion = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Remove Workflow and Staging", role: .destructive) {
                guard let workflow = pendingWorkflowDeletion else { return }
                pendingWorkflowDeletion = nil
                Task { _ = await workflowActivity.removeConfirmedWorkflow(workflow.id) }
            }
            Button("Cancel", role: .cancel) { pendingWorkflowDeletion = nil }
        } message: {
            Text("This permanently removes the selected local workflow and any retained staged copies. It does not change delivered remote files or saved receipts.")
        }
        .alert("Delivery Receipt Error", isPresented: Binding(
            get: { receiptLibrary.error != nil },
            set: { if !$0 { receiptLibrary.error = nil } }
        )) {
            Button("OK", role: .cancel) { receiptLibrary.error = nil }
        } message: {
            Text(receiptLibrary.error?.localizedDescription ?? String(localized: "Unknown error"))
        }
        .alert("Delivery Workflow Error", isPresented: Binding(
            get: { workflowActivity.error != nil },
            set: { if !$0 { workflowActivity.error = nil } }
        )) {
            Button("OK", role: .cancel) { workflowActivity.error = nil }
        } message: {
            Text(workflowActivity.error?.localizedDescription ?? String(localized: "Saved delivery workflows are unavailable."))
        }
    }

    private func toggle(_ id: UUID) {
        if expanded.contains(id) { expanded.remove(id) } else { expanded.insert(id) }
    }

    private func exportReceiptSummary(_ receipt: DeliveryReceiptActivitySummary) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "Delivery-\(receipt.id.uuidString.lowercased()).txt"
        panel.message = String(localized: "Export a privacy-preserving receipt summary. Existing files are not overwritten.")
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        Task { await receiptLibrary.exportSummary(id: receipt.id, to: destination) }
    }
}

private struct DeliveryWorkflowSection: View {
    @Bindable var model: DeliveryWorkflowActivityModel
    @Binding var pendingDeletion: DeliveryWorkflowActivitySummary?
    let resume: (UUID) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
                .padding(.vertical, 4)

            HStack {
                Label("Delivery Workflows", systemImage: "shippingbox.and.arrow.backward")
                    .font(.caption.weight(.semibold))
                Spacer()
                if model.isReloading {
                    ProgressView().controlSize(.small)
                }
                Button {
                    Task { await model.reload() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("Reload saved delivery workflows")
                .accessibilityLabel("Reload saved delivery workflows")
                .disabled(model.isReloading)
            }

            if model.workflows.isEmpty, model.isLoaded, !model.isReloading {
                Text("No retained delivery workflows.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 12)
            } else {
                ForEach(model.workflows) { workflow in
                    DeliveryWorkflowRow(
                        workflow: workflow,
                        isBusy: model.isBusy(workflow.id),
                        resume: { resume(workflow.id) },
                        remove: { pendingDeletion = workflow }
                    )
                    Divider()
                }
            }
        }
    }
}

private struct DeliveryWorkflowRow: View {
    let workflow: DeliveryWorkflowActivitySummary
    let isBusy: Bool
    let resume: () -> Void
    let remove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Image(systemName: stageSymbol)
                    .foregroundStyle(stageColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Delivery workflow")
                        .font(.caption.weight(.semibold))
                    Text("\(workflow.stageTitle) · \(workflow.completedItemCount)/\(workflow.itemCount) items")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if isBusy { ProgressView().controlSize(.small) }
            }

            HStack(spacing: 8) {
                if workflow.hasRetainedStaging {
                    Label("Staging retained", systemImage: "externaldrive.fill.badge.checkmark")
                        .foregroundStyle(.secondary)
                }
                if let failureTitle = workflow.failureTitle {
                    Label(failureTitle, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                }
            }
            .font(.caption2)

            HStack(spacing: 10) {
                if MainViewMode.isDeadlineAvailable && workflow.canResume {
                    Button("Resume This Workflow", action: resume)
                        .disabled(isBusy)
                }
                Button("Remove…", role: .destructive, action: remove)
                    .disabled(isBusy)
            }
            .font(.caption)
        }
        .padding(.vertical, 4)
    }

    private var stageSymbol: String {
        switch workflow.stage {
        case .queued: "clock"
        case .staging: "shippingbox"
        case .writing: "pencil.and.list.clipboard"
        case .verifying: "checkmark.magnifyingglass"
        case .preservationVerifying: "doc.badge.gearshape"
        case .uploading: "arrow.up.circle"
        case .remoteConfirming: "network.badge.shield.half.filled"
        case .recordingReceipt: "doc.text"
        case .sent: "checkmark.circle.fill"
        case .failed: "xmark.octagon.fill"
        case .cancelled: "stop.circle.fill"
        }
    }

    private var stageColor: Color {
        switch workflow.stage {
        case .sent: .green
        case .failed: .red
        case .cancelled: .secondary
        default: .accentColor
        }
    }
}

private struct DeliveryReceiptSection: View {
    @Bindable var model: DeliveryReceiptLibraryModel
    @Binding var expanded: Set<UUID>
    @Binding var pendingDeletion: DeliveryReceiptActivitySummary?
    let export: (DeliveryReceiptActivitySummary) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
                .padding(.vertical, 4)

            HStack {
                Label("Delivery Receipts", systemImage: "doc.text.magnifyingglass")
                    .font(.caption.weight(.semibold))
                Spacer()
                if model.isReloading {
                    ProgressView()
                        .controlSize(.small)
                }
                Button {
                    Task { await model.reload() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("Reload delivery receipts")
                .accessibilityLabel("Reload delivery receipts")
                .disabled(model.isReloading)
            }

            if model.receipts.isEmpty, model.isLoaded, !model.isReloading {
                Text("No saved delivery receipts.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 16)
            } else {
                ForEach(model.receipts) { receipt in
                    DeliveryReceiptRow(
                        receipt: receipt,
                        detail: model.detail(for: receipt.id),
                        isExpanded: expanded.contains(receipt.id),
                        isLoading: model.loadingDetailIDs.contains(receipt.id),
                        isDeleting: model.deletingReceiptIDs.contains(receipt.id),
                        toggle: { toggle(receipt.id) },
                        export: { export(receipt) },
                        delete: { pendingDeletion = receipt }
                    )
                    Divider()
                }
            }
        }
    }

    private func toggle(_ id: UUID) {
        if expanded.contains(id) {
            expanded.remove(id)
        } else {
            expanded.insert(id)
            Task { await model.loadDetail(id: id) }
        }
    }
}

private struct DeliveryReceiptRow: View {
    let receipt: DeliveryReceiptActivitySummary
    let detail: DeliveryReceiptActivityDetail?
    let isExpanded: Bool
    let isLoading: Bool
    let isDeleting: Bool
    let toggle: () -> Void
    let export: () -> Void
    let delete: () -> Void

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Button(action: toggle) {
                HStack(spacing: 8) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(width: 10)
                    Image(systemName: receiptStatus.symbolName)
                        .foregroundStyle(receiptStatus.color)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Delivery · \(receipt.evidenceSummary)")
                            .font(.caption)
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.leading)
                        HStack(spacing: 5) {
                            Text(Self.dateFormatter.string(from: receipt.completedAt))
                            Text("·")
                            Text(receiptStatus.title)
                            if receipt.warningCount > 0 {
                                Text(receipt.warningCount == 1 ? String(localized: "· 1 accepted warning") : String(localized: "· \(receipt.warningCount) accepted warnings"))
                            }
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Delivery receipt, \(receipt.evidenceSummary)")
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
            .accessibilityHint(isExpanded ? "Collapse receipt details" : "Expand receipt details")

            if isExpanded {
                Group {
                    if let detail {
                        DeliveryReceiptDetailView(detail: detail)
                    } else if isLoading {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Loading receipt evidence…")
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    } else {
                        Text("Receipt evidence is unavailable.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.leading, 28)

                HStack(spacing: 10) {
                    Button("Export Summary…", action: export)
                    Button("Delete…", role: .destructive, action: delete)
                        .disabled(isDeleting)
                    if isDeleting {
                        ProgressView().controlSize(.small)
                    }
                }
                .font(.caption)
                .padding(.leading, 28)
            }
        }
        .padding(.vertical, 3)
    }

    private var receiptStatus: DeliveryReceiptActivityStatus {
        detail?.status ?? receipt.status
    }
}

private struct DeliveryReceiptDetailView: View {
    let detail: DeliveryReceiptActivityDetail

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .medium
        return formatter
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 3) {
                safeFact("Batch", detail.batchIdentifier.uuidString.lowercased())
                safeFact("Profile", detail.profileIdentifier.uuidString.lowercased())
                safeFact("Connection", detail.destinationIdentifier)
                safeFact("Destination", detail.destinationPath)
                safeFact(
                    "Transport",
                    detail.transportSecurity?.evidenceDescription ?? String(localized: "Legacy receipt — not recorded")
                )
                safeFact("Voice memos", detail.voiceMemoDeliveryPolicy.title)
                safeFact("Started", Self.dateFormatter.string(from: detail.startedAt))
                safeFact("Completed", Self.dateFormatter.string(from: detail.completedAt))
                safeFact(
                    "App",
                    "\(detail.applicationVersion.marketingVersion) (\(detail.applicationVersion.buildNumber))"
                )
            }
            .font(.caption2)

            if !detail.acceptedWarningIdentifiers.isEmpty {
                Text("Batch accepted warnings: \(detail.acceptedWarningIdentifiers.joined(separator: ", "))")
                    .font(.caption2)
            }

            Text("Item evidence")
                .font(.caption.weight(.semibold))

            ForEach(detail.items) { item in
                DeliveryReceiptEvidenceRow(item: item)
            }

            Text("Receipt details intentionally omit filenames, source paths, content hashes, credentials, and editorial metadata values.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(8)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
    }

    @ViewBuilder
    private func safeFact(_ label: LocalizedStringKey, _ value: String) -> some View {
        GridRow {
            Text(label)
                .foregroundStyle(.secondary)
            Text(value)
                .textSelection(.enabled)
        }
    }
}

private struct DeliveryReceiptEvidenceRow: View {
    let item: DeliveryReceiptActivityItemEvidence

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Label("Item \(item.id)", systemImage: item.status.symbolName)
                    .foregroundStyle(item.status.color)
                    .font(.caption.weight(.semibold))
                Spacer()
                Text(item.status.title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Text("\(item.renderSettings.formatIdentifier) · \(item.renderSettings.colorSpaceIdentifier) · \(item.renderSettings.pixelWidth)×\(item.renderSettings.pixelHeight) · \(Self.byteCount(item.deliveredByteSize))")
            Text("Metadata: \(metadataTitle) · Upload: \(uploadTitle) · Remote size: \(remoteTitle)")

            if let voiceMemo = item.voiceMemo {
                Text("Voice memo: delivered · \(Self.byteCount(voiceMemo.deliveredByteSize)) · Upload: \(uploadTitle(voiceMemo.uploadAcknowledgement)) · Remote size: \(remoteTitle(voiceMemo.remoteStatAcknowledgement))")
            } else {
                Text("Voice memo: not delivered")
            }

            if !item.controlledFieldIdentifiers.isEmpty {
                Text("Controlled fields: \(item.controlledFieldIdentifiers.map(\.rawValue).joined(separator: ", "))")
            }
            if !item.metadataIssueIdentifiers.isEmpty {
                Text("Verification issues: \(item.metadataIssueIdentifiers.joined(separator: ", "))")
            }
            if !item.acceptedWarningIdentifiers.isEmpty {
                Text("Accepted warnings: \(item.acceptedWarningIdentifiers.joined(separator: ", "))")
            }
        }
        .font(.caption2)
        .padding(6)
        .background(.background.opacity(0.55), in: RoundedRectangle(cornerRadius: 5))
    }

    private var metadataTitle: String {
        switch item.metadataOutcome {
        case .notPerformed: String(localized: "not performed")
        case .verified: String(localized: "verified")
        case .verifiedWithWarnings: String(localized: "verified with warnings")
        case .failed: String(localized: "failed")
        }
    }

    private var uploadTitle: String {
        uploadTitle(item.uploadAcknowledgement)
    }

    private func uploadTitle(_ acknowledgement: DeliveryUploadAcknowledgement) -> String {
        switch acknowledgement.status {
        case .notAttempted: String(localized: "not attempted")
        case .protocolAcknowledged: String(localized: "protocol acknowledged")
        case .rejected: String(localized: "rejected")
        }
    }

    private var remoteTitle: String {
        remoteTitle(item.remoteStatAcknowledgement)
    }

    private func remoteTitle(_ acknowledgement: DeliveryRemoteStatAcknowledgement) -> String {
        switch acknowledgement.status {
        case .notRequested: String(localized: "not requested")
        case .unavailable: String(localized: "unavailable")
        case .matchesDeliveredByteSize: String(localized: "matches delivered size")
        case .doesNotMatchDeliveredByteSize: String(localized: "does not match delivered size")
        case .notVisibleAfterUpload: String(localized: "sent, not visible on the server (drop box or hot folder)")
        }
    }

    private static func byteCount(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }
}

private extension DeliveryReceiptActivityStatus {
    var symbolName: String {
        switch self {
        case .complete: "checkmark.circle.fill"
        case .warnings: "exclamationmark.circle.fill"
        case .incomplete: "questionmark.circle.fill"
        case .needsReview: "xmark.octagon.fill"
        }
    }

    var color: Color {
        switch self {
        case .complete: .green
        case .warnings: .orange
        case .incomplete: .secondary
        case .needsReview: .red
        }
    }
}

private struct ActivityEntryRow: View {
    let entry: ActivityEntry
    let isExpanded: Bool
    let toggle: () -> Void
    var existingFolderPaths: Set<String> = []
    var onOpenFolder: ((URL) -> Void)? = nil

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            // Layer 1: summary row (click to reveal Layer 2)
            Button(action: { if !entry.files.isEmpty { toggle() } }) {
                HStack(spacing: 8) {
                    Group {
                        if entry.files.isEmpty {
                            Color.clear
                        } else {
                            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 10)

                    Image(systemName: iconName)
                        .foregroundStyle(.secondary)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(entry.summary)
                            .font(.caption)
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        HStack(spacing: 6) {
                            if let title = entry.title, !title.isEmpty {
                                Text(title)
                                Text("·")
                            }
                            Text(Self.dateFormatter.string(from: entry.date))
                            if let security = entry.deliveryTransportSecurity {
                                Text("·")
                                Label(
                                    security.badgeTitle,
                                    systemImage: security.isInsecure
                                        ? "exclamationmark.shield.fill"
                                        : "checkmark.shield.fill"
                                )
                                .foregroundStyle(security.isInsecure ? .orange : .secondary)
                            }
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Image(systemName: entry.isClean ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(entry.isClean ? Color.green : Color.orange)
                        .font(.caption)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(entry.files.isEmpty)
            .accessibilityLabel(entry.summary)
            .accessibilityValue(
                entry.files.isEmpty ? "No file details" : (isExpanded ? "Expanded" : "Collapsed")
            )
            .accessibilityHint(
                entry.files.isEmpty ? "" : (isExpanded ? "Collapse file details" : "Expand file details")
            )

            // Quick-jump folder chips for imported project folders so users can reopen any
            // shoot folder in a tab even after closing tabs.
            if entry.kind == .importJob,
               let onOpenFolder,
               !entry.resolvedImportedFolderURLs.isEmpty {
                let folders = entry.resolvedImportedFolderURLs
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(folders, id: \.path) { folderURL in
                            let exists = existingFolderPaths.contains(folderURL.standardizedFileURL.path)
                            Button {
                                onOpenFolder(folderURL)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: exists ? "folder" : "folder.badge.questionmark")
                                        .font(.caption2)
                                    Text(folderURL.lastPathComponent)
                                        .font(.caption2.weight(.medium))
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    (exists ? Color.accentColor : Color.secondary).opacity(0.11),
                                    in: RoundedRectangle(cornerRadius: 5)
                                )
                                .foregroundStyle(exists ? Color.accentColor : Color.secondary)
                            }
                            .buttonStyle(.plain)
                            .disabled(!exists)
                            .help(exists ? "Open folder in tab: \(folderURL.path)" : "Folder not found: \(folderURL.path)")
                        }
                    }
                }
                .padding(.leading, 28)
            }

            // Layer 2: per-file detail
            if isExpanded && !entry.files.isEmpty {
                ActivityFileTable(files: entry.files, kind: entry.kind)
                    .padding(.leading, 28)
                    .padding(.top, 2)
                if let omitted = entry.omittedSuccessfulFileCount, omitted > 0 {
                    Text(omitted == 1 ? String(localized: "1 more successful file not listed") : String(localized: "\(omitted) more successful files not listed"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 28)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private var iconName: String {
        switch entry.kind {
        case .importJob: "square.and.arrow.down"
        case .upload: "square.and.arrow.up"
        case .faceScan: "viewfinder"
        case .transcription: "waveform"
        case .autoDraft: "wand.and.stars"
        }
    }
}

private struct ActiveContentSearchDownloadRow: View {
    var models: ContentSearchModelManager

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            ContentSearchModelDownloadProgress(models: models)
            Button {
                models.cancel()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.red)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Cancel the content search model download")
            .accessibilityLabel("Cancel content search model download")
        }
        .accessibilityIdentifier("activity.contentSearchDownload.active")
    }
}

private struct ActiveTranscriptionRow: View {
    var model: CaptionVoiceMemoBatchTranscriptionModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                ProgressView().controlSize(.small)
                Text(model.isRequestingCancellation ? "Cancelling transcription…" : "Transcribing voice memos")
                    .font(.caption.weight(.semibold))
                Spacer()
                Button {
                    Task { await model.requestCancellation() }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.red)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(model.isRequestingCancellation)
                .help(model.isRequestingCancellation ? "Cancelling transcription…" : "Cancel this voice memo transcription batch")
                .accessibilityLabel("Cancel voice memo transcription batch")
                .accessibilityIdentifier("activity.transcription.cancel")
            }
            Text("\(model.activeProviderTitle ?? "") · \(model.activeLanguageTitle ?? "")")
                .font(.caption2).foregroundStyle(.secondary)
            ProgressView(value: Double(model.record?.batchProgress?.items.filter { $0.state == .completed }.count ?? 0),
                         total: Double(max(model.activeImageURLs.count, 1)))
            Text(model.statusMessage).font(.caption).textSelection(.enabled)
            ForEach(Array(model.activeImageURLs.enumerated()), id: \.offset) { index, url in
                HStack {
                    Text(url.lastPathComponent).lineLimit(1).help(url.path)
                    Spacer()
                    Text(model.itemStatus(at: index)).foregroundStyle(.secondary)
                }
                .font(.caption2)
            }
            if let error = model.errorMessage {
                Text(error).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
            }
        }
        .accessibilityIdentifier("activity.transcription.active")
    }
}

private struct ActiveAutoDraftRow: View {
    var pane: BrowserViewModel
    let progress: AutoDevelopBatchProgress

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                VStack(alignment: .leading, spacing: 1) {
                    Text(progress.actionName)
                        .font(.caption.weight(.semibold))
                    let detailParts = [
                        pane.currentFolderName,
                        progress.currentFilename.isEmpty ? nil : progress.currentFilename,
                    ].compactMap { $0 }
                    if !detailParts.isEmpty {
                        Text(detailParts.joined(separator: " · "))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer()
                Text("\(progress.completed)/\(progress.total)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Button("Cancel") { pane.cancelAutoDevelopBatch() }
                    .font(.caption)
                    .buttonStyle(.plain)
                    .foregroundStyle(.red)
                    .accessibilityLabel("Cancel Auto Draft")
                    .accessibilityIdentifier("activity.autoDraft.cancel")
            }
            ProgressView(value: progress.fraction)
        }
        .padding(.vertical, 2)
        .accessibilityIdentifier("activity.autoDraft.active")
    }
}

private struct ActiveFaceScanRow: View {
    @Bindable var viewModel: FaceRecognitionViewModel

    private var titleText: String {
        if viewModel.scanningOnlyJerseyNumbers {
            return viewModel.isCancellingScan ? String(localized: "Cancelling jersey scan…") : String(localized: "Scanning jerseys")
        }
        if viewModel.isCancellingScan {
            return viewModel.scanningIncludesJerseyNumbers
                ? String(localized: "Cancelling face & jersey scan…")
                : String(localized: "Cancelling face scan…")
        }
        return viewModel.scanningIncludesJerseyNumbers
            ? String(localized: "Scanning faces & jerseys")
            : String(localized: "Scanning faces")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                VStack(alignment: .leading, spacing: 1) {
                    Text(titleText)
                        .font(.caption.weight(.semibold))
                    if let folder = viewModel.scanningFolderURL {
                        Text(folder.lastPathComponent)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Text(viewModel.scanProgress)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Button("Cancel") { viewModel.cancelScan() }
                    .font(.caption)
                    .buttonStyle(.plain)
                    .foregroundStyle(.red)
                    .disabled(viewModel.isCancellingScan)
            }
            ProgressView(
                value: Double(viewModel.scanProcessedCount),
                total: Double(max(viewModel.scanTotalCount, 1))
            )
        }
        .padding(.vertical, 2)
    }
}

private struct ActivityFileTable: View {
    let files: [ActivityFileRecord]
    let kind: ActivityKind

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text("File").frame(maxWidth: .infinity, alignment: .leading)
                Text((kind == .transcription || kind == .autoDraft) ? "Status" : kind == .importJob ? "Folder" : "Destination").frame(maxWidth: .infinity, alignment: .leading)
                Text("Verified").frame(width: 56, alignment: .center)
            }
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)

            ForEach(files) { file in
                HStack {
                    Text(file.fileName)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(file.succeeded ? .primary : .secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(kind == .transcription ? file.statusDetail ?? (file.succeeded ? String(localized: "Transcript saved") : String(localized: "No transcript saved")) : file.statusDetail ?? displayDestination(file.destination))
                        .lineLimit(kind == .transcription || file.statusDetail != nil ? nil : 1)
                        .help(file.statusDetail ?? "")
                        .truncationMode(.head)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    verificationCell(file.verification)
                        .frame(width: 56, alignment: .center)
                }
                .font(.caption2)
            }
        }
    }

    @ViewBuilder
    private func verificationCell(_ v: ActivityVerification) -> some View {
        switch v {
        case .verified:
            Image(systemName: "checkmark").foregroundStyle(.green)
        case .failed:
            Image(systemName: "xmark").foregroundStyle(.red)
        case .notApplicable:
            Text("–").foregroundStyle(.secondary)
        }
    }

    /// Shows the folder name (or last two path components) rather than the full path.
    private func displayDestination(_ path: String) -> String {
        guard !path.isEmpty else { return "—" }
        let comps = path.split(separator: "/")
        if comps.count >= 2 {
            return comps.suffix(2).joined(separator: "/")
        }
        return comps.last.map(String.init) ?? path
    }
}
