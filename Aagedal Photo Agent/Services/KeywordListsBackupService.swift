import Foundation
import Observation
import os

private let logger = Logger(subsystem: "com.aagedal.photo-agent", category: "KeywordListsBackupService")

/// Preserve timestamp ordering even when multiple snapshots are requested in one millisecond
/// or the system clock moves backwards. The UUID also prevents collisions across service
/// instances/relaunches without depending on a filesystem existence check before writing.
nonisolated struct KeywordListBackupFileNameGenerator {
    private var lastMilliseconds: Int64?

    mutating func next(for date: Date) -> String {
        let requested = Int64((date.timeIntervalSince1970 * 1_000).rounded(.down))
        let milliseconds = max(requested, lastMilliseconds.map { $0 + 1 } ?? requested)
        lastMilliseconds = milliseconds
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(identifier: "UTC")
        let stamp = formatter.string(from: Date(timeIntervalSince1970: Double(milliseconds) / 1_000))
            .replacingOccurrences(of: ":", with: "")
        return stamp + "-" + UUID().uuidString + ".txt"
    }
}

nonisolated struct KeywordListBackupPreviewSnapshot: Equatable, Sendable {
    let requestID: UUID
    let sourceURL: URL
    let text: String
    let byteCount: Int
}

nonisolated enum KeywordListBackupPreviewResult: Equatable, Sendable {
    case loaded(KeywordListBackupPreviewSnapshot)
    case cancelledBeforeRead(requestID: UUID)
    case cancelledAfterRead(requestID: UUID, sourceURL: URL, byteCount: Int)
}

nonisolated enum KeywordListBackupPreviewError: LocalizedError, Equatable {
    case invalidUTF8(URL)

    var errorDescription: String? {
        switch self {
        case .invalidUTF8:
            return String(localized: "The backup is not valid UTF-8 text.")
        }
    }
}

nonisolated struct KeywordListBackupPreviewReader: Sendable {
    let read: @Sendable (URL) throws -> Data

    static let system = KeywordListBackupPreviewReader { url in
        try Data(contentsOf: url, options: .mappedIfSafe)
    }
}

/// Serializes backup-preview reads on a dedicated Dispatch worker, keeping blocking Foundation
/// work off MainActor and the cooperative pool while retaining the caller's task context.
/// The Foundation read cannot be preempted
/// once entered, so cancellation after that point returns byte-count evidence but never publishes
/// text that belongs to a superseded preview request.
actor KeywordListBackupPreviewService {
    static let shared = KeywordListBackupPreviewService()

    private let reader: KeywordListBackupPreviewReader
    nonisolated let filesystemQueue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        filesystemQueue.asUnownedSerialExecutor()
    }

    init(
        reader: KeywordListBackupPreviewReader = .system,
        filesystemQueue: DispatchSerialQueue = DispatchSerialQueue(
            label: "com.aagedal.photo-agent.keyword-lists.backup-preview", qos: .utility
        )
    ) {
        self.reader = reader
        self.filesystemQueue = filesystemQueue
    }

    func loadPreview(
        from sourceURL: URL,
        requestID: UUID
    ) throws -> KeywordListBackupPreviewResult {
        guard !Task.isCancelled else {
            return .cancelledBeforeRead(requestID: requestID)
        }

        let data = try reader.read(sourceURL)
        guard !Task.isCancelled else {
            return .cancelledAfterRead(
                requestID: requestID,
                sourceURL: sourceURL,
                byteCount: data.count
            )
        }

        guard let text = String(data: data, encoding: .utf8) else {
            throw KeywordListBackupPreviewError.invalidUTF8(sourceURL)
        }

        guard !Task.isCancelled else {
            return .cancelledAfterRead(
                requestID: requestID,
                sourceURL: sourceURL,
                byteCount: data.count
            )
        }

        return .loaded(KeywordListBackupPreviewSnapshot(
            requestID: requestID,
            sourceURL: sourceURL,
            text: text,
            byteCount: data.count
        ))
    }
}

nonisolated struct KeywordListBackupDirectoryRequest: Equatable, Sendable {
    let identifier: String
    let directoryURL: URL
}

nonisolated struct KeywordListBackupSourceRequest: Equatable, Sendable {
    let identifier: String
    let sourceURL: URL
}

nonisolated enum KeywordListBackupUnavailableReason: Equatable, Sendable {
    case unreadable
    case invalidUTF8

    var message: String {
        switch self {
        case .unreadable: String(localized: "The backup could not be read. Reload to try again.")
        case .invalidUTF8: String(localized: "The backup is not valid UTF-8 text.")
        }
    }
}

nonisolated struct KeywordListBackupFileSnapshot: Equatable, Sendable {
    let url: URL
    let date: Date
    let text: String?
    let byteCount: Int
    let unavailableReason: KeywordListBackupUnavailableReason?

    init(url: URL, date: Date, text: String, byteCount: Int) {
        self.url = url
        self.date = date
        self.text = text
        self.byteCount = byteCount
        self.unavailableReason = nil
    }

    init(url: URL, date: Date, byteCount: Int, unavailableReason: KeywordListBackupUnavailableReason) {
        self.url = url
        self.date = date
        self.text = nil
        self.byteCount = byteCount
        self.unavailableReason = unavailableReason
    }
}

nonisolated struct KeywordListBackupDirectorySnapshot: Equatable, Sendable {
    let identifier: String
    let versions: [KeywordListBackupFileSnapshot]
    var isUnavailable: Bool = false
}

nonisolated struct KeywordListBackupInventorySnapshot: Equatable, Sendable {
    let requestID: UUID
    let directories: [KeywordListBackupDirectorySnapshot]
}

nonisolated enum KeywordListBackupInventoryResult: Equatable, Sendable {
    case loaded(KeywordListBackupInventorySnapshot)
    case cancelled(
        requestID: UUID,
        completedDirectoryCount: Int,
        discoveredVersionCount: Int
    )
}

nonisolated struct KeywordListBackupRestoreCommit: Equatable, Sendable {
    let requestID: UUID
    let sourceURL: URL
    let destinationURL: URL
    let byteCount: Int
    let cancellationObservedAfterCommit: Bool
}

nonisolated enum KeywordListBackupRestoreResult: Equatable, Sendable {
    case restored(KeywordListBackupRestoreCommit)
    case cancelledBeforeRead(requestID: UUID)
    case cancelledAfterRead(requestID: UUID, sourceURL: URL, byteCount: Int)
}

nonisolated struct KeywordListBackupFileIO: Sendable {
    let contentsOfDirectory: @Sendable (URL) throws -> [URL]
    let inspectTextFile: @Sendable (URL) -> KeywordListBackupFileSnapshot
    let createDirectory: @Sendable (URL) throws -> Void
    let readData: @Sendable (URL) throws -> Data
    let writeData: @Sendable (Data, URL) throws -> Void
    let removeItem: @Sendable (URL) throws -> Void

    static let system = KeywordListBackupFileIO(
        contentsOfDirectory: { directory in
            try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            )
        },
        inspectTextFile: { url in
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let date = values?.contentModificationDate ?? .distantPast
            do {
                let data = try Data(contentsOf: url, options: .mappedIfSafe)
                guard let text = String(data: data, encoding: .utf8) else {
                    return KeywordListBackupFileSnapshot(
                        url: url, date: date, byteCount: data.count,
                        unavailableReason: .invalidUTF8
                    )
                }
                return KeywordListBackupFileSnapshot(
                    url: url, date: date, text: text, byteCount: data.count
                )
            } catch {
                return KeywordListBackupFileSnapshot(
                    url: url, date: date, byteCount: values?.fileSize ?? 0,
                    unavailableReason: .unreadable
                )
            }
        },
        createDirectory: { directory in
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
        },
        readData: { url in
            try CloudCoordinatedIO.readData(at: url)
        },
        writeData: { data, url in
            try CloudCoordinatedIO.writeData(data, to: url)
        },
        removeItem: { url in
            try FileManager.default.removeItem(at: url)
        }
    )
}

/// Backup history is advisory: a version removed during enumeration is reported as unreadable.
/// Keep its potentially lengthy local reads independent of managed-list transactions, just like
/// individual backup previews, so opening history cannot stall edits or route reconciliation.
/// The dedicated Dispatch executor keeps enumeration and decoding off the cooperative pool
/// without replacing the caller's task, cancellation state, or task-local storage route.
actor KeywordListBackupInventoryService {
    private let io: KeywordListBackupFileIO
    nonisolated let filesystemQueue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        filesystemQueue.asUnownedSerialExecutor()
    }

    init(
        io: KeywordListBackupFileIO,
        filesystemQueue: DispatchSerialQueue = DispatchSerialQueue(
            label: "com.aagedal.photo-agent.keyword-lists.backup-inventory", qos: .utility
        )
    ) {
        self.io = io
        self.filesystemQueue = filesystemQueue
    }

    func inventory(
        directories: [KeywordListBackupDirectoryRequest],
        requestID: UUID
    ) -> KeywordListBackupInventoryResult {
        var snapshots: [KeywordListBackupDirectorySnapshot] = []
        var discoveredVersionCount = 0

        for directory in directories {
            guard !Task.isCancelled else {
                return .cancelled(
                    requestID: requestID,
                    completedDirectoryCount: snapshots.count,
                    discoveredVersionCount: discoveredVersionCount
                )
            }

            let urls: [URL]
            do {
                urls = try io.contentsOfDirectory(directory.directoryURL)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                urls = []
            } catch {
                snapshots.append(KeywordListBackupDirectorySnapshot(
                    identifier: directory.identifier, versions: [], isUnavailable: true
                ))
                continue
            }
            var versions: [KeywordListBackupFileSnapshot] = []
            for url in urls where url.pathExtension == "txt" {
                guard !Task.isCancelled else {
                    return .cancelled(
                        requestID: requestID,
                        completedDirectoryCount: snapshots.count,
                        discoveredVersionCount: discoveredVersionCount + versions.count
                    )
                }
                versions.append(io.inspectTextFile(url))
            }
            versions.sort { $0.date > $1.date }
            discoveredVersionCount += versions.count
            snapshots.append(KeywordListBackupDirectorySnapshot(
                identifier: directory.identifier,
                versions: versions
            ))
        }

        guard !Task.isCancelled else {
            return .cancelled(
                requestID: requestID,
                completedDirectoryCount: snapshots.count,
                discoveredVersionCount: discoveredVersionCount
            )
        }
        return .loaded(KeywordListBackupInventorySnapshot(
            requestID: requestID,
            directories: snapshots
        ))
    }

}

/// History bodies are immutable, uniquely named local files. Inspect and delete them outside the
/// managed executor. Newly added history
/// is absent from the deletion plan, so a concurrent snapshot only makes retention conservative.
/// Admission spans the scan/commit suspension: a second pass must observe the first pass's
/// deletions before deciding which readable versions satisfy the retained minimum.
actor KeywordListBackupRetentionService {
    static let shared = KeywordListBackupRetentionService()

    nonisolated let filesystemQueue = DispatchSerialQueue(
        label: "com.aagedal.photo-agent.keyword-lists.backup-retention", qos: .utility
    )
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        filesystemQueue.asUnownedSerialExecutor()
    }

    private var isPruning = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// Internal contention diagnostic; admission remains held while deletion awaits its worker.
    var queuedRequestCount: Int { waiters.count }

    func prune(
        directories: [URL],
        retentionCutoff: Date,
        minimumVersionCount: Int,
        io: KeywordListBackupFileIO
    ) async {
        guard !Task.isCancelled else { return }
        await acquire()
        defer { release() }

        for directoryURL in directories {
            guard !Task.isCancelled else { return }
            let urls = (try? io.contentsOfDirectory(directoryURL)) ?? []
            var versions: [KeywordListBackupFileSnapshot] = []
            for url in urls where url.pathExtension == "txt" {
                guard !Task.isCancelled else { return }
                let version = io.inspectTextFile(url)
                // Unavailable versions may be the only recoverable copy. Preserve them and
                // do not let them displace readable versions from the minimum retained set.
                if version.unavailableReason == nil { versions.append(version) }
            }
            guard !Task.isCancelled else { return }
            versions.sort { $0.date > $1.date }
            // Empty pre-restore safety copies do not displace useful history either.
            let protectedURLs = Set(versions.filter {
                !($0.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }.prefix(max(0, minimumVersionCount)).map(\.url))
            let expiredURLs = versions.filter {
                !protectedURLs.contains($0.url) && $0.date < retentionCutoff
            }.map(\.url)
            await KeywordListBackupDeletionService.shared.removeVersions(expiredURLs, io: io)
        }
    }

    private func acquire() async {
        if !isPruning {
            isPruning = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func release() {
        if waiters.isEmpty {
            isPruning = false
        } else {
            waiters.removeFirst().resume()
        }
    }

}

/// Only removes immutable local history selected by the admitted retention pass. It never writes
/// managed lists. A concurrent restore either reads the complete history body or reports a missing
/// source before changing its destination; a newly written snapshot has a unique, unselected URL.
/// Keep this separate from the scanner so retention admission remains responsive during slow unlinks.
actor KeywordListBackupDeletionService {
    static let shared = KeywordListBackupDeletionService()

    nonisolated let filesystemQueue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        filesystemQueue.asUnownedSerialExecutor()
    }

    init(filesystemQueue: DispatchSerialQueue = DispatchSerialQueue(
        label: "com.aagedal.photo-agent.keyword-lists.backup-deletion", qos: .utility
    )) {
        self.filesystemQueue = filesystemQueue
    }

    func removeVersions(_ urls: [URL], io: KeywordListBackupFileIO) {
        for url in urls {
            guard !Task.isCancelled else { return }
            try? io.removeItem(url)
        }
    }
}

/// Deduplicate and write immutable local history independently of managed-list transactions.
/// All service instances share the same writer so two snapshots cannot both observe the same
/// old history and create duplicate versions. There are no suspensions between inspection and
/// the atomic write. Retention may remove the inspected version concurrently; an unavailable
/// body conservatively produces a new copy. Restore safety copies have unique destinations.
actor KeywordListBackupSnapshotService {
    static let shared = KeywordListBackupSnapshotService()

    nonisolated let filesystemQueue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        filesystemQueue.asUnownedSerialExecutor()
    }

    init(filesystemQueue: DispatchSerialQueue = DispatchSerialQueue(
        label: "com.aagedal.photo-agent.keyword-lists.backup-snapshot", qos: .utility
    )) {
        self.filesystemQueue = filesystemQueue
    }

    func writeSnapshot(
        text: String, directoryURL: URL, destinationURL: URL, io: KeywordListBackupFileIO
    ) throws -> Bool {
        guard !Task.isCancelled else { return false }
        let urls = (try? io.contentsOfDirectory(directoryURL)) ?? []
        guard !Task.isCancelled else { return false }
        // Notification-driven snapshots commonly contain unchanged text. Read only the
        // newest timestamped body; unavailable history never suppresses a fresh safety copy.
        if let newest = urls.filter({ $0.pathExtension == "txt" })
            .max(by: { $0.lastPathComponent < $1.lastPathComponent }),
           io.inspectTextFile(newest).text == text {
            return false
        }
        guard !Task.isCancelled else { return false }
        try io.createDirectory(directoryURL)
        guard !Task.isCancelled else { return false }
        try io.writeData(Data(text.utf8), destinationURL)
        // A completed write remains successful if cancellation arrived during blocking I/O.
        return true
    }
}

/// Recovery is advisory and never changes a managed file. Keep provider reads independent of
/// managed-list transactions so a slow recovery scan cannot delay an edit or restore. The UI
/// compares the captured route and store version before publishing this immutable result.
actor KeywordListBackupRecoveryService {
    nonisolated let filesystemQueue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        filesystemQueue.asUnownedSerialExecutor()
    }

    init(filesystemQueue: DispatchSerialQueue = DispatchSerialQueue(
        label: "com.aagedal.photo-agent.keyword-lists.backup-recovery", qos: .utility
    )) {
        self.filesystemQueue = filesystemQueue
    }

    /// Missing files are recoverable; permission, encoding and provider failures are unknown.
    func emptySourceIdentifiers(
        _ sources: [KeywordListBackupSourceRequest], io: KeywordListBackupFileIO
    ) throws -> Set<String> {
        var empty: Set<String> = []
        for source in sources {
            try Task.checkCancellation()
            do {
                let data = try io.readData(source.sourceURL)
                try Task.checkCancellation()
                if try KeywordListsStore.decodeManagedText(data)
                    .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    empty.insert(source.identifier)
                }
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                empty.insert(source.identifier)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Unreadable is not evidence of an empty list.
            }
        }
        try Task.checkCancellation()
        return empty
    }
}

/// Snapshot source capture and restore commits remain synchronous managed-list transactions.
/// Immutable snapshot history writes and retention run independently after source capture.
/// Cancellation is checked between Foundation calls, with durable-after-cancel evidence for restore.
@KeywordListsFilesystemActor
final class KeywordListBackupFileService {
    nonisolated static let shared = KeywordListBackupFileService()

    nonisolated private let io: KeywordListBackupFileIO
    nonisolated private let inventoryService: KeywordListBackupInventoryService
    nonisolated private let retentionService: KeywordListBackupRetentionService
    nonisolated private let recoveryService: KeywordListBackupRecoveryService

    nonisolated init(
        io: KeywordListBackupFileIO = .system,
        retentionService: KeywordListBackupRetentionService = .shared,
        recoveryService: KeywordListBackupRecoveryService = KeywordListBackupRecoveryService()
    ) {
        self.io = io
        self.inventoryService = KeywordListBackupInventoryService(io: io)
        self.retentionService = retentionService
        self.recoveryService = recoveryService
    }

    nonisolated func inventory(
        directories: [KeywordListBackupDirectoryRequest],
        requestID: UUID
    ) async -> KeywordListBackupInventoryResult {
        await inventoryService.inventory(directories: directories, requestID: requestID)
    }

    nonisolated func emptySourceIdentifiers(
        _ sources: [KeywordListBackupSourceRequest]
    ) async throws -> Set<String> {
        try await recoveryService.emptySourceIdentifiers(sources, io: io)
    }

    @discardableResult
    func snapshot(
        sourceURL: URL,
        directoryURL: URL,
        destinationURL: URL,
        retentionCutoff: Date,
        minimumVersionCount: Int
    ) async throws -> Bool {
        try Task.checkCancellation()
        let text = try KeywordListsStore.decodeManagedText(io.readData(sourceURL))
        try Task.checkCancellation()
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return try await snapshot(text: text, directoryURL: directoryURL,
                                  destinationURL: destinationURL, retentionCutoff: retentionCutoff,
                                  minimumVersionCount: minimumVersionCount)
    }

    @discardableResult
    nonisolated func snapshot(
        text: String,
        directoryURL: URL,
        destinationURL: URL,
        retentionCutoff: Date,
        minimumVersionCount: Int
    ) async throws -> Bool {
        let written = try await KeywordListBackupSnapshotService.shared.writeSnapshot(
            text: text, directoryURL: directoryURL, destinationURL: destinationURL, io: io
        )
        if written {
            await prune(directories: [directoryURL], retentionCutoff: retentionCutoff,
                        minimumVersionCount: minimumVersionCount)
        }
        return written
    }

    nonisolated func prune(
        directories: [URL],
        retentionCutoff: Date,
        minimumVersionCount: Int
    ) async {
        await retentionService.prune(
            directories: directories, retentionCutoff: retentionCutoff,
            minimumVersionCount: minimumVersionCount, io: io
        )
    }

    func restore(
        from sourceURL: URL,
        to destinationURL: URL,
        requestID: UUID,
        previousContentBackupURL: URL? = nil
    ) throws -> KeywordListBackupRestoreResult {
        guard !Task.isCancelled else {
            return .cancelledBeforeRead(requestID: requestID)
        }
        let reservation = try MCPKeywordListReservation.acquire(for: [destinationURL])
        defer { reservation.release() }

        let data = try io.readData(sourceURL)
        guard !Task.isCancelled else {
            return .cancelledAfterRead(
                requestID: requestID,
                sourceURL: sourceURL,
                byteCount: data.count
            )
        }
        guard String(data: data, encoding: .utf8) != nil else {
            throw KeywordListBackupPreviewError.invalidUTF8(sourceURL)
        }

        if let previousContentBackupURL {
            let previous: Data?
            do {
                previous = try io.readData(destinationURL)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                previous = nil
            }
            guard !Task.isCancelled else {
                return .cancelledAfterRead(requestID: requestID, sourceURL: sourceURL, byteCount: data.count)
            }
            // Preserve exact bytes, including empty or damaged content, before replacement.
            // If reading or backing up the destination fails, the restore must not overwrite it.
            if let previous {
                try reservation.validate(for: destinationURL)
                try io.writeData(previous, previousContentBackupURL)
            }
        }
        guard !Task.isCancelled else {
            return .cancelledAfterRead(requestID: requestID, sourceURL: sourceURL, byteCount: data.count)
        }
        try reservation.validate(for: destinationURL)
        try io.writeData(data, destinationURL)
        return .restored(KeywordListBackupRestoreCommit(
            requestID: requestID,
            sourceURL: sourceURL,
            destinationURL: destinationURL,
            byteCount: data.count,
            cancellationObservedAfterCommit: Task.isCancelled
        ))
    }

}

/// Keeps timestamped **local** backups of every keyword list managed by
/// `KeywordListsStore`, so a list that disappears — e.g. an unlucky iCloud
/// launch that reads an empty/stub file, or a sync conflict that drops content
/// — can always be restored.
///
/// Design invariants:
/// - Backups live under Application Support (`ListBackups/`), **never** in the
///   iCloud container. They are the safety net *against* sync loss and must not
///   themselves sync.
/// - Empty/missing content is never snapshotted, so a bad (empty) read can't
///   poison or evict good history.
/// - A snapshot is written only when content differs from the newest existing
///   snapshot for that key (content de-dup), so the frequent
///   `.keywordListChanged` notifications (writes, imports, remote syncs) don't
///   bloat history. Writing a backup file does not post that notification, so
///   the change observer never feeds back on itself.
/// - Retention prunes snapshots older than `retentionDays` but always keeps at
///   least `minVersionsPerKey` newest, so a rarely-edited list is never lost.
@MainActor
@Observable
final class KeywordListsBackupService {
    static let shared = KeywordListsBackupService()

    /// One stored snapshot of a single list.
    struct Version: Identifiable, Equatable {
        let key: KeywordListKey
        let url: URL
        let date: Date
        /// Keyword count (structured) or entry count (flat lists).
        let entryCount: Int?
        let byteCount: Int
        var unavailableReason: KeywordListBackupUnavailableReason? = nil
        var id: URL { url }
    }

    struct VersionGroup: Equatable {
        let key: KeywordListKey
        let versions: [Version]
        var isUnavailable: Bool = false
    }

    enum VersionInventoryResult: Equatable {
        case loaded(requestID: UUID, groups: [VersionGroup])
        case cancelled(
            requestID: UUID,
            completedDirectoryCount: Int,
            discoveredVersionCount: Int
        )
    }

    /// Keys that read empty/missing while a non-empty backup exists. Drives the
    /// launch restore prompt; empty when there's nothing to recover. Observed by
    /// the UI, so updating it reactively shows/hides the prompt.
    private(set) var recoverableKeys: [KeywordListKey] = []

    /// Backups older than this are eligible for pruning…
    private let retentionDays = 30
    /// …unless they're among the newest this-many for the key (so a list edited
    /// once long ago still keeps its backup).
    private let minVersionsPerKey = 5

    private var started = false
    private var observer: NSObjectProtocol?
    private var recoverableRequestID: UUID?
    private let filesystem: KeywordListBackupFileService
    private let store: KeywordListsStore
    private var fileNameGenerator = KeywordListBackupFileNameGenerator()

    /// Every list the store manages. Same enumeration the archive uses.
    private static let allKeys: [KeywordListKey] = {
        var keys: [KeywordListKey] = []
        keys.append(contentsOf: QuickListType.allCases.map { KeywordListKey.quick($0) })
        keys.append(contentsOf: ApprovedListField.allCases.map { KeywordListKey.approved($0) })
        keys.append(.structured)
        keys.append(.structuredPersonShown)
        keys.append(.structuredLibrary)
        return keys
    }()

    init(
        filesystem: KeywordListBackupFileService = .shared,
        store: KeywordListsStore = .shared
    ) {
        self.filesystem = filesystem
        self.store = store
    }

    // MARK: - Lifecycle

    /// Idempotent. Installs the change observer, takes an initial snapshot of
    /// every list, prunes, then schedules a delayed recovery check (the iCloud
    /// container may still be resolving at launch, so an immediate check could
    /// false-flag a list whose synced file hasn't downloaded yet).
    func start() {
        guard !started else { return }
        // The test host launches the full app, which calls start(). Snapshotting
        // there would capture test-fixture list content into the user's real
        // backup history (and the recovery prompt could fire mid-test-run).
        guard !AppPaths.isTestProcess else { return }
        started = true

        observer = NotificationCenter.default.addObserver(
            forName: .keywordListChanged,
            object: nil,
            queue: .main
        ) { [weak self] note in
            // KeywordListKey is an enum of Sendable payloads; extract it before
            // hopping onto the main actor (the Notification itself isn't Sendable).
            let key = note.userInfo?[KeywordListsStore.changedKeyUserInfo] as? KeywordListKey
            Task { @MainActor [weak self] in
                guard let self, let key else { return }
                await self.snapshot(key)
                await self.refreshRecoverable()
            }
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.snapshotAll()
            await self.pruneAll()

            // Give iCloud a grace window to materialize files before deciding a list
            // is "missing". The change observer also refreshes recoverable state as
            // soon as a remote file lands, so this just covers the quiet case.
            try? await Task.sleep(nanoseconds: 8 * 1_000_000_000)
            guard !Task.isCancelled else { return }
            await self.refreshRecoverable()
        }
    }

    // MARK: - Snapshotting

    private func snapshotAll() async {
        for key in Self.allKeys {
            guard !Task.isCancelled else { return }
            await snapshot(key)
        }
    }

    /// Captures the current content of `key` if it's non-empty and differs from
    /// the most recent snapshot. Returns true if a new snapshot was written.
    @discardableResult
    private func snapshot(_ key: KeywordListKey) async -> Bool {
        let dir = directory(for: key)
        let now = Date()
        do {
            let sourceURL = try await store.resolveURL(for: key)
            return try await filesystem.snapshot(
                sourceURL: sourceURL,
                directoryURL: dir,
                destinationURL: dir.appendingPathComponent(fileNameGenerator.next(for: now)),
                retentionCutoff: now.addingTimeInterval(-Double(retentionDays) * 86_400),
                minimumVersionCount: minVersionsPerKey
            )
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return false
        } catch is CancellationError {
            return false
        } catch {
            logger.error("Failed to snapshot \(key.relativePath, privacy: .private(mask: .hash)): \(String(describing: error), privacy: .private)")
            return false
        }
    }

    // MARK: - Reading versions

    /// All keys that currently have at least one stored snapshot, paired with
    /// their version history. Used by the restore UI.
    func allVersionsByKey(requestID: UUID) async -> VersionInventoryResult {
        let result = await filesystem.inventory(
            directories: Self.allKeys.map { key in
                KeywordListBackupDirectoryRequest(
                    identifier: key.relativePath,
                    directoryURL: directory(for: key)
                )
            },
            requestID: requestID
        )

        switch result {
        case .loaded(let snapshot):
            let keyByIdentifier = Dictionary(
                uniqueKeysWithValues: Self.allKeys.map { ($0.relativePath, $0) }
            )
            let groups = snapshot.directories.compactMap { directory -> VersionGroup? in
                guard let key = keyByIdentifier[directory.identifier] else { return nil }
                let versions = directory.versions.map { file in
                    Version(
                        key: key,
                        url: file.url,
                        date: file.date,
                        entryCount: file.text.map { Self.entryCount(for: key, text: $0) },
                        byteCount: file.byteCount,
                        unavailableReason: file.unavailableReason
                    )
                }
                guard !versions.isEmpty || directory.isUnavailable else { return nil }
                return VersionGroup(key: key, versions: versions, isUnavailable: directory.isUnavailable)
            }
            return .loaded(requestID: snapshot.requestID, groups: groups)
        case .cancelled(let id, let completedDirectoryCount, let discoveredVersionCount):
            return .cancelled(
                requestID: id,
                completedDirectoryCount: completedDirectoryCount,
                discoveredVersionCount: discoveredVersionCount
            )
        }
    }

    // MARK: - Restore

    /// Restores `version` by writing it back through the store, which propagates
    /// to iCloud and notifies observers. The store write re-snapshots the
    /// restored content, so the action itself is captured in history.
    @discardableResult
    func restore(
        _ version: Version,
        requestID: UUID
    ) async throws -> KeywordListBackupRestoreResult {
        let destinationURL = try await store.resolveURL(for: version.key)
        let result = try await filesystem.restore(
            from: version.url,
            to: destinationURL,
            requestID: requestID,
            previousContentBackupURL: directory(for: version.key).appendingPathComponent(
                fileNameGenerator.next(for: Date())
            )
        )
        if case .restored = result {
            store.recordExternalWrite(to: version.key, destinationURL: destinationURL)
            await refreshRecoverable()
        }
        return result
    }

    // MARK: - Recovery detection

    /// Recomputes which lists look empty while a backup exists.
    func refreshRecoverable() async {
        let requestID = UUID()
        recoverableRequestID = requestID
        guard let capturedRoot = try? await store.resolveRootURL(),
              recoverableRequestID == requestID, !Task.isCancelled else { return }
        let capturedVersion = store.version
        let sources = Self.allKeys.map { key in
            KeywordListBackupSourceRequest(
                identifier: key.relativePath,
                sourceURL: capturedRoot.appendingPathComponent(key.relativePath)
            )
        }
        guard let emptyIdentifiers = try? await filesystem.emptySourceIdentifiers(sources),
              recoverableRequestID == requestID,
              case .loaded(_, let groups) = await allVersionsByKey(requestID: requestID),
              recoverableRequestID == requestID,
              store.currentRootURL == capturedRoot, store.version == capturedVersion,
              !Task.isCancelled else { return }
        recoverableRequestID = nil
        let backedUpKeys = Set(groups.filter { group in
            group.versions.contains { ($0.entryCount ?? 0) > 0 }
        }.map(\.key))
        // A list the user emptied on purpose is not a loss; skip it until it has content again.
        store.forgetDeliberatelyCleared(exceptEmpty: emptyIdentifiers)
        let deliberatelyCleared = store.deliberatelyClearedPaths
        recoverableKeys = Self.allKeys.filter {
            emptyIdentifiers.contains($0.relativePath) && backedUpKeys.contains($0)
                && !deliberatelyCleared.contains($0.relativePath)
        }
    }

    // MARK: - Pruning

    private func pruneAll() async {
        await filesystem.prune(
            directories: Self.allKeys.map(directory(for:)),
            retentionCutoff: Date().addingTimeInterval(-Double(retentionDays) * 86_400),
            minimumVersionCount: minVersionsPerKey
        )
    }

    // MARK: - Paths & helpers

    /// `<App Support>/Aagedal Photo Agent/ListBackups`.
    private var backupRoot: URL {
        AppPaths.applicationSupport.appendingPathComponent("ListBackups", isDirectory: true)
    }

    private func directory(for key: KeywordListKey) -> URL {
        backupRoot.appendingPathComponent(Self.slug(for: key), isDirectory: true)
    }

    /// Stable folder name per key, e.g. `structured/keywords.txt` → `structured-keywords`.
    private static func slug(for key: KeywordListKey) -> String {
        key.relativePath
            .replacingOccurrences(of: ".txt", with: "")
            .replacingOccurrences(of: "/", with: "-")
    }

    private static func entryCount(for key: KeywordListKey, text: String) -> Int {
        switch key {
        case .structured, .structuredPersonShown:
            return StructuredKeywordParser.parseString(text).reduce(0) { $0 + countKeywords(in: $1) }
        case .structuredLibrary:
            return (try? StructuredKeywordLibraryDocument.decode(text).lists.count + 2) ?? 0
        case .quick, .approved:
            return ApprovedListParser.parseString(text, csv: false).count
        }
    }

    private static func countKeywords(in node: StructuredKeyword) -> Int {
        var n = node.isKeyword ? 1 : 0
        for child in node.children { n += countKeywords(in: child) }
        return n
    }
}
