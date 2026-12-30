import Foundation
import os

private let logger = Logger(subsystem: "com.aagedal.photo-agent", category: "KeywordListsLocalFileWatcher")

/// Watches the local Lists folder while list sync is off, so edits made outside the app
/// (a text editor, an AI tool, Finder) show up live, the way the iCloud metadata query
/// already delivers them when sync is on. `KeywordListsCloudCoordinator.refresh()` turns
/// it on and off with the sync preference.
///
/// The app's own writes are ignored at the FSEvents level: they already announce themselves
/// through `KeywordListsStore` with their contents.
@MainActor
final class KeywordListsLocalFileWatcher {
    static let shared = KeywordListsLocalFileWatcher()

    private let store: KeywordListsStore
    private let isAvailable: Bool
    private var monitor: FolderChangeMonitor?
    private var watchedRoot: URL?

    init(store: KeywordListsStore = .shared, isAvailable: Bool = !AppPaths.isTestProcess) {
        self.store = store
        self.isAvailable = isAvailable
    }

    var isWatching: Bool { monitor != nil }

    /// Idempotent.
    func setActive(_ active: Bool) {
        guard active, isAvailable else {
            stop()
            return
        }
        // The route writes use; with sync off that is the local Lists folder.
        let root = store.currentRootURL
        if monitor != nil, watchedRoot == root { return }
        stop()
        // FSEvents needs an existing folder. A fresh install has none until the first save,
        // and an AI tool may be the first to write a list.
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        } catch {
            logger.error("Could not create the local Lists folder to watch it")
            return
        }
        monitor = FolderChangeMonitor(url: root, ignoresOwnProcessChanges: true) { [weak self] batch in
            Task { @MainActor [weak self] in
                self?.handle(batch)
            }
        }
        watchedRoot = monitor == nil ? nil : root
        if monitor == nil {
            logger.error("Could not watch the local Lists folder")
        } else {
            logger.info("Watching the local Lists folder for outside edits")
        }
    }

    private func stop() {
        guard let monitor else { return }
        monitor.cancel()
        self.monitor = nil
        watchedRoot = nil
        logger.info("Stopped watching the local Lists folder")
    }

    private func handle(_ batch: FolderChangeBatch) {
        // A batch can still be queued after sync was turned on; the cloud route owns updates then.
        guard monitor != nil, !store.iCloudEnabled else { return }
        store.notifyLocalFileChanges(at: batch.paths, requiresFullRescan: batch.requiresFullRescan)
    }
}
