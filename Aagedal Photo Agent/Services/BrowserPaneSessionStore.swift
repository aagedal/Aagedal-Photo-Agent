import Foundation

nonisolated struct BrowserPaneSessionResolution: Equatable, Sendable {
    let requestID: UUID
    let snapshot: BrowserPaneSessionSnapshot
    let didRefreshBookmarks: Bool
    let hadUnavailableFolders: Bool
}

nonisolated enum BrowserPaneSessionResolveResult: Equatable, Sendable {
    case loaded(BrowserPaneSessionResolution)
    case cancelledBeforeAccess(requestID: UUID)
    case cancelledAfterPrefix(requestID: UUID, inspectedCount: Int)
}

nonisolated struct BrowserPaneSessionBookmarkCommit: Equatable, Sendable {
    let requestID: UUID
    let folderURL: URL
    let bookmarkData: Data?
    let cancellationRequestedAfterAccess: Bool
}

nonisolated enum BrowserPaneSessionBookmarkCommitResult: Equatable, Sendable {
    case completed(BrowserPaneSessionBookmarkCommit)
    case cancelledBeforeAccess(requestID: UUID)
}

/// Serializes security-scoped bookmark resolution, folder-availability stats, and bookmark
/// creation for the saved browser session off the main actor. Foundation bookmark APIs and
/// `stat()` can synchronously block on file providers or dead network mounts, so launch
/// restore and session saves must never invoke them on MainActor.
actor BrowserPaneSessionBookmarkService {
    nonisolated let filesystemQueue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        filesystemQueue.asUnownedSerialExecutor()
    }

    static let shared = BrowserPaneSessionBookmarkService()

    private let securityScopes: BrowserFolderSecurityScopeStore
    private let folderAvailability: @Sendable (URL) -> BrowserViewModel.FolderAvailability
    private let cancellationRequested: @Sendable () -> Bool

    init(
        filesystemQueue: DispatchSerialQueue = DispatchSerialQueue(
            label: "com.aagedal.photo-agent.browser-session-bookmarks", qos: .utility
        ),
        securityScopes: BrowserFolderSecurityScopeStore = .shared,
        folderAvailability: @escaping @Sendable (URL) -> BrowserViewModel.FolderAvailability = BrowserViewModel.folderAvailabilityNow,
        cancellationRequested: @escaping @Sendable () -> Bool = { Task.isCancelled }
    ) {
        self.filesystemQueue = filesystemQueue
        self.securityScopes = securityScopes
        self.folderAvailability = folderAvailability
        self.cancellationRequested = cancellationRequested
    }

    func resolve(
        _ snapshot: BrowserPaneSessionSnapshot,
        requestID: UUID
    ) -> BrowserPaneSessionResolveResult {
        guard !cancellationRequested() else {
            return .cancelledBeforeAccess(requestID: requestID)
        }

        var resolvedPanes: [BrowserPaneSessionSnapshot.Pane] = []
        resolvedPanes.reserveCapacity(snapshot.panes.count)
        var didRefreshBookmarks = false
        var hadUnavailableFolders = false

        for pane in snapshot.panes {
            guard !cancellationRequested() else {
                return .cancelledAfterPrefix(
                    requestID: requestID,
                    inspectedCount: resolvedPanes.count
                )
            }

            if pane.folderURL == nil && pane.bookmarkData == nil {
                resolvedPanes.append(pane)
                continue
            }

            var candidateURL: URL?
            var resolvedBookmark: Data?
            if let bookmark = pane.bookmarkData,
               let resolution = securityScopes.resolveAndRetainAccess(bookmark) {
                candidateURL = BrowserPaneSessionSnapshot.normalizedFolderURL(resolution.url)
                resolvedBookmark = resolution.bookmarkData
            } else if let url = pane.folderURL {
                candidateURL = BrowserPaneSessionSnapshot.normalizedFolderURL(url)
            }

            guard let folderURL = candidateURL else {
                hadUnavailableFolders = true
                resolvedPanes.append(.init(id: pane.id, folderURL: nil, bookmarkData: nil))
                continue
            }

            if folderAvailability(folderURL) == .gone {
                hadUnavailableFolders = true
                resolvedPanes.append(.init(id: pane.id, folderURL: nil, bookmarkData: nil))
                continue
            }

            if resolvedBookmark == nil {
                resolvedBookmark = securityScopes.bookmarkAndRetainAccess(for: folderURL)
            }

            let resolvedPane = BrowserPaneSessionSnapshot.Pane(
                id: pane.id,
                folderURL: folderURL,
                bookmarkData: resolvedBookmark
            )
            if resolvedPane != pane {
                didRefreshBookmarks = true
            }
            resolvedPanes.append(resolvedPane)
        }

        guard !cancellationRequested() else {
            return .cancelledAfterPrefix(
                requestID: requestID,
                inspectedCount: resolvedPanes.count
            )
        }

        var updatedSnapshot = snapshot
        updatedSnapshot.panes = resolvedPanes
        return .loaded(BrowserPaneSessionResolution(
            requestID: requestID,
            snapshot: updatedSnapshot,
            didRefreshBookmarks: didRefreshBookmarks,
            hadUnavailableFolders: hadUnavailableFolders
        ))
    }

    func createBookmark(
        for url: URL,
        requestID: UUID
    ) -> BrowserPaneSessionBookmarkCommitResult {
        guard !cancellationRequested() else {
            return .cancelledBeforeAccess(requestID: requestID)
        }
        let normalized = BrowserPaneSessionSnapshot.normalizedFolderURL(url)
        let bookmarkData = securityScopes.bookmarkAndRetainAccess(for: normalized)
        return .completed(BrowserPaneSessionBookmarkCommit(
            requestID: requestID,
            folderURL: normalized,
            bookmarkData: bookmarkData,
            cancellationRequestedAfterAccess: cancellationRequested()
        ))
    }
}

/// Persists the browser's tab/split layout and open folders locally in `UserDefaults`,
/// enriching folder URLs with off-main-actor security-scoped bookmarks and debouncing
/// high-frequency split-divider drags.
@MainActor
final class BrowserPaneSessionStore {
    static let shared = BrowserPaneSessionStore()

    private let defaults: UserDefaults
    private let storageKey: String
    private let bookmarkService: BrowserPaneSessionBookmarkService
    private let saveDebounceDuration: Duration

    private var bookmarkCache: [URL: Data] = [:]
    private var bookmarkTasks: [URL: Task<Void, Never>] = [:]
    private var pendingSaveTask: Task<Void, Never>?
    private var pendingSnapshot: BrowserPaneSessionSnapshot?
    private var lastPersistedSnapshot: BrowserPaneSessionSnapshot?
    private var generation = UUID()

    init(
        defaults: UserDefaults = AppDefaults.store,
        storageKey: String = UserDefaultsKeys.browserPaneSession,
        securityScopes: BrowserFolderSecurityScopeStore = .shared,
        folderAvailability: @escaping @Sendable (URL) -> BrowserViewModel.FolderAvailability = BrowserViewModel.folderAvailabilityNow,
        saveDebounceDuration: Duration = .milliseconds(250)
    ) {
        self.defaults = defaults
        self.storageKey = storageKey
        self.bookmarkService = BrowserPaneSessionBookmarkService(
            securityScopes: securityScopes,
            folderAvailability: folderAvailability
        )
        self.saveDebounceDuration = saveDebounceDuration
    }

    /// Reads and sanitizes the stored session snapshot without touching the filesystem.
    func loadRawSnapshot(maxPaneCount: Int = BrowserPanesModel.maximumPaneCount) -> BrowserPaneSessionSnapshot? {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode(BrowserPaneSessionSnapshot.self, from: data) else {
            return nil
        }
        return decoded.sanitized(maxPaneCount: maxPaneCount)
    }

    /// Resolves bookmarks and folder availability off the main actor for app launch restore.
    func resolveForRestore(
        requestID: UUID = UUID(),
        maxPaneCount: Int = BrowserPanesModel.maximumPaneCount
    ) async -> BrowserPaneSessionResolution? {
        guard let raw = loadRawSnapshot(maxPaneCount: maxPaneCount) else { return nil }
        let startGeneration = generation
        let result = await bookmarkService.resolve(raw, requestID: requestID)
        guard generation == startGeneration,
              case .loaded(let resolution) = result,
              resolution.requestID == requestID else {
            return nil
        }
        for pane in resolution.snapshot.panes {
            if let url = pane.folderURL, let data = pane.bookmarkData {
                bookmarkCache[BrowserPaneSessionSnapshot.normalizedFolderURL(url)] = data
            }
        }
        return resolution
    }

    /// Persists `snapshot` immediately, or after `saveDebounceDuration` when `debounced` is
    /// true (used while dragging split dividers). Always writes folder URLs synchronously on
    /// commit and fills in missing security-scoped bookmarks asynchronously.
    func save(_ snapshot: BrowserPaneSessionSnapshot, debounced: Bool = false) {
        guard let sanitized = snapshot.sanitized(maxPaneCount: BrowserPanesModel.maximumPaneCount) else {
            return
        }
        let enriched = applyingCachedBookmarks(to: sanitized)
        scheduleMissingBookmarks(for: enriched)

        if debounced {
            pendingSnapshot = enriched
            pendingSaveTask?.cancel()
            let delay = saveDebounceDuration
            pendingSaveTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
                guard let self, !Task.isCancelled else { return }
                self.flushPendingSave()
            }
            return
        }

        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        pendingSnapshot = nil
        writeIfChanged(enriched)
    }

    /// Writes any debounced layout update synchronously. Safe to call on window close and
    /// application termination; does nothing if no save is pending.
    func flushPendingSave() {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        guard let snapshot = pendingSnapshot else { return }
        pendingSnapshot = nil
        writeIfChanged(applyingCachedBookmarks(to: snapshot))
    }

    /// Removes any saved session and cancels in-flight bookmark/debounce work.
    func clear() {
        generation = UUID()
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        pendingSnapshot = nil
        lastPersistedSnapshot = nil
        for task in bookmarkTasks.values { task.cancel() }
        bookmarkTasks.removeAll()
        bookmarkCache.removeAll()
        defaults.removeObject(forKey: storageKey)
    }

    /// Awaits any in-flight async bookmark creation tasks (used by tests).
    func waitForPendingBookmarks() async {
        while !bookmarkTasks.isEmpty {
            let tasks = Array(bookmarkTasks.values)
            for task in tasks { await task.value }
        }
    }

    private func applyingCachedBookmarks(
        to snapshot: BrowserPaneSessionSnapshot
    ) -> BrowserPaneSessionSnapshot {
        var updated = snapshot
        for index in updated.panes.indices {
            guard let url = updated.panes[index].folderURL else {
                updated.panes[index].bookmarkData = nil
                continue
            }
            let normalized = BrowserPaneSessionSnapshot.normalizedFolderURL(url)
            updated.panes[index].folderURL = normalized
            if updated.panes[index].bookmarkData == nil,
               let cached = bookmarkCache[normalized] {
                updated.panes[index].bookmarkData = cached
            }
        }
        return updated
    }

    private func scheduleMissingBookmarks(for snapshot: BrowserPaneSessionSnapshot) {
        let missingURLs = snapshot.panes.compactMap { pane -> URL? in
            guard let url = pane.folderURL, pane.bookmarkData == nil else { return nil }
            let normalized = BrowserPaneSessionSnapshot.normalizedFolderURL(url)
            guard bookmarkCache[normalized] == nil, bookmarkTasks[normalized] == nil else { return nil }
            return normalized
        }
        let currentGeneration = generation
        for url in Set(missingURLs) {
            let requestID = UUID()
            let service = bookmarkService
            bookmarkTasks[url] = Task { @MainActor [weak self] in
                let result = await service.createBookmark(for: url, requestID: requestID)
                guard let self else { return }
                self.bookmarkTasks.removeValue(forKey: url)
                guard self.generation == currentGeneration,
                      case .completed(let commit) = result,
                      commit.requestID == requestID,
                      let bookmarkData = commit.bookmarkData else {
                    return
                }
                self.bookmarkCache[commit.folderURL] = bookmarkData
                self.applyFreshBookmark(bookmarkData, for: commit.folderURL)
            }
        }
    }

    private func applyFreshBookmark(_ bookmarkData: Data, for url: URL) {
        if var pending = pendingSnapshot {
            var changed = false
            for index in pending.panes.indices where pending.panes[index].folderURL == url && pending.panes[index].bookmarkData == nil {
                pending.panes[index].bookmarkData = bookmarkData
                changed = true
            }
            if changed { pendingSnapshot = pending }
            return
        }
        guard var persisted = lastPersistedSnapshot else { return }
        var changed = false
        for index in persisted.panes.indices where persisted.panes[index].folderURL == url && persisted.panes[index].bookmarkData == nil {
            persisted.panes[index].bookmarkData = bookmarkData
            changed = true
        }
        if changed {
            writeIfChanged(persisted)
        }
    }

    private func writeIfChanged(_ snapshot: BrowserPaneSessionSnapshot) {
        guard snapshot != lastPersistedSnapshot else { return }
        if let data = try? JSONEncoder().encode(snapshot) {
            defaults.set(data, forKey: storageKey)
            lastPersistedSnapshot = snapshot
        }
    }
}
