import Combine
import AppKit
import CoreImage
import os.log
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Main View Mode

enum MainViewMode {
    /// Deadline UI is deferred to 3.1; keep its implementation and saved data intact.
    static let isDeadlineAvailable = false

    case planning          // Personal mission & metadata planning calendar/timeline
    case browser           // Organize (default): photo browsing + batch rating & metadata
    case caption           // Review: single-image focus with per-photo metadata on the right
    case deadline          // Delivery preflight and fix-next workspace
    case deliver           // Export files & optional FTP upload workspace
    case metadataReview    // Folder-wide metadata comparison list
    case imageAnalysis     // Source-bound evidence and OSINT workspace
    case comparison        // Revision-bound two-image comparison workspace
    case editing           // Develop: dedicated GPU image editing workspace
    case faceManagement    // Expanded face management (existing)
}

/// A pending on-disk draft is not permission to embed it during navigation or backgrounding.
/// Caption and Metadata Review use their registered buffered-editor/FIFO boundary; explicit Write commands
/// remain separate. Keeping this admission here makes both lifecycle observers share the rule.
@MainActor
enum MetadataAutomaticSaveBoundary {
    enum Trigger { case selectionChange, deactivation }

    static func perform(
        _ trigger: Trigger,
        in workspace: MainViewMode,
        viewModel: MetadataViewModel,
        captionFlush: () throws -> Void,
        commitConfigured: () -> Void
    ) rethrows {
        if workspace == .caption || workspace == .metadataReview {
            // Capture buffered AppKit text even when it has not yet changed the published
            // editing model. Caption selection uses its navigation barrier; Review retains every row.
            if trigger == .deactivation { try captionFlush() }
            return
        }
        // Keyboard navigation (Cmd+N/Cmd+P) and backgrounding leave the field editor focused,
        // so its typed text has not reached the model yet.
        viewModel.captureFocusedEditorText()
        guard viewModel.hasUnpersistedEditorChanges else { return }
        if viewModel.shouldDeferAutomaticCommitForVariables {
            // Never embed literal {variable} tokens automatically: keep the edit as a pending
            // draft that Process Variables (or an explicit Write) resolves later.
            viewModel.keepUnresolvedVariablesAsPendingDraft()
            return
        }
        commitConfigured()
    }
}

/// Lets termination persist the Browser metadata panel, which (unlike Caption) has no FIFO
/// flush coordinator: typed field text and unsaved edits would otherwise be lost on Quit.
/// Writes that must finish before the process exits but cannot fail the quit (Person Shown
/// batches) register as waits and run first. Editors register per model, so a window that
/// closed and reopened keeps the old model's entry (and its failed edit reaches the quit prompt).
@MainActor
final class MetadataEditorTerminationFlush {
    static let shared = MetadataEditorTerminationFlush()

    private struct WaitEntry {
        let key: String
        weak var owner: AnyObject?
        let hasOwner: Bool
        let wait: @MainActor () async -> Void
    }

    private struct ActivityEntry {
        let key: String
        weak var owner: AnyObject?
        let hasOwner: Bool
        let describe: @MainActor () -> [String]
    }

    private var waits: [WaitEntry] = []
    private var editorFlushes: [(key: String, flush: @MainActor () async throws -> Void)] = []
    private var activitySources: [ActivityEntry] = []

    private func pruneDeadEntries() {
        waits.removeAll { $0.hasOwner && $0.owner == nil }
        activitySources.removeAll { $0.hasOwner && $0.owner == nil }
    }

    /// Adds (or replaces, by key) an editor flush. Failures of several editors are combined.
    func registerEditorFlush(_ key: String, _ flush: @escaping @MainActor () async throws -> Void) {
        editorFlushes.removeAll { $0.key == key }
        editorFlushes.append((key, flush))
    }

    func unregisterEditorFlush(_ key: String) {
        editorFlushes.removeAll { $0.key == key }
    }

    /// Adds (or replaces, by key) a wait that runs before the editor flushes.
    func registerWait(
        _ key: String,
        owner: AnyObject? = nil,
        _ wait: @escaping @MainActor () async -> Void
    ) {
        pruneDeadEntries()
        waits.removeAll { $0.key == key }
        waits.append(WaitEntry(key: key, owner: owner, hasOwner: owner != nil, wait: wait))
    }

    /// Adds (or replaces, by key) a description of what this stage is still writing.
    func registerActivity(
        _ key: String,
        owner: AnyObject? = nil,
        _ describe: @escaping @MainActor () -> [String]
    ) {
        pruneDeadEntries()
        activitySources.removeAll { $0.key == key }
        activitySources.append(ActivityEntry(key: key, owner: owner, hasOwner: owner != nil, describe: describe))
    }

    /// "Write All: 340 of 2000 and Person Shown names", or nil when nothing specific is known.
    var pendingActivityDescription: String? {
        pruneDeadEntries()
        let parts = activitySources.flatMap { $0.describe() }
        return parts.isEmpty ? nil : BackgroundOperationMonitor.summary(of: parts)
    }

    func flush() async throws {
        pruneDeadEntries()
        for entry in waits { await entry.wait() }
        var failures: [String] = []
        for entry in editorFlushes {
            do { try await entry.flush() }
            catch { failures.append(error.localizedDescription) }
        }
        guard failures.isEmpty else {
            throw BrowserEditorTerminationError(message: failures.joined(separator: "\n"))
        }
    }

    /// The Browser editor's quit commit for one model: waits for an in-flight folder/workspace
    /// boundary commit (including its discard prompt) rather than committing the same photo
    /// again, and for every running write and metadata batch. Then it saves what is left exactly
    /// as a folder switch would, falling back to a pending draft, so quitting never loses an
    /// edit a folder switch would have kept. Only an edit nothing durable can hold fails it.
    static func commitEditor(
        _ model: MetadataViewModel,
        c2paURLs: @MainActor ([URL]) -> Set<URL>,
        refreshPendingStatus: @MainActor ([URL]) -> Void,
        isOwnedElsewhere: @MainActor () -> Bool
    ) async throws {
        await model.waitForEditorBoundary()
        await model.waitForPendingWritesAndBatches()
        guard !isOwnedElsewhere() else { return }
        let editorURLs = model.selectedURLs
        let outcome = await departingCommit(model, c2paURLs: c2paURLs)
        refreshPendingStatus(editorURLs)
        switch EditorBoundaryDecision.resolve(outcome, canStay: true) {
        case .proceed:
            return
        case .askToDiscard(let message):
            model.saveError = message
            throw BrowserEditorTerminationError(message: message)
        }
    }

    /// Waits for saves already running (they may carry these edits, and History Only drafts
    /// finish asynchronously), then saves whatever is still unsaved and waits for it too.
    static func departingCommit(
        _ model: MetadataViewModel,
        c2paURLs: @MainActor ([URL]) -> Set<URL>
    ) async -> EditorBoundaryCommitOutcome {
        await model.waitForPendingWrites()
        model.captureFocusedEditorText()
        guard model.hasUnpersistedEditorChanges else { return .nothingToCommit }
        let editorURLs = model.selectedURLs
        if model.shouldDeferAutomaticCommitForVariables {
            let failure: String? = await withCheckedContinuation { continuation in
                model.keepUnresolvedVariablesAsPendingDraft { continuation.resume(returning: $0) }
            }
            guard let failure else { return .saved }
            return .failed(message: EditorBoundaryCommitOutcome.failureMessage(
                files: editorURLs.map(\.lastPathComponent).joined(separator: ", "), reason: failure))
        }
        let known = c2paURLs(editorURLs)
        let outcome = await withCheckedContinuation { continuation in
            model.commitDepartingEditor(knownC2PAURLs: known) { continuation.resume(returning: $0) }
        }
        await model.waitForPendingWrites()
        return outcome
    }
}

/// Rename and Move must not race a folder batch (Write All, Process Variables) that is writing
/// the same files. Only those wait for it — with a visible status — and the operation is
/// abandoned if the folder or selection changed meanwhile. Every other command waits only for
/// the editor write chain.
@MainActor
enum MetadataBatchOverlapGate {
    static func perform(
        metadata: MetadataViewModel,
        browser: BrowserViewModel,
        targets: [URL],
        action: String,
        _ operation: @escaping @MainActor () -> Void
    ) {
        guard let kind = metadata.runningBatchOverlapping(targets) else { operation(); return }
        let folder = browser.currentFolderURL
        let selection = browser.selectedImageIDs
        let notice = MetadataPanelNotice(
            title: String(localized: "Waiting for \(kind.displayName) to finish before \(action)…"),
            detail: [], severity: .info)
        metadata.notice = notice
        Task { @MainActor in
            await metadata.waitForBatchOverlapping(targets)
            if metadata.notice?.id == notice.id { metadata.notice = nil }
            guard browser.currentFolderURL == folder, browser.selectedImageIDs == selection else { return }
            operation()
        }
    }
}

/// Calls `onWillClose` when the window hosting this view starts closing, while its content is
/// still mounted (SwiftUI tears the main window's views down after close; the app keeps running).
struct MainWindowCloseObserver: NSViewRepresentable {
    let onWillClose: @MainActor () -> Void

    func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.onWillClose = onWillClose
        return view
    }

    func updateNSView(_ nsView: ObserverView, context: Context) {
        nsView.onWillClose = onWillClose
    }

    static func dismantleNSView(_ nsView: ObserverView, coordinator: ()) {
        nsView.tearDown()
    }

    final class ObserverView: NSView {
        var onWillClose: (@MainActor () -> Void)?
        private nonisolated(unsafe) var observer: NSObjectProtocol?

        func tearDown() {
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            tearDown()
            guard let window else { return }
            observer = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.onWillClose?() }
            }
        }

        deinit {
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }
    }
}

/// Offers ⌘W key-downs aimed at the hosting window to `handleCommandW` before the menu's
/// Close item sees them; returning true consumes the key. A local monitor, because SwiftUI's
/// `Window` scene owns the File ▸ Close item and the window delegate.
struct MainWindowTabCloseKeyMonitor: NSViewRepresentable {
    let handleCommandW: @MainActor (NSWindow) -> Bool

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.handleCommandW = handleCommandW
        return view
    }

    func updateNSView(_ nsView: MonitorView, context: Context) {
        nsView.handleCommandW = handleCommandW
    }

    static func dismantleNSView(_ nsView: MonitorView, coordinator: ()) {
        nsView.tearDown()
    }

    nonisolated static func isCloseChord(_ event: NSEvent) -> Bool {
        // Characters, not the key code: menu key equivalents follow the keyboard layout.
        event.charactersIgnoringModifiers?.lowercased() == "w"
            && event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                .subtracting([.capsLock, .numericPad, .function]) == .command
    }

    final class MonitorView: NSView {
        var handleCommandW: (@MainActor (NSWindow) -> Bool)?
        private nonisolated(unsafe) var monitor: Any?

        func tearDown() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            tearDown()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard MainWindowTabCloseKeyMonitor.isCloseChord(event) else { return event }
                let windowNumber = event.windowNumber
                let consumed = MainActor.assumeIsolated { self?.consumeClose(inWindow: windowNumber) ?? false }
                return consumed ? nil : event
            }
        }

        private func consumeClose(inWindow windowNumber: Int) -> Bool {
            guard let window, window.windowNumber == windowNumber else { return false }
            return handleCommandW?(window) == true
        }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
    }
}

/// Browser editor quit stage failure: nothing durable holds the edit (the write and its pending
/// draft fallback both failed). The message already names the photos and the reason.
nonisolated struct BrowserEditorTerminationError: LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message }
}

enum TemplateCommandTarget: Equatable {
    case metadata
    case develop
}

enum PrimaryWorkspaceTab: String, CaseIterable, Identifiable {
    case planning = "Planning"
    case organize = "Organize"
    case develop = "Develop"
    case review = "Review"
    case deliver = "Deliver"
    case analysis = "Analysis"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .planning: String(localized: "Planning", comment: "Primary workspace tab")
        case .organize: String(localized: "Organize", comment: "Primary workspace tab")
        case .develop: String(localized: "Develop", comment: "Primary workspace tab")
        case .review: String(localized: "Review", comment: "Primary workspace tab")
        case .deliver: String(localized: "Deliver", comment: "Primary workspace tab")
        case .analysis: String(localized: "Analysis", comment: "Primary workspace tab")
        }
    }

    nonisolated static func loadLastOpened(from store: UserDefaults = AppDefaults.store) -> PrimaryWorkspaceTab {
        guard let raw = store.string(forKey: UserDefaultsKeys.lastPrimaryWorkspaceTab),
              let tab = PrimaryWorkspaceTab(rawValue: raw) else {
            return .organize
        }
        return tab
    }

    nonisolated static func saveLastOpened(_ tab: PrimaryWorkspaceTab, to store: UserDefaults = AppDefaults.store) {
        store.set(tab.rawValue, forKey: UserDefaultsKeys.lastPrimaryWorkspaceTab)
    }
}

extension MainViewMode {
    /// Primary toolbar tab highlighted for this workspace, or `nil` for secondary views.
    var primaryWorkspaceTab: PrimaryWorkspaceTab? {
        switch self {
        case .planning: .planning
        case .browser: .organize
        case .editing: .develop
        case .caption: .review
        case .deliver: .deliver
        case .imageAnalysis: .analysis
        default: nil
        }
    }

    /// Develop owns the shared template shortcuts only while its workspace is
    /// active. Every other view intentionally falls back to metadata templates.
    var templateCommandTarget: TemplateCommandTarget {
        self == .editing ? .develop : .metadata
    }

    /// Image Analysis, Planning, and Deliver hide the Browser selection behind their own workspace.
    /// Commands that would trash, move, rename, rotate, or rewrite the files of that hidden
    /// selection are ignored while those workspaces are shown. Planning and Analysis also suppress
    /// hidden-folder export, upload, external editor, transcription, copy, and write-all commands.
    func suppressesHiddenSelectionCommand(_ command: AppCommand) -> Bool {
        guard self == .imageAnalysis || self == .planning || self == .deliver else { return false }
        switch command {
        case .deleteSelected, .moveRejectedToFolder,
             .rotateClockwise, .rotateCounterclockwise,
             .renameSelected, .duplicateSelected,
             .autoDraftSelected, .resetAllEdits, .removeAllIPTC,
             .setRating, .setLabel,
             .processVariablesSelected, .processVariablesAll,
             .showTemplatePalette, .applyTemplateShortcut, .applyDevelopTemplate,
             .pasteIPTCMetadata, .addNewMask, .removeOrResetSelectedEditLayer:
            return true
        case .renderSelected, .advancedExportSelected, .renderAll,
             .saveAsJPEG, .saveAsPNG, .archiveRAW, .renderAndSignSelected,
             .uploadSelected, .uploadAll, .openInExternalEditor,
             .copyIPTCMetadata, .transcribeVoiceMemosSelected, .writeAllPendingMetadata:
            return self == .planning || self == .imageAnalysis
        case .selectPreviousImage, .selectNextImage:
            return self == .planning
        default:
            return false
        }
    }
}

struct FTPUploadItem: Identifiable {
    let id = UUID()
    let urls: [URL]
}

private struct BackupEditedItem: Identifiable {
    let id = UUID()
    let url: URL
}

/// Keeps the credentials sheet's content and source URL in one state value. A
/// `.sheet(item:)` closure that receives a missing URL renders an empty macOS
/// sheet, which presents as a small rounded rectangle on first launch.
private struct C2PADetailPresentation: Identifiable {
    let id = UUID()
    let imageURL: URL
}

/// Pulls the safety and culling command handlers out of the main content chain
/// so the type-checker can finish
/// inside its time budget.
private struct SafetyAndCullingHandlers: ViewModifier {
    let browserViewModel: BrowserViewModel
    let metadataViewModel: MetadataViewModel
    let commandRouter: AppCommandRouter
    let mainViewMode: MainViewMode
    let performAfterMetadataFlush: (@escaping @MainActor () -> Void) -> Void
    @Binding var backupEditedFolderItem: BackupEditedItem?

    func body(content: Content) -> some View {
        content
            .onChange(of: commandRouter.latestDelivery) { _, delivery in
                guard let delivery, !CaptionWorkspaceFlushCoordinator.shared.isTransitioning,
                      !mainViewMode.suppressesHiddenSelectionCommand(delivery.command) else { return }
                switch delivery.command {
                case .backupEditedFiles:
                    if let folder = browserViewModel.currentFolderURL {
                        backupEditedFolderItem = BackupEditedItem(url: folder)
                    }
                case .backupEditedFilesForFolder(let url):
                    backupEditedFolderItem = BackupEditedItem(url: url)
                case .moveRejectedToFolder:
                    performAfterMetadataFlush {
                        MetadataBatchOverlapGate.perform(metadata: metadataViewModel, browser: browserViewModel,
                            targets: browserViewModel.visibleImages.filter { $0.colorLabel == .trash }.map(\.url),
                            action: String(localized: "moving rejected photos")) { browserViewModel.moveRejectedToFolder() }
                    }
                case .openFolder, .openRecentFolder, .setRating, .setLabel,
                     .renderSelected, .advancedExportSelected, .renderAll,
                     .saveAsJPEG, .saveAsPNG, .archiveRAW,
                     .selectPreviousImage, .selectNextImage,
                     .rotateClockwise, .rotateCounterclockwise,
                     .renameSelected, .duplicateSelected,
                     .autoDraftSelected, .resetAllEdits, .removeAllIPTC,
                     .showImport, .showWebImport, .openInInternalEditor, .openInExternalEditor,
                     .deleteSelected,
                     .addNewMask, .removeOrResetSelectedEditLayer, .toggleHDR,
                     .setScopeMode, .toggleGamutClipping,
                     .uploadSelected, .uploadAll,
                     .processVariablesSelected, .processVariablesAll, .transcribeVoiceMemosSelected,
                     .showTemplatePalette, .applyTemplateShortcut, .applyDevelopTemplate,
                     .writeAllPendingMetadata, .openCaptionWorkspace,
                     .openPlanningWorkspace, .openDeliverWorkspace,
                     .openImageAnalysis, .openComparison, .openMetadataReview,
                     .renderAndSignSelected, .copyIPTCMetadata, .pasteIPTCMetadata,
                     .showVariableReference, .showRawMetadata, .showStructuredKeywords,
                     .showKnownPeopleDatabase, .revealFolderInSidebar, .browserTab,
                     .restoreCaptionEditorFocus:
                    break
                }
            }
    }
}

private struct AdvancedExportRequest {
    let urls: [URL]
    let configurations: [AdvancedExportConfiguration]
}

/// When the browse-mode inspector decodes its own scope source for a selection.
enum BrowseScopeLoadPolicy {
    /// Edit mode posts its own scope image; collapsed scopes display nothing, so the
    /// extra 720 px decode is deferred until they are expanded.
    static func shouldDecode(scopesExpanded: Bool, mainViewMode: MainViewMode) -> Bool {
        scopesExpanded && mainViewMode != .editing
    }
}

struct ContentView: View {
    @State private var panes: BrowserPanesModel
    /// The pane every single consumer follows — sidebar folder loads, metadata panel,
    /// face bar, and edit view all bind to this (the focused pane in split view).
    private var browserViewModel: BrowserViewModel { panes.active }
    /// Canonical owner of the sidebar's folder-tree state (favorites, Locations expansion,
    /// subfolders). Always the primary pane, so the sidebar stays stable no
    /// matter which pane is focused — only folder *opening* follows the active pane.
    private var sidebarViewModel: BrowserViewModel { panes.panes[0] }

    /// Open a folder into the active pane. The shared sidebar (primary pane) picks it up
    /// through the scene command router, so it shows even when a non-primary pane opened it.
    private func openFolderInActivePane(_ url: URL, revealInSidebar: Bool) {
        let targetPane = panes.active
        performAfterBrowserEditorCommit {
            targetPane.loadFolder(url: url, revealInSidebar: revealInSidebar)
        }
    }

    /// A sidebar row click: open into the active pane and keep the Locations tree on it.
    private func openSidebarFolder(_ url: URL) {
        openFolderInActivePane(url, revealInSidebar: true)
    }

    /// The sidebar's Locations roots (home folder and mounted volumes).
    @State private var sidebarLocations = SidebarLocations.shared
    @State private var metadataViewModel: MetadataViewModel
    /// A Browser-editor save admitted ahead of a folder or workspace change is still running.
    @State private var isCommittingBrowserEditor = false
    @State private var faceRecognitionViewModel: FaceRecognitionViewModel
    @State private var templateViewModel: TemplateViewModel
    @State private var developTemplateViewModel = DevelopTemplateViewModel()
    /// Reusable Metal live-preview coordinator kept alive across Browser ↔ Develop switches
    /// so re-entering Develop avoids recompiling pipelines, warming CIContexts, and dropping
    /// the speculative adjacent-RAW texture cache.
    @State private var developMetalSession = DevelopMetalPreviewSessionCoordinator()
    @State private var ftpViewModel = FTPViewModel()
    @State private var advancedExportSession: AdvancedExportSession?
    @State private var advancedExportPreparationTask: Task<Void, Never>?
    @State private var advancedExportPreparationRequestID = UUID()
    @State private var pendingAdvancedExportRequest: AdvancedExportRequest?
    @State private var settingsViewModel: SettingsViewModel
    @Environment(\.openSettings) private var openSettings
    @State private var importViewModel: ImportViewModel
    /// Shared, persisted log of recent imports and uploads.
    @State private var activityHistory: ActivityHistoryStore
    /// Privacy-preserving, immutable delivery evidence surfaced alongside Activity history.
    @State private var deliveryReceiptLibrary = DeliveryReceiptLibraryModel()
    /// Privacy-safe discovery and explicit recovery/cleanup for retained delivery workflows.
    @State private var deliveryWorkflowActivity: DeliveryWorkflowActivityModel
    /// Retains migration failures that can happen before this view exists.
    @State private var migrationRecoveryNotices = MigrationRecoveryNoticeCenter.shared

    @State private var isShowingTemplateEditor = false
    @State private var isShowingTemplatePalette = false
    @State private var captionTemplateModeOverride: TemplateApplyMode?
    @State private var isShowingDevelopTemplatePalette = false
    @State private var ftpUploadItem: FTPUploadItem?
    @State private var isShowingSaveTemplateName = false
    @State private var isShowingSaveDevelopTemplateName = false
    @State private var isShowingImport = false
    @State private var isShowingWebImport = false
    /// Height of the main window's content area, used to cap sheet heights without invalidating
    /// `ContentView.body` on every pixel of window resize.
    @State private var windowHeightBox = MainWindowHeightBox()
    @State private var backupEditedFolderItem: BackupEditedItem?
    @State private var isShowingWriteAllC2PAWarning = false
    @State private var isShowingVariableRecovery = false
    @State private var c2paDetailPresentation: C2PADetailPresentation?
    @State private var pendingWriteAllC2PACount = 0
    @State private var saveTemplateName = ""
    @State private var saveDevelopTemplateName = ""
    @State private var saveDevelopTemplateIncludesCrop = false
    @AppStorage(UserDefaultsKeys.metadataPanelWidth) private var metadataPanelWidth: Double = 320
    @State private var mainViewMode: MainViewMode = .browser
    @State private var pendingRestoredSessionImageURL: URL?
    @State private var restoredSessionActiveFolderURL: URL?
    @State private var missionPlanStore = MissionPlanStore.shared
    @State private var planningWorkspaceState = PlanningWorkspaceState()
    @State private var deadlineProfileLibrary: DeadlineProfileLibraryModel
    @State private var deadlineRenameRecipeLibrary = BatchRenameRecipeLibraryModel()
    @State private var deadlineLiveSnapshot = DeadlinePreflightLiveSnapshotModel()
    @State private var deadlineDeliverySession: DeadlineDeliveryProductionSession
    @State private var pendingDeadlineResumeWorkflowIdentifier: UUID?
    @State private var pendingDeadlineCaptionField: MetadataFieldID?
    @State private var isShowingDeadlineStagingActivity = false
    @State private var isShowingDeadlineProfileManager = false
    @State private var navigationSplitViewVisibility: NavigationSplitViewVisibility = .all
    @State private var navigationSplitViewVisibilityBeforeAnalysis: NavigationSplitViewVisibility?
    /// Set while the expanded face view keeps the sidebar it hid on opening; cleared when the
    /// user shows the sidebar again there, so closing the view leaves their choice alone.
    @State private var navigationSplitViewVisibilityBeforeFaceManagement: NavigationSplitViewVisibility?
    /// Defers the Develop transition until the separate full-screen window has
    /// actually been ordered out. Building the editor underneath that key,
    /// always-on-top window can leave AppKit focus handling wedged.
    @State private var opensEditWorkspaceAfterFullScreenDismissal = false
    /// Comparison follows the same focus-safe handoff: freeze the pair, order the dedicated
    /// full-screen window out, and only then construct the comparison workspace.
    @State private var opensComparisonAfterFullScreenDismissal = false
    @State private var faceSelectionState = FaceSelectionState()
    @State private var technicalInspectorState = SidebarTechnicalInspectorState()
    @State private var technicalMetadataTask: Task<Void, Never>?
    @State private var technicalMetadataRequestID: UUID?
    @AppStorage(UserDefaultsKeys.scopesExpanded) private var scopesExpanded = true
    @State private var isRenderingEditedFolder = false
    @State private var renderExportCurrent = 0
    @State private var renderExportTotal = 0
    @State private var renderEditedFolderSuccessCount = 0
    @State private var renderEditedFolderFailureCount = 0
    @State private var renderExportTask: Task<Void, Never>?
    @State private var lastBatchResult: BatchOperationResult?
    @State private var isBatchResultExpanded = false
    /// Folders queued for sequential post-import face scanning (handles multi-subfolder date imports).
    @State private var pendingPostImportFaceScanFolders: [URL] = []
    /// Guards sequential post-import face scans (listing + awaited completion) against re-entrancy.
    @State private var isDrivingPostImportFaceScan = false
    @State private var scopeViewModel = ScopeViewModel()
    @State private var scopeImageTask: Task<Void, Never>?
    @State private var analysisWorkspaceModel = AnalysisWorkspaceModel()
    @State private var comparisonImages: [ImageFile] = []
    @State private var comparisonRenameEvent: ComparisonRenameEvent?
    @State private var comparisonOrigin: ComparisonOriginWorkspace = .browser
    @State private var comparisonInitialLeftRepresentation: ComparisonRepresentation?
    /// The photo in Compare's focused pane. Ratings and labels apply to it explicitly (like
    /// full screen): rating it out of the active filter moves the Browser selection on.
    @State private var comparisonFocusedURL: URL?
    private let uiTestLaunchConfiguration: UITestLaunchConfiguration
    private let commandRouter: AppCommandRouter

    // Keyword-list backup recovery (prompts when a list comes back empty at launch).
    @State private var voiceMemoBatchModel: CaptionVoiceMemoBatchTranscriptionModel
    @State private var isShowingVoiceMemoBatch = false
    @State private var voiceMemoBatchPreparationTask: Task<Void, Never>?

    @State private var isShowingListRecoveryPrompt = false
    @State private var isShowingListBackups = false
    @State private var listRecoveryHandled = false
    /// Names of the lists that read empty when the prompt fired, frozen at that
    /// moment so the alert and sheet describe exactly what was flagged.
    @State private var listRecoveryAffectedNames: [String] = []
    /// Restored active folder waiting for favorites to load before deciding whether
    /// to expand the sidebar's Locations tree to it.
    @State private var restoredActiveFolderAwaitingSidebarReveal: URL?

    init(settingsViewModel: SettingsViewModel, commandRouter: AppCommandRouter,
         faceRecognition: FaceRecognitionViewModel, history: ActivityHistoryStore) {
        let uiTestLaunchConfiguration = UITestLaunchConfiguration.current
        let deliverySession = DeadlineDeliveryProductionSession()
        let thumbnailService = ThumbnailService()
        let fullScreenImageCache = FullScreenImageCache()
        let browser = BrowserViewModel(thumbnailService: thumbnailService, fullScreenImageCache: fullScreenImageCache)
        // Wire face deletion onto every pane (primary now, the split pane when created).
        let configurePane: (BrowserViewModel) -> Void = { [weak faceRecognition] vm in
            vm.onImagesDeleted = { urls in faceRecognition?.deleteFaces(forImageURLs: urls) }
        }
        let panesModel = BrowserPanesModel(
            primary: browser,
            thumbnailService: thumbnailService,
            fullScreenImageCache: fullScreenImageCache
        )
        // Sidebar folder rename/move/trash runs on the primary pane; every other pane showing
        // that folder (or a descendant) must follow it too instead of keeping a dead path.
        let configureWithPanes: (BrowserViewModel) -> Void = { [weak panesModel, weak commandRouter] vm in
            configurePane(vm)
            vm.onRevealFolderInSidebar = { [weak commandRouter, weak panesModel] url in
                // Secondary tabs/split panes don't load `favoriteFolders`; check the current
                // primary sidebar owner before asking Locations to expand.
                if panesModel?.primary.isAtOrBelowFavorite(url) == true { return }
                commandRouter?.send(.revealFolderInSidebar(url))
            }
            // Quit waits for (and the quit prompts list) secondary panes' rating/label/rotate writes.
            // The primary pane registers in `registerTerminationFlushes()` on appear so discarded
            // `ContentView.init` evaluations never perform global side effects.
            if vm !== panesModel?.primary {
                BrowserFieldMutationTermination.register(vm)
            }
            vm.onFolderRelocated = { [weak panesModel, weak vm] oldURL, newURL in
                for pane in panesModel?.panes ?? [] where pane !== vm {
                    pane.followRelocatedFolder(from: oldURL, to: newURL)
                }
            }
            vm.onSubfoldersDiscovered = { [weak panesModel, weak vm] folderURL, discovered in
                guard let primary = panesModel?.primary, primary !== vm else { return }
                primary.noteDiscoveredSubfolders(discovered, for: folderURL)
            }
        }
        configureWithPanes(browser)
        panesModel.configurePane = configureWithPanes
        if !uiTestLaunchConfiguration.isEnabled {
            panesModel.attachSessionStore(BrowserPaneSessionStore.shared)
        }
        _panes = State(initialValue: panesModel)
        _metadataViewModel = State(initialValue: MetadataViewModel(readService: browser.metadataReadService, writeEngine: browser.writeEngine))
        _faceRecognitionViewModel = State(initialValue: faceRecognition)
        _templateViewModel = State(initialValue: TemplateViewModel(
            storage: TemplateStorageService(directoryURL: uiTestLaunchConfiguration.templateRootURL)
        ))
        _settingsViewModel = State(initialValue: settingsViewModel)
        if uiTestLaunchConfiguration.isEnabled,
           let profileStoreURL = uiTestLaunchConfiguration.profileStoreURL {
            _deadlineProfileLibrary = State(initialValue: DeadlineProfileLibraryModel(
                repository: DeadlineProfileRepository(documentURL: profileStoreURL)
            ))
        } else {
            _deadlineProfileLibrary = State(initialValue: DeadlineProfileLibraryModel())
        }
        _activityHistory = State(initialValue: history)
        _voiceMemoBatchModel = State(initialValue: CaptionVoiceMemoBatchTranscriptionModel(activityHistory: history))
        _deadlineDeliverySession = State(initialValue: deliverySession)
        _deliveryWorkflowActivity = State(initialValue: DeliveryWorkflowActivityModel(
            dependencies: .production(session: deliverySession)
        ))
        _pendingDeadlineResumeWorkflowIdentifier = State(initialValue: nil)
        _importViewModel = State(initialValue: ImportViewModel(readService: browser.metadataReadService, writeEngine: browser.writeEngine, activityHistory: history))
        self.uiTestLaunchConfiguration = uiTestLaunchConfiguration
        self.commandRouter = commandRouter
    }

    @Environment(\.openWindow) private var openWindow

    var body: some View {
        contentWithStateHandlers
            .disabled(CaptionWorkspaceFlushCoordinator.shared.isTransitioning)
            .task {
                _ = await settingsViewModel.refreshC2PACertificateStatus(requestID: UUID())
                if MainViewMode.isDeadlineAvailable {
                    await deadlineProfileLibrary.loadIfNeeded()
                    await deadlineRenameRecipeLibrary.loadIfNeeded()
                }
                await deliveryReceiptLibrary.reload()
                await deliveryWorkflowActivity.reload()
                await runUITestWorkflowIfRequested()
            }
            .overlay {
                if mainViewMode == .deadline, MainViewMode.isDeadlineAvailable {
                    DeadlineLiveCaptureObserverView(
                        browserViewModel: browserViewModel,
                        metadataViewModel: metadataViewModel,
                        deadlineProfileLibrary: deadlineProfileLibrary,
                        deadlineRenameRecipeLibrary: deadlineRenameRecipeLibrary,
                        templateViewModel: templateViewModel,
                        ftpViewModel: ftpViewModel,
                        deadlineLiveSnapshot: deadlineLiveSnapshot,
                        advancedExportConfiguration: advancedExportConfiguration
                    )
                }
            }
            .onChange(of: mainViewMode) { _, newMode in
                if newMode != .deadline {
                    Task { await deadlineLiveSnapshot.clear() }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification).receive(on: DispatchQueue.main)) { _ in
                if MainViewMode.isDeadlineAvailable {
                    deadlineLiveSnapshot.refreshValidationPreferences()
                }
                // Settings ▸ Metadata Fields can change what "Incomplete" means while a pane
                // is filtered by it.
                for pane in panes.panes { pane.metadataRequirementsMayHaveChanged() }
            }
            .sheet(isPresented: $isShowingDeadlineProfileManager) {
                DeadlineProfileManagementView(
                    model: deadlineProfileLibrary,
                    onClose: { isShowingDeadlineProfileManager = false }
                )
            }
            .onChange(of: KeywordListsBackupService.shared.recoverableKeys.map(\.relativePath)) { _, keys in
                // A keyword list read empty at launch while a backup exists.
                // Offer to restore — once per launch, and never auto-write.
                if !keys.isEmpty && !listRecoveryHandled {
                    listRecoveryHandled = true
                    listRecoveryAffectedNames = KeywordListsBackupService.shared.recoverableKeys.map(\.displayName)
                    isShowingListRecoveryPrompt = true
                }
            }
            .alert("Some keyword lists look empty", isPresented: $isShowingListRecoveryPrompt) {
                Button("Not Now", role: .cancel) { }
                Button("Restore…") { isShowingListBackups = true }
            } message: {
                Text("These lists came back empty, but local backups are available:\n\n\(listRecoveryAffectedNames.joined(separator: "\n"))\n\nYou can restore an earlier version.")
            }
            .alert(
                migrationRecoveryNotices.notice?.title ?? String(localized: "Some data still needs updating"),
                isPresented: Binding(
                    get: { migrationRecoveryNotices.notice != nil },
                    set: { if !$0 { migrationRecoveryNotices.dismiss() } }
                )
            ) {
                Button("OK") { migrationRecoveryNotices.dismiss() }
            } message: {
                Text(migrationRecoveryNotices.notice?.message ?? "")
            }
            .sheet(isPresented: $isShowingListBackups) {
                KeywordListBackupsSheet(
                    initialKey: KeywordListsBackupService.shared.recoverableKeys.first,
                    recoverableKeys: KeywordListsBackupService.shared.recoverableKeys
                )
            }
    }

    /// Cap sheets at 90% of the window so they don't reach the window's bottom edge.
    private var sheetMaxHeight: CGFloat? {
        let height = windowHeightBox.height
        return height > 0 ? height * 0.9 : nil
    }

    private var contentBase: some View {
        mainContent
            .background(
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { windowHeightBox.height = proxy.size.height }
                        .onChange(of: proxy.size.height) { _, newValue in
                            windowHeightBox.height = newValue
                        }
                }
            )
            .toolbar { toolbarContent }
            .toolbar(removing: .title)
            .navigationTitle(browserViewModel.currentFolderName ?? "Aagedal Photo Agent")
            .background(
                MainWindowTitleSynchronizer(
                    title: browserViewModel.currentFolderName ?? "Aagedal Photo Agent"
                )
            )
            .modifier(ContentViewModifiers(
                panes: panes,
                browserViewModel: browserViewModel,
                metadataViewModel: metadataViewModel,
                ftpViewModel: ftpViewModel,
                faceRecognitionViewModel: faceRecognitionViewModel,
                settingsViewModel: settingsViewModel,
                importViewModel: importViewModel,
                mainViewMode: mainViewMode,
                comparisonFocusedURL: { comparisonFocusedURL },
                commandRouter: commandRouter,
                loadTechnicalMetadata: loadTechnicalMetadata,
                performAfterMetadataFlush: performAfterBrowserEditorCommit,
                selectAdjacentAnalysisImage: selectAdjacentAnalysisImage(offset:),
                onSelectionChanged: {
                    if c2paDetailPresentation != nil { c2paDetailPresentation = nil }
                    if technicalInspectorState.c2paValidation != nil {
                        technicalInspectorState.c2paValidation = nil
                    }
                    cancelAdvancedExportPreparation()
                    recordLastSessionImageIfNeeded()
                },
                technicalInspectorState: technicalInspectorState
            ))
            .onChange(of: browserViewModel.lastClickedImageURL) { _, _ in
                recordLastSessionImageIfNeeded()
            }
            // Single source of truth for the develop-editor gate (multiple enter/exit sites set
            // `mainViewMode`). While editing, suppress speculative full-screen prefetch — its
            // ImageIO XMP parsing races the editor's concurrent sidecar write — and tighten the
            // edited-image cache to relieve the IOSurface memory pressure that amplifies the fault.
            .onChange(of: mainViewMode) { oldMode, mode in
                // Compare and Develop edit/rate their focused photo; keep the Browser selection
                // (and editor) on it even when editing clears an active filter (e.g. Unedited or
                // Auto Draft Review).
                for pane in panes.panes {
                    pane.keepsSelectionThroughFilterChanges = (mode == .comparison || mode == .editing)
                }
                if mode != .browser {
                    pendingRestoredSessionImageURL = nil
                }
                recordLastSessionImageIfNeeded()
                let editing = (mode == .editing)
                browserViewModel.fullScreenImageCache.setPrefetchSuppressed(editing)
                browserViewModel.fullScreenImageCache.setEditingMemoryProfile(editing)
                // Develop shows the live Metal scope and no longer publishes a CPU scope image,
                // so the browse scope must load its own source again when the editor closes,
                // and any detached Develop scope windows should close with the workspace.
                if oldMode == .editing, !editing {
                    DetachedScopeWindowManager.shared.closeAll(in: .develop)
                    reloadBrowseScopeImage()
                }
            }
            .onChange(of: importViewModel.isImporting) { _, isImporting in
                BackgroundOperationMonitor.shared.isImporting = isImporting
            }
            .onChange(of: ftpViewModel.isUploading) { _, isUploading in
                BackgroundOperationMonitor.shared.isUploading = isUploading
            }
            .onChange(of: ftpViewModel.isRendering) { _, isRendering in
                BackgroundOperationMonitor.shared.isRenderingForUpload = isRendering
            }
    }

    private var contentWithSheets: some View {
        contentBase
            .sheet(item: Binding(
                get: { metadataViewModel.voiceMemoVariablePreview },
                set: { newValue in
                    if newValue == nil, let current = metadataViewModel.voiceMemoVariablePreview {
                        metadataViewModel.cancelVoiceMemoVariablePreview(current.id)
                    }
                }
            )) { preview in
                VoiceMemoVariablePreviewView(
                    preview: preview,
                    onConfirm: { metadataViewModel.confirmVoiceMemoVariablePreview(preview.id) },
                    onCancel: { metadataViewModel.cancelVoiceMemoVariablePreview(preview.id) }
                )
            }
            .sheet(isPresented: $isShowingVoiceMemoBatch) {
                CaptionVoiceMemoBatchTranscriptionView(
                    model: voiceMemoBatchModel,
                    reviewOrSaveBusy: metadataViewModel.isSaving || metadataViewModel.isProcessingFolder,
                    providerBusy: FFmpegWhisperSetupModel.shared.isTranscribing,
                    onClose: { isShowingVoiceMemoBatch = false },
                    onReset: { prepareSelectedVoiceMemoBatch(imageURLs: voiceMemoBatchModel.selectedImageURLs,
                        languageIdentifier: voiceMemoBatchModel.selectedLanguageIdentifier) },
                    onSelectLanguage: { language in
                        prepareSelectedVoiceMemoBatch(imageURLs: voiceMemoBatchModel.selectedImageURLs,
                            languageIdentifier: language)
                    }
                )
            }
            .sheet(isPresented: Bindable(metadataViewModel).isShowingPrimaryDevelopRecovery) {
                PrimaryDevelopRecoveryHost(viewModel: metadataViewModel)
            }
            .sheet(isPresented: $isShowingVariableRecovery) {
                VariableConflictRecoveryHost(viewModel: metadataViewModel)
            }
            .sheet(isPresented: $isShowingSaveTemplateName, onDismiss: {
                // Template palette → Save New… ends here; hand Caption its field focus (and
                // Tab traversal) back the way closing the palette does.
                if mainViewMode == .caption { commandRouter.send(.restoreCaptionEditorFocus) }
            }) { saveTemplateSheet }
            .sheet(isPresented: $isShowingSaveDevelopTemplateName) { saveDevelopTemplateSheet }
            .sheet(item: $ftpUploadItem) { item in
                FTPUploadView(
                    viewModel: ftpViewModel,
                    files: item.urls,
                    hasC2PASigningCertificate: settingsViewModel.c2paHasCertificate
                        && C2PASigningService.isAvailable,
                    readService: browserViewModel.metadataReadService,
                    writeEngine: browserViewModel.writeEngine,
                    inMemoryCameraRaw: browserViewModel.currentCameraRawSettings,
                    thumbnailService: browserViewModel.thumbnailService,
                    onStartUpload: { ftpUploadItem = nil }
                )
            }
            .sheet(isPresented: Binding(
                get: { ftpViewModel.isShowingServerForm && ftpUploadItem == nil },
                set: { if !$0, ftpUploadItem == nil { ftpViewModel.isShowingServerForm = false } }
            )) {
                FTPServerForm(viewModel: ftpViewModel)
            }
            .sheet(isPresented: $isShowingDeadlineStagingActivity) {
                ActivityHistoryView(
                    history: activityHistory,
                    faceViewModel: faceRecognitionViewModel,
                    transcriptionModel: voiceMemoBatchModel,
                    panes: panes,
                    receiptLibrary: deliveryReceiptLibrary,
                    workflowActivity: deliveryWorkflowActivity,
                    onResumeWorkflow: { workflowIdentifier in
                        await resumeDeadlineWorkflow(workflowIdentifier)
                    }
                )
            }
            .sheet(item: $advancedExportSession, onDismiss: {
                guard let request = pendingAdvancedExportRequest else { return }
                pendingAdvancedExportRequest = nil
                renderAndSaveEditedFolder(
                    urls: request.urls,
                    configurations: request.configurations
                )
            }) { session in
                AdvancedExportView(
                    session: session,
                    initialConfiguration: advancedExportConfiguration
                ) { configurations in
                    if let primaryConfiguration = configurations.first {
                        applyAdvancedExportConfiguration(primaryConfiguration)
                    }
                    pendingAdvancedExportRequest = AdvancedExportRequest(
                        urls: session.items.map(\.sourceURL),
                        configurations: configurations
                    )
                    advancedExportSession = nil
                }
            }
            .sheet(isPresented: $isShowingImport) { importSheet }
            .sheet(isPresented: $isShowingWebImport) {
                WebImportView(initialFolder: browserViewModel.currentFolderURL) { folder in
                    browserViewModel.loadFolder(url: folder)
                }
            }
            .sheet(item: Bindable(browserViewModel).batchRenameSheetRequest) { request in
                BatchRenameSheet(
                    request: request,
                    executionQuiescence: BatchRenameExecutionQuiescence(
                        prepare: {
                            let workspace = mainViewMode
                            let selection = browserViewModel.selectedImageIDs
                            let isCurrent: @MainActor @Sendable () -> Bool = {
                                mainViewMode == workspace
                                    && browserViewModel.currentFolderURL == request.folderURL
                                    && browserViewModel.selectedImageIDs == selection
                                    && browserViewModel.batchRenameSheetRequest?.id == request.id
                            }
                            try await CaptionWorkspaceFlushCoordinator.shared.prepareForTransition(
                                hasLiveEditor: workspace == .caption || workspace == .metadataReview,
                                isCurrent: isCurrent
                            )
                            browserViewModel.beginRenameQuiescence()
                            do {
                                try await faceRecognitionViewModel.quiesceScanForRename(
                                    in: request.folderURL
                                )
                                try Task.checkCancellation()
                                guard isCurrent() else { throw CancellationError() }
                            } catch {
                                browserViewModel.endRenameQuiescence()
                                faceRecognitionViewModel.endRenameQuiescence(in: request.folderURL)
                                if error is CancellationError { throw error }
                                throw BatchRenameExecutionQuiescenceError.faceScan(
                                    error.localizedDescription
                                )
                            }
                            do {
                                try await analysisWorkspaceModel.beginRenameQuiescence(
                                    in: request.folderURL
                                )
                            } catch {
                                browserViewModel.endRenameQuiescence()
                                faceRecognitionViewModel.endRenameQuiescence(
                                    in: request.folderURL
                                )
                                throw BatchRenameExecutionQuiescenceError.analysis(
                                    error.localizedDescription
                                )
                            }
                            if Task.isCancelled || !isCurrent() {
                                defer {
                                    browserViewModel.endRenameQuiescence()
                                    faceRecognitionViewModel.endRenameQuiescence(in: request.folderURL)
                                }
                                try await analysisWorkspaceModel.cancelRenameQuiescenceBeforeExecution()
                                throw CancellationError()
                            }
                        },
                        complete: { completion in
                            defer {
                                faceRecognitionViewModel.endRenameQuiescence(
                                    in: request.folderURL
                                )
                            }
                            switch completion {
                            case .succeeded(let mappings):
                                do {
                                    try await analysisWorkspaceModel.finishRenameQuiescence(
                                        using: mappings
                                    )
                                } catch {
                                    throw BatchRenameExecutionQuiescenceError.analysis(
                                        error.localizedDescription
                                    )
                                }
                            case .abortedBeforeExecution:
                                defer { browserViewModel.endRenameQuiescence() }
                                do {
                                    try await analysisWorkspaceModel
                                        .cancelRenameQuiescenceBeforeExecution()
                                } catch {
                                    throw BatchRenameExecutionQuiescenceError.analysis(
                                        error.localizedDescription
                                    )
                                }
                            case .executionFailed:
                                await analysisWorkspaceModel.invalidateAfterRenameExecutionFailure()
                            }
                        }
                    ),
                    onSuccess: { presentation, reassociation in
                        for mapping in presentation.mappings {
                            technicalInspectorState.technicalMetadataCache.removeValue(forKey: mapping.sourceURL)
                            technicalInspectorState.technicalMetadataCache.removeValue(forKey: mapping.destinationURL)
                        }
                        let destinations = Dictionary(uniqueKeysWithValues: presentation.mappings.map {
                            ($0.sourceURL.standardizedFileURL, $0.destinationURL.standardizedFileURL)
                        })
                        comparisonImages = comparisonImages.map { image in
                            guard let destination = destinations[image.url.standardizedFileURL] else {
                                return image
                            }
                            return ImageFile(url: destination, relocating: image)
                        }
                        comparisonRenameEvent = ComparisonRenameEvent(mappings: presentation.mappings)
                        // Keep the sheet open when app references need review so its
                        // reassociation report stays visible.
                        browserViewModel.applySuccessfulRename(
                            presentation,
                            dismissSheet: reassociation.succeeded
                        )
                        faceRecognitionViewModel.loadFaceData(
                            for: request.folderURL,
                            cleanupPolicy: settingsViewModel.faceCleanupPolicy
                        )
                        if !reassociation.succeeded,
                           browserViewModel.currentFolderURL?.standardizedFileURL
                            == request.folderURL.standardizedFileURL {
                            browserViewModel.loadFolder(
                                url: request.folderURL,
                                revealInSidebar: false
                            )
                        }
                    },
                    onFailureOrCancellation: { result in
                        for item in request.items {
                            technicalInspectorState.technicalMetadataCache.removeValue(forKey: item.sourceImageURL)
                        }
                        for bundle in result.bundles {
                            if let destination = bundle.destinationImageURL {
                                technicalInspectorState.technicalMetadataCache.removeValue(forKey: destination)
                            }
                        }
                        for residual in result.residuals {
                            technicalInspectorState.technicalMetadataCache.removeValue(forKey: residual.expectedSourceURL)
                            technicalInspectorState.technicalMetadataCache.removeValue(forKey: residual.intendedDestinationURL)
                            if let current = residual.currentURL {
                                technicalInspectorState.technicalMetadataCache.removeValue(forKey: current)
                            }
                        }
                        browserViewModel.recoverAfterRenameFailure(result, request: request)
                    }
                )
            }
            .sheet(item: $backupEditedFolderItem) { item in
                BackupEditedFilesSheet(
                    sourceFolder: item.url,
                    onDismiss: { backupEditedFolderItem = nil }
                )
            }
            .sheet(item: $c2paDetailPresentation) { presentation in
                C2PADetailSheet(
                    imageURL: presentation.imageURL,
                    readService: browserViewModel.metadataReadService,
                    initialValidation: technicalInspectorState.c2paValidation,
                    onValidationChanged: { technicalInspectorState.c2paValidation = $0 }
                )
            }
    }

    private var contentWithAlerts: some View {
        contentWithSheets
            .alert("C2PA Protected Images", isPresented: $isShowingWriteAllC2PAWarning) {
                Button("Cancel", role: .cancel) { }
                Button("Skip C2PA") {
                    performAfterCaptionFlush {
                        metadataViewModel.writeAllPendingChanges(
                            in: browserViewModel.currentFolderURL,
                            images: browserViewModel.images,
                            skipC2PA: true
                        )
                    }
                }
                Button("Write Anyway") {
                    performAfterCaptionFlush {
                        metadataViewModel.writeAllPendingChanges(
                            in: browserViewModel.currentFolderURL,
                            images: browserViewModel.images,
                            skipC2PA: false
                        )
                    }
                }
            } message: {
                let count = pendingWriteAllC2PACount
                if count == 1 {
                    Text("1 pending image has C2PA content credentials in this folder. Writing metadata will invalidate the authenticity chain.")
                } else {
                    Text("\(count) pending images have C2PA content credentials in this folder. Writing metadata will invalidate the authenticity chain.")
                }
            }
            .imageDeletionConfirmation(
                viewModel: browserViewModel,
                isFullScreenHost: false
            )
            // Sidebar folder dialogs: the folder tree rows act on the sidebar's pane (always the
            // primary one), so these must too — not the active pane, or they never appear in split view.
            .alert("Move Folder to Trash", isPresented: Bindable(sidebarViewModel).showTrashSubfolderConfirmation) {
                Button("Cancel", role: .cancel) {
                    sidebarViewModel.pendingTrashSubfolderURL = nil
                }
                Button("Move to Trash", role: .destructive) {
                    sidebarViewModel.trashPendingSubfolder()
                }
            } message: {
                if let url = sidebarViewModel.pendingTrashSubfolderURL {
                    Text("Are you sure you want to move \"\(url.lastPathComponent)\" and all its contents to the Trash?")
                }
            }
            .sheet(isPresented: Bindable(sidebarViewModel).showRenameSubfolderAlert) {
                RenameFolderSheet(viewModel: sidebarViewModel)
            }
            .alert("New Subfolder", isPresented: Bindable(sidebarViewModel).showNewSubfolderAlert) {
                TextField("Name", text: Bindable(sidebarViewModel).newSubfolderName)
                Button("Cancel", role: .cancel) {
                    sidebarViewModel.pendingNewSubfolderParentURL = nil
                }
                Button("Create") {
                    sidebarViewModel.createPendingSubfolder()
                }
            } message: {
                Text("Enter a name for the new subfolder.")
            }
            .alert("Reset All Edits", isPresented: Bindable(browserViewModel).showResetEditsConfirmation) {
                Button("Cancel", role: .cancel) { }
                Button("Reset", role: .destructive) {
                    let affected = browserViewModel.selectedImageIDs
                    browserViewModel.resetAllEditsOnSelected()
                    // If the live edit session is showing image(s) that were just reset,
                    // clear their CRS in memory too — otherwise the develop editor keeps
                    // (or reloads) the stale edits until the async XMP rewrite lands.
                    if !metadataViewModel.selectedURLs.isEmpty,
                       metadataViewModel.selectedURLs.allSatisfy({ affected.contains($0) }) {
                        metadataViewModel.resetCameraRawEdits()
                    }
                }
            } message: {
                let count = browserViewModel.selectedImageIDs.count
                if count == 1 {
                    Text("Reset camera raw edits and crop on 1 image? This cannot be undone.")
                } else {
                    Text("Reset camera raw edits and crop on \(count) images? This cannot be undone.")
                }
            }
            .alert("Remove All IPTC Metadata", isPresented: Bindable(browserViewModel).showRemoveIPTCConfirmation) {
                Button("Cancel", role: .cancel) { }
                Button("Remove", role: .destructive) {
                    browserViewModel.removeIPTCFromImageFiles { [self] in
                        reloadMetadataForSelection()
                    }
                }
            } message: {
                let count = browserViewModel.removeIPTCSelectedURLs.count
                if count == 1 {
                    Text("Remove all IPTC and XMP metadata from 1 image? This writes directly to the files and cannot be undone.")
                } else {
                    Text("Remove all IPTC and XMP metadata from \(count) images? This writes directly to the files and cannot be undone.")
                }
            }
            .confirmationDialog(
                "Remove All IPTC Metadata",
                isPresented: Bindable(browserViewModel).showRemoveIPTCSidecarChoice,
                titleVisibility: .visible
            ) {
                Button("Remove from Image Files Only", role: .destructive) {
                    browserViewModel.removeIPTCFromImageFiles { [self] in
                        reloadMetadataForSelection()
                    }
                }
                Button("Delete XMP Sidecars Only", role: .destructive) {
                    browserViewModel.removeIPTCFromXMPSidecars { [self] in
                        reloadMetadataForSelection()
                    }
                }
                Button("Remove from Both", role: .destructive) {
                    browserViewModel.removeIPTCFromBoth { [self] in
                        reloadMetadataForSelection()
                    }
                }
                Button("Cancel", role: .cancel) { }
            } message: {
                let count = browserViewModel.removeIPTCSelectedURLs.count
                if count == 1 {
                    Text("Some of the 1 selected image has an XMP sidecar file. Where do you want to remove metadata from?")
                } else {
                    Text("Some of the \(count) selected images have an XMP sidecar file. Where do you want to remove metadata from?")
                }
            }
    }

    private var contentWithOverlay: some View {
        contentWithAlerts
            .overlay {
                if isShowingTemplatePalette {
                    Color.black.opacity(0.3)
                        .ignoresSafeArea()
                        .onTapGesture {
                            closeTemplatePalette(restoringGridFocus: true)
                        }
                        .onAppear {
                            templateViewModel.loadTemplates()
                        }
                    TemplatePaletteView(
                        templates: templateViewModel.templates,
                        onApply: { template, mode in
                            let resolvedMode = captionTemplateModeOverride ?? mode
                            closeTemplatePalette(restoringGridFocus: true)
                            // Presenting the picker is read-only and stays reachable during
                            // recovery. Applying a choice still crosses the persistence barrier.
                            performAfterCaptionFlush {
                                applyTemplate(template, mode: resolvedMode)
                            }
                        },
                        onSaveNew: {
                            closeTemplatePalette(restoringGridFocus: false)
                            performAfterCaptionFlush {
                                isShowingSaveTemplateName = true
                            }
                        },
                        onManageTemplates: {
                            closeTemplatePalette(restoringGridFocus: false)
                            settingsViewModel.requestedDestination = .metadataTemplates
                            openSettings()
                        },
                        onDismiss: {
                            closeTemplatePalette(restoringGridFocus: true)
                        }
                    )
                } else if isShowingDevelopTemplatePalette {
                    Color.black.opacity(0.3)
                        .ignoresSafeArea()
                        .onTapGesture {
                            closeDevelopTemplatePalette()
                        }
                        .onAppear {
                            developTemplateViewModel.loadTemplates()
                        }
                    DevelopTemplatePaletteView(
                        templates: developTemplateViewModel.templates,
                        onApply: { template in
                            commandRouter.send(.applyDevelopTemplate(template))
                            closeDevelopTemplatePalette()
                        },
                        onSaveNew: {
                            closeDevelopTemplatePalette()
                            saveDevelopTemplateIncludesCrop = false
                            isShowingSaveDevelopTemplateName = true
                        },
                        onManageTemplates: {
                            closeDevelopTemplatePalette()
                            settingsViewModel.requestedDestination = .developTemplates
                            openSettings()
                        },
                        onDismiss: {
                            closeDevelopTemplatePalette()
                        }
                    )
                }
            }
    }

    private var contentWithFileOperationHandlers: some View {
        contentWithOverlay
            .onChange(of: commandRouter.latestDelivery) { _, delivery in
                guard let delivery, !CaptionWorkspaceFlushCoordinator.shared.isTransitioning,
                      !mainViewMode.suppressesHiddenSelectionCommand(delivery.command) else { return }
                if browserViewModel.isCurrentFolderUnavailable, delivery.command.requiresAvailableFolder { return }
                if delivery.command.actsOnBrowserSelection {
                    browserViewModel.collapseSelectionToFullScreenImage()
                }
                // Export, Save As and FTP warn first when a JPEG would go out without the face
                // blurs its RAW+JPEG sibling has (RedactionPrivacyGuard).
                if delivery.command.publishesSelectionPixels,
                   !confirmPairedJPEGRedaction(allImages: delivery.command.publishesWholeFolder) {
                    return
                }
                switch delivery.command {
                case .renderSelected:
                    let urls = browserViewModel.selectedImages.map(\.url)
                    renderAndSaveEditedFolder(urls: urls)
                case .advancedExportSelected:
                    showAdvancedExportSelected()
                case .renderAll:
                    renderAndSaveEditedFolder()
                case .saveAsJPEG:
                    saveSelectedAs(format: .jpeg)
                case .saveAsPNG:
                    saveSelectedAs(format: .png)
                case .archiveRAW(let format):
                    archiveSelectedRAW(as: format)
                case .renameSelected:
                    // Commit the Browser metadata panel first: a rename moves the files the
                    // panel's unsaved edits are keyed to.
                    performAfterMetadataFileOperation { renameSelectedAfterOverlappingBatch() }
                case .duplicateSelected:
                    performAfterCaptionFlush { browserViewModel.duplicateSelectedImages() }
                case .autoDraftSelected(let options):
                    guard mainViewMode != .editing else { break }
                    performAfterCaptionFlush { runAutoDraftBatchOnSelected(options: options) }
                case .resetAllEdits:
                    performAfterCaptionFlush { browserViewModel.confirmResetAllEdits() }
                case .removeAllIPTC:
                    performAfterCaptionFlush { browserViewModel.confirmRemoveAllIPTC() }
                case .showWebImport:
                    isShowingWebImport = true
                case .showImport:
                    importViewModel.prepareForNewSession()
                    isShowingImport = true
                case .openInInternalEditor:
                    openEditWorkspace()
                case .uploadSelected:
                    // Like the export commands: commit Caption and the metadata panel first so
                    // the upload dialog inspects (and publishes) what the user just typed.
                    performAfterMetadataFileOperation {
                        let urls = browserViewModel.selectedImages.map(\.url)
                        if !urls.isEmpty {
                            ftpUploadItem = FTPUploadItem(urls: urls)
                        } else {
                            browserViewModel.fileOperationNotice = FileOperationNotice(
                                message: String(localized: "Select the photos to upload first."), systemImage: "info.circle")
                        }
                    }
                case .uploadAll:
                    performAfterMetadataFileOperation {
                        let urls = browserViewModel.images.map(\.url)
                        if !urls.isEmpty {
                            ftpUploadItem = FTPUploadItem(urls: urls)
                        } else {
                            browserViewModel.fileOperationNotice = FileOperationNotice(
                                message: String(localized: "Open a folder with photos to upload."), systemImage: "info.circle")
                        }
                    }
                case .browserTab(let tabCommand):
                    performBrowserTabCommand(tabCommand)
                case .openFolder, .openRecentFolder, .setRating, .setLabel,
                     .selectPreviousImage, .selectNextImage,
                     .rotateClockwise, .rotateCounterclockwise,
                     .backupEditedFiles, .backupEditedFilesForFolder,
                     .openInExternalEditor,
                     .deleteSelected, .moveRejectedToFolder,
                     .addNewMask, .removeOrResetSelectedEditLayer, .toggleHDR,
                     .setScopeMode, .toggleGamutClipping,
                     .processVariablesSelected, .processVariablesAll, .transcribeVoiceMemosSelected,
                     .showTemplatePalette, .applyTemplateShortcut, .applyDevelopTemplate,
                     .writeAllPendingMetadata, .openCaptionWorkspace,
                     .openPlanningWorkspace, .openDeliverWorkspace,
                     .openImageAnalysis, .openComparison, .openMetadataReview,
                     .renderAndSignSelected, .copyIPTCMetadata, .pasteIPTCMetadata,
                     .showVariableReference, .showRawMetadata, .showStructuredKeywords,
                     .showKnownPeopleDatabase, .revealFolderInSidebar,
                     .restoreCaptionEditorFocus:
                    break
                }
            }
    }

    private var contentWithNotificationHandlers: some View {
        contentWithFileOperationHandlers
            .modifier(SafetyAndCullingHandlers(
                browserViewModel: browserViewModel,
                metadataViewModel: metadataViewModel,
                commandRouter: commandRouter,
                mainViewMode: mainViewMode,
                performAfterMetadataFlush: performAfterCaptionFlush,
                backupEditedFolderItem: $backupEditedFolderItem
            ))
            .onReceive(NotificationCenter.default.publisher(for: .importStarted)) { notification in
                handleImportStarted(notification)
            }
            .onReceive(NotificationCenter.default.publisher(for: .importCompleted)) { notification in
                handleImportCompleted(notification)
            }
            .onChange(of: faceRecognitionViewModel.isScanning) { wasScanning, isScanning in
                guard wasScanning, !isScanning, !isDrivingPostImportFaceScan, !pendingPostImportFaceScanFolders.isEmpty else { return }
                startNextPostImportFaceScan()
            }
            .onReceive(NotificationCenter.default.publisher(for: .templatesStorageDidChange)) { _ in
                templateViewModel.loadTemplates()
                developTemplateViewModel.loadTemplates()
            }
            .onReceive(NotificationCenter.default.publisher(for: .folderMissionContextDidChange)) { notification in
                if let changedFolder = notification.object as? URL {
                    let changedPath = changedFolder.standardizedFileURL.path
                    let changedPrefix = changedPath.hasSuffix("/") ? changedPath : changedPath + "/"
                    for pane in panes.panes {
                        guard let panePath = pane.currentFolderURL?.standardizedFileURL.path else { continue }
                        if panePath == changedPath || panePath.hasPrefix(changedPrefix) {
                            pane.refreshFolderMissionContext()
                        }
                    }
                    if let facePath = faceRecognitionViewModel.displayedFolderURL?.standardizedFileURL.path,
                       facePath == changedPath || facePath.hasPrefix(changedPrefix) {
                        faceRecognitionViewModel.refreshFolderMissionContext()
                    }
                } else if notification.object == nil {
                    for pane in panes.panes {
                        pane.refreshFolderMissionContext()
                    }
                    faceRecognitionViewModel.refreshFolderMissionContext()
                }
            }
            .onChange(of: commandRouter.latestDelivery) { _, delivery in
                guard let delivery, !CaptionWorkspaceFlushCoordinator.shared.isTransitioning,
                      !mainViewMode.suppressesHiddenSelectionCommand(delivery.command) else { return }
                switch delivery.command {
                case .processVariablesSelected:
                    if metadataViewModel.hasRetainedVariableWrites {
                        // Command-P is also the natural recovery gesture. It must not pass
                        // through the lifecycle gate held by the request it needs to retry.
                        metadataViewModel.retryVariableWrites()
                    } else {
                        let selected = browserViewModel.selectedImages
                        guard !selected.isEmpty else { break }
                        performAfterCaptionFlush { metadataViewModel.processVariablesForImages(selected) }
                    }
                case .processVariablesAll:
                    if metadataViewModel.hasRetainedVariableWrites {
                        metadataViewModel.retryVariableWrites()
                    } else {
                        performAfterCaptionFlush {
                            metadataViewModel.processVariablesInFolder(images: browserViewModel.images)
                        }
                    }
                case .showTemplatePalette:
                    switch mainViewMode.templateCommandTarget {
                    case .metadata:
                        // Opening the palette does not change metadata. The selected action
                        // performs its own flush before applying or saving a template.
                        isShowingTemplatePalette = true
                    case .develop:
                        isShowingDevelopTemplatePalette = true
                    }
                case .applyTemplateShortcut(let slot):
                    switch mainViewMode.templateCommandTarget {
                    case .metadata:
                        performAfterCaptionFlush {
                            templateViewModel.withLoadedTemplates { templates in
                                guard let templates else {
                                    metadataViewModel.notice = MetadataPanelNotice(
                                        title: String(localized: "Templates couldn’t be loaded"),
                                        detail: [templateViewModel.errorMessage ?? String(localized: "Template shortcut \(slot) was not applied.")],
                                        severity: .warning)
                                    return
                                }
                                guard let template = templates.first(where: { $0.shortcutSlot == slot }) else {
                                    metadataViewModel.notice = MetadataPanelNotice(
                                        title: String(localized: "No template is assigned to shortcut \(slot)"),
                                        detail: [String(localized: "Assign a shortcut in the template editor.")],
                                        severity: .info)
                                    return
                                }
                                applyTemplate(template)
                                restoreGridFocus()
                            }
                        }
                    case .develop:
                        developTemplateViewModel.loadTemplates { templates in
                            if let template = templates.first(where: { $0.shortcutSlot == slot }) {
                                commandRouter.send(.applyDevelopTemplate(template))
                            }
                        }
                    }
                case .writeAllPendingMetadata:
                    requestWriteAllPendingMetadata()
                case .transcribeVoiceMemosSelected:
                    prepareSelectedVoiceMemoBatch()
                case .openCaptionWorkspace:
                    openCaptionWorkspace()
                case .openPlanningWorkspace:
                    openPlanningWorkspace()
                case .openDeliverWorkspace:
                    openDeliverWorkspace()
                case .openImageAnalysis:
                    openImageAnalysis()
                case .openComparison:
                    openComparison()
                case .openMetadataReview:
                    leaveEditWorkspaceIfNeeded {
                        setMainViewMode(.metadataReview)
                    }
                case .renderAndSignSelected:
                    renderAndSignSelected()
                case .copyIPTCMetadata:
                    copyIPTCMetadata()
                case .pasteIPTCMetadata:
                    pasteIPTCMetadata()
                case .showStructuredKeywords:
                    openWindow(id: "structuredKeywords")
                case .showKnownPeopleDatabase:
                    openPeopleDatabase()
                case .revealFolderInSidebar(let url):
                    panes.panes[0].revealFolderInSidebar(url, locations: sidebarLocations)
                default:
                    break
                }
            }
    }

    private var contentWithStateHandlers: some View {
        contentWithNotificationHandlers
            .onChange(of: browserViewModel.isFullScreen) { _, isFullScreen in
                guard isFullScreen else {
                    // Selection may have moved while Full Screen paused hidden inspector reloads.
                    let selected = browserViewModel.selectedImages
                    if selected.map(\.url) != metadataViewModel.selectedURLs {
                        metadataViewModel.loadSelectionMetadata(for: selected, folderURL: browserViewModel.currentFolderURL)
                        loadTechnicalMetadata()
                    }
                    return
                }
                // Sync current editing state (including masks) to the ImageFile in place so the
                // fullscreen view has up-to-date local adjustments without triggering an O(N)
                // `images.didSet` cascade.
                if let url = metadataViewModel.selectedURLs.first,
                   metadataViewModel.selectedCount == 1,
                   let index = browserViewModel.validImageIndex(for: url) {
                    let editingCameraRaw = metadataViewModel.editingMetadata.cameraRaw
                    if editingCameraRaw != browserViewModel.images[index].cameraRawSettings {
                        browserViewModel.updateImagesInPlace([url]) { image in
                            image.cameraRawSettings = editingCameraRaw
                        }
                    }
                }
                guard browserViewModel.fullScreenFaceContext == nil else { return }
                browserViewModel.fullScreenFaceContext = BrowserViewModel.FullScreenFaceContext(
                    faceRecognitionViewModel: faceRecognitionViewModel,
                    highlightedFaceID: nil,
                    navigationItems: nil,
                    onNavigateToFace: nil
                )
            }
            .fullScreenImagePresenter(
                viewModel: browserViewModel,
                scopeViewModel: scopeViewModel,
                canOpenComparison: { fullScreenComparisonImages != nil },
                onRequestComparison: openComparisonFromFullScreen,
                onDismissed: { preservedResponderOrSkippedFocus in
                    if opensComparisonAfterFullScreenDismissal {
                        opensComparisonAfterFullScreenDismissal = false
                        setMainViewMode(.comparison)
                        return
                    }
                    if opensEditWorkspaceAfterFullScreenDismissal {
                        opensEditWorkspaceAfterFullScreenDismissal = false
                        openEditWorkspace()
                        return
                    }
                    guard !preservedResponderOrSkippedFocus else { return }
                    if mainViewMode == .browser {
                        browserViewModel.shouldRestoreGridFocus = true
                    } else if mainViewMode == .faceManagement {
                        faceSelectionState.requestKeyboardFocus()
                    }
                }
            )
            .cleanFeedPresenter(controller: CleanFeedController.shared, panes: panes)
            .onDisappear {
                technicalMetadataTask?.cancel()
                technicalMetadataTask = nil
                scopeImageTask?.cancel()
                scopeImageTask = nil
                advancedExportPreparationTask?.cancel()
                advancedExportPreparationTask = nil
                voiceMemoBatchPreparationTask?.cancel()
                voiceMemoBatchPreparationTask = nil
                DetachedScopeWindowManager.shared.closeAll(in: .develop)
            }
            .task {
                await sidebarViewModel.loadFavorites()
                guard !Task.isCancelled else { return }
                sidebarViewModel.loadFavoriteTopLevelSubfolders()
                if let folder = restoredActiveFolderAwaitingSidebarReveal {
                    restoredActiveFolderAwaitingSidebarReveal = nil
                    if panes.active.currentFolderURL?.standardizedFileURL == folder.standardizedFileURL,
                       !sidebarViewModel.isAtOrBelowFavorite(folder) {
                        sidebarViewModel.revealFolderInSidebar(folder, locations: sidebarLocations)
                    }
                }
            }
            .task {
                guard !uiTestLaunchConfiguration.isEnabled else { return }
                guard let activeFolder = await panes.restoreSavedSession() else {
                    pendingRestoredSessionImageURL = nil
                    return
                }
                guard !Task.isCancelled else { return }
                restoredSessionActiveFolderURL = activeFolder.standardizedFileURL
                pendingRestoredSessionImageURL = LastSessionImageStore.load()
                applyPendingRestoredSessionImageSelectionIfReady()
                if sidebarViewModel.hasLoadedFavorites {
                    if !sidebarViewModel.isAtOrBelowFavorite(activeFolder) {
                        sidebarViewModel.revealFolderInSidebar(activeFolder, locations: sidebarLocations)
                    }
                } else {
                    restoredActiveFolderAwaitingSidebarReveal = activeFolder
                }
            }
            .task {
                guard !uiTestLaunchConfiguration.isEnabled else { return }
                // Let initial window presentation and folder loading settle, then compile all
                // Develop + Scope Metal shaders and CoreImage contexts off-main so the first
                // entry into Edit/Develop doesn't stall on shader compilation.
                try? await Task.sleep(for: .milliseconds(800))
                guard !Task.isCancelled else { return }
                let scopePipeline = await Task.detached(priority: .utility) { () -> MetalScopePipeline? in
                    let device = MetalPreviewView.Coordinator.device
                    let queue = MetalPreviewView.Coordinator.commandQueue
                    MetalPipelineStateCache.shared.prewarmDevelopAndScopePipelines(device: device)
                    _ = MetalPreviewView.Coordinator.ciContext
                    return MetalScopePipeline(device: device, commandQueue: queue)
                }.value
                guard !Task.isCancelled else { return }
                if scopeViewModel.metalScopePipeline == nil, let scopePipeline {
                    scopeViewModel.metalScopePipeline = scopePipeline
                    scopeViewModel.metalScopeCoordinator = MetalScopeView.Coordinator(scopePipeline: scopePipeline)
                }
                developMetalSession.prewarmPipelineIfNeeded()
            }
            .onAppear {
                templateViewModel.loadTemplates()
                developTemplateViewModel.loadTemplates()
                ftpViewModel.loadConnections()
                ftpViewModel.activityHistory = activityHistory
                BackgroundOperationMonitor.shared.isImporting = importViewModel.isImporting
                BackgroundOperationMonitor.shared.isUploading = ftpViewModel.isUploading
                BackgroundOperationMonitor.shared.isRenderingForUpload = ftpViewModel.isRendering
                registerTerminationFlushes()
                registerBackgroundOperationSources()
                AnalysisWorkspaceTerminationFlush.shared.register(analysisWorkspaceModel)
            }
            .onChange(of: browserViewModel.visibleImageCount) { _, count in
                applyPendingRestoredSessionImageSelectionIfReady()
                guard count > 0 else { return }
                if mainViewMode == .imageAnalysis,
                   analysisWorkspaceModel.sourceURL == nil,
                   let image = selectedAnalysisImage {
                    analysisWorkspaceModel.requestOpen(image)
                }
            }
            .onChange(of: browserViewModel.isLoading) { _, isLoading in
                if !isLoading {
                    applyPendingRestoredSessionImageSelectionIfReady()
                }
            }
    }

    @ViewBuilder
    private var mainContent: some View {
        NavigationSplitView(columnVisibility: $navigationSplitViewVisibility) {
            workspaceSidebar
                .navigationSplitViewColumnWidth(min: 250, ideal: 320, max: 800)
        } detail: {
            detailContent
                .toolbar { detailToolbarContent }
        }
        // Kept off the long `base`/`body` modifier chains (type-checker budget).
        .background(MainWindowCloseObserver(onWillClose: handleMainWindowWillClose))
        .background(MainWindowTabCloseKeyMonitor(handleCommandW: handleMainWindowCommandW))
        .onChange(of: navigationSplitViewVisibility) { _, visibility in
            // The user showed the sidebar in the expanded face view: theirs from now on.
            if mainViewMode == .faceManagement, visibility != .detailOnly {
                navigationSplitViewVisibilityBeforeFaceManagement = nil
            }
        }
    }

    @ViewBuilder
    private var workspaceSidebar: some View {
        switch mainViewMode {
        case .planning:
            PlanningSidebarView(
                store: missionPlanStore,
                state: planningWorkspaceState,
                activeFolderURL: browserViewModel.currentFolderURL,
                onOpenFolder: { folderURL in
                    openFolderInNewTabOrFocus(folderURL, revealInSidebar: true)
                },
                onApplyMissionToCurrentFolder: { mission in
                    linkMissionToCurrentFolder(mission)
                },
                onIngestMission: { mission in
                    ingestPlannedMission(mission)
                }
            )
        case .editing:
            DevelopScopesSidebarSection(
                browserViewModel: browserViewModel,
                inspectorState: technicalInspectorState,
                scopeViewModel: scopeViewModel,
                settingsViewModel: settingsViewModel,
                commandRouter: commandRouter,
                onLoadC2PADetail: loadC2PADetail,
                onRevealInFinder: revealInFinder,
                croppedResolutionString: croppedResolutionString(metadata:orientation:)
            )
        default:
            sidebar
        }
    }

    /// ⌘W with browser tabs closes the active tab instead of the window (Safari/Finder/Bridge).
    /// With one pane, or outside the Browser, confirms before closing the main window whenever
    /// background work is still running; otherwise closes the window immediately as before.
    private func handleMainWindowCommandW(window: NSWindow) -> Bool {
        if mainViewMode == .browser, !browserViewModel.isFullScreen, panes.hasMultiplePanes {
            performBrowserTabCommand(.closeTab)
            return true
        }
        guard !browserViewModel.isFullScreen else { return false }
        let operations = BackgroundOperationMonitor.shared.activeOperations
        guard !operations.isEmpty else { return false }
        guard NSApp.modalWindow == nil else { return true }

        // Present the confirmation asynchronously so we don't block inside the local event monitor.
        Task { @MainActor [weak window] in
            guard let window, window.isVisible, NSApp.modalWindow == nil else { return }
            let activeNow = BackgroundOperationMonitor.shared.activeOperations
            guard !activeNow.isEmpty else {
                window.performClose(nil)
                return
            }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = String(localized: "Background Work Still Running")
            alert.informativeText = BackgroundOperationMonitor.windowCloseWarningText(for: activeNow)
            alert.addButton(withTitle: String(localized: "Keep Open"))
            alert.addButton(withTitle: String(localized: "Close Window"))
            if alert.runModal() == .alertSecondButtonReturn {
                window.performClose(nil)
            }
        }
        return true
    }

    @ViewBuilder
    private var detailContent: some View {
        VStack(spacing: 0) {
            // Face bar shown full-width for non-browser, non-editing modes
            if browserViewModel.hasImages, mainViewMode == .faceManagement {
                faceBar
                Divider()
            }

            switch mainViewMode {
            case .planning:
                PlanningWorkspaceView(
                    store: missionPlanStore,
                    state: planningWorkspaceState,
                    templates: templateViewModel.templates,
                    settingsViewModel: settingsViewModel,
                    activeFolderURL: browserViewModel.currentFolderURL,
                    onOpenFolder: { folderURL in
                        openFolderInNewTabOrFocus(folderURL, revealInSidebar: true)
                    },
                    onApplyMissionToCurrentFolder: { mission in
                        linkMissionToCurrentFolder(mission)
                    },
                    onIngestMission: { mission in
                        ingestPlannedMission(mission)
                    }
                )
            case .browser:
                browserAndMetadataPanel
            case .deliver:
                DeliverWorkspaceView(
                    browserViewModel: browserViewModel,
                    onAdvancedExport: { urls in
                        guard !urls.isEmpty else { return }
                        guard confirmPairedJPEGRedaction(allImages: false, explicitURLs: urls) else { return }
                        showAdvancedExportSelected(urls: urls)
                    },
                    onRenderEdited: { urls in
                        guard !urls.isEmpty else { return }
                        guard confirmPairedJPEGRedaction(allImages: false, explicitURLs: urls) else { return }
                        renderAndSaveEditedFolder(urls: urls)
                    },
                    onSaveAsJPEG: { urls in
                        guard !urls.isEmpty else { return }
                        guard confirmPairedJPEGRedaction(allImages: false, explicitURLs: urls) else { return }
                        saveSelectedAs(format: .jpeg, urls: urls)
                    },
                    onSaveAsPNG: { urls in
                        guard !urls.isEmpty else { return }
                        guard confirmPairedJPEGRedaction(allImages: false, explicitURLs: urls) else { return }
                        saveSelectedAs(format: .png, urls: urls)
                    },
                    onRenderAndSign: { urls in
                        guard !urls.isEmpty else { return }
                        renderAndSignSelected(urls: urls)
                    },
                    onUploadFTP: { urls in
                        guard !urls.isEmpty else { return }
                        guard confirmPairedJPEGRedaction(allImages: false, explicitURLs: urls) else { return }
                        performAfterMetadataFileOperation {
                            ftpUploadItem = FTPUploadItem(urls: urls)
                        }
                    },
                    onInspectInReview: { imageURL in
                        browserViewModel.selectedImageIDs = [imageURL]
                        browserViewModel.lastClickedImageURL = imageURL
                        openCaptionWorkspace()
                    }
                )
            case .caption:
                CaptionWorkspaceView(
                    metadataViewModel: metadataViewModel,
                    browserViewModel: browserViewModel,
                    settingsViewModel: settingsViewModel,
                    deadlineProfile: MainViewMode.isDeadlineAvailable ? deadlineProfileLibrary.selectedProfile : nil,
                    initialFocusedField: pendingDeadlineCaptionField,
                    isOverlayPresented: isShowingTemplatePalette,
                    onApplyTemplate: { mode in
                        captionTemplateModeOverride = mode
                        isShowingTemplatePalette = true
                    },
                    onClose: {
                        pendingDeadlineCaptionField = nil
                        setMainViewMode(.browser)
                        browserViewModel.shouldRestoreGridFocus = true
                    }
                )
            case .deadline:
                DeadlineWorkspaceView(
                    input: deadlineWorkspaceInput,
                    deliveryDependencies: deadlineDeliveryDependencies,
                    resumeWorkflowIdentifier: pendingDeadlineResumeWorkflowIdentifier,
                    onFixNext: handleDeadlineRemediation,
                    onManageProfiles: {
                        isShowingDeadlineProfileManager = true
                    },
                    onResumeWorkflowConsumed: { workflowIdentifier in
                        if pendingDeadlineResumeWorkflowIdentifier == workflowIdentifier {
                            pendingDeadlineResumeWorkflowIdentifier = nil
                        }
                    },
                    onClose: {
                        setMainViewMode(.browser)
                        browserViewModel.shouldRestoreGridFocus = true
                    }
                )
            case .metadataReview:
                MetadataReviewView(viewModel: browserViewModel)
            case .imageAnalysis:
                AnalysisWorkspaceView(
                    model: analysisWorkspaceModel,
                    folderImages: browserViewModel.imageOnlySortedImages,
                    thumbnailService: browserViewModel.thumbnailService,
                    onSelectImage: { image in
                        // The Browser selection follows once the photo actually opens
                        // (onShownImageChanged); an unsaved-changes prompt may cancel it.
                        analysisWorkspaceModel.requestOpenInCurrentWorkspace(image)
                    },
                    onShownImageChanged: { url in
                        browserViewModel.selectedImageIDs = [url]
                        browserViewModel.lastClickedImageURL = url
                    },
                    onOpenImportedProject: { folderURL in
                        // Close through the unsaved-changes gate, like the Close button: a failed
                        // Analysis save raises Retry Save / Discard / Cancel before leaving.
                        performAfterAnalysisClose {
                            openFolderInActivePane(folderURL, revealInSidebar: true)
                            setMainViewMode(.browser)
                        }
                    },
                    onClose: {
                        setMainViewMode(.browser)
                        browserViewModel.shouldRestoreGridFocus = true
                    }
                )
            case .comparison:
                ComparisonWorkspaceView(
                    images: comparisonImages,
                    navigationImages: browserViewModel.visibleImages,
                    availableImages: browserViewModel.imageOnlySortedImages,
                    fullScreenImageCache: browserViewModel.fullScreenImageCache,
                    origin: comparisonOrigin,
                    initialLeftRepresentation: comparisonInitialLeftRepresentation,
                    liveSource: nil,
                    initialRightSource: nil,
                    allowsSourceReplacement: true,
                    allowsDeletion: true,
                    renameEvent: comparisonRenameEvent,
                    isRenaming: browserViewModel.batchRenameSheetRequest != nil,
                    onFocusedImageChange: { image in
                        comparisonFocusedURL = image.url
                        browserViewModel.selectedImageIDs = [image.url]
                        browserViewModel.lastClickedImageURL = image.url
                    },
                    onRequestDelete: { image in
                        browserViewModel.selectedImageIDs = [image.url]
                        browserViewModel.lastClickedImageURL = image.url
                        performAfterCaptionFlush { browserViewModel.confirmDeleteSelectedImages() }
                    },
                    onClose: { sourceURLs, focusedURL in
                        comparisonFocusedURL = nil
                        browserViewModel.selectedImageIDs = sourceURLs
                        browserViewModel.lastClickedImageURL = focusedURL ?? sourceURLs.first
                        setMainViewMode(.browser)
                        if comparisonOrigin == .fullScreen, focusedURL != nil {
                            browserViewModel.shouldRestoreGridFocus = false
                            Task { @MainActor in
                                // Let SwiftUI remove Compare and restore Browser before creating
                                // a new dedicated key window for the returning full-screen image.
                                await Task.yield()
                                guard mainViewMode == .browser else { return }
                                browserViewModel.isFullScreen = true
                            }
                        } else {
                            browserViewModel.shouldRestoreGridFocus = true
                        }
                    }
                )
            case .editing:
                editingWorkspaceView
            case .faceManagement:
                ExpandedFaceManagementView(
                    viewModel: faceRecognitionViewModel,
                    settingsViewModel: settingsViewModel,
                    selectionState: faceSelectionState,
                    folderURL: browserViewModel.currentFolderURL,
                    images: browserViewModel.images,
                    onLabelImages: { urls, label in
                        browserViewModel.selectedImageIDs = urls
                        browserViewModel.setLabel(label)
                    },
                    onClose: { setMainViewMode(.browser) },
                    onPhotosDeleted: { trashedURLs in
                        browserViewModel.removeDeletedImages(trashedURLs)
                    },
                    isFullScreenOpen: browserViewModel.isFullScreen,
                    onOpenFullScreen: { imageURL, highlightedFaceID in
                        browserViewModel.selectedImageIDs = [imageURL]
                        browserViewModel.lastClickedImageURL = imageURL

                        let navigationItems = highlightedFaceID.flatMap {
                            faceRecognitionViewModel.fullScreenNavigationItems(opening: $0, in: imageURL)
                        }

                        browserViewModel.fullScreenFaceContext = BrowserViewModel.FullScreenFaceContext(
                            faceRecognitionViewModel: faceRecognitionViewModel,
                            highlightedFaceID: highlightedFaceID,
                            navigationItems: navigationItems,
                            onNavigateToFace: { faceID in
                                guard let faceID else { return }
                                if faceRecognitionViewModel.face(byID: faceID) != nil {
                                    faceSelectionState.selectFace(faceID)
                                } else {
                                    faceSelectionState.selectNumber(faceID)
                                }
                            }
                        )
                        browserViewModel.isFullScreen = true
                    },
                    onShowPhotosOfPerson: { name in
                        browserViewModel.personShownNameFilter = name
                        setMainViewMode(.browser)
                    }
                )
                // The review queues ask only about the photos the browser's filters show.
                .onChange(of: FaceReviewScopeKey(
                    browser: ObjectIdentifier(browserViewModel),
                    visibleVersion: browserViewModel.visibleMembershipVersion,
                    isFiltering: browserViewModel.isFilteringActive
                ), initial: true) { _, _ in
                    faceRecognitionViewModel.setReviewPhotoScope(
                        browserViewModel.isFilteringActive ? browserViewModel.visibleImages.map(\.url) : nil
                    )
                }
            }
        }
    }

    // MARK: - People Database Navigation

    private func openPeopleDatabase() {
        openWindow(id: KnownPeopleWindow.id)
    }

    private func togglePeopleDatabase() {
        openPeopleDatabase()
    }

    private func toggleEditWorkspace() {
        if mainViewMode == .editing {
            leaveEditWorkspaceIfNeeded {
                setMainViewMode(.browser)
                browserViewModel.shouldRestoreGridFocus = true
            }
            return
        }
        openEditWorkspace()
    }

    /// Toolbar and workspace-menu transitions live outside `EditWorkspaceView`, so they cannot use
    /// its local exit button. Route them through the same registered flush handler and leave the
    /// editor visible when persistence fails.
    private func leaveEditWorkspaceIfNeeded(_ transition: @escaping @MainActor () -> Void) {
        performAfterBrowserEditorCommit {
            performAfterAnalysisClose {
                performAfterDevelopFlush(reason: .workspaceExit, transition)
            }
        }
    }

    /// Analysis keeps its case editable after a failed save; leaving it from outside the
    /// workspace raises the same Retry Save / Discard / Cancel prompt as its Close button.
    private func performAfterAnalysisClose(_ transition: @escaping @MainActor () -> Void) {
        guard mainViewMode == .imageAnalysis else { transition(); return }
        analysisWorkspaceModel.requestClose(thenPerform: transition)
    }

    private func requestWriteAllPendingMetadata() {
        performAfterCaptionFlush {
            let c2paPending = browserViewModel.images.filter {
                $0.hasPendingMetadataChanges && $0.hasC2PA
            }
            if !c2paPending.isEmpty {
                pendingWriteAllC2PACount = c2paPending.count
                isShowingWriteAllC2PAWarning = true
            } else {
                metadataViewModel.writeAllPendingChanges(
                    in: browserViewModel.currentFolderURL,
                    images: browserViewModel.images
                )
            }
        }
    }

    /// Capture the command's target context before suspending for durable metadata. Folder or
    /// selection replacement abandons the command rather than applying it to a new target set.
    private func performAfterMetadataFileOperation(_ operation: @escaping @MainActor () -> Void) {
        let folder = browserViewModel.currentFolderURL
        let selection = browserViewModel.selectedImageIDs
        performAfterCaptionFlush {
            guard browserViewModel.currentFolderURL == folder,
                  browserViewModel.selectedImageIDs == selection else { return }
            Task { @MainActor in
                // Paste/Copy IPTC and file exports act on disk (or the editor) state: commit the
                // Browser panel's typed and unsaved edits first so they are neither lost nor stale.
                do { try await commitBrowserMetadataEditor() }
                catch { return }
                guard browserViewModel.currentFolderURL == folder,
                      browserViewModel.selectedImageIDs == selection else { return }
                operation()
            }
        }
    }

    /// Browser-mode counterpart of the Caption flush: captures the focused field's typed text
    /// and saves unsaved edits with the configured write mode, waiting for the write to finish.
    /// Literal variable tokens are kept as a pending draft rather than embedded.
    private func commitBrowserMetadataEditor() async throws {
        // Rename and Copy/Paste IPTC must wait for saves already running in every workspace —
        // Caption's Write / Write & Next and deactivation commits share this write chain — even
        // when the editor itself has nothing new to commit.
        await metadataViewModel.waitForPendingWrites()
        guard !metadataEditorIsOwnedElsewhere else { return }
        metadataViewModel.captureFocusedEditorText()
        guard metadataViewModel.hasUnpersistedEditorChanges else { return }
        let editorURLs = metadataViewModel.selectedURLs
        if metadataViewModel.shouldDeferAutomaticCommitForVariables {
            let failure: String? = await withCheckedContinuation { continuation in
                metadataViewModel.keepUnresolvedVariablesAsPendingDraft { continuation.resume(returning: $0) }
            }
            await metadataViewModel.waitForPendingWrites()
            browserViewModel.refreshPendingStatusBatch(for: editorURLs)
            if let failure { throw CaptionWorkspaceFlushError.persistenceFailed(failure) }
            return
        }
        let mode = metadataViewModel.editorWriteMode(knownC2PAURLs: browserViewModel.c2paURLs(among: editorURLs))
        let result = await withCheckedContinuation { continuation in
            metadataViewModel.commitEditsReportingResult(mode: mode) { continuation.resume(returning: $0) }
        }
        await metadataViewModel.waitForPendingWrites()
        browserViewModel.refreshPendingStatusBatch(for: editorURLs)
        switch result {
        case .succeeded: return
        case .failed(let message), .cancelled(let message):
            throw CaptionWorkspaceFlushError.persistenceFailed(message)
        }
    }

    /// Workspaces whose shared editor state another owner persists: Caption and Metadata Review
    /// through the Caption FIFO (its own quit stage), and Develop through its sidecar-only
    /// Primary/named-version writes (the Develop stage). A generic metadata commit there would
    /// capture a second copy of those edits with the wrong write mode.
    private var metadataEditorIsOwnedElsewhere: Bool {
        mainViewMode == .caption || mainViewMode == .metadataReview || mainViewMode == .editing
    }

    /// Quit-time Browser editor stage registrations, keyed per model so a closed-and-reopened
    /// window never replaces the old model's entries.
    private func registerTerminationFlushes() {
        let flush = MetadataEditorTerminationFlush.shared
        let model = metadataViewModel
        let faces = faceRecognitionViewModel
        BrowserFieldMutationTermination.register(panes.primary)
        flush.registerEditorFlush(Self.terminationKey("editor", model)) {
            try await MetadataEditorTerminationFlush.commitEditor(
                model,
                c2paURLs: { browserViewModel.c2paURLs(among: $0) },
                refreshPendingStatus: { browserViewModel.refreshPendingStatusBatch(for: $0) },
                isOwnedElsewhere: { metadataEditorIsOwnedElsewhere }
            )
        }
        flush.registerWait(Self.terminationKey("personShown", faces), owner: faces) { [weak faces] in
            await faces?.waitForPendingPersonShownWritesAndRecords()
        }
        flush.registerActivity(Self.terminationKey("activity", model), owner: model) { [weak model, weak faces] in
            guard let model else { return [] }
            var parts: [String] = []
            if let batch = model.runningBatchDescription { parts.append(batch) }
            if faces?.hasPendingFieldMutationWrites == true { parts.append(String(localized: "Person Shown names")) }
            if model.isSaving || model.hasUnpersistedEditorChanges { parts.append(String(localized: "metadata panel edits")) }
            return parts
        }
    }

    /// Rename moves files a running folder batch may be writing; wait for that batch first.
    private func renameSelectedAfterOverlappingBatch() {
        MetadataBatchOverlapGate.perform(metadata: metadataViewModel, browser: browserViewModel,
            targets: Array(browserViewModel.selectedImageIDs), action: String(localized: "renaming")) {
            browserViewModel.renameSelected()
        }
    }

    private static func terminationKey(_ role: String, _ object: AnyObject) -> String {
        "\(role)-\(ObjectIdentifier(object).hashValue)"
    }

    /// Lists the window-owned background writers in the quit warning.
    private func registerBackgroundOperationSources() {
        let metadata = metadataViewModel
        let faces = faceRecognitionViewModel
        let voiceMemos = voiceMemoBatchModel
        let paneCoordinator = panes
        BackgroundOperationMonitor.shared.registerSource("mainWindow") {
            var running: [String] = []
            if metadata.isProcessingFolder { running.append(String(localized: "a metadata batch write")) }
            if faces.hasPendingFieldMutationWrites { running.append(String(localized: "a Person Shown write")) }
            if voiceMemos.isRunning { running.append(String(localized: "a voice memo transcription batch")) }
            if faces.isScanning { running.append(String(localized: "a face scan")) }
            if paneCoordinator.panes.contains(where: \.isRunningAutoDevelopBatch) {
                running.append(String(localized: "an Auto Draft batch"))
            }
            return running
        }
    }

    /// Closing the main window keeps the app running but tears this view down: Caption and
    /// Review unregister without capturing, and a failed Analysis save would vanish with its
    /// weakly registered model. Capture and start saving everything now, while the editors are
    /// still mounted.
    ///
    /// The close is not vetoed: SwiftUI's `Window` scene owns the NSWindow delegate, and
    /// replacing or proxying it to answer `windowShouldClose` would break SwiftUI's own window
    /// handling. Instead the model's quit entry is re-registered with the state captured here
    /// (it holds only the models, never this dismantled view), so an edit that could not be kept
    /// at close is retried at quit and reaches the quit prompt even after the window reopens.
    private func handleMainWindowWillClose() {
        panes.flushPendingSessionSave()
        let caption = CaptionWorkspaceFlushCoordinator.shared
        if caption.hasRegisteredHandler {
            do { try caption.enqueueFlushAll() }
            catch { metadataViewModel.saveError = error.localizedDescription }
        }
        let model = metadataViewModel
        if !metadataEditorIsOwnedElsewhere {
            model.captureFocusedEditorText()
            if model.shouldDeferAutomaticCommitForVariables {
                model.keepUnresolvedVariablesAsPendingDraft()
            } else if model.hasUnpersistedEditorChanges {
                model.commitDepartingEditor(
                    knownC2PAURLs: browserViewModel.c2paURLs(among: model.selectedURLs)) { _ in }
            }
        }
        let editorKey = Self.terminationKey("editor", model)
        let needsClosedWindowEditorRetention = model.isSaving
            || model.hasUnpersistedEditorChanges
            || model.isProcessingFolder
            || model.saveError != nil
            || model.hasRetainedPrimaryDevelopWrites
        if needsClosedWindowEditorRetention {
            let browser = browserViewModel
            let ownedElsewhere = metadataEditorIsOwnedElsewhere
            MetadataEditorTerminationFlush.shared.registerEditorFlush(editorKey) {
                try await MetadataEditorTerminationFlush.commitEditor(
                    model,
                    c2paURLs: { browser.c2paURLs(among: $0) },
                    refreshPendingStatus: { browser.refreshPendingStatusBatch(for: $0) },
                    isOwnedElsewhere: { ownedElsewhere }
                )
            }
        } else {
            MetadataEditorTerminationFlush.shared.unregisterEditorFlush(editorKey)
        }
        if analysisWorkspaceModel.hasPendingTerminationWork {
            AnalysisWorkspaceTerminationFlush.shared.retainUntilTermination(analysisWorkspaceModel)
        }
    }

    private func resumeDeadlineWorkflow(_ identifier: UUID) async -> Bool {
        guard MainViewMode.isDeadlineAvailable else { return false }
        let workspace = mainViewMode
        let folder = browserViewModel.currentFolderURL
        let selection = browserViewModel.selectedImageIDs
        do {
            try await CaptionWorkspaceFlushCoordinator.shared.prepareForTransition(
                hasLiveEditor: workspace == .caption || workspace == .metadataReview,
                isCurrent: {
                    mainViewMode == workspace
                        && browserViewModel.currentFolderURL == folder
                        && browserViewModel.selectedImageIDs == selection
                }
            )
            pendingDeadlineResumeWorkflowIdentifier = identifier
            isShowingDeadlineStagingActivity = false
            setMainViewMode(.deadline)
            return true
        } catch is CancellationError {
            return false
        } catch {
            if workspace == .metadataReview { browserViewModel.errorMessage = error.localizedDescription }
            else { metadataViewModel.saveError = error.localizedDescription }
            return false
        }
    }

    /// Folder switches, folder closes and workspace exits leave the Browser editor's photos.
    /// Save them first — with the editor's own mode and folder, before the browser arrays are
    /// replaced — then run the usual flush. A failed write keeps a pending draft and continues.
    /// When nothing durable can hold the edit (a read-only card), ask whether to discard it and
    /// continue or stay, so Close Folder, Open Folder and workspace exits are never a dead end.
    private func performAfterBrowserEditorCommit(_ operation: @escaping @MainActor () -> Void) {
        let workspace = mainViewMode
        guard workspace == .browser || workspace == .faceManagement,
              !CaptionWorkspaceFlushCoordinator.shared.isTransitioning else {
            performAfterCaptionFlush(operation)
            return
        }
        metadataViewModel.captureFocusedEditorText()
        guard metadataViewModel.hasUnpersistedEditorChanges || metadataViewModel.isSaving else {
            performAfterCaptionFlush(operation)
            return
        }
        guard !isCommittingBrowserEditor else { return }
        isCommittingBrowserEditor = true
        // Tracked so a quit during this commit (or its discard prompt) waits for it instead of
        // committing the same photo again and stacking a second prompt.
        metadataViewModel.trackEditorBoundary(Task { @MainActor in
            defer { isCommittingBrowserEditor = false }
            let editorURLs = metadataViewModel.selectedURLs
            let outcome = await commitDepartingBrowserEditor()
            browserViewModel.refreshPendingStatusBatch(for: editorURLs)
            switch EditorBoundaryDecision.resolve(outcome, canStay: true) {
            case .proceed(let attention):
                guard mainViewMode == workspace else { return }
                performAfterCaptionFlush(operation)
                // After the operation: a folder load clears the browser's error banner.
                if let attention { browserViewModel.errorMessage = attention }
            case .askToDiscard(let message):
                metadataViewModel.saveError = message
                guard confirmDiscardAfterFailedSave(message) else { return }
                metadataViewModel.discardUnsavedEditorChanges()
                guard mainViewMode == workspace else { return }
                performAfterCaptionFlush(operation)
            }
        })
    }

    /// Waits for saves already running (they may carry these edits, and History Only drafts
    /// finish asynchronously), then saves whatever is still unsaved and waits for it too.
    private func commitDepartingBrowserEditor() async -> EditorBoundaryCommitOutcome {
        await MetadataEditorTerminationFlush.departingCommit(
            metadataViewModel, c2paURLs: { browserViewModel.c2paURLs(among: $0) })
    }

    private func confirmDiscardAfterFailedSave(_ message: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Metadata Edits Not Saved")
        alert.informativeText = message
        alert.addButton(withTitle: String(localized: "Stay"))
        alert.addButton(withTitle: String(localized: "Discard Edits and Continue"))
        alert.buttons.last?.hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }

    private func performAfterCaptionFlush(_ operation: @escaping @MainActor () -> Void) {
        let coordinator = CaptionWorkspaceFlushCoordinator.shared
        guard !coordinator.isTransitioning else { return }
        let workspace = mainViewMode
        let hasLiveEditor = workspace == .caption || workspace == .metadataReview
        guard hasLiveEditor || coordinator.hasPendingPersistence else { operation(); return }
        let token: UUID
        do { token = try coordinator.reserveTransition() }
        catch { return }
        Task { @MainActor in
            do {
                try await coordinator.performReservedTransition(token, flush: {
                    // A workspace transition captures every mounted editor, not just the latest.
                    if hasLiveEditor, coordinator.hasRegisteredHandler { try await coordinator.flushAllAsync() }
                    else if hasLiveEditor { try await coordinator.flushAsync() }
                    else { try await coordinator.flushQueuedPersistenceAsync() }
                }, operation: {
                    guard mainViewMode == workspace else { return }
                    operation()
                })
            } catch is CancellationError {
                // Admitted writes finish; cancellation abandons the requested transition.
            } catch {
                if workspace == .metadataReview {
                    browserViewModel.errorMessage = error.localizedDescription
                } else {
                    metadataViewModel.saveError = error.localizedDescription
                }
            }
        }
    }

    /// The photo open in Develop. Only its in-memory develop settings may be newer than disk,
    /// so exports let them win over the persisted copy (redactions are never dropped either way).
    private var liveDevelopImageURL: URL? {
        guard mainViewMode == .editing, metadataViewModel.selectedCount == 1 else { return nil }
        return metadataViewModel.selectedURLs.first
    }

    private func performAfterDevelopFlush(
        reason: DevelopVersionFlushReason,
        _ transition: @escaping @MainActor () -> Void
    ) {
        guard mainViewMode == .editing else { transition(); return }
        Task { @MainActor in
            let outcome = await DevelopVersionFlushCoordinator.shared.flush(reason,
                allowingBackedUpPrimary: reason != .applicationTermination)
            guard outcome == .succeeded, mainViewMode == .editing else { return }
            transition()
        }
    }

    private func openEditWorkspace() {
        guard mainViewMode != .editing else { return }
        leaveEditWorkspaceIfNeeded {
            self.activateEditWorkspaceAfterFlush()
        }
    }

    private func activateEditWorkspaceAfterFlush() {
        if !browserViewModel.selectedImages.contains(where: \.isImageFile),
           let firstVisible = browserViewModel.visibleImages.first(where: \.isImageFile) {
            browserViewModel.selectedImageIDs = [firstVisible.url]
            browserViewModel.lastClickedImageURL = firstVisible.url
        }
        // Don't open edit mode for non-image files (visible when "Show all files" is on)
        guard let selectedURL = browserViewModel.lastClickedImageURL ?? browserViewModel.selectedImageIDs.first,
              SupportedImageFormats.isSupported(url: selectedURL) else {
            return
        }
        // Full screen is a separate key, always-on-top NSWindow. Tear it down before
        // constructing Develop so the editor cannot activate behind it and contend for
        // focus/event monitors. FullScreenPresenter calls us back after orderOut.
        if browserViewModel.isFullScreen {
            opensEditWorkspaceAfterFullScreenDismissal = true
            browserViewModel.isFullScreen = false
            return
        }
        setMainViewMode(.editing)
    }

    private func prepareSelectedVoiceMemoBatch(imageURLs: [URL]? = nil, languageIdentifier: String? = nil) {
        // Right-click preserves an existing multi-selection. Freeze Browser order before any
        // association or provider check can suspend and the user can change selection.
        let urls = imageURLs ?? browserViewModel.visibleImages.filter {
            browserViewModel.selectedImageIDs.contains($0.url) && $0.isImageFile
        }.map(\.url)
        guard !voiceMemoBatchModel.isChecking, voiceMemoBatchPreparationTask == nil else { return }
        if voiceMemoBatchModel.isRunning {
            isShowingDeadlineStagingActivity = true
            return
        }
        let reviewBusy = metadataViewModel.isSaving || metadataViewModel.isProcessingFolder
        let setup = FFmpegWhisperSetupModel.shared
        let providerBusy = setup.isTranscribing
        // Withdraw the old confirmation synchronously before provider restoration suspends.
        // A language change must never leave the previous batch start button available.
        voiceMemoBatchModel.dismissConfirmation()
        voiceMemoBatchPreparationTask = Task {
            defer { voiceMemoBatchPreparationTask = nil }
            await setup.restoreSelections()
            let provider: AutomationVoiceTranscriptionBatchService.Provider?
            let providerReadyForAssociation: Bool
            let languageTitle: String
            let selectedLanguage: String
            let languages: [WhisperTranscriptionLanguage.Option]
            switch setup.choice {
            case .appleSpeech:
                let requestedLocale = languageIdentifier.map { Locale(identifier: $0) }
                    ?? Locale(identifier: setup.appleSpeechLocaleIdentifier)
                let availability = await VoiceMemoTranscriptionService().availability(preferredLocale: requestedLocale)
                let locale = availability.selectedLocale ?? requestedLocale
                selectedLanguage = locale.identifier
                languages = availability.supportedLocales.map { .init(id: $0.identifier,
                    title: Locale.current.localizedString(forIdentifier: $0.identifier) ?? $0.identifier) }.sorted { $0.title < $1.title }
                provider = .apple(locale)
                providerReadyForAssociation = availability.status == .installed
                languageTitle = Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier
            case .whisper:
                selectedLanguage = languageIdentifier ?? setup.language
                languages = WhisperTranscriptionLanguage.options
                await ManagedWhisperSetupModel.shared.refresh()
                provider = WhisperTranscriptionLanguage.isValid(selectedLanguage) ? ManagedWhisperSetupModel.shared.provider(language: selectedLanguage,
                    useGPU: setup.useGPU, translate: setup.translate, useVAD: setup.useVAD).map { .whisper($0) } : nil
                providerReadyForAssociation = provider != nil
                languageTitle = WhisperTranscriptionLanguage.title(for: selectedLanguage) + " · " + (setup.translate ? String(localized: "Translate into English") : String(localized: "Original language"))
            case .customWhisper:
                selectedLanguage = languageIdentifier ?? setup.language
                languages = WhisperTranscriptionLanguage.options
                provider = WhisperTranscriptionLanguage.isValid(selectedLanguage) ? setup.provider(language: selectedLanguage).map { .whisper($0) } : nil
                providerReadyForAssociation = provider != nil
                languageTitle = WhisperTranscriptionLanguage.title(for: selectedLanguage) + " · " + (setup.translate ? String(localized: "Translate into English") : String(localized: "Original language"))
            }
            if !reviewBusy, !providerBusy, providerReadyForAssociation,
               (1...AutomationVoiceTranscriptionBatchService.maximumPhotos).contains(urls.count) {
                let associations = CaptionVoiceMemoAssociationService()
                for url in urls {
                    guard !Task.isCancelled else { return }
                    _ = try? await associations.associateAutomatically(imageURL: url)
                }
            }
            guard !Task.isCancelled else { return }
            await voiceMemoBatchModel.prepare(imageURLs: urls, provider: provider,
                providerTitle: setup.choice.title, languageTitle: languageTitle,
                languageIdentifier: selectedLanguage, availableLanguages: languages,
                reviewOrSaveBusy: reviewBusy, providerBusy: providerBusy)
            if !Task.isCancelled { isShowingVoiceMemoBatch = true }
        }
    }

    private func openPlanningWorkspace() {
        guard mainViewMode != .planning else { return }
        leaveEditWorkspaceIfNeeded {
            setMainViewMode(.planning)
        }
    }

    private func openDeliverWorkspace() {
        guard mainViewMode != .deliver else { return }
        leaveEditWorkspaceIfNeeded {
            setMainViewMode(.deliver)
        }
    }

    private func linkMissionToCurrentFolder(_ mission: PlannedMission) {
        guard let folderURL = browserViewModel.currentFolderURL else { return }
        Task {
            let context = mission.makeFolderContext()
            do {
                try await FolderMissionContextService.shared.save(context, to: folderURL)
                if let roster = mission.matchConfiguration?.makeMatchRoster(for: folderURL) {
                    _ = try await MatchRosterService.shared.save(roster, requestID: UUID())
                }
                await MainActor.run {
                    missionPlanStore.recordIngestedFolder(folderURL, for: mission.id)
                    browserViewModel.refreshFolderMissionContext()
                    browserViewModel.fileOperationNotice = FileOperationNotice(
                        message: String(localized: "Linked mission \"\(mission.title)\" to \(folderURL.lastPathComponent)."),
                        systemImage: "calendar.badge.checkmark"
                    )
                }
            } catch {
                await MainActor.run {
                    browserViewModel.fileOperationNotice = FileOperationNotice(
                        message: String(localized: "Could not link mission to \(folderURL.lastPathComponent): \(error.localizedDescription)"),
                        systemImage: "exclamationmark.triangle"
                    )
                }
            }
        }
    }

    private func openCaptionWorkspace() {
        guard mainViewMode != .caption else { return }
        leaveEditWorkspaceIfNeeded {
            if !browserViewModel.selectedImages.contains(where: \.isImageFile),
               let firstVisible = browserViewModel.visibleImages.first(where: \.isImageFile) {
                browserViewModel.selectedImageIDs = [firstVisible.url]
                browserViewModel.lastClickedImageURL = firstVisible.url
            }
            guard browserViewModel.selectedImages.contains(where: \.isImageFile) else { return }
            setMainViewMode(.caption)
        }
    }

    private func openDeadlineWorkspace() {
        guard MainViewMode.isDeadlineAvailable, mainViewMode != .deadline else { return }
        leaveEditWorkspaceIfNeeded {
            if !browserViewModel.selectedImages.contains(where: \.isImageFile),
               let firstVisible = browserViewModel.visibleImages.first(where: \.isImageFile) {
                browserViewModel.selectedImageIDs = [firstVisible.url]
                browserViewModel.lastClickedImageURL = firstVisible.url
            }
            guard browserViewModel.selectedImages.contains(where: \.isImageFile) else { return }
            setMainViewMode(.deadline)
        }
    }

    /// Drives real workflow entry points with disposable paths supplied by the UI-test process.
    /// The explicit `--ui-testing` gate keeps this entirely inert for interactive launches.
    private func runUITestWorkflowIfRequested() async {
        let configuration = uiTestLaunchConfiguration
        guard configuration.isEnabled, let workflow = configuration.workflow else { return }

        if workflow == .importPreflight {
            guard let sourceURL = configuration.sourceURL,
                  let destinationURL = configuration.destinationURL else { return }
            importViewModel.prepareForNewSession()
            importViewModel.configuration.sourceURL = sourceURL
            importViewModel.configuration.destinationBaseURL = destinationURL
            importViewModel.configuration.importTitle = "UI Smoke Import"
            importViewModel.configuration.fileTypeFilter = .both
            importViewModel.configuration.conflictPolicy = .overwrite
            importViewModel.configuration.createSubFolders = false
            importViewModel.configuration.applyMetadata = false
            importViewModel.configuration.verificationMode = .off
            importViewModel.configuration.skipPreviouslyImported = false
            importViewModel.sortByDate = false
            do {
                importViewModel.sourceFiles = try await browserViewModel.fileSystemService
                    .supportedFilesSnapshot(at: sourceURL)
            } catch is CancellationError {
                return
            } catch {
                importViewModel.sourceFiles = []
            }
            isShowingImport = true
            return
        }

        guard let folderURL = configuration.folderURL else { return }
        if configuration.templateRootURL != nil {
            let fixtureID = UUID(uuidString: "00000000-0000-0000-0000-000000000031")!
            let template = MetadataTemplate(
                id: fixtureID,
                name: "UI Smoke Voice Memo",
                fields: [
                    .init(fieldKey: "title", templateValue: VoiceMemoTranscriptVariablePolicy.token),
                    .init(fieldKey: "description", templateValue: VoiceMemoTranscriptVariablePolicy.token),
                    .init(fieldKey: "extendedDescription", templateValue: VoiceMemoTranscriptVariablePolicy.token),
                    .init(fieldKey: "instructions", templateValue: VoiceMemoTranscriptVariablePolicy.token),
                ],
                processInstantly: true
            )
            _ = await templateViewModel.saveTemplate(template)
        }
        openFolderInActivePane(folderURL, revealInSidebar: false)

        for _ in 0..<200 where browserViewModel.isLoading {
            try? await Task.sleep(for: .milliseconds(50))
        }

        if workflow == .openFolder || workflow == .recoveryError { return }
        guard !browserViewModel.visibleImages.isEmpty else { return }

        let selection = workflow == .batchRename || workflow == .voiceMemoVariableBatch || workflow == .voiceMemoTranscriptionBatch
            ? Array(browserViewModel.visibleImages.prefix(2))
            : Array(browserViewModel.visibleImages.prefix(1))
        let selectedURLs = Set(selection.map(\.url))
        browserViewModel.applySelection(ids: selectedURLs, active: selection.first?.url)
        metadataViewModel.loadMetadata(for: selection, folderURL: folderURL)

        switch workflow {
        case .caption, .voiceMemoTranscriptionBatch:
            openCaptionWorkspace()
        case .voiceMemoVariableBatch:
            break
        case .batchRename:
            browserViewModel.renameSelected()
        case .deadline:
            guard MainViewMode.isDeadlineAvailable else { return }
            if deadlineProfileLibrary.selectedProfile == nil {
                await deadlineProfileLibrary.create(name: "UI Smoke Deadline")
            }
            openDeadlineWorkspace()
        case .openFolder, .importPreflight, .recoveryError, .knownPeopleInterchange:
            break
        }
    }

    private var deadlineWorkspaceInput: DeadlineWorkspaceInput? {
        deadlineLiveSnapshot.workspaceInput
    }

    private func handleDeadlineRemediation(_ destination: DeadlineRemediationDestination) {
        switch destination {
        case let .caption(imageURL, field):
            if let field {
                settingsViewModel.setIPTCMetadataField(field, visible: true)
            }
            pendingDeadlineCaptionField = field
            guard selectDeadlineRemediationImages(imageURL) else { return }
            setMainViewMode(.caption)

        case let .sourceImage(imageURL):
            pendingDeadlineCaptionField = nil
            guard selectDeadlineRemediationImages(imageURL) else { return }
            setMainViewMode(.browser)
            browserViewModel.shouldRestoreGridFocus = true

        case .profileSettings:
            isShowingDeadlineProfileManager = true

        case let .renameSettings(imageURL):
            guard selectDeadlineRemediationImages(imageURL) else { return }
            performAfterMetadataFileOperation { renameSelectedAfterOverlappingBatch() }

        case let .exportSettings(imageURL):
            guard selectDeadlineRemediationImages(imageURL) else { return }
            showAdvancedExportSelected()

        case let .connectionSettings(identifier):
            let exactIdentifier = identifier
                ?? deadlineWorkspaceInput?.request.profile.destination?.connectionIdentifier
            if let exactIdentifier,
               let connection = ftpViewModel.connections.first(where: {
                   $0.id.uuidString.caseInsensitiveCompare(exactIdentifier) == .orderedSame
               }) {
                ftpViewModel.startEditingConnection(connection)
            } else {
                ftpViewModel.startEditingConnection()
            }

        case .stagingSettings:
            Task { await deliveryWorkflowActivity.reload() }
            isShowingDeadlineStagingActivity = true
        }
    }

    /// A per-image remediation keeps that exact image. Batch remediation uses the complete,
    /// ordered Deadline request rather than guessing from an unrelated browser selection.
    @discardableResult
    private func selectDeadlineRemediationImages(_ imageURL: URL?) -> Bool {
        let urls: [URL]
        if let imageURL {
            urls = [imageURL]
        } else {
            urls = deadlineWorkspaceInput?.request.items.map(\.sourceURL) ?? []
        }
        guard !urls.isEmpty else { return false }
        browserViewModel.selectedImageIDs = Set(urls)
        browserViewModel.lastClickedImageURL = imageURL ?? urls.first
        return true
    }

    /// Live production composition for one confirmed Deadline batch. The preparation closure
    /// captures value state on the main actor, hashes source bytes in a detached task, and asks the
    /// pure planner to revalidate every frozen input before the confirmation sheet is published.
    private var deadlineDeliveryDependencies: DeadlineDeliveryExecutionDependencies {
        let browser = browserViewModel
        let profileLibrary = deadlineProfileLibrary
        let liveSnapshot = deadlineLiveSnapshot
        let ftp = ftpViewModel
        let receipts = deliveryReceiptLibrary
        let workflowActivity = deliveryWorkflowActivity
        let session = deadlineDeliverySession

        return DeadlineDeliveryExecutionDependencies(
            prepare: { preparation in
                let batch = try await session.prepare(
                    preparation,
                    browser: browser,
                    profileLibrary: profileLibrary,
                    liveSnapshot: liveSnapshot
                )
                let identifier = batch.plan.destination.connectionIdentifier
                guard let connection = ftp.connections.first(where: {
                    $0.id.uuidString.caseInsensitiveCompare(identifier) == .orderedSame
                }) else { return batch }
                return batch.recordingTransportSecurity(connection)
            },
            start: { batch, progress in
                try await session.execute(
                    batch,
                    connections: ftp.connections,
                    writeEngine: browser.writeEngine,
                    resume: false,
                    onCompatibilityLearned: { id, outcome, fileName in
                        Task { @MainActor in
                            ftp.learnServerCompatibility(connectionID: id, outcome: outcome, fileName: fileName)
                        }
                    },
                    progress: progress
                )
            },
            resume: { batch, progress in
                try await session.execute(
                    batch,
                    connections: ftp.connections,
                    writeEngine: browser.writeEngine,
                    resume: true,
                    onCompatibilityLearned: { id, outcome, fileName in
                        Task { @MainActor in
                            ftp.learnServerCompatibility(connectionID: id, outcome: outcome, fileName: fileName)
                        }
                    },
                    progress: progress
                )
            },
            cancel: { await session.requestCancellation() },
            recover: { try await session.recoverableBatch() },
            reloadReceipts: {
                await receipts.reload()
                await workflowActivity.reload()
            },
            acknowledgeInsecureTransport: { identifier, expectedSecurity in
                guard let connectionID = UUID(uuidString: identifier),
                      let connection = ftp.connections.first(where: { $0.id == connectionID }),
                      connection.transportSecurity == expectedSecurity,
                      connection.requiresFirstInsecureUploadAcknowledgement else {
                    return false
                }
                return ftp.acknowledgeFirstInsecureUpload(connectionID: connectionID) != nil
            },
            recoverWorkflow: { try await session.recoverReservedBatch(for: $0) },
            releaseRecoveredWorkflow: { session.releaseResumeReservation(for: $0) }
        )
    }

    private var selectedAnalysisImage: ImageFile? {
        AnalysisSelectionResolver.preferredImage(
            images: browserViewModel.images,
            visibleImages: browserViewModel.visibleImages,
            fallbackImages: browserViewModel.imageOnlySortedImages,
            selectedURLs: browserViewModel.selectedImageIDs,
            lastClickedURL: browserViewModel.lastClickedImageURL
        )
    }

    /// Previous/Next Image in Analysis step through the workspace's own photo rail (the same
    /// list and open path as clicking a rail thumbnail) instead of the hidden Browser selection.
    private func selectAdjacentAnalysisImage(offset: Int) {
        let images = browserViewModel.imageOnlySortedImages.filter {
            SupportedImageFormats.isSupported(url: $0.url)
        }
        guard let current = analysisWorkspaceModel.sourceURL?.standardizedFileURL,
              let index = images.firstIndex(where: { $0.url.standardizedFileURL == current }),
              images.indices.contains(index + offset) else { return }
        let image = images[index + offset]
        // The Browser selection follows when the photo opens (AnalysisWorkspaceView's
        // onShownImageChanged), so a cancelled unsaved-changes prompt leaves it alone.
        analysisWorkspaceModel.requestOpenInCurrentWorkspace(image)
    }

    private func openImageAnalysis() {
        guard mainViewMode != .imageAnalysis else { return }
        leaveEditWorkspaceIfNeeded {
            if let image = selectedAnalysisImage {
                // After a failed save the workspace keeps the unsaved case and asks before reloading.
                analysisWorkspaceModel.requestOpen(image)
            } else {
                analysisWorkspaceModel.clearForEmptySelection()
            }
            setMainViewMode(.imageAnalysis)
        }
    }

    private var selectedComparisonImages: [ImageFile]? {
        ComparisonSelectionResolver.images(
            in: browserViewModel.visibleImages,
            selectedURLs: browserViewModel.selectedImageIDs
        )
    }

    private func openComparison() {
        guard mainViewMode != .comparison, let selectedComparisonImages else { return }
        leaveEditWorkspaceIfNeeded {
            comparisonImages = selectedComparisonImages
            comparisonFocusedURL = nil
            comparisonOrigin = .browser
            comparisonInitialLeftRepresentation = nil
            setMainViewMode(.comparison)
        }
    }

    private var fullScreenComparisonImages: [ImageFile]? {
        let currentURL: URL?
        if let activeURL = browserViewModel.lastClickedImageURL,
           browserViewModel.selectedImageIDs.contains(activeURL) {
            currentURL = activeURL
        } else {
            currentURL = browserViewModel.selectedImageIDs.first
        }
        return FullScreenComparisonSelectionResolver.images(
            in: browserViewModel.visibleImages,
            currentURL: currentURL,
            selectedURLs: browserViewModel.selectedImageIDs
        )
    }

    private func openComparisonFromFullScreen(renderEdits: Bool) {
        guard browserViewModel.isFullScreen,
              let fullScreenComparisonImages else { return }
        // Compare leaves the Browser editor's photos like any workspace exit: save them first.
        performAfterBrowserEditorCommit {
            guard browserViewModel.isFullScreen else { return }
            comparisonImages = fullScreenComparisonImages
            comparisonFocusedURL = nil
            comparisonOrigin = .fullScreen
            comparisonInitialLeftRepresentation = renderEdits ? .committedEdit : .original
            opensComparisonAfterFullScreenDismissal = true
            browserViewModel.isFullScreen = false
        }
    }

    @ViewBuilder
    private var browserAndMetadataPanel: some View {
        HStack(spacing: 0) {
            // Left column: face bar + browser
            VStack(spacing: 0) {
                // Keep the face bar mounted even on empty folders so switching between empty and
                // populated folders never shifts the browser tab bar or grid vertically.
                faceBar
                Divider()

                BrowserPaneContainer(
                    panes: panes,
                    faceRecognitionViewModel: faceRecognitionViewModel,
                    selectFileVisibility: { settingsViewModel.fileVisibility = $0 },
                    closeTab: closeBrowserPane,
                    openDroppedFolder: openDroppedFolder,
                    openSubfolder: { paneID, subfolder in
                        performAfterBrowserEditorCommit {
                            guard let pane = panes.pane(withID: paneID) else { return }
                            panes.activate(paneID)
                            pane.loadFolder(url: subfolder, revealInSidebar: true)
                        }
                    },
                    revealInSidebar: revealTabFolderInSidebar,
                    revealInFinder: revealInFinder
                )
                .frame(minWidth: 300, maxWidth: .infinity, maxHeight: .infinity)
                .onKeyPress("m") {
                    guard NSEvent.modifierFlags.contains(.option),
                          !metadataViewModel.isBatchEdit,
                          metadataViewModel.originalImageMetadata != nil else {
                        return .ignored
                    }
                    guard metadataViewModel.hasXmpMetadata else { return .ignored }
                    let next: MetadataReferenceSource = metadataViewModel.metadataReferenceSource == .embedded ? .xmp : .embedded
                    metadataViewModel.applyReferenceSource(next)
                    return .handled
                }
            }

            MetadataPanelDivider(panelWidth: $metadataPanelWidth)

            // Right column: faces-in-image + metadata (full height)
            VStack(spacing: 0) {
                BrowserImageFacesSection(
                    viewModel: faceRecognitionViewModel,
                    settingsViewModel: settingsViewModel,
                    browserViewModel: browserViewModel
                )

                BrowserMetadataPanelHost(
                    metadataViewModel: metadataViewModel,
                    browserViewModel: browserViewModel,
                    settingsViewModel: settingsViewModel,
                    faceRecognitionViewModel: faceRecognitionViewModel,
                    onApplyTemplate: { isShowingTemplatePalette = true },
                    onSaveTemplate: { isShowingSaveTemplateName = true },
                    onPendingStatusChanged: {
                        browserViewModel.refreshPendingStatus()
                    },
                    onPendingStatusChangedForURLs: { urls in
                        browserViewModel.refreshPendingStatusBatch(for: urls)
                    }
                )
            }
            .frame(width: CGFloat(metadataPanelWidth))
            .clipped()
        }
    }

    @ViewBuilder
    private var faceBar: some View {
        FaceBarView(
            viewModel: faceRecognitionViewModel,
            folderURL: browserViewModel.currentFolderURL,
            hasImages: browserViewModel.hasImages,
            images: { browserViewModel.images },
            settingsViewModel: settingsViewModel,
            isExpanded: mainViewMode == .faceManagement,
            selectionState: mainViewMode == .faceManagement ? faceSelectionState : nil,
            onSelectImages: { urls in
                browserViewModel.selectedImageIDs = urls
            },
            onPhotosDeleted: { trashedURLs in
                // Never mutate `images` directly: while a metadata load suppresses the images
                // cascade, only `removeDeletedImages` rebuilds the URL index, so a bare removal
                // leaves stale indices that trap `images[index]` readers.
                browserViewModel.removeDeletedImages(trashedURLs)
            },
            onToggleExpanded: {
                setMainViewMode(mainViewMode == .faceManagement ? .browser : .faceManagement)
            },
            onOpenPeopleDatabase: {
                togglePeopleDatabase()
            }
        )
    }

    @ViewBuilder
    private var editingWorkspaceView: some View {
        EditWorkspaceView(
            metadataViewModel: metadataViewModel,
            browserViewModel: browserViewModel,
            settingsViewModel: settingsViewModel,
            scopeViewModel: scopeViewModel,
            cleanFeedController: CleanFeedController.shared,
            metalSession: developMetalSession,
            isOverlayPresented: isShowingTemplatePalette || isShowingDevelopTemplatePalette,
            onExit: {
                setMainViewMode(.browser)
                browserViewModel.shouldRestoreGridFocus = true
            },
            onPendingStatusChanged: {
                browserViewModel.refreshPendingStatus()
            }
        )
    }

    private func returnToBrowserWorkspace() {
        guard mainViewMode != .browser else { return }
        leaveEditWorkspaceIfNeeded {
            setMainViewMode(.browser)
            browserViewModel.shouldRestoreGridFocus = true
        }
    }

    private var primaryWorkspaceBar: some View {
        PrimaryWorkspaceSwitcherView(
            mainViewMode: mainViewMode,
            browserViewModel: browserViewModel,
            onSelectPlanning: openPlanningWorkspace,
            onSelectOrganize: returnToBrowserWorkspace,
            onSelectDevelop: openEditWorkspace,
            onSelectReview: openCaptionWorkspace,
            onSelectDeliver: openDeliverWorkspace,
            onSelectAnalysis: openImageAnalysis
        )
    }

    /// The editor follows the active pane only; other tabs close directly.
    private func closeBrowserPane(_ id: BrowserPaneID) {
        guard id == panes.activePaneID else { panes.close(id); return }
        // The commit can await a save prompt; by then this pane may be gone and its ID reused.
        let pane = panes.pane(withID: id)
        performAfterBrowserEditorCommit { [weak pane] in
            if let id = panes.liveID(of: pane) { panes.close(id) }
        }
    }

    /// A folder dropped on a pane opens in that pane (the window-wide drop in
    /// `ContentViewModifiers` covers the rest of the window and uses the active pane).
    /// Files that aren't folders are ignored.
    private func openDroppedFolder(into paneID: BrowserPaneID, providers: [NSItemProvider]) -> Bool {
        // Held weakly across the awaits below: a closed pane's ID can be reused by a new one.
        let target = panes.pane(withID: paneID)
        for provider in providers {
            _ = provider.loadObject(ofClass: URL.self) { [weak target] url, _ in
                guard let url else { return }
                Task { @MainActor [weak target] in
                    guard let snapshot = try? await browserViewModel.fileSystemService
                        .dropSourceSnapshot(for: [url]),
                          snapshot.directories.first == url,
                          panes.liveID(of: target) != nil
                    else { return }
                    // The commit gate saves the departing pane's editor first; the sidebar,
                    // metadata panel and faces then follow the pane that shows the folder.
                    performAfterBrowserEditorCommit {
                        guard let pane = target, let id = panes.liveID(of: pane) else { return }
                        panes.activate(id)
                        pane.loadFolder(url: url, revealInSidebar: true)
                    }
                }
            }
        }
        return true
    }

    /// View ▸ Tabs and ⌘W. Browser workspace only: Develop, Caption, Analysis and Compare
    /// work on the active pane's photos, so changing the active pane under them would swap
    /// their photo (the toolbar Layout menu is likewise Browser-only).
    private func performBrowserTabCommand(_ command: BrowserTabCommand) {
        guard mainViewMode == .browser, !browserViewModel.isFullScreen else { return }
        switch command {
        case .newTab:
            guard panes.canAddPane else { NSSound.beep(); return }
            panes.addTab()
        case .closeTab:
            guard panes.canCloseActivePane else { NSSound.beep(); return }
            closeBrowserPane(panes.activePaneID)
        case .showNextTab:
            panes.activateAdjacentPane(offset: 1)
        case .showPreviousTab:
            panes.activateAdjacentPane(offset: -1)
        }
    }

    /// Close every other pane but keep showing the active pane's folder. The primary pane
    /// owns the sidebar state and always survives, so a non-primary folder is reopened in it.
    private func collapseToSinglePane() {
        let folder = panes.active.currentFolderURL
        let primary = panes.primary
        performAfterBrowserEditorCommit {
            panes.closeAllButPrimary()
            if let folder, primary.currentFolderURL != folder {
                primary.loadFolder(url: folder, revealInSidebar: false)
            }
        }
    }

    private static func usesFocusedWorkspace(_ mode: MainViewMode) -> Bool {
        mode == .caption || mode == .imageAnalysis || mode == .comparison || mode == .deliver
    }

    /// Remembers the actively edited (Develop) or reviewed (Review) image so the next
    /// launch can start cleanly in Organize with that image pre-selected if still available.
    private func recordLastSessionImageIfNeeded() {
        guard !uiTestLaunchConfiguration.isEnabled else { return }
        guard mainViewMode == .editing || mainViewMode == .caption else { return }
        guard let activeURL = browserViewModel.lastClickedImageURL ?? browserViewModel.selectedImageIDs.first,
              SupportedImageFormats.isSupported(url: activeURL) else {
            return
        }
        LastSessionImageStore.save(activeURL)
    }

    /// Safely pre-selects the last edited/reviewed image in Organize once the restored
    /// active folder finishes loading. If the image or folder no longer exists, or the user
    /// has already navigated/selected elsewhere, clears the pending restore without errors.
    private func applyPendingRestoredSessionImageSelectionIfReady() {
        guard let targetURL = pendingRestoredSessionImageURL else { return }
        guard mainViewMode == .browser else {
            pendingRestoredSessionImageURL = nil
            return
        }
        guard browserViewModel.selectedImageIDs.isEmpty else {
            pendingRestoredSessionImageURL = nil
            return
        }
        guard let currentFolder = browserViewModel.currentFolderURL?.standardizedFileURL,
              let restoredFolder = restoredSessionActiveFolderURL,
              currentFolder == restoredFolder else {
            pendingRestoredSessionImageURL = nil
            return
        }

        let imageURLs = browserViewModel.visibleImages.filter(\.isImageFile).map(\.url)
        if let match = LastSessionImageStore.matchingImageURL(
            savedImageURL: targetURL,
            inFolder: currentFolder,
            visibleImageURLs: imageURLs
        ) {
            pendingRestoredSessionImageURL = nil
            browserViewModel.selectedImageIDs = [match]
            browserViewModel.lastClickedImageURL = match
        } else if !browserViewModel.isLoading {
            // Folder finished loading and the saved image isn't present (deleted, moved,
            // or filtered out). Clear silently with no error.
            pendingRestoredSessionImageURL = nil
        }
    }

    private func setMainViewMode(_ newMode: MainViewMode, persistPrimaryTab: Bool = true) {
        if persistPrimaryTab {
            if !uiTestLaunchConfiguration.isEnabled, let tab = newMode.primaryWorkspaceTab {
                PrimaryWorkspaceTab.saveLastOpened(tab)
            }
        }
        let oldUsesFocused = Self.usesFocusedWorkspace(mainViewMode)
        let newUsesFocused = Self.usesFocusedWorkspace(newMode)
        let leavesFaceManagement = mainViewMode == .faceManagement && newMode != .faceManagement
        let entersFaceManagement = mainViewMode != .faceManagement && newMode == .faceManagement
        var visibility = navigationSplitViewVisibility
        var changesVisibility = false
        // Leaving first, so a workspace entered next remembers the sidebar as it is restored.
        if oldUsesFocused, !newUsesFocused {
            visibility = navigationSplitViewVisibilityBeforeAnalysis ?? .all
            navigationSplitViewVisibilityBeforeAnalysis = nil
            changesVisibility = true
        }
        if leavesFaceManagement, let restored = navigationSplitViewVisibilityBeforeFaceManagement {
            visibility = restored
            navigationSplitViewVisibilityBeforeFaceManagement = nil
            changesVisibility = true
        }
        if !oldUsesFocused, newUsesFocused {
            navigationSplitViewVisibilityBeforeAnalysis = visibility
            visibility = .detailOnly
            changesVisibility = true
        }
        // The expanded face view wants the width; only a sidebar it hid itself comes back.
        if entersFaceManagement, visibility != .detailOnly {
            navigationSplitViewVisibilityBeforeFaceManagement = visibility
            visibility = .detailOnly
            changesVisibility = true
        }
        let targetVisibility = changesVisibility ? visibility : nil

        if let targetVisibility {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                mainViewMode = newMode
                navigationSplitViewVisibility = targetVisibility
            }
        } else {
            mainViewMode = newMode
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(id: "primary-workspaces", placement: .navigation) {
            primaryWorkspaceBar
        }

        if mainViewMode == .metadataReview {
            ToolbarItem(placement: .navigation) {
                Button(action: returnToBrowserWorkspace) {
                    Label("Back to Browser", systemImage: "chevron.left")
                }
                .help("Exit Metadata Review and return to the browser")
                .accessibilityLabel("Exit Metadata Review")
            }
        }

        folderActionToolbarContent
    }

    /// Filter, sort, and search controls belong to the `NavigationSplitView` detail column's
    /// toolbar so `ToolbarSpacer(.flexible)` sits after the split-view separator and view
    /// switcher rather than colliding with the sidebar's built-in flexible space.
    @ToolbarContentBuilder
    private var detailToolbarContent: some ToolbarContent {
        if mainViewMode == .browser || mainViewMode == .metadataReview {
            ToolbarSpacer(.flexible, placement: .automatic)

            ToolbarItemGroup(placement: .automatic) {
                compactFilterControls
            }

            ToolbarItemGroup(placement: .automatic) {
                BrowserFilterMenu(
                    viewModel: browserViewModel,
                    includesFileVisibility: mainViewMode == .browser,
                    selectFileVisibility: { settingsViewModel.fileVisibility = $0 }
                )
            }

            ToolbarItemGroup(placement: .automatic) {
                Button {
                    browserViewModel.sortReversed.toggle()
                } label: {
                    Image(systemName: browserViewModel.sortReversed ? "arrow.up" : "arrow.down")
                }
                .help(browserViewModel.sortReversed ? "Sort ascending" : "Sort descending")
                .disabled(browserViewModel.sortOrder == .manual)
                .accessibilityLabel(browserViewModel.sortReversed ? "Sort ascending" : "Sort descending")

                BrowserSortOrderMenu(viewModel: browserViewModel)
            }

            ToolbarItemGroup(placement: .automatic) {
                BrowserToolbarSearchField(
                    viewModel: browserViewModel,
                    returnsFocusToGrid: mainViewMode == .browser
                )
            }
        }

        // Face management: the filters choose which photos the review queues ask about, so a
        // photographer can rate or label their selects and review only those.
        if mainViewMode == .faceManagement {
            ToolbarSpacer(.flexible, placement: .automatic)

            // The group sort and sharpness filter belong to the people lenses' groups.
            if faceRecognitionViewModel.activeLens.isPeopleLens {
                ToolbarItemGroup(placement: .automatic) {
                    FaceSharpnessToolbarControl(viewModel: faceRecognitionViewModel)
                }

                ToolbarItemGroup(placement: .automatic) {
                    FaceGroupSortMenu(viewModel: faceRecognitionViewModel)
                }
            }

            ToolbarItemGroup(placement: .automatic) {
                compactFilterControls
            }

            ToolbarItemGroup(placement: .automatic) {
                editFilterMenu
            }
        }

        // Show filter and sort controls in the toolbar when in Develop, Review, or Deliver
        if mainViewMode == .editing || mainViewMode == .caption || mainViewMode == .deliver {
            ToolbarSpacer(.flexible, placement: .automatic)

            ToolbarItemGroup(placement: .automatic) {
                compactFilterControls
            }

            ToolbarItemGroup(placement: .automatic) {
                editFilterMenu
            }

            ToolbarItemGroup(placement: .automatic) {
                Button {
                    browserViewModel.sortReversed.toggle()
                } label: {
                    Image(systemName: browserViewModel.sortReversed ? "arrow.up" : "arrow.down")
                }
                .help(browserViewModel.sortReversed ? "Sort ascending" : "Sort descending")
                .disabled(browserViewModel.sortOrder == .manual)
                .accessibilityLabel(browserViewModel.sortReversed ? "Sort ascending" : "Sort descending")

                BrowserSortOrderMenu(viewModel: browserViewModel)
            }
        }
    }

    /// Give each action a native toolbar identity and explicit accessible name
    /// instead of sharing one hosted item with an inferred group description.
    @ToolbarContentBuilder
    private var folderActionToolbarContent: some ToolbarContent {
        if metadataViewModel.hasRetainedPrimaryDevelopWrites {
            ToolbarItem(id: "develop-primary-review", placement: .secondaryAction) {
                Button {
                    do {
                        try metadataViewModel.showPrimaryDevelopReview()
                    } catch {
                        OperationIssueDetailsPresenter.present(title: String(localized: "Develop Recovery"), message: error.localizedDescription)
                    }
                } label: {
                    Label("Review Develop Conflicts", systemImage: "doc.text.magnifyingglass")
                }
                .accessibilityIdentifier("toolbar.develop.review")
                .help("Review unsaved Develop edits for a photo, optionally export a recovery file, or discard them.")
            }
            ToolbarItem(id: "develop-primary-retry", placement: .secondaryAction) {
                Button {
                    Task { @MainActor in
                        do { try await metadataViewModel.retryPrimaryDevelopWrites() }
                        catch {
                            OperationIssueDetailsPresenter.present(title: String(localized: "Develop Save Failed"), message: error.localizedDescription)
                        }
                    }
                } label: {
                    Label("Retry Develop Writes", systemImage: "arrow.clockwise")
                }
                .accessibilityIdentifier("toolbar.develop.retry")
                .help("Try saving the Develop edits again to the same photos.")
            }
        }
        if let attention = metadataViewModel.variableBatchOutcome?.attention {
            ToolbarItem(id: "folder-variable-details", placement: .secondaryAction) {
                Button {
                    OperationIssueDetailsPresenter.present(title: attention.title, message: attention.message)
                } label: {
                    Label("Variable Processing Details", systemImage: "exclamationmark.triangle")
                }
                .accessibilityLabel(attention.title)
                .accessibilityIdentifier("toolbar.processVariables.details")
                .help("See the full variable processing results, including photos with unsaved edits.")
            }
        }
        if metadataViewModel.hasRetainedVariableWrites {
            ToolbarItem(id: "folder-variable-review", placement: .secondaryAction) {
                Button {
                    // Recovery must remain reachable while retained variable work blocks flush.
                    do {
                        try metadataViewModel.prepareVariableRecoveryPresentation()
                        isShowingVariableRecovery = true
                    } catch {
                        metadataViewModel.saveError = error.localizedDescription
                    }
                } label: {
                    Label("Review Variable Conflicts", systemImage: "doc.text.magnifyingglass")
                }
                .accessibilityIdentifier("toolbar.processVariables.review")
                .help("Review unsaved variable edits for a photo, optionally export a recovery file, or discard them.")
            }
            ToolbarItem(id: "folder-variable-retry", placement: .secondaryAction) {
                Button {
                    // Retry owns an immutable request and must remain reachable when its
                    // unpersisted draft is itself blocking ordinary lifecycle transitions.
                    metadataViewModel.retryVariableWrites()
                } label: {
                    Label("Retry Variable Writes", systemImage: "arrow.clockwise")
                }
                .accessibilityIdentifier("toolbar.processVariables.retry")
                .help("Try saving the variable edits again, with the same values and save settings.")
                .disabled(metadataViewModel.isProcessingFolder)
            }
        }
        if let attention = metadataViewModel.pendingWriteBatchOutcome?.attention {
            ToolbarItem(id: "folder-write-pending-details", placement: .secondaryAction) {
                Button {
                    OperationIssueDetailsPresenter.present(title: attention.title, message: attention.message)
                } label: {
                    Label("Write All Details", systemImage: "exclamationmark.triangle")
                }
                .accessibilityLabel(attention.title)
                .accessibilityIdentifier("toolbar.writeAllPending.details")
                .help("See the full Write All results, including partly written photos and those with unsaved changes.")
            }
        }
        if metadataViewModel.isProcessingFolder {
            ToolbarItem(id: "folder-processing-status", placement: .secondaryAction) {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text(metadataViewModel.folderProcessProgress)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize()
                }
                .padding(.horizontal, 8)
                .fixedSize()
            }
        }
    }

    private var compactFilterControls: some View {
        HStack(spacing: 6) {
            ColorLabelFilterBar(selectedLabels: Bindable(browserViewModel).selectedColorLabels)
            Divider()
                .frame(height: 12)
            StarRatingFilterBar(minimumRating: Bindable(browserViewModel).minimumStarRating)
        }
        .disabled(!browserViewModel.hasImages)
        .padding(.horizontal, 6)
    }

    private var editFilterMenu: some View {
        BrowserFilterMenu(viewModel: browserViewModel, includesFileVisibility: false)
    }

    @ViewBuilder
    private var importSheet: some View {
        ImportView(
            viewModel: importViewModel,
            templates: templateViewModel.templates,
            thumbnailService: browserViewModel.thumbnailService,
            settingsViewModel: settingsViewModel,
            maxSheetHeight: sheetMaxHeight,
            onDismiss: { isShowingImport = false }
        )
        // Settings edits templates through its own view model, so refresh this window's copy
        // whenever Import opens instead of offering the list from launch.
        .onAppear { templateViewModel.loadTemplates() }
    }

    private func ingestPlannedMission(_ mission: PlannedMission) {
        importViewModel.prepareForNewSession(preselectingMission: mission)
        isShowingImport = true
    }

    private func openFolderInNewTabOrFocus(_ url: URL, revealInSidebar: Bool = true) {
        let target = url.standardizedFileURL
        performAfterBrowserEditorCommit {
            if let existing = panes.panes.first(where: {
                $0.currentFolderURL?.standardizedFileURL == target
            }) {
                panes.activate(BrowserPaneID(existing))
                existing.refreshCurrentFolderIfNeeded()
                existing.refreshFolderMissionContext()
            } else if panes.active.currentFolderURL == nil {
                panes.active.loadFolder(url: target, revealInSidebar: revealInSidebar)
            } else if let newPane = panes.addTab() {
                newPane.loadFolder(url: target, revealInSidebar: revealInSidebar)
            } else {
                panes.active.loadFolder(url: target, revealInSidebar: revealInSidebar)
            }
            if mainViewMode != .browser {
                setMainViewMode(.browser)
            }
        }
    }

    private func openImportedFoldersAsTabs(_ urls: [URL]) {
        var uniqueFolders: [URL] = []
        var seen = Set<String>()
        for url in urls {
            let standardized = url.standardizedFileURL
            if seen.insert(standardized.path).inserted {
                uniqueFolders.append(standardized)
            }
        }
        guard !uniqueFolders.isEmpty else { return }

        performAfterBrowserEditorCommit {
            var firstPane: BrowserViewModel?
            var skippedCount = 0

            for (index, folderURL) in uniqueFolders.enumerated() {
                if let existing = panes.panes.first(where: {
                    $0.currentFolderURL?.standardizedFileURL == folderURL
                }) {
                    existing.refreshCurrentFolderIfNeeded()
                    existing.refreshFolderMissionContext()
                    if firstPane == nil { firstPane = existing }
                } else if index == 0, panes.active.currentFolderURL == nil {
                    panes.active.loadFolder(url: folderURL, revealInSidebar: true)
                    firstPane = panes.active
                } else if let emptyPane = panes.panes.first(where: { $0.currentFolderURL == nil }) {
                    emptyPane.loadFolder(url: folderURL, revealInSidebar: index == 0)
                    if firstPane == nil { firstPane = emptyPane }
                } else if let newPane = panes.addTab() {
                    newPane.loadFolder(url: folderURL, revealInSidebar: index == 0)
                    if firstPane == nil { firstPane = newPane }
                } else {
                    skippedCount += 1
                }
            }

            if firstPane == nil, let fallbackFolder = uniqueFolders.first {
                panes.active.loadFolder(url: fallbackFolder, revealInSidebar: true)
                firstPane = panes.active
                skippedCount = max(0, skippedCount - 1)
            }

            if let firstPane {
                panes.activate(BrowserPaneID(firstPane))
                if skippedCount > 0 {
                    let openedCount = uniqueFolders.count - skippedCount
                    firstPane.fileOperationNotice = FileOperationNotice(
                        message: String(localized: "Opened \(openedCount) of \(uniqueFolders.count) imported folders in tabs (tab limit reached). Open remaining folders from Activity."),
                        systemImage: "rectangle.stack.badge.plus"
                    )
                }
            }
            if mainViewMode != .browser {
                setMainViewMode(.browser)
            }
        }
    }

    private func handleImportStarted(_ notification: NotificationCenter.Publisher.Output) {
        isShowingImport = false
        if let folders = notification.userInfo?[ImportStartedUserInfoKey.importedFolders] as? [URL],
           !folders.isEmpty {
            openImportedFoldersAsTabs(folders)
        } else if let folderURL = notification.object as? URL {
            openImportedFoldersAsTabs([folderURL])
        }
    }

    private func syncAutoDraftPhotoUpdate(
        _ url: URL,
        updatedSettings: CameraRawSettings?,
        persistenceResult: AutoDevelopBatchPersistenceResult?,
        sourcePane: BrowserViewModel
    ) {
        // Mirror updated Develop state across any other panes displaying this photo's folder.
        let updatedImage = sourcePane.image(at: url)
        for pane in panes.panes where pane !== sourcePane {
            if pane.image(at: url) != nil {
                pane.updateImagesInPlace([url]) { image in
                    image.cameraRawSettings = updatedImage?.cameraRawSettings ?? updatedSettings
                    image.hasDevelopEdits = updatedImage?.hasDevelopEdits ?? (updatedSettings?.hasEffectiveEdits == true)
                    image.hasCropEdits = updatedImage?.hasCropEdits ?? (updatedSettings?.crop?.isEffectiveCrop == true)
                    image.developSettingsLoaded = true
                }
                pane.thumbnailService.invalidateEditedThumbnail(for: url)
                pane.fullScreenImageCache.invalidateEditedImage(for: url)
            }
        }
        metadataViewModel.syncExternalCameraRawUpdate(
            for: url,
            cameraRaw: updatedSettings,
            persistenceResult: persistenceResult,
            isEditingInDevelop: mainViewMode == .editing
        )
        if scopesExpanded, browserViewModel.selectedImageIDs == [url] {
            reloadBrowseScopeImage()
        }
    }

    private func shouldSkipPhotoInAutoDevelopBatch(_ url: URL) -> Bool {
        mainViewMode == .editing && metadataViewModel.selectedURLs == [url]
    }

    private func runAutoDraftBatchOnSelected(options: AutoDevelopDraftOptions) {
        let targetPane = browserViewModel
        targetPane.runAutoDevelopBatch(
            options: options,
            shouldSkipPhoto: { [self] url in
                shouldSkipPhotoInAutoDevelopBatch(url)
            },
            onPhotoUpdated: { [self] url, updatedSettings, persistenceResult in
                syncAutoDraftPhotoUpdate(
                    url,
                    updatedSettings: updatedSettings,
                    persistenceResult: persistenceResult,
                    sourcePane: targetPane
                )
            },
            onComplete: { [self] result in
                recordAutoDraftActivity(result)
                isBatchResultExpanded = false
                lastBatchResult = result
            }
        )
    }

    private func recordAutoDraftActivity(_ result: BatchOperationResult) {
        let failureRecords = result.failures.map { failure in
            ActivityFileRecord(
                fileName: failure.filename,
                destination: result.sourceFolderURL?.lastPathComponent ?? "",
                succeeded: false,
                verification: .notApplicable,
                statusDetail: failure.reason
            )
        }
        activityHistory.record(ActivityEntry(
            kind: .autoDraft,
            date: .now,
            title: result.sourceFolderURL?.lastPathComponent ?? result.title,
            successCount: result.successCount,
            totalCount: result.totalCount,
            wasCancelled: result.outcome == .cancelled,
            files: failureRecords
        ))
    }

    private func handleImportCompleted(_ notification: NotificationCenter.Publisher.Output) {
        let userInfo = notification.userInfo ?? [:]
        let importedFolders: [URL] = {
            if let folders = userInfo[ImportCompletedUserInfoKey.importedFolders] as? [URL], !folders.isEmpty {
                return folders.map(\.standardizedFileURL)
            }
            if let single = notification.object as? URL {
                return [single.standardizedFileURL]
            }
            return []
        }()

        // Refresh every open tab viewing any of the imported folders so newly copied
        // thumbnails and mission contexts appear immediately.
        if !importedFolders.isEmpty {
            let folderPaths = Set(importedFolders.map(\.path))
            for pane in panes.panes {
                guard let panePath = pane.currentFolderURL?.standardizedFileURL.path else { continue }
                if folderPaths.contains(panePath) {
                    pane.refreshCurrentFolderIfNeeded()
                    pane.refreshFolderMissionContext()
                }
            }
        }

        guard let importedURLs = userInfo[ImportCompletedUserInfoKey.importedImageURLs] as? [URL],
              !importedURLs.isEmpty else {
            return
        }
        let rawMode = userInfo[ImportCompletedUserInfoKey.autoDraftMode] as? String
        let mode = rawMode.flatMap(ImportAutoDraftMode.init(rawValue:)) ?? .off
        let autoFaceScan = (userInfo[ImportCompletedUserInfoKey.autoFaceScanAfterImport] as? Bool) ?? false
        let folderURL = importedFolders.first ?? (notification.object as? URL)

        // For multi-folder imports, run post-import Auto Draft on the non-closable primary pane so
        // closing Tab 1 doesn't cancel Auto Draft or skip chained Face Scans for Tabs 2..N.
        let targetPane: BrowserViewModel
        if importedFolders.count > 1 {
            targetPane = panes.primary
        } else {
            targetPane = folderURL.flatMap { targetFolder in
                panes.panes.first { $0.currentFolderURL?.standardizedFileURL == targetFolder.standardizedFileURL }
            } ?? panes.primary
        }

        // Advanced Auto Draft is currently hidden from the UI; coerce any previously saved
        // `.advanced` preference to standard Auto Draft (`.all`) so imports match the UI toggle.
        let effectiveDraftOptions: AutoDevelopDraftOptions? = mode == .off ? nil : .all
        if let options = effectiveDraftOptions {
            let queued = targetPane.enqueueAutoDevelopBatch(
                urls: importedURLs,
                options: options,
                sourceFolderURL: folderURL,
                shouldSkipPhoto: { [self] url in
                    shouldSkipPhotoInAutoDevelopBatch(url)
                },
                onPhotoUpdated: { [self] url, updatedSettings, persistenceResult in
                    syncAutoDraftPhotoUpdate(
                        url,
                        updatedSettings: updatedSettings,
                        persistenceResult: persistenceResult,
                        sourcePane: targetPane
                    )
                },
                onComplete: { [self] result in
                    recordAutoDraftActivity(result)
                    isBatchResultExpanded = false
                    lastBatchResult = result
                    if autoFaceScan, result.outcome != .cancelled {
                        enqueuePostImportFaceScan(for: importedURLs)
                    }
                }
            )
            if !queued && autoFaceScan {
                enqueuePostImportFaceScan(for: importedURLs)
            }
        } else if autoFaceScan {
            enqueuePostImportFaceScan(for: importedURLs)
        }
    }

    private func enqueuePostImportFaceScan(for importedImageURLs: [URL]) {
        guard faceRecognitionViewModel.faceModelAvailability.isAvailable else { return }
        var seen = Set(pendingPostImportFaceScanFolders.map(\.standardizedFileURL))
        for url in importedImageURLs {
            let folder = url.deletingLastPathComponent().standardizedFileURL
            if seen.insert(folder).inserted {
                pendingPostImportFaceScanFolders.append(folder)
            }
        }
        if !faceRecognitionViewModel.isScanning && !isDrivingPostImportFaceScan {
            startNextPostImportFaceScan()
        }
    }

    private func startNextPostImportFaceScan() {
        guard !isDrivingPostImportFaceScan,
              !faceRecognitionViewModel.isScanning,
              faceRecognitionViewModel.faceModelAvailability.isAvailable,
              !pendingPostImportFaceScanFolders.isEmpty else { return }

        isDrivingPostImportFaceScan = true
        let targetFolder = pendingPostImportFaceScanFolders.removeFirst()
        Task { @MainActor in
            let imageURLs = await Task.detached(priority: .utility) {
                let entries = (try? FileManager.default.contentsOfDirectory(
                    at: targetFolder,
                    includingPropertiesForKeys: nil,
                    options: [.skipsHiddenFiles]
                )) ?? []
                return entries
                    .filter { SupportedImageFormats.isSupported(url: $0) }
                    .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            }.value

            guard !imageURLs.isEmpty else {
                isDrivingPostImportFaceScan = false
                startNextPostImportFaceScan()
                return
            }
            let submission = faceRecognitionViewModel.scheduleFolderScan(
                imageURLs: imageURLs,
                folderURL: targetFolder
            )
            switch submission.admission {
            case .scheduled:
                let completion = await submission.completion()
                isDrivingPostImportFaceScan = false
                if completion?.outcome == .cancelled {
                    pendingPostImportFaceScanFolders.removeAll()
                    return
                }
                startNextPostImportFaceScan()
            case .refused(.scanAlreadyRunning):
                // Another scan started while listing this folder; requeue it so the
                // `isScanning` observer resumes once that scan finishes.
                pendingPostImportFaceScanFolders.insert(targetFolder, at: 0)
                isDrivingPostImportFaceScan = false
            case .refused:
                // Refused for a folder-specific reason; do not strand remaining folders.
                isDrivingPostImportFaceScan = false
                startNextPostImportFaceScan()
            }
        }
    }

    private var hasActiveSidebarWork: Bool {
        importViewModel.isImporting || ftpViewModel.isUploading || ftpViewModel.isRendering
            || faceRecognitionViewModel.isScanning || voiceMemoBatchModel.isRunning
            || metadataViewModel.isProcessingFolder || isRenderingEditedFolder
            || panes.panes.contains(where: \.isRunningAutoDevelopBatch)
            || ContentSearchModelManager.shared.isDownloading
    }

    private var sidebarOverallProgress: Double? {
        var fractions: [Double] = []
        if importViewModel.isImporting {
            if importViewModel.importPhase == .applyingMetadata {
                fractions.append(Double(importViewModel.metadataProcessedFiles) / Double(max(importViewModel.metadataTotalFiles, 1)))
            } else {
                fractions.append(Double(importViewModel.processedFiles) / Double(max(importViewModel.totalFiles, 1)))
            }
        }
        if ftpViewModel.isRendering {
            fractions.append(Double(ftpViewModel.renderCompletedCount) / Double(max(ftpViewModel.renderTotalCount, 1)))
        } else if ftpViewModel.isUploading { fractions.append(ftpViewModel.overallProgress) }
        if faceRecognitionViewModel.isScanning {
            fractions.append(Double(faceRecognitionViewModel.scanProcessedCount) / Double(max(faceRecognitionViewModel.scanTotalCount, 1)))
        }
        if voiceMemoBatchModel.isRunning {
            fractions.append(Double(voiceMemoBatchModel.record?.batchProgress?.items.filter { $0.state == .completed }.count ?? 0)
                / Double(max(voiceMemoBatchModel.activeImageURLs.count, 1)))
        }
        if isRenderingEditedFolder { fractions.append(Double(renderExportCurrent) / Double(max(renderExportTotal, 1))) }
        for pane in panes.panes {
            if let progress = pane.autoDevelopBatchProgress {
                fractions.append(progress.fraction)
            }
        }
        if let fraction = ContentSearchModelManager.shared.downloadFraction {
            fractions.append(fraction)
        }
        if metadataViewModel.isProcessingFolder { return nil }
        guard !fractions.isEmpty else { return nil }
        return min(max(fractions.reduce(0, +) / Double(fractions.count), 0), 1)
    }

    // MARK: - Sidebar

    private func sidebarSectionHeader(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.leading, 14)
            .padding(.top, 8)
            .padding(.bottom, 3)
    }

    @ViewBuilder
    private var sidebar: some View {
        VStack(spacing: 0) {
            // A plain ScrollView rather than List(.sidebar): the NSTableView
            // behind a sidebar list imposes its own row height and inter-row
            // spacing, so compact rows are impossible there — only the
            // highlight shrinks, not the row pitch.
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if !sidebarViewModel.favoriteFolders.isEmpty {
                            sidebarSectionHeader("Favorites")
                            ForEach(sidebarViewModel.favoriteFolders) { favorite in
                                FolderTreeRow(
                                    url: favorite.url,
                                    depth: 0,
                                    section: .favoriteRoot,
                                    tree: .favorites(rootID: favorite.id),
                                    isRootOfSection: true,
                                    viewModel: sidebarViewModel,
                                    currentFolderURL: browserViewModel.currentFolderURL,
                                    otherPaneFolderURLs: panes.otherVisibleFolderURLs,
                                    emphasizesCurrent: panes.hasMultiplePanes,
                                    openFolder: openSidebarFolder,
                                    revealInFinder: revealInFinder
                                )
                            }
                            Rectangle()
                                .fill(Color(nsColor: .separatorColor))
                                .frame(height: 1)
                                .padding(.vertical, 6)
                        }

                        sidebarSectionHeader("Locations")
                        ForEach(sidebarLocations.roots) { location in
                            FolderTreeRow(
                                url: location.url,
                                depth: 0,
                                section: .locationRoot,
                                tree: .locations,
                                isRootOfSection: true,
                                viewModel: sidebarViewModel,
                                currentFolderURL: browserViewModel.currentFolderURL,
                                otherPaneFolderURLs: panes.otherVisibleFolderURLs,
                                emphasizesCurrent: panes.hasMultiplePanes,
                                openFolder: openSidebarFolder,
                                revealInFinder: revealInFinder,
                                location: location,
                                ejectLocation: { sidebarViewModel.ejectLocation($0, locations: sidebarLocations) }
                            )
                        }
                    }
                    .padding(.vertical, 8)
                }
                .task(id: sidebarLocations.roots) {
                    sidebarViewModel.loadLocationRootSubfolders(sidebarLocations.roots.map(\.url))
                }
                .onChange(of: sidebarViewModel.sidebarRevealRequest) { _, request in
                    guard let request else { return }
                    // The row appears once its parent's expansion renders; scroll on the next turn.
                    Task { @MainActor in
                        withAnimation(.easeInOut(duration: 0.2)) {
                            proxy.scrollTo(
                                SidebarFolderRowIdentity(tree: request.tree, url: request.url),
                                anchor: .center
                            )
                        }
                    }
                }
            }
            .frame(maxHeight: .infinity)

            AuraFaceDownloadSidebarStatus()

            if ftpViewModel.isUploading || ftpViewModel.isRendering || ftpViewModel.uploadCompleted {
                Divider()
                FTPUploadProgressView(viewModel: ftpViewModel)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
            }

            if importViewModel.isImporting {
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        if importViewModel.importPhase == .applyingMetadata {
                            Text("Writing metadata \(importViewModel.metadataProcessedFiles) of \(importViewModel.metadataTotalFiles)")
                        } else {
                            Text("Importing \(importViewModel.processedFiles) of \(importViewModel.totalFiles)")
                        }
                        Spacer()
                        Button("Cancel") {
                            importViewModel.cancelImport()
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.red)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    if importViewModel.importPhase == .applyingMetadata {
                        ProgressView(value: Double(importViewModel.metadataProcessedFiles), total: Double(max(importViewModel.metadataTotalFiles, 1)))
                    } else {
                        ProgressView(value: Double(importViewModel.processedFiles), total: Double(max(importViewModel.totalFiles, 1)))
                    }
                    if importViewModel.importPhase == .copying {
                        // Refreshes between files too, so one long video doesn't freeze it.
                        TimelineView(.periodic(from: .now, by: 5)) { context in
                            if let timeLeft = importViewModel.copyTimeLeftText(now: context.date) {
                                Text(timeLeft)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
            }

            if importViewModel.showCompletionBanner, let entry = importViewModel.lastCompletionEntry {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    CompletionBannerView(
                        isClean: entry.isClean,
                        message: entry.summary,
                        onConfirm: { importViewModel.dismissCompletionBanner() }
                    )
                    ImportEjectSourceRow(viewModel: importViewModel)
                        .font(.caption)
                        .controlSize(.small)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }

            if hasActiveSidebarWork
                || !activityHistory.entries.isEmpty
                || !deliveryReceiptLibrary.receipts.isEmpty
                || !deliveryWorkflowActivity.workflows.isEmpty
                || deliveryWorkflowActivity.error != nil
                || deliveryReceiptLibrary.error != nil {
                Divider()
                HStack {
                    ActivityHistoryButton(
                        history: activityHistory,
                        faceViewModel: faceRecognitionViewModel,
                        transcriptionModel: voiceMemoBatchModel,
                        panes: panes,
                        receiptLibrary: deliveryReceiptLibrary,
                        workflowActivity: deliveryWorkflowActivity,
                        onResumeWorkflow: { workflowIdentifier in
                            await resumeDeadlineWorkflow(workflowIdentifier)
                        },
                        onOpenFolder: { folderURL in
                            openFolderInNewTabOrFocus(folderURL)
                        },
                        isWorking: hasActiveSidebarWork,
                        overallProgress: sidebarOverallProgress
                    )
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
            }

            if isRenderingEditedFolder {
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Exporting image \(renderExportCurrent) of \(renderExportTotal)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Cancel") {
                            renderExportTask?.cancel()
                        }
                        .font(.caption)
                        .buttonStyle(.plain)
                        .foregroundStyle(.red)
                    }
                    ProgressView(value: Double(renderExportCurrent), total: Double(max(renderExportTotal, 1)))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
            }

            if let result = lastBatchResult {
                Divider()
                batchResultBanner(result)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
            }

            SidebarTechnicalInspectorSection(
                browserViewModel: browserViewModel,
                inspectorState: technicalInspectorState,
                scopeViewModel: scopeViewModel,
                settingsViewModel: settingsViewModel,
                commandRouter: commandRouter,
                scopesExpanded: $scopesExpanded,
                onReloadBrowseScope: reloadBrowseScopeImage,
                onLoadC2PADetail: loadC2PADetail,
                onRevealInFinder: revealInFinder,
                croppedResolutionString: croppedResolutionString(metadata:orientation:)
            )
        }
        .onChange(of: settingsViewModel.showOriginalThumbnails) { _, newValue in
            // A global preference: every split pane follows it, not just the active one.
            for pane in panes.panes where pane.showOriginalThumbnails != newValue {
                pane.showOriginalThumbnails = newValue
            }
        }
        .frame(minWidth: 180)
        .task {
            // Keep the sidebar's subfolder lists in sync with disk: favorites, locations,
            // expanded folders, and open tab folders are synced periodically and whenever
            // the app regains focus, always against the sidebar-owning primary pane.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4))
                let activeFolders = panes.panes.compactMap(\.currentFolderURL)
                sidebarViewModel.refreshExpandedSubfolders(
                    locations: sidebarLocations,
                    activeFolders: activeFolders
                )
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            let activeFolders = panes.panes.compactMap(\.currentFolderURL)
            sidebarViewModel.refreshExpandedSubfolders(
                locations: sidebarLocations,
                activeFolders: activeFolders
            )
        }
    }

    // MARK: - Save Template Sheet

    @ViewBuilder
    private var saveTemplateSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Save as Template")
                .font(.headline)
            TextField("Template Name", text: $saveTemplateName)
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("Cancel") {
                    isShowingSaveTemplateName = false
                    saveTemplateName = ""
                }
                Button("Save") {
                    let metadata = metadataViewModel.editingMetadata
                    let name = saveTemplateName
                    Task {
                        await templateViewModel.createTemplateFromMetadata(metadata, name: name)
                    }
                    isShowingSaveTemplateName = false
                    saveTemplateName = ""
                }
                .buttonStyle(.borderedProminent)
                .disabled(saveTemplateName.isEmpty)
            }
        }
        .padding()
        .frame(minWidth: 300)
    }

    @ViewBuilder
    private var saveDevelopTemplateSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Save Develop Template")
                .font(.headline)
            TextField("Template Name", text: $saveDevelopTemplateName)
                .textFieldStyle(.roundedBorder)
            Toggle("Include crop", isOn: $saveDevelopTemplateIncludesCrop)
                .toggleStyle(.checkbox)
            Text("When crop is excluded, applying this template preserves the destination image's current crop. Image-specific RAW decoder data is never included.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") {
                    isShowingSaveDevelopTemplateName = false
                    saveDevelopTemplateName = ""
                    saveDevelopTemplateIncludesCrop = false
                }
                .keyboardShortcut(.cancelAction)
                Button("Save") {
                    let settings = metadataViewModel.editingMetadata.cameraRaw
                    let name = saveDevelopTemplateName.trimmingCharacters(in: .whitespacesAndNewlines)
                    let includesCrop = saveDevelopTemplateIncludesCrop
                    Task {
                        _ = await developTemplateViewModel.createTemplate(
                            from: settings,
                            name: name,
                            includesCrop: includesCrop
                        )
                    }
                    isShowingSaveDevelopTemplateName = false
                    saveDevelopTemplateName = ""
                    saveDevelopTemplateIncludesCrop = false
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(saveDevelopTemplateName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding()
        .frame(minWidth: 360)
    }

    // MARK: - Render and Sign

    private var advancedExportConfiguration: AdvancedExportConfiguration {
        AdvancedExportConfiguration(
            sdrFormat: settingsViewModel.exportFormatSDR,
            sdrQuality: settingsViewModel.exportQualitySDR,
            sdrGamut: settingsViewModel.exportColorGamutSDR,
            hdrFormat: settingsViewModel.exportFormatHDR,
            hdrQuality: settingsViewModel.exportQualityHDR,
            hdrGamut: settingsViewModel.exportColorGamutHDR,
            tiffCompression: settingsViewModel.exportTIFFCompression,
            resolutionLimit: settingsViewModel.exportResolutionLimit,
            locationMode: settingsViewModel.exportLocationMode,
            customSubfolderName: settingsViewModel.exportCustomSubfolderName
        )
    }

    private func showAdvancedExportSelected(urls explicitURLs: [URL]? = nil) {
        performAfterMetadataFileOperation {
            showAdvancedExportSelectedAfterMetadataFlush(explicitURLs: explicitURLs)
        }
    }

    private func showAdvancedExportSelectedAfterMetadataFlush(explicitURLs: [URL]? = nil) {
        guard !isRenderingEditedFolder else { return }

        // A Set backs selection, so derive the queue from visibleImages to preserve
        // the exact order the user sees in the browser.
        let targetIDs = explicitURLs.map(Set.init) ?? browserViewModel.selectedImageIDs
        // Videos and other non-image files in an "All media" view can't be rendered.
        let orderedImages = AdvancedExportQueueBuilder.orderedSelection(
            from: browserViewModel.visibleImages,
            selectedIDs: targetIDs
        ).filter(\.isImageFile)
        guard !orderedImages.isEmpty else {
            browserViewModel.errorMessage = targetIDs.isEmpty
                ? String(localized: "No images selected")
                : String(localized: "The selection has no photos that can be exported")
            return
        }

        advancedExportPreparationTask?.cancel()
        let requestID = UUID()
        advancedExportPreparationRequestID = requestID
        let service = AdvancedExportPreparationService.shared
        advancedExportPreparationTask = Task {
            // The preview must show the same develop state the export renders: load the
            // persisted settings of photos the browser's lazy batch hasn't reached yet.
            await browserViewModel.loadDevelopSettings(for: orderedImages.map(\.url))
            guard advancedExportPreparationRequestID == requestID, !Task.isCancelled else { return }
            let inputs = orderedImages.map { image in
                AdvancedExportPreparationInput(
                    sourceURL: image.url,
                    filename: image.filename,
                    liveCameraRaw: browserViewModel.currentCameraRawSettings(for: image.url),
                    sourceFileSize: image.fileSize > 0 ? image.fileSize : nil,
                    exifOrientation: image.exifOrientation,
                    isICloudDownloadPending: image.isICloudDownloadPending
                )
            }
            let result = await service.prepare(inputs, requestID: requestID)
            guard advancedExportPreparationRequestID == requestID else { return }
            advancedExportPreparationTask = nil
            guard case .complete(let snapshot) = result else { return }
            let currentOrderedURLs = AdvancedExportQueueBuilder.orderedSelection(
                from: browserViewModel.visibleImages,
                selectedIDs: explicitURLs.map(Set.init) ?? browserViewModel.selectedImageIDs
            ).filter(\.isImageFile).map(\.url)
            guard currentOrderedURLs == snapshot.requestedURLs else { return }
            advancedExportSession = AdvancedExportSession(items: snapshot.preparedItems)
        }
    }

    private func cancelAdvancedExportPreparation() {
        guard advancedExportPreparationTask != nil else { return }
        advancedExportPreparationTask?.cancel()
        advancedExportPreparationTask = nil
        advancedExportPreparationRequestID = UUID()
    }

    private func applyAdvancedExportConfiguration(
        _ configuration: AdvancedExportConfiguration
    ) {
        settingsViewModel.exportFormatSDR = configuration.sdrFormat
        settingsViewModel.exportQualitySDR = configuration.sdrQuality
        settingsViewModel.exportColorGamutSDR = configuration.sdrGamut
        settingsViewModel.exportFormatHDR = configuration.hdrFormat
        settingsViewModel.exportQualityHDR = configuration.hdrQuality
        settingsViewModel.exportColorGamutHDR = configuration.hdrGamut
        settingsViewModel.exportTIFFCompression = configuration.tiffCompression
        settingsViewModel.exportResolutionLimit = configuration.resolutionLimit
        settingsViewModel.exportLocationMode = configuration.locationMode
        settingsViewModel.exportCustomSubfolderName = configuration.customSubfolderName
    }

    /// Resolves the batch destination for `.askOnSave` / `.specificFolder` exports.
    /// Returns `.cancelled` if the user dismisses a folder prompt.
    @MainActor
    private func resolveExportDestination(
        for locationMode: ExportLocationMode,
        message: String = String(localized: "Choose a destination folder for exported files")
    ) -> ExportDestinationPrompt.Outcome {
        ExportDestinationPrompt.resolve(
            for: locationMode,
            startingAt: browserViewModel.currentFolderURL,
            message: message
        )
    }

    /// See `RedactionPrivacyPrompt.confirmPairedJPEGs`.
    private func confirmPairedJPEGRedaction(allImages: Bool, explicitURLs: [URL]? = nil) -> Bool {
        let targets: [ImageFile]
        if let explicitURLs {
            let targetSet = Set(explicitURLs)
            targets = browserViewModel.images.filter { targetSet.contains($0.url) }
        } else {
            targets = allImages ? browserViewModel.images : browserViewModel.selectedImages
        }
        return RedactionPrivacyPrompt.confirmPairedJPEGs(
            in: targets,
            candidates: browserViewModel.images
        )
    }

    private func renderAndSignSelected(urls explicitURLs: [URL]? = nil) {
        guard confirmPairedJPEGRedaction(allImages: false, explicitURLs: explicitURLs) else { return }
        performAfterMetadataFileOperation {
            renderAndSignSelectedAfterMetadataFlush(explicitURLs: explicitURLs)
        }
    }

    private func renderAndSignSelectedAfterMetadataFlush(explicitURLs: [URL]? = nil) {
        guard C2PASigningService.isAvailable else {
            browserViewModel.errorMessage = String(localized: "Content Credentials aren't available in this copy of the app. Reinstall Photo Agent.")
            return
        }
        guard !isRenderingEditedFolder else { return }

        let certPath = settingsViewModel.c2paCertificatePath
        let usesTestCertificate = settingsViewModel.c2paUseTestCertificate
        guard settingsViewModel.c2paHasCertificate else {
            let alert = NSAlert()
            alert.messageText = String(localized: "No Signing Certificate")
            alert.informativeText = String(localized: "Render and Sign needs a C2PA signing certificate. In Settings → Signing, choose Import Certificate…, or Enable Test Signing (Untrusted) to try it out.")
            alert.addButton(withTitle: String(localized: "Open Signing Settings"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            if alert.runModal() == .alertFirstButtonReturn {
                settingsViewModel.requestedDestination = .signing
                openSettings()
            }
            return
        }

        let selected: [ImageFile]
        if let explicitURLs {
            let targetSet = Set(explicitURLs)
            selected = browserViewModel.visibleImages.filter { targetSet.contains($0.url) }
        } else {
            selected = browserViewModel.selectedImages
        }
        guard !selected.isEmpty else {
            browserViewModel.errorMessage = String(localized: "No images selected")
            return
        }

        let privateKeyPEM = usesTestCertificate ? "" : KeychainService.load(forKey: "c2pa_private_key")
        guard let privateKeyPEM else {
            browserViewModel.errorMessage = String(localized: "No private key found in Keychain for C2PA signing.")
            return
        }

        guard let folderURL = browserViewModel.currentFolderURL else { return }

        let author = settingsViewModel.c2paDefaultAuthor.isEmpty ? nil : settingsViewModel.c2paDefaultAuthor

        let locationMode = EditedImageRenderer.currentLocationMode
        guard case .folder(let askedFolder) = resolveExportDestination(for: locationMode) else { return }

        isRenderingEditedFolder = true
        renderExportCurrent = 0
        renderExportTotal = selected.count
        renderEditedFolderSuccessCount = 0
        renderEditedFolderFailureCount = 0

        // Capture the pane that started the sign so the final refresh targets it.
        let browserViewModel = browserViewModel
        let liveDevelopURL = liveDevelopImageURL
        let liveDevelopActiveVersionID = liveDevelopURL.flatMap {
            DevelopVersionFlushCoordinator.shared.activeVersionID(for: $0)
        }
        renderExportTask = Task {
            defer { renderExportTask = nil }
            let urls = selected.map(\.url)
            let failureTracker = MetadataFailureTracker()

            // Read metadata and overlay CameraRawSettings
            var metadataByURL: [URL: IPTCMetadata]
            do {
                metadataByURL = try await browserViewModel.metadataReadService.readBatchFullMetadata(urls: urls)
                try await EditExportPipeline.resolveCameraRaw(
                    into: &metadataByURL,
                    urls: urls,
                    inMemory: browserViewModel.currentCameraRawSettings,
                    liveDevelopImageURL: liveDevelopURL,
                    liveDevelopIsNamedVersion: liveDevelopActiveVersionID != nil
                )
            } catch is CancellationError {
                // Release the export gate, or every later Export/Save As/Sign is a no-op.
                isRenderingEditedFolder = false
                return
            } catch {
                isRenderingEditedFolder = false
                browserViewModel.errorMessage = String(localized: "Failed to read metadata: \(error.localizedDescription)")
                return
            }

            var successCount = 0
            var failureCount = 0
            var signFailures: [BatchOperationResult.Failure] = []
            var signedURLs: [URL] = []
            var createdFolders: Set<String> = []
            var lastOutputFolder: URL?

            for (index, image) in selected.enumerated() {
                guard !Task.isCancelled else { break }
                renderExportCurrent = index + 1
                let cameraRaw = metadataByURL[image.url]?.cameraRaw
                let isHDR = cameraRaw?.hdrEditMode == 1

                // Determine output folder per the configured export location mode
                let outputFolder = EditedImageRenderer.resolveOutputFolder(
                    sourceURL: image.url, rootFolder: folderURL,
                    isHDR: isHDR, formatPrefix: "Signed", askedFolder: askedFolder)

                // Create folder on first encounter
                if !createdFolders.contains(outputFolder.path) {
                    do {
                        _ = try await ExportDirectoryService.shared.ensureDirectory(at: outputFolder)
                        createdFolders.insert(outputFolder.path)
                        lastOutputFolder = outputFolder
                    } catch {
                        failureCount += 1
                        signFailures.append(.init(filename: image.url.lastPathComponent, error: error))
                        continue
                    }
                }

                var unsignedRenderURL: URL?
                do {
                    // Step 1: Render + copy source metadata + overlay pending IPTC edits
                    let renderedURL = try await EditExportPipeline.renderForDelivery(
                        sourceURL: image.url, cameraRaw: cameraRaw, kind: .format,
                        outputFolder: outputFolder, folderURL: folderURL,
                        writeEngine: browserViewModel.writeEngine, failureTracker: failureTracker)
                    unsignedRenderURL = renderedURL

                    // Step 2: Build C2PA actions from edit settings
                    let actions = C2PAAction.fromSettings(cameraRaw)

                    // Step 3: Sign — preserve history if source already had C2PA, unless the
                    // render redacts: the parent ingredient would embed the unredacted original.
                    let sourceHasC2PA: Bool
                    if image.hasC2PA {
                        sourceHasC2PA = true
                    } else {
                        sourceHasC2PA = await Task.detached(priority: .userInitiated) {
                            SwiftExifReadService.fileHasContentCredentials(at: image.url)
                        }.value
                    }
                    let signingMode = C2PARenderSigningMode.forRender(
                        sourceHasC2PA: sourceHasC2PA, renderedSettings: cameraRaw)
                    if signingMode == .signWithParentIngredient {
                        try await C2PASigningService.signWithParentIngredient(
                            imageURL: renderedURL,
                            parentURL: image.url,
                            certificatePath: usesTestCertificate ? "" : certPath,
                            privateKeyPEM: privateKeyPEM,
                            author: author,
                            actions: actions
                        )
                    } else {
                        try await C2PASigningService.sign(
                            imageURL: renderedURL,
                            certificatePath: usesTestCertificate ? "" : certPath,
                            privateKeyPEM: privateKeyPEM,
                            author: author,
                            actions: actions
                        )
                    }

                    successCount += 1
                    signedURLs.append(renderedURL)
                } catch {
                    // A cancelled run is reported as cancelled, not as a failed file.
                    let cancelled = error is CancellationError
                    if !cancelled {
                        failureCount += 1
                        signFailures.append(.init(filename: image.url.lastPathComponent, error: error))
                    }
                    // A Signed_* folder must only hold signed files: discard the unsigned
                    // render so it can't be mistaken for (or delivered as) a signed copy.
                    // A metadata-incomplete render throws after finalizing, before returning.
                    if let unsigned = unsignedRenderURL ?? (error as? ExportMetadataIncompleteError)?.renderedURL {
                        do {
                            try FileManager.default.removeItem(at: unsigned)
                        } catch let cleanupError as NSError
                            where cleanupError.domain == NSCocoaErrorDomain
                                && cleanupError.code == NSFileNoSuchFileError {
                            // Already removed.
                        } catch {
                            signFailures.append(.init(
                                filename: unsigned.lastPathComponent,
                                error: NSError(
                                    domain: "RenderAndSignCleanup",
                                    code: 1,
                                    userInfo: [NSLocalizedDescriptionKey: String(localized: "Signing failed and the unsigned file could not be removed from \(outputFolder.lastPathComponent): \(error.localizedDescription)")]
                                )
                            ))
                        }
                    }
                    if cancelled { break }
                }
            }

            renderEditedFolderSuccessCount = successCount
            renderEditedFolderFailureCount = failureCount
            isRenderingEditedFolder = false

            // Files written next to the originals land in the current folder — refresh to show them.
            if locationMode == .sameAsOriginal {
                browserViewModel.refreshCurrentFolderIfNeeded()
            } else if let outputFolder = lastOutputFolder, outputFolder != folderURL {
                // Files went into a sub-folder — surface it in the sidebar tree.
                sidebarViewModel.revealExportedSubfolder(outputFolder)
            }

            let copyFailures = await failureTracker.metadataCopyFailures
            let overlayFailures = await failureTracker.sidecarOverlayFailures
            let staleWarnings = await failureTracker.staleSidecarWarnings
            let watermarkWarnings = await failureTracker.missingWatermarkWarnings
            let outcome: BatchOperationResult.Outcome
            if Task.isCancelled {
                outcome = .cancelled
            } else if failureCount > 0 || !copyFailures.isEmpty || !overlayFailures.isEmpty || !staleWarnings.isEmpty || !watermarkWarnings.isEmpty {
                outcome = .partial
            } else {
                outcome = .success
            }
            isBatchResultExpanded = false
            lastBatchResult = BatchOperationResult(
                title: String(localized: "Sign"),
                outcome: outcome,
                successCount: successCount,
                totalCount: selected.count,
                failures: signFailures,
                copyFailureFilenames: copyFailures,
                overlayFailureFilenames: overlayFailures,
                staleSidecarFilenames: staleWarnings,
                missingWatermarkFilenames: watermarkWarnings,
                sourceFolderURL: folderURL,
                outputURLs: signedURLs
            )
        }
    }

    // MARK: - Copy & Paste IPTC

    private func copyIPTCMetadata() {
        performAfterMetadataFileOperation { copyIPTCMetadataAfterMetadataFlush() }
    }

    private func copyIPTCMetadataAfterMetadataFlush() {
        guard browserViewModel.selectedImages.count == 1 else {
            browserViewModel.errorMessage = String(localized: "Select a single image to copy IPTC metadata from.")
            return
        }

        let selectedURL = browserViewModel.selectedImages.first?.url
        let source: IPTCMetadata
        if mainViewMode == .metadataReview, let reviewed = browserViewModel.selectedImages.first?.metadata {
            source = reviewed
        } else {
            // Selection loads are debounced: until the editor describes the selected photo, its
            // buffer still holds the previously selected photo's metadata.
            guard let selectedURL, metadataViewModel.selectedURLs == [selectedURL],
                  !metadataViewModel.isLoading, metadataViewModel.metadata != nil else {
                browserViewModel.errorMessage = String(localized: "The selected photo's metadata is still loading. Try Copy IPTC again.")
                return
            }
            source = metadataViewModel.editingMetadata
        }
        browserViewModel.copiedIPTCMetadata = source.copyableIPTCRecord
    }

    private func pasteIPTCMetadata() {
        performAfterMetadataFileOperation { pasteIPTCMetadataAfterMetadataFlush() }
    }

    private func pasteIPTCMetadataAfterMetadataFlush() {
        guard let copied = browserViewModel.copiedIPTCMetadata else {
            browserViewModel.errorMessage = String(localized: "No IPTC metadata copied.")
            return
        }

        let selected = browserViewModel.selectedImages
        guard !selected.isEmpty else {
            browserViewModel.errorMessage = String(localized: "No images selected.")
            return
        }

        guard browserViewModel.currentFolderURL != nil else { return }

        // Preserve the historical no-op for a completely blank copied record while allowing a
        // structured-only record (including localized Title intent) to reach the writer.
        guard copied.hasDescriptiveContent else { return }
        // Each photo follows the configured write preset: RAW and (by default) C2PA get an
        // XMP sidecar that keeps Develop settings; other files are embedded.
        let targets = selected.map { image in
            (url: image.url, mode: MetadataWriteMode.current(
                forC2PA: image.hasC2PA, isRaw: SupportedImageFormats.isRaw(url: image.url)))
        }
        let boundary = DescriptiveMetadataWriteBoundary(writeEngine: browserViewModel.writeEngine)

        let folderURL = browserViewModel.currentFolderURL
        Task {
            let summary = await boundary.pasteMerging(copied, into: targets)
            if let folderURL {
                await metadataViewModel.applyPastedIPTCToPendingDrafts(copied, urls: summary.written, in: folderURL)
            }
            if let message = summary.problemMessage {
                browserViewModel.errorMessage = message
            }
            browserViewModel.refreshPendingStatusBatch(for: summary.written)

            // Reload metadata panel to reflect changes
            reloadMetadataForSelection()
        }
    }

    // MARK: - Helpers

    private func closeTemplatePalette(restoringGridFocus: Bool) {
        isShowingTemplatePalette = false
        captionTemplateModeOverride = nil
        switch CaptionWorkspaceFocusRestorePolicy.target(
            afterTransientPresentationInCaptionWorkspace: mainViewMode == .caption,
            restoreRequested: restoringGridFocus
        ) {
        case .captionEditor:
            commandRouter.send(.restoreCaptionEditorFocus)
        case .browserGrid:
            restoreGridFocus()
        case .unchanged:
            break
        }
    }

    private func closeDevelopTemplatePalette() {
        isShowingDevelopTemplatePalette = false
    }

    private func restoreGridFocus() {
        let targetViewModel = browserViewModel
        DispatchQueue.main.async {
            targetViewModel.shouldRestoreGridFocus = true
        }
    }

    private func reloadMetadataForSelection() {
        let selected = browserViewModel.selectedImages
        metadataViewModel.loadMetadata(for: selected, folderURL: browserViewModel.currentFolderURL)
    }

    private func applyTemplate(_ template: MetadataTemplate, mode: TemplateApplyMode = .replace) {
        // The template belongs to the photos selected when it was invoked. The editor loads a
        // new selection only after a debounce, and that load replaces the editor; applying
        // before it completes would hit the previous photo or be discarded.
        let targets = browserViewModel.selectedImages
        let targetURLs = Set(targets.map(\.url))
        let metadataViewModel = metadataViewModel
        let editorMatches = Set(metadataViewModel.selectedURLs) == targetURLs
        if editorMatches, !metadataViewModel.isLoading, !metadataViewModel.isLoadingBatchMetadata {
            applyTemplateToEditor(template, to: targets, mode: mode)
            return
        }
        if !editorMatches {
            metadataViewModel.loadSelectionMetadataNow(for: targets, folderURL: browserViewModel.currentFolderURL)
        }
        let browserViewModel = browserViewModel
        Task {
            await metadataViewModel.waitForMetadataLoad()
            // The selection may have moved on while the photos loaded; its save already ran and
            // the next load would discard the template, so say so instead of dropping it.
            guard Set(metadataViewModel.selectedURLs) == targetURLs,
                  Set(browserViewModel.selectedImages.map(\.url)) == targetURLs,
                  !metadataViewModel.isLoading, !metadataViewModel.isLoadingBatchMetadata else {
                metadataViewModel.notice = MetadataPanelNotice(
                    title: String(localized: "Template “\(template.name)” was not applied"),
                    detail: [String(localized: "The selection changed before its metadata finished loading. Apply the template again.")],
                    severity: .warning)
                return
            }
            applyTemplateToEditor(template, to: targets, mode: mode)
        }
    }

    private func applyTemplateToEditor(_ template: MetadataTemplate, to appliedImages: [ImageFile], mode: TemplateApplyMode) {
        // Apply raw template values — variables like {date} and {persons}
        // stay as-is until the user clicks "Process Variables"
        var raw: [String: String] = [:]
        var fieldAffixOverrides: [String: [VariableAffixRule]] = [:]
        for field in template.fields {
            raw[field.fieldKey] = field.templateValue
            if let affixes = field.variableAffixes, !affixes.isEmpty {
                fieldAffixOverrides[field.fieldKey] = affixes
            }
        }
        if template.processInstantly {
            // Snapshot the images the template is being applied to right now.
            // The user may change the selection while the async variable
            // resolution runs, so the resolved values must be written back to
            // exactly these images, not whatever is selected later.
            metadataViewModel.applyTemplateFieldsAndProcessVariables(
                raw,
                to: appliedImages,
                mode: mode,
                fieldAffixOverrides: fieldAffixOverrides,
                templateName: template.name
            )
        } else {
            let applied = metadataViewModel.applyTemplateFields(
                raw,
                mode: mode,
                fieldAffixOverrides: fieldAffixOverrides,
                templateName: template.name
            )
            // In Organize view, static templates without unresolved variables commit
            // automatically to file/XMP, matching Photo Mechanic's Stationery Pad.
            if applied,
               !metadataEditorIsOwnedElsewhere,
               !metadataViewModel.isShowingLoadPlaceholder,
               metadataViewModel.hasUnpersistedEditorChanges,
               !metadataViewModel.shouldDeferAutomaticCommitForVariables {
                let editorURLs = metadataViewModel.selectedURLs
                guard !editorURLs.isEmpty else { return }
                let writeMode = metadataViewModel.editorWriteMode(
                    knownC2PAURLs: browserViewModel.c2paURLs(among: editorURLs)
                )
                metadataViewModel.commitEdits(
                    mode: writeMode,
                    onComplete: {
                        browserViewModel.refreshPendingStatusBatch(for: editorURLs)
                    }
                )
            }
        }
    }

    private func loadTechnicalMetadata() {
        technicalMetadataTask?.cancel()
        technicalMetadataTask = nil
        let requestID = UUID()
        technicalMetadataRequestID = requestID

        guard browserViewModel.selectedImageIDs.count == 1,
              let image = browserViewModel.selectedImages.first else {
            technicalInspectorState.technicalMetadata = nil
            loadScopeImage(for: nil)
            return
        }

        // Load scope for browse mode (edit mode posts its own notification)
        loadBrowseScopeImage(for: image)

        if let cached = technicalInspectorState.cachedMetadata(for: image.url) {
            technicalInspectorState.technicalMetadata = cached
            return
        }

        let url = image.url
        let hasC2PA = image.hasC2PA
        let readService = browserViewModel.metadataReadService
        // Do not leave the previous image's inspector values visible while this selection loads.
        technicalInspectorState.technicalMetadata = nil
        technicalMetadataTask = Task {
            let fastResult = await TechnicalMetadataFastLoadService.shared.load(
                imageURL: url,
                hasC2PA: hasC2PA,
                requestID: requestID
            )
            guard !Task.isCancelled,
                  technicalMetadataRequestID == requestID,
                  browserViewModel.selectedImages.first?.url == url,
                  case .loaded(let snapshot) = fastResult,
                  snapshot.requestID == requestID,
                  snapshot.imageURL == url else { return }
            let fast = snapshot.metadata
            technicalInspectorState.technicalMetadata = fast

            // Always enrich from SwiftExif for formats ImageIO cannot fully parse and for
            // MakerNote-only fields. The fast path already read native dimensions/profile,
            // so tell this pass not to repeat the same ImageIO header read.
            guard let exifMeta = try? await readService.readTechnicalMetadata(
                url: url,
                includeNativeImageInfo: false
            ), !Task.isCancelled,
                  technicalMetadataRequestID == requestID,
                  browserViewModel.selectedImages.first?.url == url else {
                if technicalMetadataRequestID == requestID,
                   browserViewModel.selectedImages.first?.url == url {
                    technicalInspectorState.storeMetadata(fast, for: url)
                }
                return
            }
            // When ImageIO already supplied camera fields, keep them and overlay only the
            // MakerNote extras; otherwise take exifMeta's camera/exposure fields wholesale.
            let merged = fast.hasCameraInfo
                ? fast.mergingTechnicalExtras(from: exifMeta)
                : fast.mergingCameraFields(from: exifMeta)
            technicalInspectorState.storeMetadata(merged, for: url)
            technicalInspectorState.technicalMetadata = merged
        }
    }

    /// Browse-mode scope source for the single selected photo. While the scopes are collapsed
    /// nothing displays them, so the second 720 px decode (a full RAW read on a NAS) is skipped
    /// and any stale scope image cleared; expanding them calls `reloadBrowseScopeImage()`.
    private func loadBrowseScopeImage(for image: ImageFile) {
        guard BrowseScopeLoadPolicy.shouldDecode(scopesExpanded: scopesExpanded, mainViewMode: mainViewMode) else {
            // Still set the waveform scale and gamut from the photo: full screen's gamut-clip
            // overlay reads them with the scopes collapsed.
            if mainViewMode != .editing { loadScopeImage(for: nil, isNativeHDR: image.isNativeHDR) }
            return
        }
        loadScopeImage(
            for: image.url,
            isNativeHDR: image.isNativeHDR,
            settings: image.cameraRawSettings,
            exifOrientation: image.exifOrientation
        )
    }

    /// Expanding the scopes loads them for the current selection (the selection load skipped it).
    private func reloadBrowseScopeImage() {
        guard browserViewModel.selectedImageIDs.count == 1,
              let image = browserViewModel.selectedImages.first else { return }
        loadBrowseScopeImage(for: image)
    }

    private func loadScopeImage(
        for url: URL?,
        isNativeHDR: Bool = false,
        settings: CameraRawSettings? = nil,
        exifOrientation: Int = 1
    ) {
        scopeImageTask?.cancel()
        scopeImageTask = nil
        scopeViewModel.waveformScale = isNativeHDR ? .nits : .percentage
        scopeViewModel.targetGamut = isNativeHDR ? settingsViewModel.exportColorGamutHDR : settingsViewModel.exportColorGamutSDR

        guard let url else {
            scopeViewModel.updateImage(nil)
            return
        }

        // Mirror the edit-view scope: when the browse-mode image carries develop edits,
        // bake them (and the crop) into the scope source so the waveform matches what the
        // user sees in the develop view and in the edited thumbnail. Without this the scope
        // reads the unedited pixels and looks very different across the two views.
        let editSettings = (settings?.isEmpty == false) ? settings : nil

        scopeImageTask = Task {
            // Detached to keep the decode at utility priority off MainActor, but forward the
            // selection change's cancellation to it so a superseded decode stops at the next
            // stage boundary instead of reading the rest of the file.
            // The source lands in the display orientation (sidecar-first), like full screen.
            let decode = Task.detached(priority: .utility) { () -> CGImage? in
                FullScreenImageCache.browseScopeSource(
                    for: url,
                    isNativeHDR: isNativeHDR,
                    settings: editSettings,
                    displayOrientation: exifOrientation
                )
            }
            let cgImage = await withTaskCancellationHandler {
                await decode.value
            } onCancel: {
                decode.cancel()
            }
            guard !Task.isCancelled else { return }
            scopeViewModel.updateImage(cgImage)
        }
    }

    private func croppedResolutionString(metadata: TechnicalMetadata?, orientation: Int) -> String? {
        guard let meta = metadata,
              let w = meta.imageWidth, let h = meta.imageHeight,
              let crop = metadataViewModel.editingMetadata.cameraRaw?.crop,
              crop.hasCrop == true else { return nil }

        let displayCrop = crop.transformedForDisplay(orientation: orientation)
        let cropW = (displayCrop.right ?? 1) - (displayCrop.left ?? 0)
        let cropH = (displayCrop.bottom ?? 1) - (displayCrop.top ?? 0)

        // Swap dimensions for rotated orientations (5–8)
        let (displayW, displayH): (Int, Int)
        switch orientation {
        case 5, 6, 7, 8: (displayW, displayH) = (h, w)
        default: (displayW, displayH) = (w, h)
        }

        // safeInt: a crafted/corrupt XMP crop value of inf/nan would otherwise trap Int(_:).
        guard let croppedW = safeInt((Double(displayW) * cropW).rounded()),
              let croppedH = safeInt((Double(displayH) * cropH).rounded()) else { return nil }

        // Don't show if essentially full resolution
        if croppedW >= displayW && croppedH >= displayH { return nil }

        return "\(croppedW) x \(croppedH)"
    }

    private func loadC2PADetail() {
        guard let image = browserViewModel.selectedImages.first else { return }
        technicalInspectorState.c2paValidation = nil
        // Present first; the sheet owns its loading and retry lifecycle so a
        // slow or failed C2PA read can never make the user's action go silent.
        c2paDetailPresentation = C2PADetailPresentation(imageURL: image.url)
    }

    private func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func revealTabFolderInSidebar(_ url: URL) {
        let wasCollapsed = (navigationSplitViewVisibility != .all)
        if wasCollapsed {
            navigationSplitViewVisibility = .all
            Task { @MainActor in
                // Allow NavigationSplitView to expand and lay out the sidebar ScrollView
                // before scrolling and starting the transient highlight timer.
                try? await Task.sleep(for: .milliseconds(250))
                sidebarViewModel.revealFolderInSidebar(
                    url,
                    locations: sidebarLocations,
                    includeFavorites: true,
                    highlight: true
                )
            }
        } else {
            sidebarViewModel.revealFolderInSidebar(
                url,
                locations: sidebarLocations,
                includeFavorites: true,
                highlight: true
            )
        }
    }

    @ViewBuilder
    private func batchResultBanner(_ result: BatchOperationResult) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: bannerIcon(for: result.outcome, hasFailures: result.hasFailures))
                    .foregroundStyle(bannerColor(for: result.outcome, hasFailures: result.hasFailures))
                Text(result.summaryLine)
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if !result.outputURLs.isEmpty {
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting(result.outputURLs)
                    }
                    .font(.caption)
                    .buttonStyle(.link)
                    .help("Reveal the exported files in Finder")
                }
                Button {
                    lastBatchResult = nil
                    isBatchResultExpanded = false
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Dismiss")
                .accessibilityLabel("Dismiss")
            }

            if result.hasFailures || result.hasWarnings {
                DisclosureGroup(isExpanded: $isBatchResultExpanded) {
                    VStack(alignment: .leading, spacing: 2) {
                        bannerItemFailureSection(label: String(localized: "Failed"), failures: result.failures, folder: result.sourceFolderURL)
                        bannerFailureSection(label: String(localized: "Metadata copy failed"), names: result.copyFailureFilenames, folder: result.sourceFolderURL)
                        bannerFailureSection(label: String(localized: "Caption and keywords not added"), names: result.overlayFailureFilenames, folder: result.sourceFolderURL)
                        bannerPathFailureSection(label: String(localized: "Temporary files couldn't be removed"), paths: result.cleanupFailurePaths)
                        bannerFailureSection(label: String(localized: "Used the file's own metadata (XMP file was out of date)"), names: result.staleSidecarFilenames, folder: result.sourceFolderURL)
                        bannerFailureSection(label: String(localized: "Exported without watermark (image missing)"), names: result.missingWatermarkFilenames, folder: result.sourceFolderURL)
                    }
                    .padding(.top, 4)
                } label: {
                    Text("Show details")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .task(id: result.id) {
            // Auto-dismiss clean success-without-failures.
            guard !result.hasFailures, !result.hasWarnings, result.outcome == .success else { return }
            try? await Task.sleep(for: .seconds(result.outputURLs.isEmpty ? 4 : 15))
            if lastBatchResult?.id == result.id {
                lastBatchResult = nil
            }
        }
    }

    @ViewBuilder
    private func bannerItemFailureSection(
        label: String,
        failures: [BatchOperationResult.Failure],
        folder: URL?
    ) -> some View {
        if !failures.isEmpty {
            VStack(alignment: .leading, spacing: 1) {
                Text("\(label) (\(failures.count))")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                ForEach(Array(failures.enumerated()), id: \.offset) { _, failure in
                    HStack(alignment: .top, spacing: 4) {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(failure.displayName)
                                .font(.caption2)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if let reason = failure.reason, !reason.isEmpty {
                                Text(reason)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                            }
                        }
                        Spacer(minLength: 0)
                        if let targetURL = failure.url ?? folder?.appendingPathComponent(failure.filename) {
                            Button {
                                revealInFinder(targetURL)
                            } label: {
                                Image(systemName: "folder")
                                    .font(.caption2)
                            }
                            .buttonStyle(.plain)
                            .help("Reveal in Finder")
                            .accessibilityLabel("Reveal in Finder")
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func bannerPathFailureSection(label: String, paths: [String]) -> some View {
        if !paths.isEmpty {
            VStack(alignment: .leading, spacing: 1) {
                Text("\(label) (\(paths.count))")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                ForEach(paths, id: \.self) { path in
                    HStack(spacing: 4) {
                        Text(path)
                            .font(.caption2)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 0)
                        Button {
                            revealInFinder(URL(fileURLWithPath: path))
                        } label: {
                            Image(systemName: "folder")
                                .font(.caption2)
                        }
                        .buttonStyle(.plain)
                        .help("Reveal in Finder")
                        .accessibilityLabel("Reveal in Finder")
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func bannerFailureSection(label: String, names: [String], folder: URL?) -> some View {
        if !names.isEmpty {
            VStack(alignment: .leading, spacing: 1) {
                Text("\(label) (\(names.count))")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                ForEach(names, id: \.self) { name in
                    HStack(spacing: 4) {
                        Text(name)
                            .font(.caption2)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 0)
                        if let folder {
                            Button {
                                revealInFinder(folder.appendingPathComponent(name))
                            } label: {
                                Image(systemName: "folder")
                                    .font(.caption2)
                            }
                            .buttonStyle(.plain)
                            .help("Reveal in Finder")
                            .accessibilityLabel("Reveal in Finder")
                        }
                    }
                }
            }
        }
    }

    private func bannerIcon(for outcome: BatchOperationResult.Outcome, hasFailures: Bool) -> String {
        switch outcome {
        case .cancelled: return "xmark.circle"
        case .partial: return "exclamationmark.triangle.fill"
        case .success: return hasFailures ? "exclamationmark.triangle" : "checkmark.circle.fill"
        }
    }

    private func bannerColor(for outcome: BatchOperationResult.Outcome, hasFailures: Bool) -> Color {
        switch outcome {
        case .cancelled: return .secondary
        case .partial: return .orange
        case .success: return hasFailures ? .orange : .green
        }
    }

    private func saveSelectedAs(format: EditedImageRenderer.SaveAsFormat, urls explicitURLs: [URL]? = nil) {
        performAfterMetadataFileOperation {
            saveSelectedAsAfterMetadataFlush(format: format, explicitURLs: explicitURLs)
        }
    }

    private func saveSelectedAsAfterMetadataFlush(format: EditedImageRenderer.SaveAsFormat, explicitURLs: [URL]? = nil) {
        guard !isRenderingEditedFolder else { return }
        let urls = explicitURLs ?? browserViewModel.selectedImages.map(\.url)
        guard !urls.isEmpty else { return }

        let locationMode = EditedImageRenderer.currentLocationMode
        guard case .folder(let askedFolder) = resolveExportDestination(for: locationMode) else { return }

        // Capture the pane and its folder now: `browserViewModel` follows the active
        // pane, so switching pane/folder mid-batch must not redirect the remaining
        // outputs, sidecar overlays or Reveal links to another folder.
        let browser = browserViewModel
        let sourceFolderURL = browser.currentFolderURL

        isRenderingEditedFolder = true
        renderExportCurrent = 0
        renderExportTotal = urls.count

        let liveDevelopURL = liveDevelopImageURL
        renderExportTask = Task {
            defer { renderExportTask = nil }
            let failureTracker = MetadataFailureTracker()
            var createdFolders: Set<String> = []

            var metadataByURL: [URL: IPTCMetadata]
            do {
                metadataByURL = try await browser.metadataReadService.readBatchFullMetadata(urls: urls)
                try await EditExportPipeline.resolveCameraRaw(
                    into: &metadataByURL,
                    urls: urls,
                    inMemory: browser.currentCameraRawSettings,
                    liveDevelopImageURL: liveDevelopURL
                )
            } catch is CancellationError {
                // Release the export gate, or every later Export/Save As/Sign is a no-op.
                isRenderingEditedFolder = false
                return
            } catch {
                isRenderingEditedFolder = false
                browser.errorMessage = String(localized: "Failed to read metadata: \(error.localizedDescription)")
                return
            }

            // Resolve and create every destination before rendering starts, so photos rendering
            // side by side never race on the same folder. Save As always renders SDR
            // (JPEG/PNG), so use isHDR: false for naming, and name the format sub-folder after
            // the Save As format rather than the configured Export format.
            let rootFolder = sourceFolderURL
            let destinationFolders = urls.map { url in
                EditedImageRenderer.resolveOutputFolder(
                    sourceURL: url, rootFolder: rootFolder ?? url.deletingLastPathComponent(),
                    isHDR: false, formatPrefix: "Edited", askedFolder: askedFolder,
                    sdrFormat: format.exportFormat)
            }
            var folderErrors: [String: Error] = [:]
            for folder in destinationFolders where !Task.isCancelled && createdFolders.insert(folder.path).inserted {
                do {
                    _ = try await ExportDirectoryService.shared.ensureDirectory(at: folder)
                } catch {
                    folderErrors[folder.path] = error
                }
            }

            var savedURLs: [(index: Int, url: URL)] = []
            var saveFailures: [(index: Int, failure: BatchOperationResult.Failure)] = []
            let writeEngine = browser.writeEngine
            let cameraRawByURL = metadataByURL.mapValues(\.cameraRaw)
            let folderFailures = folderErrors
            // Save As appends a number on a name clash. Sources sharing an output name (a
            // RAW+JPEG pair) run in order, so the first in the list keeps the plain name.
            let width = ExportBatchScheduler.width(forOutputNames: zip(urls, destinationFolders).map { url, folder in
                folder.appendingPathComponent(url.deletingPathExtension().lastPathComponent).path
            })
            await ExportBatchScheduler.run(
                count: Task.isCancelled ? 0 : urls.count,
                width: width,
                onStart: { renderExportCurrent = $0 + 1 },
                job: { index -> Result<URL, any Error> in
                    let url = urls[index]
                    let destinationFolder = destinationFolders[index]
                    if let folderError = folderFailures[destinationFolder.path] {
                        return .failure(folderError)
                    }
                    do {
                        return .success(try await EditExportPipeline.renderItem(
                            sourceURL: url, cameraRaw: cameraRawByURL[url] ?? nil, kind: .saveAs(format),
                            outputFolder: destinationFolder, folderURL: sourceFolderURL,
                            writeEngine: writeEngine, failureTracker: failureTracker))
                    } catch {
                        return .failure(error)
                    }
                },
                onResult: { index, result in
                    switch result {
                    case .success(let outputURL):
                        savedURLs.append((index, outputURL))
                        return true
                    case .failure(let error) where error is CancellationError:
                        // A cancelled run is reported as cancelled, not as a failed file.
                        return false
                    case .failure(let error):
                        saveFailures.append((index, .init(filename: urls[index].lastPathComponent, error: error)))
                        return true
                    }
                }
            )
            // Photos finish out of order when two render at once; report them in order.
            let savedURLsInOrder = savedURLs.sorted { $0.index < $1.index }.map(\.url)
            let saveFailuresInOrder = saveFailures.sorted { $0.index < $1.index }.map(\.failure)

            isRenderingEditedFolder = false

            // Add saved files to browser if they're in the same folder; otherwise
            // surface the sub-folder(s) they landed in within the sidebar tree.
            let outputFolders = Set(savedURLsInOrder.map { $0.deletingLastPathComponent() })
            if let folderURL = sourceFolderURL {
                if outputFolders.contains(folderURL), browser.currentFolderURL == folderURL {
                    browser.refreshCurrentFolderIfNeeded()
                }
                for subfolder in outputFolders where subfolder != folderURL {
                    sidebarViewModel.revealExportedSubfolder(subfolder)
                }
            } else {
                for subfolder in outputFolders {
                    sidebarViewModel.revealExportedSubfolder(subfolder)
                }
            }

            let copyFailures = await failureTracker.metadataCopyFailures
            let overlayFailures = await failureTracker.sidecarOverlayFailures
            let staleWarnings = await failureTracker.staleSidecarWarnings
            let watermarkWarnings = await failureTracker.missingWatermarkWarnings
            let outcome: BatchOperationResult.Outcome
            if Task.isCancelled {
                outcome = .cancelled
            } else if !saveFailuresInOrder.isEmpty || !copyFailures.isEmpty || !overlayFailures.isEmpty || !staleWarnings.isEmpty || !watermarkWarnings.isEmpty {
                outcome = .partial
            } else {
                outcome = .success
            }
            isBatchResultExpanded = false
            lastBatchResult = BatchOperationResult(
                title: String(localized: "Save As"),
                outcome: outcome,
                successCount: savedURLsInOrder.count,
                totalCount: urls.count,
                failures: saveFailuresInOrder,
                copyFailureFilenames: copyFailures,
                overlayFailureFilenames: overlayFailures,
                staleSidecarFilenames: staleWarnings,
                missingWatermarkFilenames: watermarkWarnings,
                sourceFolderURL: sourceFolderURL,
                outputURLs: savedURLsInOrder
            )
        }
    }

    private func archiveSelectedRAW(as format: RAWArchiveFormat) {
        performAfterMetadataFileOperation { archiveSelectedRAWAfterMetadataFlush(as: format) }
    }

    private func archiveSelectedRAWAfterMetadataFlush(as format: RAWArchiveFormat) {
        guard !isRenderingEditedFolder else { return }
        let selectedRAW = browserViewModel.selectedImages
            .filter { SupportedImageFormats.isRaw(url: $0.url) }
        let urls = selectedRAW.map(\.url)
        guard !urls.isEmpty else { return }

        let c2paRAWURLs = Set(
            selectedRAW.lazy
                .filter(\.hasC2PA)
                .map(\.url)
        )
        let archiveSigningConfiguration: C2PAArchiveSigningConfiguration?
        if c2paRAWURLs.isEmpty {
            archiveSigningConfiguration = nil
        } else {
            archiveSigningConfiguration = makeC2PAArchiveSigningConfiguration()
            if archiveSigningConfiguration == nil,
               !confirmUnsignedC2PAArchive(count: c2paRAWURLs.count) {
                return
            }
        }
        // An archive is an unedited decode by design; Anonymizer redactions only travel as
        // editable settings in the copied .xmp. Make that explicit before archiving.
        let redactedCount = selectedRAW.filter { $0.cameraRawSettings?.hasActiveRedaction == true }.count
        if redactedCount > 0, !confirmUnredactedRAWArchive(count: redactedCount) {
            return
        }

        let locationMode = RAWArchiveService.currentLocationMode
        var askedFolder: URL?
        if locationMode == .askEveryTime {
            guard let chosen = ExportDestinationPrompt.chooseFolder(
                startingAt: browserViewModel.currentFolderURL,
                message: String(localized: "Choose a destination folder for this RAW archive batch")
            ) else { return }
            askedFolder = chosen
        }

        let configuredIngestRoot: URL?
        let configuredArchiveRoot: URL?
        if locationMode == .mirroredArchiveRoot {
            configuredIngestRoot = RAWArchiveService.ingestRootURL
            configuredArchiveRoot = RAWArchiveService.archiveRootURL
        } else {
            configuredIngestRoot = nil
            configuredArchiveRoot = nil
        }

        do {
            for url in urls {
                _ = try RAWArchiveService.destinationFolder(
                    for: url,
                    manualDestination: askedFolder,
                    mode: locationMode,
                    ingestRoot: configuredIngestRoot,
                    archiveRoot: configuredArchiveRoot
                )
            }
        } catch {
            browserViewModel.errorMessage = error.localizedDescription
            return
        }

        // Capture the pane and its folder now (see Save As): the active pane can change
        // while the batch runs.
        let browser = browserViewModel
        let sourceFolderURL = browser.currentFolderURL

        isRenderingEditedFolder = true
        renderExportCurrent = 0
        renderExportTotal = urls.count

        renderExportTask = Task {
            defer { renderExportTask = nil }
            let dngConverterURL: URL?
            if format.requiresAdobeDNGConverter {
                let discovery = await AdobeDNGDiscoveryStore.shared.refresh()
                guard !Task.isCancelled else {
                    isRenderingEditedFolder = false
                    return
                }
                guard case .complete(let installedURL?) = discovery else {
                    isRenderingEditedFolder = false
                    browser.errorMessage = String(localized: "Adobe DNG Converter is required for DNG archiving. Install the free converter from Adobe, then try again.")
                    return
                }
                dngConverterURL = installedURL
            } else {
                dngConverterURL = nil
            }
            let securityScopeRequest = RAWArchiveSecurityScopeRequest(
                ingestRoot: configuredIngestRoot,
                archiveRoot: configuredArchiveRoot
            )
            let securityScopeAcquisition = await RAWArchiveSecurityScopeService.shared.acquire(
                securityScopeRequest
            )
            let securityScopeClaim: RAWArchiveSecurityScopeClaim?
            switch securityScopeAcquisition {
            case .acquired(let claim):
                securityScopeClaim = claim
            case .cancelledBeforeAccess, .cancelledAfterAccess:
                securityScopeClaim = nil
            }
            let failureTracker = MetadataFailureTracker()
            var createdFolders: Set<String> = []

            var convertedURLs: [URL] = []
            var archiveFailures: [BatchOperationResult.Failure] = []
            var cleanupFailurePaths: [String] = []
            for (index, url) in urls.enumerated() where securityScopeClaim != nil {
                guard !Task.isCancelled else { break }
                renderExportCurrent = index + 1
                do {
                    let destinationFolder = try RAWArchiveService.destinationFolder(
                        for: url,
                        manualDestination: askedFolder,
                        mode: locationMode,
                        ingestRoot: configuredIngestRoot,
                        archiveRoot: configuredArchiveRoot
                    )
                    if !createdFolders.contains(destinationFolder.path) {
                        _ = try await ExportDirectoryService.shared.ensureDirectory(at: destinationFolder)
                        createdFolders.insert(destinationFolder.path)
                    }

                    let renderKind: RenderKind
                    switch format {
                    case .jpegXLLinear:
                        renderKind = .rawJXL16(.linear)
                    case .jpegXLCamera:
                        renderKind = .rawJXL16(.camera)
                    case .tiffLinear:
                        renderKind = .rawTIFF16(.linear)
                    case .tiffCamera:
                        renderKind = .rawTIFF16(.camera)
                    case .dngLossless:
                        guard let dngConverterURL else {
                            throw AdobeDNGConverterError.notInstalled
                        }
                        renderKind = .rawDNG(
                            .lossless,
                            executableURL: dngConverterURL
                        )
                    case .dngLossy:
                        guard let dngConverterURL else {
                            throw AdobeDNGConverterError.notInstalled
                        }
                        renderKind = .rawDNG(
                            .lossy,
                            executableURL: dngConverterURL
                        )
                    }

                    let currentFolderURL = sourceFolderURL
                    let writeEngine = browser.writeEngine
                    let signer: RAWArchiveTransactionRequest.Sign?
                    if c2paRAWURLs.contains(url), let archiveSigningConfiguration {
                        signer = { archiveURL, parentURL in
                            try await archiveSigningConfiguration.sign(
                                archiveURL: archiveURL,
                                parentURL: parentURL,
                                format: format
                            )
                        }
                    } else {
                        signer = nil
                    }
                    let receipt = try await RAWArchiveTransactionService.shared.archive(
                        RAWArchiveTransactionRequest(
                            sourceURL: url,
                            destinationFolder: destinationFolder,
                            fileExtension: format.fileExtension,
                            render: { sourceURL, stagingDirectory in
                                try await EditExportPipeline.renderItem(
                                    sourceURL: sourceURL,
                                    cameraRaw: nil,
                                    kind: renderKind,
                                    outputFolder: stagingDirectory,
                                    folderURL: currentFolderURL,
                                    writeEngine: writeEngine,
                                    failureTracker: failureTracker
                                )
                            },
                            sign: signer
                        )
                    )
                    convertedURLs.append(receipt.archiveURL)
                    cleanupFailurePaths.append(contentsOf: receipt.cleanupResidualURLs.map(\.path))
                } catch is CancellationError {
                    // A cancelled run is reported as cancelled, not as a failed file.
                    break
                } catch {
                    archiveFailures.append(.init(filename: url.lastPathComponent, error: error))
                }
            }

            if let securityScopeClaim {
                _ = await RAWArchiveSecurityScopeService.shared.release(securityScopeClaim)
            }

            isRenderingEditedFolder = false

            let destinationFolders = Set(convertedURLs.map { $0.deletingLastPathComponent() })
            if let folderURL = sourceFolderURL {
                if destinationFolders.contains(folderURL), browser.currentFolderURL == folderURL {
                    browser.refreshCurrentFolderIfNeeded()
                }
                for subfolder in destinationFolders where subfolder != folderURL {
                    sidebarViewModel.revealExportedSubfolder(subfolder)
                }
            } else {
                for subfolder in destinationFolders {
                    sidebarViewModel.revealExportedSubfolder(subfolder)
                }
            }

            let copyFailures = await failureTracker.metadataCopyFailures
            let overlayFailures = await failureTracker.sidecarOverlayFailures
            let staleWarnings = await failureTracker.staleSidecarWarnings
            let watermarkWarnings = await failureTracker.missingWatermarkWarnings
            let outcome: BatchOperationResult.Outcome
            if Task.isCancelled {
                outcome = .cancelled
            } else if !archiveFailures.isEmpty || !copyFailures.isEmpty
                        || !overlayFailures.isEmpty || !cleanupFailurePaths.isEmpty
                        || !staleWarnings.isEmpty || !watermarkWarnings.isEmpty {
                outcome = .partial
            } else {
                outcome = .success
            }
            isBatchResultExpanded = false
            lastBatchResult = BatchOperationResult(
                title: format.batchTitle,
                outcome: outcome,
                successCount: convertedURLs.count,
                totalCount: urls.count,
                failures: archiveFailures,
                copyFailureFilenames: copyFailures,
                overlayFailureFilenames: overlayFailures,
                cleanupFailurePaths: cleanupFailurePaths,
                staleSidecarFilenames: staleWarnings,
                missingWatermarkFilenames: watermarkWarnings,
                sourceFolderURL: sourceFolderURL,
                outputURLs: convertedURLs
            )
        }
    }

    private func makeC2PAArchiveSigningConfiguration()
        -> C2PAArchiveSigningConfiguration? {
        guard C2PASigningService.isAvailable,
              settingsViewModel.c2paHasCertificate
        else {
            return nil
        }

        let usesTestCertificate = settingsViewModel.c2paUseTestCertificate
        let privateKeyPEM: String
        if usesTestCertificate {
            privateKeyPEM = ""
        } else {
            guard let storedKey = KeychainService.load(
                forKey: "c2pa_private_key"
            ), !storedKey.isEmpty else {
                return nil
            }
            privateKeyPEM = storedKey
        }

        return C2PAArchiveSigningConfiguration(
            certificatePath: settingsViewModel.c2paCertificatePath,
            privateKeyPEM: privateKeyPEM,
            author: settingsViewModel.c2paDefaultAuthor,
            usesTestCertificate: usesTestCertificate
        )
    }

    @MainActor
    private func confirmUnsignedC2PAArchive(count: Int) -> Bool {
        let alert = NSAlert()
        alert.messageText = String(localized: "Archive Files Will Be Unsigned")
        let firstSentence = count == 1
            ? String(localized: "1 selected RAW file contains C2PA Content Credentials.")
            : String(localized: "\(count) selected RAW files contain C2PA Content Credentials.")
        alert.informativeText = firstSentence + " " + String(localized: """
        Creating an archive produces a new file, so the original signature cannot simply be copied.

        No usable signing identity is configured. The archive file will be unsigned and will not carry the original provenance chain. The source RAW remains unchanged.

        Configure a certificate or test signature in Settings → Signing to sign archives and link each source as its parent ingredient.
        """)
        alert.alertStyle = .warning
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.addButton(withTitle: String(localized: "Archive Unsigned"))
        return alert.runModal() == .alertSecondButtonReturn
    }

    private func confirmUnredactedRAWArchive(count: Int) -> Bool {
        let alert = NSAlert()
        alert.messageText = String(localized: "Archive Contains Unredacted Originals")
        let firstSentence = count == 1
            ? String(localized: "1 selected RAW file has Anonymizer redactions.")
            : String(localized: "\(count) selected RAW files have Anonymizer redactions.")
        alert.informativeText = firstSentence + " " + String(localized: """
        This archive contains the unredacted original. Face blurs are kept only as editable settings in the copied XMP.

        Don't publish the archive file. Use Export or Save As for a redacted copy.
        """)
        alert.alertStyle = .warning
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.addButton(withTitle: String(localized: "Archive Anyway"))
        return alert.runModal() == .alertSecondButtonReturn
    }

    private func renderAndSaveEditedFolder(
        urls: [URL]? = nil,
        configurations: [AdvancedExportConfiguration]? = nil
    ) {
        performAfterMetadataFileOperation {
            renderAndSaveEditedFolderAfterMetadataFlush(urls: urls, configurations: configurations)
        }
    }

    private func renderAndSaveEditedFolderAfterMetadataFlush(
        urls: [URL]?,
        configurations: [AdvancedExportConfiguration]?
    ) {
        guard !isRenderingEditedFolder,
              let folderURL = browserViewModel.currentFolderURL else { return }
        // The whole folder: skip videos and other files that can't be rendered.
        let urls = urls ?? browserViewModel.images.filter(\.isImageFile).map(\.url)
        guard !urls.isEmpty else { return }

        let exportConfigurations: [AdvancedExportConfiguration?]
        if let configurations, !configurations.isEmpty {
            exportConfigurations = configurations.map(Optional.some)
        } else {
            exportConfigurations = [nil]
        }

        var askedFolders: [Int: URL] = [:]
        for (index, configuration) in exportConfigurations.enumerated() {
            let prompt = index == 0
                ? String(localized: "Choose a destination folder for the primary export")
                : String(localized: "Choose a destination folder for the secondary export")
            guard case .folder(let chosen) = resolveExportDestination(
                for: configuration?.locationMode ?? EditedImageRenderer.currentLocationMode,
                message: prompt
            ) else { return }
            askedFolders[index] = chosen
        }

        isRenderingEditedFolder = true
        renderExportCurrent = 0
        renderExportTotal = urls.count * exportConfigurations.count
        renderEditedFolderSuccessCount = 0
        renderEditedFolderFailureCount = 0

        // Capture the pane that started the export so the final refresh targets it.
        let browserViewModel = browserViewModel
        let liveDevelopURL = liveDevelopImageURL
        let liveDevelopActiveVersionID = liveDevelopURL.flatMap {
            DevelopVersionFlushCoordinator.shared.activeVersionID(for: $0)
        }
        let editVersionsMode = EditedImageRenderer.currentEditVersionsMode
        let shouldFlushDevelop = (mainViewMode == .editing)
        renderExportTask = Task {
            defer { renderExportTask = nil }
            let failureTracker = MetadataFailureTracker()

            if shouldFlushDevelop {
                let flushOutcome = await DevelopVersionFlushCoordinator.shared.flush(
                    .export,
                    allowingBackedUpPrimary: false
                )
                guard !Task.isCancelled else {
                    isRenderingEditedFolder = false
                    return
                }
                if case .failed(let message) = flushOutcome {
                    isRenderingEditedFolder = false
                    browserViewModel.errorMessage = String(localized: "Could not save Develop changes before export: \(message)")
                    return
                }
            }

            var metadataByURL: [URL: IPTCMetadata]
            var catalogsByURL: [URL: DevelopVersionCatalog] = [:]
            var persistedPrimaryByURL: [URL: CameraRawSettings?] = [:]
            do {
                metadataByURL = try await browserViewModel.metadataReadService.readBatchFullMetadata(urls: urls)
                try await EditExportPipeline.resolveCameraRaw(
                    into: &metadataByURL,
                    urls: urls,
                    inMemory: browserViewModel.currentCameraRawSettings,
                    liveDevelopImageURL: liveDevelopURL,
                    liveDevelopIsNamedVersion: liveDevelopActiveVersionID != nil
                )
                if editVersionsMode == .allVersions {
                    catalogsByURL = await EditExportPipeline.loadExactVersionCatalogs(for: urls)
                    try Task.checkCancellation()
                    for (url, catalog) in catalogsByURL where !catalog.versions.isEmpty {
                        let saved = await EditExportPipeline.loadSavedDevelopState(url)
                        persistedPrimaryByURL[url] = saved.persisted
                    }
                }
            } catch is CancellationError {
                // Release the export gate, or every later Export/Save As/Sign is a no-op.
                isRenderingEditedFolder = false
                return
            } catch {
                isRenderingEditedFolder = false
                browserViewModel.errorMessage = String(localized: "Failed to read metadata for export: \(error.localizedDescription)")
                return
            }

            var successCount = 0
            var failureCount = 0
            var renderFailures: [(job: Int, failure: BatchOperationResult.Failure)] = []
            var exportedURLs: [(job: Int, url: URL)] = []
            var createdOutputFolders: [URL] = []

            let resolvedSettingsByURL = Dictionary(
                urls.map { ($0, metadataByURL[$0]?.cameraRaw) },
                uniquingKeysWith: { first, _ in first }
            )
            let variantsByURL = EditExportPipeline.resolveExportVariants(
                for: urls,
                resolvedSettingsByURL: resolvedSettingsByURL,
                persistedPrimaryByURL: persistedPrimaryByURL,
                catalogsByURL: catalogsByURL,
                mode: editVersionsMode,
                liveDevelopImageURL: liveDevelopURL,
                liveDevelopActiveVersionID: liveDevelopActiveVersionID
            )

            // One job per photo, edit version variant, and export configuration.
            struct ExportJob {
                let url: URL
                let cameraRaw: CameraRawSettings?
                let configuration: AdvancedExportConfiguration?
                let versionName: String?
                let filenameSuffix: String
                let isSecondary: Bool
                let outputFolder: URL
                var failureDisplayName: String {
                    var parts: [String] = []
                    if let versionName { parts.append(versionName) }
                    if isSecondary { parts.append(String(localized: "Secondary", comment: "Secondary export configuration")) }
                    guard !parts.isEmpty else { return url.lastPathComponent }
                    return "\(url.lastPathComponent) (\(parts.joined(separator: ", ")))"
                }
            }
            var jobs: [ExportJob] = []
            for url in urls {
                let variants = variantsByURL[url] ?? [ExportVersionVariant(
                    versionName: nil,
                    filenameSuffix: "",
                    cameraRaw: metadataByURL[url]?.cameraRaw
                )]
                for variant in variants {
                    let isHDR = variant.cameraRaw?.hdrEditMode == 1
                    for (configurationIndex, configuration) in exportConfigurations.enumerated() {
                        let isSecondary = configurationIndex > 0
                        let combinedSuffix = variant.filenameSuffix + (isSecondary ? " Secondary" : "")
                        jobs.append(ExportJob(
                            url: url,
                            cameraRaw: variant.cameraRaw,
                            configuration: configuration,
                            versionName: variant.versionName,
                            filenameSuffix: combinedSuffix,
                            isSecondary: isSecondary,
                            outputFolder: EditedImageRenderer.resolveOutputFolder(
                                sourceURL: url,
                                rootFolder: folderURL,
                                isHDR: isHDR,
                                formatPrefix: isSecondary ? "Edited_Secondary" : "Edited",
                                askedFolder: askedFolders[configurationIndex],
                                configuration: configuration
                            )
                        ))
                    }
                }
            }
            renderExportTotal = jobs.count

            // Create every output folder before rendering starts, so photos rendering side by
            // side never race on the same folder. A folder that can't be created fails its jobs.
            var folderErrors: [String: Error] = [:]
            var checkedFolders: Set<String> = []
            for job in jobs where !Task.isCancelled && checkedFolders.insert(job.outputFolder.path).inserted {
                do {
                    _ = try await ExportDirectoryService.shared.ensureDirectory(at: job.outputFolder)
                    createdOutputFolders.append(job.outputFolder)
                } catch {
                    browserViewModel.errorMessage = String(localized: "Failed to create \(job.outputFolder.lastPathComponent) folder: \(error.localizedDescription)")
                    folderErrors[job.outputFolder.path] = error
                }
            }

            let writeEngine = browserViewModel.writeEngine
            let snapshot = jobs
            let folderFailures = folderErrors
            // Jobs sharing an output name (a RAW+JPEG pair, or several Secondary configurations
            // into one folder) run in order, so the numbering matches the job order.
            let width = ExportBatchScheduler.width(forOutputNames: jobs.map { job in
                job.outputFolder.appendingPathComponent(
                    job.url.deletingPathExtension().lastPathComponent + job.filenameSuffix).path
            })
            await ExportBatchScheduler.run(
                count: Task.isCancelled ? 0 : jobs.count,
                width: width,
                onStart: { renderExportCurrent = $0 + 1 },
                job: { index -> Result<URL, any Error> in
                    let job = snapshot[index]
                    if let folderError = folderFailures[job.outputFolder.path] {
                        return .failure(folderError)
                    }
                    do {
                        return .success(try await EditExportPipeline.renderItem(
                            sourceURL: job.url,
                            cameraRaw: job.cameraRaw,
                            kind: .format,
                            outputFolder: job.outputFolder,
                            folderURL: folderURL,
                            writeEngine: writeEngine,
                            failureTracker: failureTracker,
                            configuration: job.configuration,
                            outputFilenameSuffix: job.filenameSuffix,
                            collisionPolicy: .appendNumber
                        ))
                    } catch {
                        return .failure(error)
                    }
                },
                onResult: { index, result in
                    switch result {
                    case .success(let outputURL):
                        successCount += 1
                        exportedURLs.append((index, outputURL))
                        return true
                    case .failure(let error) where error is CancellationError:
                        // A cancelled run is reported as cancelled, not as a failed file.
                        return false
                    case .failure(let error):
                        let job = snapshot[index]
                        failureCount += 1
                        renderFailures.append((index, .init(
                            displayName: job.failureDisplayName,
                            filename: job.url.lastPathComponent,
                            reason: error.localizedDescription
                        )))
                        return true
                    }
                }
            )
            // Jobs finish out of order when two run at once; report them in job order.
            let exportedURLsInOrder = exportedURLs.sorted { $0.job < $1.job }.map(\.url)
            let renderFailuresInOrder = renderFailures.sorted { $0.job < $1.job }.map(\.failure)

            renderEditedFolderSuccessCount = successCount
            renderEditedFolderFailureCount = failureCount
            isRenderingEditedFolder = false

            // Drop any technical metadata cached while exported files were being finalized.
            for outputURL in exportedURLsInOrder {
                technicalInspectorState.invalidateMetadata(for: outputURL)
            }
            if browserViewModel.selectedImageIDs.count == 1,
               let selectedURL = browserViewModel.selectedImages.first?.url,
               exportedURLsInOrder.contains(where: { $0.standardizedFileURL == selectedURL.standardizedFileURL }) {
                loadTechnicalMetadata()
            }

            // Files written next to the originals land in the current folder — refresh to show them.
            let exportedBesideOriginals = exportConfigurations.contains {
                ($0?.locationMode ?? EditedImageRenderer.currentLocationMode) == .sameAsOriginal
            }
            if exportedBesideOriginals {
                browserViewModel.refreshCurrentFolderIfNeeded()
            }
            // Any files written into sub-folders (including secondary Advanced Export outputs)
            // should also be surfaced in the sidebar tree.
            let sourceFolderPath = folderURL.standardizedFileURL.path
            for outputFolder in createdOutputFolders
            where outputFolder.standardizedFileURL.path != sourceFolderPath {
                sidebarViewModel.revealExportedSubfolder(outputFolder)
            }

            let copyFailures = await failureTracker.metadataCopyFailures
            let overlayFailures = await failureTracker.sidecarOverlayFailures
            let staleWarnings = await failureTracker.staleSidecarWarnings
            let watermarkWarnings = await failureTracker.missingWatermarkWarnings
            let outcome: BatchOperationResult.Outcome
            if Task.isCancelled {
                outcome = .cancelled
            } else if failureCount > 0 || !copyFailures.isEmpty || !overlayFailures.isEmpty || !staleWarnings.isEmpty || !watermarkWarnings.isEmpty {
                outcome = .partial
            } else {
                outcome = .success
            }
            isBatchResultExpanded = false
            lastBatchResult = BatchOperationResult(
                title: String(localized: "Export"),
                outcome: outcome,
                successCount: successCount,
                totalCount: jobs.count,
                failures: renderFailuresInOrder,
                copyFailureFilenames: copyFailures,
                overlayFailureFilenames: overlayFailures,
                staleSidecarFilenames: staleWarnings,
                missingWatermarkFilenames: watermarkWarnings,
                sourceFolderURL: folderURL,
                outputURLs: exportedURLsInOrder
            )
        }
    }

}

struct ContentViewModifiers: ViewModifier {
    @State private var isShowingWhatsNew = false
    let panes: BrowserPanesModel
    let browserViewModel: BrowserViewModel
    let metadataViewModel: MetadataViewModel
    let ftpViewModel: FTPViewModel
    let faceRecognitionViewModel: FaceRecognitionViewModel
    let settingsViewModel: SettingsViewModel
    let importViewModel: ImportViewModel
    let mainViewMode: MainViewMode
    /// Compare's focused photo, read when a rating/label command arrives (not in `body`).
    let comparisonFocusedURL: () -> URL?
    let commandRouter: AppCommandRouter
    let loadTechnicalMetadata: () -> Void
    let performAfterMetadataFlush: (@escaping @MainActor () -> Void) -> Void
    /// Previous/Next Image while Image Analysis is shown (offset -1 or 1).
    let selectAdjacentAnalysisImage: (Int) -> Void
    let onSelectionChanged: () -> Void
    let technicalInspectorState: SidebarTechnicalInspectorState
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openSettings) private var openSettings
    @State private var selectionLoadTask: Task<Void, Never>?
    @State private var lastSelectionChangeInstant: ContinuousClock.Instant?
    private let perfLog = Logger(subsystem: "com.aagedal.photo-agent", category: "MetadataPerf")

    private var comparisonFocusedImage: ImageFile? {
        guard mainViewMode == .comparison, let url = comparisonFocusedURL() else { return nil }
        return browserViewModel.image(at: url)
    }

    /// Kept out of `body` so the modifier chain stays within the type-checker budget.
    private func handleBrowserCommand(_ delivery: AppCommandDelivery?) {
        guard let delivery, !CaptionWorkspaceFlushCoordinator.shared.isTransitioning,
              !mainViewMode.suppressesHiddenSelectionCommand(delivery.command) else { return }
        // A vanished folder's hidden rows must not be rated, labelled or templated.
        if browserViewModel.isCurrentFolderUnavailable, delivery.command.requiresAvailableFolder { return }
        // Full-screen actions affect the photo on screen, not the hidden kept selection.
        if delivery.command.actsOnBrowserSelection {
            browserViewModel.collapseSelectionToFullScreenImage()
        }
        switch delivery.command {
        case .openFolder:
            performAfterMetadataFlush { browserViewModel.openFolder() }
        case .openRecentFolder(let url):
            let targetPane = panes.active
            performAfterMetadataFlush { targetPane.loadFolder(url: url, revealInSidebar: true) }
        // Full screen shows one photo of a possibly larger selection; menu key
        // equivalents reach here instead of the full-screen window's key handler.
        // Compare likewise rates only its focused photo, which can have left the filter.
        case .setRating(let rating):
            if browserViewModel.isFullScreen {
                browserViewModel.setRatingOnFullScreenImage(rating)
            } else if let image = comparisonFocusedImage {
                browserViewModel.setRating(rating, imagesToMutate: [image])
            } else {
                browserViewModel.setRating(rating)
            }
        case .setLabel(let label):
            if browserViewModel.isFullScreen {
                browserViewModel.setLabelOnFullScreenImage(label)
            } else if let image = comparisonFocusedImage {
                browserViewModel.setLabel(label, imagesToMutate: [image])
            } else {
                browserViewModel.setLabel(label)
            }
        case .selectPreviousImage:
            if EditSliderInteractionController.shared.isDraggingAnySlider { break }
            EditSliderInteractionController.shared.flushPendingKeySteps()
            if mainViewMode == .imageAnalysis {
                selectAdjacentAnalysisImage(-1)
            } else if browserViewModel.isFullScreen {
                browserViewModel.stepFullScreen(by: -1)
            } else if mainViewMode != .caption {
                browserViewModel.selectPrevious()
            }
        case .selectNextImage:
            if EditSliderInteractionController.shared.isDraggingAnySlider { break }
            EditSliderInteractionController.shared.flushPendingKeySteps()
            if mainViewMode == .imageAnalysis {
                selectAdjacentAnalysisImage(1)
            } else if browserViewModel.isFullScreen {
                browserViewModel.stepFullScreen(by: 1)
            } else if mainViewMode != .caption {
                browserViewModel.selectNext()
            }
        case .rotateClockwise:
            if browserViewModel.isFullScreen {
                browserViewModel.rotateFullScreenImage(clockwise: true)
            } else {
                browserViewModel.rotateClockwise()
            }
        case .rotateCounterclockwise:
            if browserViewModel.isFullScreen {
                browserViewModel.rotateFullScreenImage(clockwise: false)
            } else {
                browserViewModel.rotateCounterclockwise()
            }
        case .openInExternalEditor:
            openSelectedInExternalEditor()
        case .deleteSelected:
            performAfterMetadataFlush {
                if browserViewModel.isFullScreen {
                    browserViewModel.confirmDeleteFullScreenImage()
                } else {
                    browserViewModel.confirmDeleteSelectedImages()
                }
            }
        case .renderSelected, .advancedExportSelected, .renderAll,
             .saveAsJPEG, .saveAsPNG, .archiveRAW,
             .renameSelected, .duplicateSelected,
             .autoDraftSelected, .resetAllEdits, .removeAllIPTC,
             .showImport, .showWebImport, .backupEditedFiles, .backupEditedFilesForFolder,
             .openInInternalEditor,
             .moveRejectedToFolder,
             .addNewMask, .removeOrResetSelectedEditLayer, .toggleHDR,
             .setScopeMode, .toggleGamutClipping,
             .uploadSelected, .uploadAll,
             .processVariablesSelected, .processVariablesAll, .transcribeVoiceMemosSelected,
             .showTemplatePalette, .applyTemplateShortcut, .applyDevelopTemplate,
             .writeAllPendingMetadata, .openCaptionWorkspace,
             .openPlanningWorkspace, .openDeliverWorkspace,
             .openImageAnalysis, .openComparison, .openMetadataReview,
             .renderAndSignSelected, .copyIPTCMetadata, .pasteIPTCMetadata,
             .showVariableReference, .showRawMetadata, .showStructuredKeywords,
             .showKnownPeopleDatabase, .revealFolderInSidebar, .browserTab,
             .restoreCaptionEditorFocus:
            break
        }
    }

    func body(content: Content) -> some View {
        let base = content
            .onChange(of: browserViewModel.selectedImageIDs) { oldValue, _ in
                onSelectionChanged()
                if !oldValue.isEmpty {
                    MetadataAutomaticSaveBoundary.perform(.selectionChange, in: mainViewMode,
                        viewModel: metadataViewModel, captionFlush: {}) {
                        // The editor's own photos, C2PA facts and load folder decide the save: a
                        // folder or pane switch has already replaced the browser's arrays.
                        let previousURLs = metadataViewModel.selectedURLs
                        let browser = browserViewModel
                        let departingFolder = metadataViewModel.currentFolderURL?.standardizedFileURL
                        let knownC2PA = panes.panes.reduce(into: Set<URL>()) {
                            $0.formUnion($1.c2paURLs(among: previousURLs))
                        }
                        let matchingPanes = panes.panes.filter { pane in
                            guard let departingFolder else { return false }
                            return pane.currentFolderURL?.standardizedFileURL == departingFolder
                        }
                        let refreshTargets = matchingPanes.isEmpty ? [browser] : matchingPanes
                        // Admit the save before scheduling the next selection load; its I/O
                        // is already asynchronous. A failure keeps a pending draft and is shown
                        // in the browser, because the editor has moved on to the next photo.
                        metadataViewModel.commitDepartingEditor(
                            knownC2PAURLs: knownC2PA
                        ) { outcome in
                            for pane in refreshTargets {
                                pane.refreshPendingStatusBatch(for: previousURLs)
                            }
                            if case .proceed(let attention?) = EditorBoundaryDecision.resolve(outcome, canStay: false) {
                                browser.errorMessage = attention
                            }
                        }
                    }
                }
                selectionLoadTask?.cancel()
                // While Full Screen covers the browser window, skip hidden inspector & browse
                // scope loads so stepping through photos doesn't contend with full-screen decoding.
                // Selection metadata reconciles once when Full Screen closes.
                guard !browserViewModel.isFullScreen else { return }
                let now = ContinuousClock.now
                let elapsed = lastSelectionChangeInstant.map { $0.duration(to: now) }
                lastSelectionChangeInstant = now
                let selected = browserViewModel.selectedImages
                let debounceNs = BrowserSelectionDebouncePolicy.delayNanoseconds(
                    isEditing: mainViewMode == .editing,
                    isEmptySelection: selected.isEmpty,
                    elapsedSincePreviousChange: elapsed
                )
                selectionLoadTask = Task {
                    let selectionStart = ContinuousClock.now
                    perfLog.info("[Selection] onChange — \(selected.count) image(s)")
                    if debounceNs > 0 {
                        try? await Task.sleep(nanoseconds: debounceNs)
                    }
                    guard !Task.isCancelled, !browserViewModel.isFullScreen else { return }
                    let debounceMs = selectionStart.elapsedMilliseconds()
                    perfLog.info("[Selection] debounce done — \(debounceMs)ms, dispatching loadMetadata")
                    metadataViewModel.loadSelectionMetadata(for: selected, folderURL: browserViewModel.currentFolderURL)
                    loadTechnicalMetadata()
                }
            }
            .onChange(of: scenePhase) { oldPhase, newPhase in
                guard oldPhase == .active, newPhase != .active else { return }
                do {
                    try MetadataAutomaticSaveBoundary.perform(.deactivation, in: mainViewMode,
                        viewModel: metadataViewModel, captionFlush: {
                            let coordinator = CaptionWorkspaceFlushCoordinator.shared
                            if coordinator.hasRegisteredHandler {
                                try coordinator.enqueueFlushAll()
                            } else if mainViewMode == .metadataReview || metadataViewModel.hasUnpersistedEditorChanges {
                                throw CaptionWorkspaceFlushError.handlerUnavailable
                            }
                        }, commitConfigured: {
                            let model = metadataViewModel
                            let browser = browserViewModel
                            let commit = {
                                guard model.hasUnpersistedEditorChanges else { return }
                                model.commitEdits(mode: model.editorWriteMode(
                                    knownC2PAURLs: browser.c2paURLs(among: model.selectedURLs)))
                            }
                            // A running save may already carry these edits; superseding it would
                            // write the same change twice.
                            guard model.isSaving else { commit(); return }
                            Task { @MainActor in
                                await model.waitForPendingWrites()
                                commit()
                            }
                        })
                } catch {
                    if mainViewMode == .metadataReview {
                        browserViewModel.errorMessage = error.localizedDescription
                    } else {
                        metadataViewModel.saveError = error.localizedDescription
                    }
                }
            }
            .onDrop(of: [.fileURL], isTargeted: nil) { providers in
                handleDrop(providers: providers)
            }
            .onChange(of: commandRouter.latestDelivery) { _, delivery in
                handleBrowserCommand(delivery)
            }
            .onReceive(NotificationCenter.default.publisher(for: .automationDraftDidChange)) { notification in
                guard let photoURL = notification.object as? URL,
                      photoURL.deletingLastPathComponent().standardizedFileURL == browserViewModel.currentFolderURL?.standardizedFileURL else { return }
                browserViewModel.refreshPendingStatusBatch(for: [photoURL])
                guard metadataViewModel.selectedURLs.contains(photoURL) else { return }
                guard !metadataViewModel.hasUnpersistedEditorChanges, !metadataViewModel.isSaving else {
                    metadataViewModel.saveError = String(localized: "An automation draft was saved for this photo. Your current editor changes remain open; reload and reconcile the pending draft before publishing.")
                    return
                }
                metadataViewModel.loadMetadata(for: browserViewModel.selectedImages,
                    folderURL: browserViewModel.currentFolderURL)
            }
            .onReceive(NotificationCenter.default.publisher(for: .faceMetadataDidChange)) { notification in
                // The writer names the photos it changed; re-read only those sidecars.
                if let written = notification.userInfo?["imageURLs"] as? [URL] {
                    browserViewModel.refreshPendingStatusBatch(for: written)
                } else {
                    browserViewModel.refreshPendingStatus()
                }
                // A loaded pending draft sets `hasChanges` but is not an unsaved edit; the face
                // write lands in that draft, so the editor must reload to show the names.
                guard !metadataViewModel.hasUnpersistedEditorChanges else { return }
                let selected = browserViewModel.selectedImages
                // Only reload when the written photos are selected: a reload invalidates the
                // focused field's buffer, so an unrelated photo must not be disturbed.
                if let changed = notification.userInfo?["imageURLs"] as? [URL] {
                    let changedPaths = Set(changed.map(\.standardizedFileURL))
                    guard selected.contains(where: { changedPaths.contains($0.url.standardizedFileURL) }) else { return }
                }
                metadataViewModel.loadMetadata(for: selected, folderURL: browserViewModel.currentFolderURL,
                    preservingUnsavedEdits: true)
            }
            .onReceive(NotificationCenter.default.publisher(for: .showAllFilesChanged)) { _ in
                // Settings' "Show" is global; apply it to every split pane. Only panes whose
                // value differs reload their folder.
                let visibility = settingsViewModel.fileVisibility
                for pane in panes.panes where pane.fileVisibility != visibility {
                    pane.fileVisibility = visibility
                }
            }
            .onChange(of: browserViewModel.currentFolderURL) {
                let openFolders = Set(panes.panes.compactMap { $0.currentFolderURL?.standardizedFileURL })
                technicalInspectorState.pruneCache(keepingFolders: openFolders)
                faceRecognitionViewModel.pruneWarmFolderCache(keeping: openFolders)
                if browserViewModel.selectedImageIDs.count == 1,
                   let selectedURL = browserViewModel.selectedImages.first?.url,
                   let cached = technicalInspectorState.cachedMetadata(for: selectedURL) {
                    technicalInspectorState.technicalMetadata = cached
                } else {
                    technicalInspectorState.technicalMetadata = nil
                }
                if let folderURL = browserViewModel.currentFolderURL {
                    faceRecognitionViewModel.loadFaceData(
                        for: folderURL,
                        cleanupPolicy: settingsViewModel.faceCleanupPolicy
                    )
                    metadataViewModel.currentFolderURL = folderURL
                } else {
                    // The active pane has no folder (e.g. an empty second pane).
                    faceRecognitionViewModel.clearDisplayedFolder()
                    metadataViewModel.currentFolderURL = nil
                }
            }
            .onChange(of: metadataViewModel.variableBatchOutcome?.requestID) { _, requestID in
                guard let outcome = metadataViewModel.variableBatchOutcome,
                      let attention = outcome.attention,
                      attention.id == requestID else { return }
                let failedURLs = outcome.results.filter { !$0.completed }.map(\.imageURL)
                if metadataViewModel.hasRetainedVariableWrites {
                    OperationIssueDetailsPresenter.present(
                        title: attention.title,
                        message: attention.message,
                        primaryAction: .init(title: String(localized: "Retry Variable Writes")) {
                            metadataViewModel.retryVariableWrites()
                        },
                        secondaryActions: [
                            .init(title: String(localized: "Discard Retained"), isDestructive: true) {
                                metadataViewModel.discardRetainedVariableWrites(
                                    for: failedURLs.isEmpty ? nil : failedURLs
                                )
                                browserViewModel.refreshPendingStatus()
                            }
                        ]
                    )
                } else {
                    OperationIssueDetailsPresenter.present(title: attention.title, message: attention.message)
                }
            }
            .onChange(of: metadataViewModel.pendingWriteBatchOutcome?.requestID) { _, requestID in
                guard let attention = metadataViewModel.pendingWriteBatchOutcome?.attention,
                      attention.id == requestID else { return }
                // Folder writes can outlive the original selection. Present their own scoped
                // outcome without replacing the newly selected editor's message or metadata.
                OperationIssueDetailsPresenter.present(title: attention.title, message: attention.message)
            }
            .onChange(of: metadataViewModel.isProcessingFolder) { _, isProcessing in
                if !isProcessing {
                    browserViewModel.refreshPendingStatus()
                }
            }
        return base
            .sheet(isPresented: $isShowingWhatsNew) { WhatsNewView() }
            .task {
                // Wait a moment so the window and its restored folder settle first.
                try? await Task.sleep(for: .seconds(1))
                if WhatsNewLaunchState.shared.consume(in: AppDefaults.store) { isShowingWhatsNew = true }
            }
            .environment(
                \.openSettingsDestination,
                OpenSettingsDestinationAction(owner: settingsViewModel) { [settingsViewModel] destination in
                    settingsViewModel.requestedDestination = destination
                    openSettings()
                }
            )
            .modifier(PersonShownUpdatePromptModifier(viewModel: faceRecognitionViewModel,
                                                      isEnabled: !browserViewModel.isFullScreen,
                                                      images: { browserViewModel.images }))
            .modifier(AutoRefreshModifier(
                panes: panes,
                metadataViewModel: metadataViewModel,
                importDeferralFolders: importViewModel.importRefreshDeferralFolders,
                unfinishedImportURLs: { [importViewModel] in importViewModel.unfinishedImportDestinations }
            ))
            .onChange(of: settingsViewModel.rawDecodeProfile) { _, _ in
                discardRAWDecodeCaches(browserViewModel)
            }
            .onReceive(NotificationCenter.default.publisher(for: .eventsLibraryDidChange)) { _ in
                // A guest list edited in the library changes this folder's priority people.
                faceRecognitionViewModel.eventsLibraryDidChange()
            }
            .onChange(of: settingsViewModel.rawDecoderVersionPreference) { _, _ in
                discardRAWDecodeCaches(browserViewModel)
            }
            .onChange(of: ftpViewModel.uploadCompleted) { _, completed in
                // When an upload that rendered files finishes, re-scan and expand each source
                // folder that got a new `Uploaded/` sub-folder so the user discovers it (the
                // sidecar tree otherwise only builds child lists on first manual expand).
                guard completed else { return }
                for folder in ftpViewModel.renderedUploadedFolders {
                    panes.primary.revealExportedSubfolder(folder)
                }
            }
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        for provider in providers {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in
                    guard let snapshot = try? await browserViewModel.fileSystemService
                        .dropSourceSnapshot(for: [url]),
                          snapshot.directories.first == url
                    else { return }
                    let targetPane = panes.active
                    performAfterMetadataFlush { targetPane.loadFolder(url: url, revealInSidebar: true) }
                }
            }
        }
        return true
    }

    private func openSelectedInExternalEditor() {
        let images = browserViewModel.selectedImages
        let urls = images.map(\.url)
        guard !urls.isEmpty else { return }
        let editorPath = AppDefaults.store.string(forKey: UserDefaultsKeys.defaultExternalEditor) ?? ""
        guard !editorPath.isEmpty else {
            offerExternalEditorSettings(String(localized: "No external editor is set."))
            return
        }
        let editorURL = URL(fileURLWithPath: editorPath)
        let editorName = editorURL.deletingPathExtension().lastPathComponent
        guard FileManager.default.fileExists(atPath: editorPath) else {
            offerExternalEditorSettings(String(localized: "The external editor “\(editorName)” is no longer at \(editorPath)."))
            return
        }
        guard RedactionPrivacyPrompt.confirmExternalEditor(for: images) else { return }
        Task { @MainActor in
            do {
                _ = try await NSWorkspace.shared.open(
                    urls,
                    withApplicationAt: editorURL,
                    configuration: NSWorkspace.OpenConfiguration()
                )
            } catch {
                offerExternalEditorSettings(String(localized: "“\(editorName)” could not open the selected photos: \(error.localizedDescription)"))
            }
        }
    }

    /// Open in Editor used to do nothing when the editor was unset or stale; explain why and
    /// offer the Settings window where the editor is chosen.
    @MainActor
    private func offerExternalEditorSettings(_ message: String) {
        let alert = NSAlert()
        alert.messageText = String(localized: "Can’t Open in External Editor")
        alert.informativeText = message + "\n\n" + String(localized: "Choose an external editor in Settings.")
        alert.alertStyle = .warning
        alert.addButton(withTitle: String(localized: "Open Settings"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        if alert.runModal() == .alertFirstButtonReturn {
            // The editor choice lives in General; don't land on whichever tab was last open.
            settingsViewModel.requestedDestination = .general
            openSettings()
        }
    }
}

struct AutoRefreshModifier: ViewModifier {
    let panes: BrowserPanesModel
    let metadataViewModel: MetadataViewModel
    /// The running import's destination folders; their auto-refresh is throttled until the import ends.
    var importDeferralFolders: [URL] = []
    @State private var coordinator: BrowserAutoRefreshCoordinator

    init(
        panes: BrowserPanesModel,
        metadataViewModel: MetadataViewModel,
        importDeferralFolders: [URL] = [],
        unfinishedImportURLs: @escaping @MainActor () -> Set<URL> = { [] }
    ) {
        self.panes = panes
        self.metadataViewModel = metadataViewModel
        self.importDeferralFolders = importDeferralFolders
        _coordinator = State(
            initialValue: BrowserAutoRefreshCoordinator(
                panes: panes,
                metadataViewModel: metadataViewModel,
                unfinishedImportURLs: unfinishedImportURLs
            )
        )
    }

    func body(content: Content) -> some View {
        let folderURLs = panes.panes.map(\.currentFolderURL)
        content
            .onAppear {
                coordinator.setImportDeferralFolders(importDeferralFolders)
                coordinator.start()
            }
            .onChange(of: importDeferralFolders) { _, folders in
                coordinator.setImportDeferralFolders(folders)
            }
            .onChange(of: folderURLs) {
                coordinator.synchronizeMonitors()
            }
            .onChange(of: panes.panes.count) {
                coordinator.synchronizeMonitors()
            }
            .onChange(of: panes.activePaneID) {
                coordinator.synchronizeMonitors()
                coordinator.refreshNewlyVisiblePanes()
            }
            .onChange(of: panes.visiblePaneIDs) {
                coordinator.synchronizeMonitors()
                coordinator.refreshNewlyVisiblePanes()
            }
            .onDisappear {
                coordinator.stop()
            }
    }
}

struct MetadataPanelDivider: View {
    private let hitWidth: CGFloat = 7
    private let visibleWidth: CGFloat = 1
    private let minPanelWidth: Double = 280
    private let maxPanelWidth: Double = 500

    @Binding var panelWidth: Double
    @State private var isDragging = false
    @State private var dragStartWidth: Double = 0
    @State private var cursorPushed = false

    var body: some View {
        ZStack {
            Rectangle()
                .fill(isDragging ? Color.accentColor.opacity(0.65) : Color(nsColor: .separatorColor))
                .frame(width: visibleWidth)
        }
            .frame(width: hitWidth)
            .contentShape(Rectangle())
            .onHover { hovering in
                if hovering && !cursorPushed {
                    NSCursor.resizeLeftRight.push()
                    cursorPushed = true
                } else if !hovering && cursorPushed {
                    NSCursor.pop()
                    cursorPushed = false
                }
            }
            .onDisappear {
                if cursorPushed {
                    NSCursor.pop()
                    cursorPushed = false
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .global)
                    .onChanged { value in
                        if !isDragging {
                            isDragging = true
                            dragStartWidth = panelWidth
                        }
                        let newWidth = dragStartWidth - Double(value.translation.width)
                        panelWidth = min(max(newWidth, minPanelWidth), maxPanelWidth)
                    }
                    .onEnded { _ in
                        isDragging = false
                    }
            )
            .zIndex(1)
    }
}

/// Full-screen decodes, edited thumbnails and Develop's adjacent textures are all keyed by URL
/// alone (shared by every pane), so a new RAW decode profile or decoder version must drop them.
@MainActor
private func discardRAWDecodeCaches(_ browserViewModel: BrowserViewModel) {
    browserViewModel.fullScreenImageCache.clearAll()
    browserViewModel.thumbnailService.clearEditedCache()
    NotificationCenter.default.post(name: .rawDecodeSettingsDidChange, object: nil)
}

/// Non-observable box for the main window's content height so resizing does not invalidate
/// `ContentView.body` on every pixel solely to update `sheetMaxHeight`.
@MainActor
private final class MainWindowHeightBox {
    var height: CGFloat = 0
}

/// Isolated observable state for the sidebar's technical-metadata and C2PA inspector so
/// fast/merged metadata updates don't re-evaluate `ContentView.body` or the sidebar folder tree.
@Observable
final class SidebarTechnicalInspectorState {
    private struct FileStamp: Equatable {
        let fileSize: Int?
        let modificationDate: Date?
    }

    var technicalMetadata: TechnicalMetadata?
    var c2paValidation: C2PAValidationResult?
    @ObservationIgnored var technicalMetadataCache: [URL: TechnicalMetadata] = [:]
    @ObservationIgnored private var technicalMetadataStamps: [URL: FileStamp] = [:]

    func cachedMetadata(for url: URL) -> TechnicalMetadata? {
        guard let metadata = technicalMetadataCache[url] else { return nil }
        if let cachedStamp = technicalMetadataStamps[url] {
            let currentStamp = Self.fileStamp(for: url)
            guard cachedStamp == currentStamp else {
                invalidateMetadata(for: url)
                return nil
            }
        }
        return metadata
    }

    func storeMetadata(_ metadata: TechnicalMetadata, for url: URL) {
        technicalMetadataCache[url] = metadata
        technicalMetadataStamps[url] = Self.fileStamp(for: url)
    }

    func invalidateMetadata(for url: URL) {
        technicalMetadataCache.removeValue(forKey: url)
        technicalMetadataStamps.removeValue(forKey: url)
    }

    private static func fileStamp(for url: URL) -> FileStamp {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        return FileStamp(fileSize: values?.fileSize, modificationDate: values?.contentModificationDate)
    }

    /// Keeps cached technical metadata for folders still open in any browser pane so
    /// switching between visible split panes stays instant without unbounded memory growth.
    func pruneCache(keepingFolders openFolders: Set<URL>, maxEntries: Int = 500) {
        guard !technicalMetadataCache.isEmpty else { return }
        technicalMetadataCache = technicalMetadataCache.filter { url, _ in
            openFolders.contains(url.deletingLastPathComponent().standardizedFileURL)
        }
        technicalMetadataStamps = technicalMetadataStamps.filter { url, _ in
            technicalMetadataCache[url] != nil
        }
        if technicalMetadataCache.count > maxEntries {
            technicalMetadataCache.removeAll(keepingCapacity: true)
            technicalMetadataStamps.removeAll(keepingCapacity: true)
        }
    }
}

/// Adaptive debounce for inspector / technical metadata loads after a browser selection change.
/// Isolated clicks and single arrow taps start loading after one frame (16 ms) so the
/// selection highlight paints first without a 200 ms stall, while rapid scrubbing / key-repeat
/// coalesces at 120 ms so intermediate photos don't trigger redundant disk reads.
nonisolated enum BrowserSelectionDebouncePolicy {
    static let rapidSelectionThreshold: Duration = .milliseconds(180)
    static let settledDelayNanoseconds: UInt64 = 16_000_000
    static let scrubbingDelayNanoseconds: UInt64 = 120_000_000
    static let editingDelayNanoseconds: UInt64 = 20_000_000

    static func delayNanoseconds(
        isEditing: Bool,
        isEmptySelection: Bool,
        elapsedSincePreviousChange: Duration?
    ) -> UInt64 {
        if isEmptySelection { return 0 }
        if isEditing { return editingDelayNanoseconds }
        if let elapsed = elapsedSincePreviousChange, elapsed < rapidSelectionThreshold {
            return scrubbingDelayNanoseconds
        }
        return settledDelayNanoseconds
    }
}

/// Isolated host for `ImageFacesSection` so reading `lastClickedImageURL` and
/// `selectedImageCount` does not invalidate `ContentView.body` on every selection change.
private struct BrowserImageFacesSection: View {
    let viewModel: FaceRecognitionViewModel
    let settingsViewModel: SettingsViewModel
    let browserViewModel: BrowserViewModel

    var body: some View {
        ImageFacesSection(
            viewModel: viewModel,
            settingsViewModel: settingsViewModel,
            selectedImageURL: browserViewModel.lastClickedImageURL,
            selectedCount: browserViewModel.selectedImageCount
        )
    }
}

/// Isolated host for the inspector's `MetadataPanel` so observing the single selected image's
/// confirmed faces and previous-photo people never invalidates `ContentView.body`.
private struct BrowserMetadataPanelHost: View {
    let metadataViewModel: MetadataViewModel
    let browserViewModel: BrowserViewModel
    let settingsViewModel: SettingsViewModel
    let faceRecognitionViewModel: FaceRecognitionViewModel
    let onApplyTemplate: () -> Void
    let onSaveTemplate: () -> Void
    let onPendingStatusChanged: () -> Void
    let onPendingStatusChangedForURLs: ([URL]) -> Void

    @State private var confirmedPeople: [CaptionConfirmedPerson] = []
    @State private var previousPhotoPeople: [String] = []

    /// This folder's face-group names, for Person Shown suggestions (none while another folder's
    /// face data is still loaded).
    private var faceGroupNames: [String] {
        guard let faceData = faceRecognitionViewModel.faceData,
              let folderURL = browserViewModel.currentFolderURL,
              faceData.folderURL.standardizedFileURL == folderURL.standardizedFileURL else { return [] }
        return faceData.personShownSuggestionNames
    }

    private var singleSelectedURL: URL? {
        guard browserViewModel.selectedImageCount == 1 else { return nil }
        return browserViewModel.lastClickedImageURL
    }

    private var previousVisibleImageURL: URL? {
        guard let currentURL = singleSelectedURL?.standardizedFileURL else { return nil }
        let visible = browserViewModel.visibleImages
        guard let index = visible.firstIndex(where: { $0.url.standardizedFileURL == currentURL }),
              index > 0 else { return nil }
        return visible[index - 1].url
    }

    private struct SelectionLoadKey: Equatable {
        let currentURL: URL?
        let previousURL: URL?
        let faceDataGroupsNames: [String?]
        let faceDataFacesCount: Int
        let confirmedNumbers: [ConfirmedNumber]
    }

    private struct ConfirmedNumber: Equatable {
        let id: UUID
        let name: String?
    }

    private var loadKey: SelectionLoadKey {
        SelectionLoadKey(
            currentURL: singleSelectedURL?.standardizedFileURL,
            previousURL: previousVisibleImageURL?.standardizedFileURL,
            faceDataGroupsNames: faceRecognitionViewModel.faceData?.groups.map(\.name) ?? [],
            faceDataFacesCount: faceRecognitionViewModel.faceData?.faces.count ?? 0,
            confirmedNumbers: (faceRecognitionViewModel.faceData?.numberDetections ?? [])
                .filter { $0.effectiveClaimState == .confirmed }
                .map { ConfirmedNumber(id: $0.id, name: $0.resolvedPlayerName) }
        )
    }

    var body: some View {
        MetadataPanel(
            viewModel: metadataViewModel,
            browserViewModel: browserViewModel,
            settingsViewModel: settingsViewModel,
            onApplyTemplate: onApplyTemplate,
            onSaveTemplate: onSaveTemplate,
            onPendingStatusChanged: onPendingStatusChanged,
            onPendingStatusChangedForURLs: onPendingStatusChangedForURLs,
            confirmedPeople: confirmedPeople,
            faceGroupNames: faceGroupNames,
            previousPhotoPeople: previousPhotoPeople
        )
        .task(id: loadKey) {
            if let url = singleSelectedURL {
                let image = browserViewModel.visibleImages.first {
                    $0.url.standardizedFileURL == url.standardizedFileURL
                }
                let orientation = await FaceDisplayOrientation.resolved(
                    for: url,
                    modelDisplayOrientation: image?.exifOrientation ?? 1
                )
                guard !Task.isCancelled else { return }
                confirmedPeople = CaptionConfirmedPersonOrdering.people(
                    for: url,
                    in: faceRecognitionViewModel.faceData,
                    orientation: orientation
                )
            } else {
                confirmedPeople = []
            }

            if let prevURL = previousVisibleImageURL {
                let metadata = try? await metadataViewModel.loadCaptionCopyPreviousMetadata(for: prevURL)
                guard !Task.isCancelled else { return }
                previousPhotoPeople = metadata?.personShown ?? []
            } else {
                previousPhotoPeople = []
            }
        }
    }
}

/// Six-stage primary toolbar switcher: Planning · Organize · Develop · Review · Deliver · Analysis.
private struct PrimaryWorkspaceSwitcherView: View {
    let mainViewMode: MainViewMode
    let browserViewModel: BrowserViewModel
    let onSelectPlanning: () -> Void
    let onSelectOrganize: () -> Void
    let onSelectDevelop: () -> Void
    let onSelectReview: () -> Void
    let onSelectDeliver: () -> Void
    let onSelectAnalysis: () -> Void

    private var activeTab: PrimaryWorkspaceTab? {
        mainViewMode.primaryWorkspaceTab
    }

    var body: some View {
        HStack(spacing: 2) {
            tabButton(.planning, isDisabled: false, action: onSelectPlanning)
            tabButton(.organize, isDisabled: false, action: onSelectOrganize)
            tabButton(.develop, isDisabled: !browserViewModel.hasVisiblePhoto, action: onSelectDevelop)
            tabButton(.review, isDisabled: !browserViewModel.hasVisiblePhoto, action: onSelectReview)
            tabButton(.deliver, isDisabled: false, action: onSelectDeliver)
            tabButton(.analysis, isDisabled: false, action: onSelectAnalysis)
        }
        .frame(minHeight: 36, idealHeight: 36, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Primary Workspaces")
    }

    private func tabButton(_ tab: PrimaryWorkspaceTab, isDisabled: Bool, action: @escaping () -> Void) -> some View {
        let isSelected = activeTab == tab
        return Button(action: action) {
            // Reserve semibold metrics so selecting a tab never shifts sibling labels horizontally.
            Text(tab.displayName)
                .font(.callout.weight(.semibold))
                .hidden()
                .overlay {
                    Text(tab.displayName)
                        .font(.callout.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(isSelected ? Color.white : (isDisabled ? Color.secondary.opacity(0.5) : Color.primary))
                }
                .padding(.horizontal, 12)
                .frame(maxHeight: .infinity)
                .background(
                    isSelected ? Color.accentColor : Color.clear,
                    in: Capsule()
                )
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// Dedicated left-sidebar content for Develop: hides Favorites/Locations and displays
/// multiple simultaneous live scopes (Waveform + Vectorscope by default) above technical metadata.
private struct DevelopScopesSidebarSection: View {
    let browserViewModel: BrowserViewModel
    let inspectorState: SidebarTechnicalInspectorState
    let scopeViewModel: ScopeViewModel
    let settingsViewModel: SettingsViewModel
    let commandRouter: AppCommandRouter
    let onLoadC2PADetail: () -> Void
    let onRevealInFinder: (URL) -> Void
    let croppedResolutionString: (TechnicalMetadata?, Int) -> String?
    @AppStorage(UserDefaultsKeys.developSidebarScopes) private var storedScopeModes = "waveform,vectorscope"

    private var activeSelectedImage: ImageFile? {
        if let url = browserViewModel.lastClickedImageURL,
           browserViewModel.selectedImageIDs.contains(url),
           let match = browserViewModel.image(at: url) {
            return match
        }
        return browserViewModel.selectedImages.first
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.vertical) {
                DevelopMultiScopeView(scopeViewModel: scopeViewModel)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
            }
            .frame(maxHeight: .infinity)

            if let selectedImage = activeSelectedImage {
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    if let meta = inspectorState.technicalMetadata, meta.hasC2PA {
                        C2PAMetadataView(metadata: meta, validation: inspectorState.c2paValidation) {
                            onLoadC2PADetail()
                        }
                        Divider()
                    }
                    TechnicalMetadataView(
                        metadata: inspectorState.technicalMetadata,
                        fileSize: selectedImage.fileSize,
                        orientation: selectedImage.exifOrientation,
                        croppedResolution: croppedResolutionString(
                            inspectorState.technicalMetadata,
                            selectedImage.exifOrientation
                        )
                    )
                }
                .contextMenu {
                    Button("Reveal in Finder") {
                        onRevealInFinder(selectedImage.url)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
        }
        .frame(minWidth: 180)
        .modifier(ScopeSidebarSyncModifier(
            scopeViewModel: scopeViewModel,
            settingsViewModel: settingsViewModel
        ))
        .onChange(of: commandRouter.latestDelivery) { _, delivery in
            guard let delivery, !CaptionWorkspaceFlushCoordinator.shared.isTransitioning else { return }
            switch delivery.command {
            case .setScopeMode(let mode):
                var current = Set(DevelopMultiScopeView.decodeModes(storedScopeModes))
                if current.contains(mode) {
                    current.remove(mode)
                } else {
                    current.insert(mode)
                }
                storedScopeModes = DevelopMultiScopeView.encodeModes(current)
            case .toggleGamutClipping:
                scopeViewModel.showClippedGamut.toggle()
            default:
                break
            }
        }
    }
}

/// Shared observer modifier synchronizing scope image updates, drag state, and SDR/HDR target
/// gamut settings for both `DevelopScopesSidebarSection` and `SidebarTechnicalInspectorSection`.
private struct ScopeSidebarSyncModifier: ViewModifier {
    let scopeViewModel: ScopeViewModel
    let settingsViewModel: SettingsViewModel

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .scopeSourceImageDidChange)) { notification in
                let update = ScopeSourceImageUpdate(notification: notification)
                scopeViewModel.updateImage(update?.image)
                if let isHDR = update?.isHDR {
                    scopeViewModel.waveformScale = isHDR ? .nits : .percentage
                    scopeViewModel.displayGamut = isHDR
                        ? settingsViewModel.exportColorGamutHDR
                        : settingsViewModel.exportColorGamutSDR
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .editSliderDragStateChanged)) { notification in
                if let isDragging = notification.userInfo?["isDragging"] as? Bool {
                    scopeViewModel.isDragMode = isDragging
                }
            }
            .onChange(of: settingsViewModel.exportColorGamutSDR) { _, newValue in
                if scopeViewModel.waveformScale == .percentage {
                    scopeViewModel.targetGamut = newValue
                }
            }
            .onChange(of: settingsViewModel.exportColorGamutHDR) { _, newValue in
                if scopeViewModel.waveformScale == .nits {
                    scopeViewModel.targetGamut = newValue
                }
            }
    }
}

/// Isolated sidebar bottom inspector (scopes, C2PA badge, technical metadata) so changing
/// selection or completing fast/merged metadata reads never invalidates `ContentView.body`
/// or the sidebar's folder tree.
private struct SidebarTechnicalInspectorSection: View {
    let browserViewModel: BrowserViewModel
    let inspectorState: SidebarTechnicalInspectorState
    let scopeViewModel: ScopeViewModel
    let settingsViewModel: SettingsViewModel
    let commandRouter: AppCommandRouter
    @Binding var scopesExpanded: Bool
    let onReloadBrowseScope: () -> Void
    let onLoadC2PADetail: () -> Void
    let onRevealInFinder: (URL) -> Void
    let croppedResolutionString: (TechnicalMetadata?, Int) -> String?

    var body: some View {
        if browserViewModel.selectedImageIDs.count == 1,
           let selectedImage = browserViewModel.selectedImages.first {
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                ScopeDisplayView(
                    scopeViewModel: scopeViewModel,
                    isExpanded: $scopesExpanded
                )
                .onChange(of: scopesExpanded) { _, expanded in
                    if expanded { onReloadBrowseScope() }
                }
                Divider()
                if let meta = inspectorState.technicalMetadata, meta.hasC2PA {
                    C2PAMetadataView(metadata: meta, validation: inspectorState.c2paValidation) {
                        onLoadC2PADetail()
                    }
                    Divider()
                }
                TechnicalMetadataView(
                    metadata: inspectorState.technicalMetadata,
                    fileSize: selectedImage.fileSize,
                    orientation: selectedImage.exifOrientation,
                    croppedResolution: croppedResolutionString(
                        inspectorState.technicalMetadata,
                        selectedImage.exifOrientation
                    )
                )
            }
            .contextMenu {
                Button("Reveal in Finder") {
                    onRevealInFinder(selectedImage.url)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .modifier(ScopeSidebarSyncModifier(
                scopeViewModel: scopeViewModel,
                settingsViewModel: settingsViewModel
            ))
            .onChange(of: commandRouter.latestDelivery) { _, delivery in
                guard let delivery, !CaptionWorkspaceFlushCoordinator.shared.isTransitioning else { return }
                switch delivery.command {
                case .setScopeMode(let mode):
                    scopeViewModel.scopeMode = mode
                case .toggleGamutClipping:
                    scopeViewModel.showClippedGamut.toggle()
                default:
                    break
                }
            }
        }
    }
}

private struct AuraFaceDownloadSidebarStatus: View {
    @ObservedObject private var auraFaceComponent = AuraFaceComponentManager.shared
    @Environment(\.openSettingsDestination) private var openSettingsDestination

    var body: some View {
        if case .downloading(let progress) = auraFaceComponent.availability {
            let clamped = min(max(progress, 0), 1)
            let percent = Int(clamped * 100)
            Divider()
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.down.circle")
                        .foregroundStyle(.secondary)
                    Text(clamped >= 0.95
                         ? "Preparing face model…"
                         : "Downloading face model (\(percent)%)")
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if let openSettingsDestination {
                        Button("Settings") {
                            openSettingsDestination(.faceRecognition)
                        }
                        .buttonStyle(.link)
                        .font(.caption2)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                ProgressView(value: clamped, total: 1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Downloading AuraFace face recognition model")
            .accessibilityValue(auraFaceComponent.availability.detail)
            .accessibilityIdentifier("sidebar.auraFaceDownloadProgress")
        }
    }
}

/// Keeps `NSWindow.title` populated for the macOS Window menu, Dock menu, and Mission Control
/// even when `.toolbar(removing: .title)` removes the title from the toolbar.
private struct MainWindowTitleSynchronizer: NSViewRepresentable {
    let title: String

    func makeNSView(context: Context) -> TitleSyncNSView {
        let view = TitleSyncNSView()
        view.desiredTitle = title
        return view
    }

    func updateNSView(_ nsView: TitleSyncNSView, context: Context) {
        nsView.desiredTitle = title
        nsView.syncTitleIfNeeded()
    }

    final class TitleSyncNSView: NSView {
        var desiredTitle: String = "Aagedal Photo Agent"
        private var titleObservation: NSKeyValueObservation?
        private var isUpdating = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            titleObservation?.invalidate()
            titleObservation = nil
            guard let window else { return }
            syncTitleIfNeeded()
            titleObservation = window.observe(\.title, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    self?.syncTitleIfNeeded()
                }
            }
        }

        func syncTitleIfNeeded() {
            guard !isUpdating, let window else { return }
            let target = desiredTitle.isEmpty ? "Aagedal Photo Agent" : desiredTitle
            guard window.title != target || window.titleVisibility != .hidden else { return }
            isUpdating = true
            defer { isUpdating = false }
            window.titleVisibility = .hidden
            window.title = target
        }

        deinit {
            titleObservation?.invalidate()
        }
    }
}

/// What the face review queues' photo scope depends on: which browser, which photos its
/// filters show, and whether it filters at all.
private struct FaceReviewScopeKey: Equatable {
    let browser: ObjectIdentifier
    let visibleVersion: UInt64
    let isFiltering: Bool
}
