import Foundation

/// Owns the `BrowserViewModel` panes that share the center thumbnail area, their
/// Bridge-style arrangement (tab groups in nested splits, `tree`), and which pane is
/// active. Only the grid area splits: the sidebar, face bar, metadata panel and edit
/// view stay single and follow the active pane.
///
/// All panes share one `ThumbnailService` (decode gate + NSCache) and one
/// `FullScreenImageCache` so several folders can't multiply the concurrent-decode load
/// or the IOSurface memory pressure.
@Observable
final class BrowserPanesModel {
    /// Upper bound on open panes. Each one keeps a folder's image list, metadata and grid
    /// alive (and is auto-refreshed), so this keeps a busy layout from growing unbounded
    /// while comfortably supporting Photo Mechanic-style multi-shoot ingest tabs.
    static let maximumPaneCount = 24

    /// Every open pane. `panes[0]` hosts the shared sidebar folder-tree state; if it is
    /// closed, sidebar state transfers to the promoted `panes[0]` (or a fresh empty tab if it
    /// was the last pane).
    private(set) var panes: [BrowserViewModel]
    /// Where each pane sits. Restored from `BrowserPaneSessionStore` at launch when a saved
    /// layout exists, or starts as a single pane otherwise.
    private(set) var tree: BrowserPaneTree
    private(set) var activePaneID: BrowserPaneID
    /// Summaries of `tree` for views outside the grid (sidebar, toolbar). Stored and only
    /// reassigned when they differ, so a divider drag — which replaces `tree` every frame —
    /// doesn't re-render those views.
    private(set) var visiblePaneIDs: [BrowserPaneID]
    private(set) var groupCount: Int = 1

    private let sharedThumbnailService: ThumbnailService
    private let sharedFullScreenImageCache: FullScreenImageCache

    private enum SessionRestorePhase {
        case idle
        case pending(UUID)
        case active
    }

    /// Stable persisted UUID per live pane so repeated snapshots compare equal without churn.
    @ObservationIgnored private var persistedPaneIDs: [BrowserPaneID: UUID] = [:]
    @ObservationIgnored private var sessionStore: BrowserPaneSessionStore?
    @ObservationIgnored private var sessionRestorePhase: SessionRestorePhase = .idle
    @ObservationIgnored private var isRestoringSession = false

    /// Run on every newly created pane so callers can wire cross-cutting hooks
    /// (e.g. face deletion) without this model knowing about them.
    @ObservationIgnored var configurePane: ((BrowserViewModel) -> Void)?

    init(primary: BrowserViewModel,
         thumbnailService: ThumbnailService,
         fullScreenImageCache: FullScreenImageCache) {
        self.panes = [primary]
        self.sharedThumbnailService = thumbnailService
        self.sharedFullScreenImageCache = fullScreenImageCache
        let primaryID = BrowserPaneID(primary)
        self.persistedPaneIDs = [primaryID: UUID()]
        self.tree = BrowserPaneTree(single: primaryID)
        self.activePaneID = primaryID
        self.visiblePaneIDs = [primaryID]
        wirePrimaryHooks(for: primary)
        primary.onCurrentFolderChanged = { [weak self] _ in
            self?.notifySessionChanged(debounced: false)
        }
    }

    private func wirePrimaryHooks(for pane: BrowserViewModel) {
        pane.paneOwningImages = { [weak self] urls, dragSource in
            self?.pane(owningImagesAt: urls, draggedFrom: dragSource)
        }
        pane.paneDraggingImages = { [weak self] in self?.paneDraggingImages }
        pane.folderOperationErrorReporter = { [weak self, weak pane] message in
            (self?.active ?? pane)?.errorMessage = message
        }
    }

    /// The pane listing the folder the photos were dragged from. When several panes show that
    /// folder, the grid the drag started in wins, then the active pane, then one on screen, so a
    /// move never runs through a hidden tab. Nil for files from outside every pane (a Finder drag).
    func pane(owningImagesAt urls: [URL], draggedFrom dragSource: BrowserViewModel? = nil) -> BrowserViewModel? {
        guard let folder = urls.first?.deletingLastPathComponent().standardizedFileURL else { return nil }
        let owners = panes.filter { $0.currentFolderURL?.standardizedFileURL == folder }
        let visible = visiblePanes
        return owners.first { $0 === dragSource }
            ?? owners.first { $0 === active }
            ?? owners.first { pane in visible.contains { $0 === pane } }
            ?? owners.first
    }

    /// The pane whose grid has a photo drag in flight. Drop targets must read it synchronously:
    /// the grid clears its dragged URLs when the session ends, before an async drop resolves.
    var paneDraggingImages: BrowserViewModel? {
        panes.first { !$0.draggedImageURLs.isEmpty }
    }

    /// Where a pane's file-operation banners go: the pane itself while it is on screen,
    /// otherwise the active pane, so a move run through a background tab still reports.
    private func paneShowingErrors(for pane: BrowserViewModel) -> BrowserViewModel {
        visiblePanes.contains { $0 === pane } ? pane : active
    }

    /// Every `tree` change goes through here so the stored summaries stay in sync.
    private func updateTree(_ change: (inout BrowserPaneTree) -> Void) {
        change(&tree)
        let visible = tree.visiblePaneIDs
        if visible != visiblePaneIDs { visiblePaneIDs = visible }
        let count = tree.groups.count
        if count != groupCount { groupCount = count }
        if !isRestoringSession {
            loadDeferredVisiblePanes()
        }
    }

    private func loadDeferredVisiblePanes() {
        for pane in visiblePanes {
            pane.loadDeferredFolderIfNeeded()
        }
    }

    /// The pane every single consumer (sidebar, metadata, faces, edit) follows.
    var active: BrowserViewModel {
        pane(withID: activePaneID) ?? panes[0]
    }

    var primary: BrowserViewModel { panes[0] }

    /// More than one pane exists (split and/or tabs) — drives the pane chrome.
    var hasMultiplePanes: Bool { panes.count > 1 }

    var canAddPane: Bool { panes.count < Self.maximumPaneCount }

    func pane(withID id: BrowserPaneID) -> BrowserViewModel? {
        panes.first { BrowserPaneID($0) == id }
    }

    /// The ID of `pane` if it is still open. A `BrowserPaneID` is the pane's object address,
    /// which a newly opened pane can reuse once a closed one is freed, so code that holds a
    /// pane across an `await` keeps a weak reference and resolves its ID afterwards.
    func liveID(of pane: BrowserViewModel?) -> BrowserPaneID? {
        guard let pane, panes.contains(where: { $0 === pane }) else { return nil }
        return BrowserPaneID(pane)
    }

    func isPrimary(_ id: BrowserPaneID) -> Bool {
        id == BrowserPaneID(panes[0])
    }

    /// Panes currently on screen (the front tab of every group), active pane included.
    var visiblePanes: [BrowserViewModel] {
        visiblePaneIDs.compactMap(pane(withID:))
    }

    /// Folders shown by on-screen panes other than the active one — the sidebar marks
    /// them so it's clear which folder is where.
    var otherVisibleFolderURLs: Set<URL> {
        Set(visiblePanes.filter { BrowserPaneID($0) != activePaneID }.compactMap(\.currentFolderURL))
    }

    // MARK: Focus

    /// Focus a pane (and bring it to the front of its tab group).
    func activate(_ id: BrowserPaneID) {
        guard setActivePane(id) else { return }
        // Debounce session persistence so switching between visible split panes never
        // blocks mouseDown with JSON encoding, UserDefaults writes, and didChange broadcasts.
        // Window close and app termination call `flushPendingSessionSave()` synchronously.
        notifySessionChanged(debounced: true)
    }

    @discardableResult
    private func setActivePane(_ id: BrowserPaneID) -> Bool {
        guard pane(withID: id) != nil else { return false }
        var changed = false
        if tree.group(containing: id)?.selectedPaneID != id {
            updateTree { $0.select(id) }
            changed = true
        }
        if activePaneID != id {
            activePaneID = id
            changed = true
        }
        return changed
    }

    /// Focus the next (`offset` 1) or previous (-1) pane in reading order — every tab of
    /// every group, wrapping around. No-op with a single pane.
    func activateAdjacentPane(offset: Int) {
        let order = tree.paneIDs
        guard order.count > 1, let index = order.firstIndex(of: activePaneID) else { return }
        let next = ((index + offset) % order.count + order.count) % order.count
        activate(order[next])
    }

    /// Every tab can be closed: closing the active tab removes it (promoting the next pane if
    /// it was primary), and closing the last remaining tab opens a fresh empty tab in its place.
    var canCloseActivePane: Bool { true }

    // MARK: Creating and closing panes

    /// Make a new empty pane sharing the heavy services. Not yet placed in the tree.
    private func makePane(persistedID: UUID = UUID(), bypassLimit: Bool = false) -> BrowserViewModel? {
        guard bypassLimit || canAddPane else { return nil }
        let pane = BrowserViewModel(
            thumbnailService: sharedThumbnailService,
            fullScreenImageCache: sharedFullScreenImageCache
        )
        configurePane?(pane)
        pane.folderOperationErrorReporter = { [weak self, weak pane] message in
            guard let pane else { return }
            (self?.paneShowingErrors(for: pane) ?? pane).errorMessage = message
        }
        pane.onCurrentFolderChanged = { [weak self] _ in
            self?.notifySessionChanged(debounced: false)
        }
        panes.append(pane)
        persistedPaneIDs[BrowserPaneID(pane)] = persistedID
        return pane
    }

    /// New tab in `groupID` (default: the active pane's group). The new pane becomes active.
    @discardableResult
    func addTab(toGroup groupID: UUID? = nil) -> BrowserViewModel? {
        guard let target = groupID ?? tree.group(containing: activePaneID)?.id,
              let pane = makePane() else { return nil }
        let id = BrowserPaneID(pane)
        updateTree { $0.addTab(id, toGroup: target) }
        setActivePane(id)
        notifySessionChanged(debounced: false)
        return pane
    }

    /// New pane in a split beside the active pane's group. The new pane becomes active.
    @discardableResult
    func splitActive(_ edge: BrowserPaneDropEdge) -> BrowserViewModel? {
        guard let target = tree.group(containing: activePaneID)?.id,
              let pane = makePane() else { return nil }
        let id = BrowserPaneID(pane)
        updateTree { $0.split(id, besideGroup: target, edge: edge) }
        setActivePane(id)
        notifySessionChanged(debounced: false)
        return pane
    }

    /// Close any pane, including the primary tab. When closing the last remaining tab,
    /// opens a fresh empty tab in its place while preserving the shared sidebar state.
    func close(_ id: BrowserPaneID) {
        guard removePane(id) else { return }
        notifySessionChanged(debounced: false)
    }

    @discardableResult
    private func removePane(_ id: BrowserPaneID) -> Bool {
        guard let index = panes.firstIndex(where: { BrowserPaneID($0) == id }) else {
            return false
        }

        let closingPane = panes[index]
        let wasPrimary = (index == 0)

        // Closing the last remaining pane opens a fresh empty tab while keeping sidebar state intact.
        if panes.count == 1 {
            closingPane.cancelBackgroundReadTasksForClose()
            if !closingPane.hasMultiFolderAutoDevelopBatch {
                closingPane.cancelAutoDevelopBatch()
            }
            guard let fresh = makePane(bypassLimit: true) else { return false }
            fresh.adoptSidebarState(from: closingPane)
            wirePrimaryHooks(for: fresh)
            let freshID = BrowserPaneID(fresh)
            panes = [fresh]
            persistedPaneIDs = [freshID: persistedPaneIDs[freshID] ?? UUID()]
            updateTree { $0 = BrowserPaneTree(single: freshID) }
            activePaneID = freshID
            return true
        }

        let replacement = tree.group(containing: id).flatMap { group -> BrowserPaneID? in
            guard group.paneIDs.count > 1, let tab = group.paneIDs.firstIndex(of: id) else { return nil }
            var remaining = group.paneIDs
            remaining.remove(at: tab)
            return remaining[min(tab, remaining.count - 1)]
        }
        updateTree { $0.remove(id) }
        closingPane.cancelBackgroundReadTasksForClose()
        if !closingPane.hasMultiFolderAutoDevelopBatch {
            closingPane.cancelAutoDevelopBatch()
        }
        panes.remove(at: index)
        persistedPaneIDs.removeValue(forKey: id)
        if wasPrimary, let newPrimary = panes.first {
            newPrimary.adoptSidebarState(from: closingPane)
            wirePrimaryHooks(for: newPrimary)
        }
        if activePaneID == id {
            setActivePane(replacement ?? visiblePaneIDs.first ?? BrowserPaneID(panes[0]))
        }
        return true
    }

    /// Back to the classic single browser: close every pane except the primary (which owns
    /// the sidebar's folder-tree state). Callers that want to keep showing a non-primary
    /// pane's folder load it into the primary afterwards.
    func closeAllButPrimary() {
        var changed = false
        for pane in panes.dropFirst() {
            if removePane(BrowserPaneID(pane)) { changed = true }
        }
        if setActivePane(BrowserPaneID(panes[0])) { changed = true }
        if changed { notifySessionChanged(debounced: false) }
    }

    /// Gather every pane into one tab group.
    func mergeAllIntoTabs() {
        let before = tree
        let selected = activePaneID
        updateTree { $0.mergeAllIntoTabs(selected: selected) }
        if tree != before { notifySessionChanged(debounced: false) }
    }

    // MARK: Drag and drop / resizing

    /// Move a pane's tab onto a group edge (split) or into its tab bar.
    func move(_ id: BrowserPaneID, toGroup groupID: UUID, edge: BrowserPaneDropEdge, tabIndex: Int? = nil) {
        var moved = false
        updateTree { moved = $0.move(id, toGroup: groupID, edge: edge, tabIndex: tabIndex) }
        let activated = setActivePane(id)
        if moved || activated { notifySessionChanged(debounced: false) }
    }

    func setFractions(_ fractions: [Double], forSplit splitID: UUID) {
        let before = tree
        updateTree { $0.setFractions(fractions, forSplit: splitID) }
        if tree != before { notifySessionChanged(debounced: true) }
    }

    // MARK: Session persistence

    /// True while this window is still in its clean initial single-empty-pane state,
    /// before any user folder open or layout edit has happened.
    var isPristineForSessionRestore: Bool {
        panes.count == 1 && primary.currentFolderURL == nil
    }

    /// Binds a persistence store and holds automatic saves until `restoreSavedSession()`
    /// completes (or the user edits the layout/opens a folder first).
    func attachSessionStore(_ store: BrowserPaneSessionStore) {
        sessionStore = store
        sessionRestorePhase = .pending(UUID())
    }

    /// Resolves and restores the saved tab/split layout and open folders from the attached
    /// store. Returns the restored active pane's folder URL (if any) so the scene can
    /// reveal it in the sidebar once favorites finish loading.
    @discardableResult
    func restoreSavedSession() async -> URL? {
        guard case .pending(let requestID) = sessionRestorePhase,
              let store = sessionStore,
              isPristineForSessionRestore else {
            return nil
        }

        let resolution = await store.resolveForRestore(requestID: requestID)
        guard !Task.isCancelled,
              case .pending(let currentID) = sessionRestorePhase,
              currentID == requestID,
              isPristineForSessionRestore else {
            return nil
        }

        guard let resolution else {
            sessionRestorePhase = .active
            return nil
        }

        let activeFolder = applyRestoredSession(resolution.snapshot)
        sessionRestorePhase = .active
        // Persist refreshed bookmarks only when every saved folder was still available,
        // so launching while an external drive is unplugged never wipes its remembered tabs.
        if resolution.didRefreshBookmarks && !resolution.hadUnavailableFolders {
            store.save(captureSessionSnapshot(), debounced: false)
        }
        return activeFolder
    }

    func flushPendingSessionSave() {
        sessionStore?.flushPendingSave()
    }

    /// Captures the current tab/split tree, active pane, primary pane, and each pane's
    /// open folder URL as a serializable snapshot.
    func captureSessionSnapshot() -> BrowserPaneSessionSnapshot {
        let readingOrder = tree.paneIDs
        let paneRecords: [BrowserPaneSessionSnapshot.Pane] = readingOrder.compactMap { liveID in
            guard let pane = pane(withID: liveID) else { return nil }
            let url = pane.currentFolderURL.map(BrowserPaneSessionSnapshot.normalizedFolderURL)
            return .init(id: persistedID(for: liveID), folderURL: url, bookmarkData: nil)
        }

        func convert(_ node: BrowserPaneNode) -> BrowserPaneSessionSnapshot.Node {
            switch node {
            case .group(let group):
                return .group(.init(
                    id: group.id,
                    paneIDs: group.paneIDs.map(persistedID(for:)),
                    selectedPaneID: persistedID(for: group.selectedPaneID)
                ))
            case .split(let split):
                return .split(.init(
                    id: split.id,
                    axis: split.axis,
                    children: split.children.map(convert),
                    fractions: split.fractions
                ))
            }
        }

        return BrowserPaneSessionSnapshot(
            panes: paneRecords,
            primaryPaneID: persistedID(for: BrowserPaneID(panes[0])),
            activePaneID: persistedID(for: activePaneID),
            root: convert(tree.root)
        )
    }

    /// Rebuilds the live panes and layout tree from a sanitized snapshot, loading visible
    /// panes immediately (active pane first) and deferring hidden tabs until first shown.
    @discardableResult
    func applyRestoredSession(_ snapshot: BrowserPaneSessionSnapshot) -> URL? {
        guard let sanitized = snapshot.sanitized(maxPaneCount: Self.maximumPaneCount) else {
            return nil
        }

        isRestoringSession = true
        defer { isRestoringSession = false }

        let primaryPane = panes[0]
        let primaryLiveID = BrowserPaneID(primaryPane)
        panes = [primaryPane]
        persistedPaneIDs = [primaryLiveID: sanitized.primaryPaneID]

        var liveIDByPersistedID: [UUID: BrowserPaneID] = [sanitized.primaryPaneID: primaryLiveID]
        var folderByLiveID: [BrowserPaneID: URL] = [:]

        for spec in sanitized.panes {
            let liveID: BrowserPaneID
            if spec.id == sanitized.primaryPaneID {
                liveID = primaryLiveID
            } else if let created = makePane(persistedID: spec.id) {
                liveID = BrowserPaneID(created)
                liveIDByPersistedID[spec.id] = liveID
            } else {
                continue
            }
            if let folderURL = spec.folderURL {
                folderByLiveID[liveID] = folderURL
            }
        }

        func rebuild(_ node: BrowserPaneSessionSnapshot.Node) -> BrowserPaneNode? {
            switch node {
            case .group(let group):
                let mappedIDs = group.paneIDs.compactMap { liveIDByPersistedID[$0] }
                guard !mappedIDs.isEmpty else { return nil }
                let selected = liveIDByPersistedID[group.selectedPaneID]
                return .group(BrowserPaneGroup(id: group.id, paneIDs: mappedIDs, selectedPaneID: selected))
            case .split(let split):
                var children: [BrowserPaneNode] = []
                var fractions: [Double] = []
                for (child, fraction) in zip(split.children, split.fractions) {
                    if let rebuilt = rebuild(child) {
                        children.append(rebuilt)
                        fractions.append(fraction)
                    }
                }
                guard !children.isEmpty else { return nil }
                if children.count == 1 { return children[0] }
                return .split(BrowserPaneSplit(
                    id: split.id,
                    axis: split.axis,
                    children: children,
                    fractions: fractions
                ))
            }
        }

        guard let rebuiltRoot = rebuild(sanitized.root) else { return nil }
        let restoredActiveID = liveIDByPersistedID[sanitized.activePaneID] ?? primaryLiveID

        updateTree { tree in
            tree = BrowserPaneTree(root: rebuiltRoot)
            tree.select(restoredActiveID)
        }
        activePaneID = restoredActiveID

        // Load visible panes immediately (active pane first so it gets I/O priority),
        // and prepare hidden background tabs for lazy load when first brought forward.
        let visibleSet = Set(visiblePaneIDs)
        var visibleLoadOrder: [BrowserPaneID] = []
        if visibleSet.contains(restoredActiveID) {
            visibleLoadOrder.append(restoredActiveID)
        }
        for liveID in visiblePaneIDs where liveID != restoredActiveID {
            visibleLoadOrder.append(liveID)
        }

        for liveID in visibleLoadOrder {
            guard let url = folderByLiveID[liveID], let pane = pane(withID: liveID) else { continue }
            pane.loadFolder(url: url, revealInSidebar: false, trackInRecentFolders: false)
        }

        for liveID in tree.paneIDs where !visibleSet.contains(liveID) {
            guard let url = folderByLiveID[liveID], let pane = pane(withID: liveID) else { continue }
            pane.prepareDeferredRestoredFolder(url: url)
        }

        return folderByLiveID[restoredActiveID]
    }

    private func persistedID(for id: BrowserPaneID) -> UUID {
        if let existing = persistedPaneIDs[id] { return existing }
        let fresh = UUID()
        persistedPaneIDs[id] = fresh
        return fresh
    }

    private func notifySessionChanged(debounced: Bool) {
        guard !isRestoringSession, let store = sessionStore else { return }
        switch sessionRestorePhase {
        case .idle:
            return
        case .pending:
            // User opened a folder or arranged tabs before async restore finished;
            // keep their action and let the stale restore bail out.
            sessionRestorePhase = .active
        case .active:
            break
        }
        store.save(captureSessionSnapshot(), debounced: debounced)
    }
}
