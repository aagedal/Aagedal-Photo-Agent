import Foundation
import os.log

nonisolated private let eventLog = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "AagedalPhotoAgent",
    category: "EventStore"
)

extension Notification.Name {
    /// Posted whenever the Events library changes (local edit or remote sync).
    static let eventsLibraryDidChange = Notification.Name("eventsLibraryDidChange")
}

nonisolated struct EventTombstone: Codable, Sendable {
    let id: UUID
    let deletedAt: Date
}

nonisolated enum EventStoreError: LocalizedError, Equatable {
    /// The event changed on disk since the caller read it.
    case staleRevision
    case eventNotFound

    var errorDescription: String? {
        switch self {
        case .staleRevision:
            String(localized: "This event was changed somewhere else. Try again with the latest version.")
        case .eventNotFound:
            String(localized: "This event is no longer in the library.")
        }
    }
}

nonisolated struct EventLibrarySnapshot: Sendable {
    let requestID: UUID
    let events: [PhotoEvent]
    let inspectedEntryCount: Int
    /// Cleanup can durably remove expired tombstones, corrupt filenames, or records shadowed
    /// by tombstones even when cancellation prevents publication of the final snapshot.
    let cleanupCommitURLs: [URL]
}

nonisolated enum EventLibraryLoadResult: Sendable {
    case loaded(EventLibrarySnapshot)
    case failed(requestID: UUID)
    case cancelledBeforeAccess(requestID: UUID)
    case cancelledAfterPrefix(
        requestID: UUID,
        inspectedEntryCount: Int,
        cleanupCommitURLs: [URL]
    )
}

nonisolated struct EventLibraryUpsertCommit: Sendable {
    let requestID: UUID
    let event: PhotoEvent
    let recordURL: URL
    let cancellationRequestedAfterCommit: Bool
}

nonisolated enum EventLibraryUpsertResult: Sendable {
    case committed(EventLibraryUpsertCommit)
    case cancelledBeforeCommit(requestID: UUID)
}

nonisolated struct EventLibraryDeleteCommit: Sendable {
    let requestID: UUID
    let eventID: UUID
    let markerURL: URL
    let cancellationRequestedAfterCommit: Bool
}

nonisolated enum EventLibraryDeleteResult: Sendable {
    case committed(EventLibraryDeleteCommit)
    case cancelledBeforeCommit(requestID: UUID, eventID: UUID)
}

nonisolated struct EventLibraryFileAccess: @unchecked Sendable {
    let ensureDirectory: @Sendable (URL) throws -> Void
    let contentsOfDirectory: @Sendable (URL) throws -> [URL]
    let readData: @Sendable (URL) throws -> Data
    let writeData: @Sendable (Data, URL) throws -> Void
    let removeItem: @Sendable (URL) throws -> Void
    let itemExists: @Sendable (URL) -> Bool

    init(
        ensureDirectory: @escaping @Sendable (URL) throws -> Void,
        contentsOfDirectory: @escaping @Sendable (URL) throws -> [URL],
        readData: @escaping @Sendable (URL) throws -> Data,
        writeData: @escaping @Sendable (Data, URL) throws -> Void,
        removeItem: @escaping @Sendable (URL) throws -> Void,
        itemExists: @escaping @Sendable (URL) -> Bool = { CloudCoordinatedIO.itemExists(at: $0) }
    ) {
        self.ensureDirectory = ensureDirectory
        self.contentsOfDirectory = contentsOfDirectory
        self.readData = readData
        self.writeData = writeData
        self.removeItem = removeItem
        self.itemExists = itemExists
    }

    static let system = EventLibraryFileAccess(
        ensureDirectory: { try CloudCoordinatedIO.ensureDirectory($0) },
        contentsOfDirectory: { try CloudCoordinatedIO.contentsOfDirectory(at: $0) },
        readData: { try CloudCoordinatedIO.readData(at: $0) },
        writeData: { try CloudCoordinatedIO.writeData($0, to: $1) },
        removeItem: { try CloudCoordinatedIO.removeItem(at: $0) },
        itemExists: { CloudCoordinatedIO.itemExists(at: $0) }
    )
}

/// A captured conflict handle is consumed only by the persistence actor after a durable write.
nonisolated struct EventLibraryConflictVersion: Sendable {
    let url: URL
    let resolve: @Sendable () throws -> Void
}

nonisolated struct EventLibraryConflictAccess: Sendable {
    let versions: @Sendable (URL) -> [EventLibraryConflictVersion]
    let readVersion: @Sendable (URL) throws -> Data

    static let system = EventLibraryConflictAccess(
        versions: { url in
            (NSFileVersion.unresolvedConflictVersionsOfItem(at: url) ?? []).map { version in
                let handle = EventLibrarySystemConflict(version: version)
                return EventLibraryConflictVersion(url: version.url) {
                    try handle.resolve()
                }
            }
        },
        readVersion: { try Data(contentsOf: $0) }
    )
}

/// Foundation version handles remain inside the persistence actor's serial transaction.
nonisolated private final class EventLibrarySystemConflict: @unchecked Sendable {
    let version: NSFileVersion
    init(version: NSFileVersion) { self.version = version }
    func resolve() throws {
        version.isResolved = true
        try version.remove()
    }
}

/// Owns every coordinated Events-library filesystem operation. A copy of
/// ``RosterLibraryPersistenceService``: one JSON record per event plus `.deleted` tombstones
/// (30-day retention), all I/O through ``CloudCoordinatedIO`` so an iCloud library never forks.
actor EventLibraryPersistenceService {
    static let shared = EventLibraryPersistenceService()

    /// Coordinated reads, writes, and conflict handling can block. Keep the caller's task on a
    /// retained Dispatch executor, preserving task locals, cancellation, and transaction ordering
    /// without occupying Swift's cooperative pool.
    nonisolated let filesystemQueue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        filesystemQueue.asUnownedSerialExecutor()
    }

    private let access: EventLibraryFileAccess
    private let conflictAccess: EventLibraryConflictAccess
    private let deletionIO: DurableDeletionIO?
    private let now: @Sendable () -> Date

    static let tombstoneRetention: TimeInterval = 30 * 24 * 60 * 60
    static let recordsDirectoryName = "events"

    init(
        access: EventLibraryFileAccess = .system,
        conflictAccess: EventLibraryConflictAccess = .system,
        deletionIO: DurableDeletionIO? = nil,
        now: @escaping @Sendable () -> Date = Date.init,
        filesystemQueue: DispatchSerialQueue = DispatchSerialQueue(
            label: "com.aagedal.photo-agent.events.persistence", qos: .utility
        )
    ) {
        self.filesystemQueue = filesystemQueue
        self.access = access
        self.conflictAccess = conflictAccess
        self.deletionIO = deletionIO
        self.now = now
    }

    func load(from rootDirectory: URL, requestID: UUID) -> EventLibraryLoadResult {
        guard !Task.isCancelled else {
            return .cancelledBeforeAccess(requestID: requestID)
        }

        let directory = eventsDirectory(in: rootDirectory)
        do {
            try access.ensureDirectory(rootDirectory)
            try access.ensureDirectory(directory)
        } catch {
            eventLog.error("Failed to prepare Events library: \(error.localizedDescription, privacy: .private)")
            return .failed(requestID: requestID)
        }
        guard !Task.isCancelled else {
            return .cancelledAfterPrefix(requestID: requestID, inspectedEntryCount: 0, cleanupCommitURLs: [])
        }

        let entries: [URL]
        do {
            entries = try access.contentsOfDirectory(directory)
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
        } catch {
            eventLog.error("Failed to enumerate Events library: \(error.localizedDescription, privacy: .private)")
            return .failed(requestID: requestID)
        }

        var inspected = 0
        var cleanupCommits: [URL] = []
        var tombstoned = Set<UUID>()
        let decoder = JSONDecoder()

        for url in entries where url.pathExtension == "deleted" {
            guard !Task.isCancelled else {
                return .cancelledAfterPrefix(
                    requestID: requestID,
                    inspectedEntryCount: inspected,
                    cleanupCommitURLs: cleanupCommits
                )
            }
            inspected += 1
            guard let data = try? access.readData(url),
                  let tombstone = try? decoder.decode(EventTombstone.self, from: data) else {
                if let id = eventID(fromFileURL: url) {
                    tombstoned.insert(id)
                } else if removeIfPresent(url) {
                    cleanupCommits.append(url)
                }
                continue
            }
            if now().timeIntervalSince(tombstone.deletedAt) >= Self.tombstoneRetention {
                if removeIfPresent(url) { cleanupCommits.append(url) }
            } else {
                tombstoned.insert(tombstone.id)
            }
        }

        var loaded: [PhotoEvent] = []
        for url in entries where url.pathExtension == "json" {
            guard !Task.isCancelled else {
                return .cancelledAfterPrefix(
                    requestID: requestID,
                    inspectedEntryCount: inspected,
                    cleanupCommitURLs: cleanupCommits
                )
            }
            inspected += 1
            guard let id = eventID(fromFileURL: url) else { continue }
            if tombstoned.contains(id) {
                if removeIfPresent(url) { cleanupCommits.append(url) }
                continue
            }
            if let event = loadEventFile(at: url, cleanupCommits: &cleanupCommits) {
                loaded.append(event)
            }
        }

        guard !Task.isCancelled else {
            return .cancelledAfterPrefix(
                requestID: requestID,
                inspectedEntryCount: inspected,
                cleanupCommitURLs: cleanupCommits
            )
        }
        EventStore.sort(&loaded)
        return .loaded(EventLibrarySnapshot(
            requestID: requestID,
            events: loaded,
            inspectedEntryCount: inspected,
            cleanupCommitURLs: cleanupCommits
        ))
    }

    /// Writes `event`, bumping its revision past the stored one. With `expectedRevision`, refuses
    /// the write when the stored record has moved on (stale-write protection, as Teams' MCP path).
    func upsert(
        _ event: PhotoEvent,
        expectedRevision: Int? = nil,
        in rootDirectory: URL,
        requestID: UUID
    ) throws -> EventLibraryUpsertResult {
        guard !Task.isCancelled else {
            return .cancelledBeforeCommit(requestID: requestID)
        }
        let directory = eventsDirectory(in: rootDirectory)
        try access.ensureDirectory(rootDirectory)
        try access.ensureDirectory(directory)
        guard !Task.isCancelled else {
            return .cancelledBeforeCommit(requestID: requestID)
        }

        // An ID that already has a `.deleted` tombstone (or an undownloaded iCloud tombstone
        // placeholder) would be purged on the next reload or by a peer still holding it. Mint a
        // fresh UUID so a re-created event survives, exactly as Teams do.
        var persisted = event
        if access.itemExists(tombstoneURL(for: event.id, in: directory)) {
            guard expectedRevision == nil else { throw EventStoreError.eventNotFound }
            persisted.id = UUID()
        }

        let recordURL = eventFileURL(for: persisted.id, in: directory)
        let storedRevision = storedRevision(at: recordURL)
        if let expectedRevision {
            guard let storedRevision else { throw EventStoreError.eventNotFound }
            guard storedRevision == expectedRevision else { throw EventStoreError.staleRevision }
        }
        persisted.revision = max(storedRevision ?? 0, event.revision) + 1
        try writeEvent(persisted, to: recordURL)
        return .committed(EventLibraryUpsertCommit(
            requestID: requestID,
            event: persisted,
            recordURL: recordURL,
            cancellationRequestedAfterCommit: Task.isCancelled
        ))
    }

    func delete(
        eventID: UUID,
        in rootDirectory: URL,
        requestID: UUID,
        io overrideIO: DurableDeletionIO? = nil
    ) throws -> EventLibraryDeleteResult {
        guard !Task.isCancelled else {
            return .cancelledBeforeCommit(requestID: requestID, eventID: eventID)
        }
        let directory = eventsDirectory(in: rootDirectory)
        try access.ensureDirectory(rootDirectory)
        try access.ensureDirectory(directory)
        guard !Task.isCancelled else {
            return .cancelledBeforeCommit(requestID: requestID, eventID: eventID)
        }

        let marker = EventTombstone(id: eventID, deletedAt: now())
        let markerURL = tombstoneURL(for: eventID, in: directory)
        let recordURL = eventFileURL(for: eventID, in: directory)
        try DurableDeletionTransaction.execute(
            marker: marker,
            markerURL: markerURL,
            recordURL: recordURL,
            markerMatches: { $0.id == eventID },
            io: overrideIO ?? deletionIO ?? .live
        )
        return .committed(EventLibraryDeleteCommit(
            requestID: requestID,
            eventID: eventID,
            markerURL: markerURL,
            cancellationRequestedAfterCommit: Task.isCancelled
        ))
    }

    private func eventsDirectory(in rootDirectory: URL) -> URL {
        rootDirectory.appendingPathComponent(Self.recordsDirectoryName, isDirectory: true)
    }

    private func eventFileURL(for id: UUID, in directory: URL) -> URL {
        directory.appendingPathComponent("\(id.uuidString).json")
    }

    private func tombstoneURL(for id: UUID, in directory: URL) -> URL {
        directory.appendingPathComponent("\(id.uuidString).deleted")
    }

    private func eventID(fromFileURL url: URL) -> UUID? {
        UUID(uuidString: url.deletingPathExtension().lastPathComponent)
    }

    private func storedRevision(at url: URL) -> Int? {
        guard access.itemExists(url),
              let data = try? access.readData(url),
              let stored = try? JSONDecoder().decode(PhotoEvent.self, from: data) else { return nil }
        return stored.revision
    }

    private func removeIfPresent(_ url: URL) -> Bool {
        do {
            try access.removeItem(url)
            return true
        } catch {
            eventLog.error("Failed to clean Events item \(url.lastPathComponent, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)")
            return false
        }
    }

    private func loadEventFile(at url: URL, cleanupCommits: inout [URL]) -> PhotoEvent? {
        if let resolved = resolveConflicts(at: url, cleanupCommits: &cleanupCommits) {
            return resolved
        }
        do {
            let data = try access.readData(url)
            let event = try JSONDecoder().decode(PhotoEvent.self, from: data)
            guard event.id == eventID(fromFileURL: url) else { return nil }
            return event
        } catch {
            eventLog.error("Failed to load event file \(url.lastPathComponent, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)")
            backupCorruptFile(at: url, cleanupCommits: &cleanupCommits)
            return nil
        }
    }

    private func backupCorruptFile(at url: URL, cleanupCommits: inout [URL]) {
        let timestamp = ISO8601DateFormatter().string(from: now())
            .replacingOccurrences(of: ":", with: "-")
        let backupURL = url.deletingLastPathComponent()
            .appendingPathComponent("\(url.lastPathComponent).corrupt.\(timestamp)")
        guard let corrupt = try? access.readData(url) else { return }
        do {
            try access.writeData(corrupt, backupURL)
            cleanupCommits.append(backupURL)
        } catch {
            eventLog.error("Failed to back up corrupt event file: \(error.localizedDescription, privacy: .private)")
        }
    }

    private func writeEvent(_ event: PhotoEvent, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try access.writeData(try encoder.encode(event), url)
    }

    /// Conflict versions are inspected and rewritten on this actor, never by the UI owner.
    /// The newest `modifiedAt` wins, as Teams' `updatedAt` does.
    private func resolveConflicts(at url: URL, cleanupCommits: inout [URL]) -> PhotoEvent? {
        let conflicts = conflictAccess.versions(url)
        guard !conflicts.isEmpty, let expectedID = eventID(fromFileURL: url) else { return nil }
        let decoder = JSONDecoder()
        var records: [PhotoEvent] = []
        do {
            let current = try decoder.decode(PhotoEvent.self, from: access.readData(url))
            guard current.id == expectedID else { return nil }
            records.append(current)
            for version in conflicts {
                let event = try decoder.decode(PhotoEvent.self, from: conflictAccess.readVersion(version.url))
                guard event.id == expectedID else { return nil }
                records.append(event)
            }
        } catch {
            // An unreadable version may contain the newest guest list. Preserve every input for retry.
            eventLog.error("Preserving unreadable Events conflicts: \(error.localizedDescription, privacy: .private)")
            return nil
        }
        guard var merged = records.max(by: { $0.modifiedAt < $1.modifiedAt }) else { return nil }
        merged.revision = (records.map(\.revision).max() ?? merged.revision) + 1
        guard !Task.isCancelled else { return nil }
        do {
            try writeEvent(merged, to: url)
            cleanupCommits.append(url)
        } catch {
            eventLog.error("Failed to write merged event: \(error.localizedDescription, privacy: .private)")
            return nil
        }
        do {
            // Only captured versions may be removed; newly arriving conflicts remain for another load.
            for version in conflicts { try version.resolve() }
        } catch {
            eventLog.error("Failed to resolve Events conflicts: \(error.localizedDescription, privacy: .private)")
        }
        return merged
    }
}

/// Global, optionally iCloud-synced library of events and their guest lists.
///
/// The observable object owns only UI-facing state and request identity. Directory scans,
/// coordinated reads/writes, tombstone cleanup, and conflict resolution are serialized by
/// ``EventLibraryPersistenceService`` away from MainActor. Mirrors ``RosterStore``.
@MainActor
@Observable
final class EventStore {

    static let shared = EventStore()

    private(set) var events: [PhotoEvent] = []

    @ObservationIgnored static var storageOverrideURL: URL?
    @ObservationIgnored static var deletionIO = DurableDeletionIO.live

    @ObservationIgnored private var didLoad = false
    @ObservationIgnored private var cachedDirectory: URL?
    @ObservationIgnored private var recentLocalWrites: [String: Date] = [:]
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var loadRequestID = UUID()
    @ObservationIgnored private var storageGeneration = UUID()
    @ObservationIgnored private let persistence: EventLibraryPersistenceService
    @ObservationIgnored private let injectedStorageRoot: URL?
    @ObservationIgnored private let injectedDeletionIO: DurableDeletionIO?
    /// Reloads after the MCP helper writes the local library (see EventStore+AgentImports).
    @ObservationIgnored private var automationObserver: AnyObject?

    private static let selfWriteWindow: TimeInterval = 10
    private static let selfWriteTolerance: TimeInterval = 3

    init(
        persistence: EventLibraryPersistenceService = .shared,
        storageRoot: URL? = nil,
        deletionIO: DurableDeletionIO? = nil
    ) {
        self.persistence = persistence
        injectedStorageRoot = storageRoot
        injectedDeletionIO = deletionIO
        if storageRoot == nil {
            automationObserver = EventAutomationObserver.observing(self)
        }
    }

    /// `Application Support/Aagedal Photo Agent/Events`; records live in its `events` folder.
    nonisolated static var localEventsDirectory: URL {
        AppPaths.applicationSupport.appendingPathComponent("Events", isDirectory: true)
    }

    /// Library order: newest start date first, undated last, then by name.
    nonisolated static func sort(_ events: inout [PhotoEvent]) {
        events.sort { lhs, rhs in
            switch (lhs.startDate, rhs.startDate) {
            case let (l?, r?) where l != r: return l > r
            case (_?, nil): return true
            case (nil, _?): return false
            default:
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
        }
    }

    private var eventsRootDirectory: URL {
        if let cachedDirectory { return cachedDirectory }
        let url: URL
        if let injectedStorageRoot {
            url = injectedStorageRoot
        } else if let override = Self.storageOverrideURL {
            url = override
        } else if AppDefaults.store.bool(forKey: UserDefaultsKeys.eventsICloudEnabled),
                  let cloud = AppPaths.iCloudEventsURL {
            url = cloud
        } else {
            url = Self.localEventsDirectory
        }
        cachedDirectory = url
        return url
    }

    private func stampLocalWrite(_ url: URL) {
        let now = Date()
        recentLocalWrites[url.standardizedFileURL.path] = now
        recentLocalWrites = recentLocalWrites.filter {
            now.timeIntervalSince($0.value) < Self.selfWriteWindow
        }
    }

    func shouldSkipRemoteReload(path: String, contentChangeDate: Date?) -> Bool {
        let key = URL(fileURLWithPath: path).standardizedFileURL.path
        guard let stamped = recentLocalWrites[key] else { return false }
        if Date().timeIntervalSince(stamped) >= Self.selfWriteWindow {
            recentLocalWrites[key] = nil
            return false
        }
        guard let changeDate = contentChangeDate else { return true }
        return abs(changeDate.timeIntervalSince(stamped)) <= Self.selfWriteTolerance
    }

    /// Re-resolves the selected local/iCloud root and asynchronously replaces the full library.
    func reloadAfterStorageChange(resolvedStorageURL: URL? = nil) async {
        invalidateStorageCache(resolvedStorageURL: resolvedStorageURL)
        await loadIfNeeded()
    }

    /// Reloads the library from disk without clearing in-memory events while reading.
    func refreshFromDisk(resolvedStorageURL: URL? = nil) async {
        if let resolvedStorageURL,
           resolvedStorageURL.standardizedFileURL != eventsRootDirectory.standardizedFileURL {
            await reloadAfterStorageChange(resolvedStorageURL: resolvedStorageURL)
            return
        }
        didLoad = false
        loadTask?.cancel()
        loadTask = nil
        await loadIfNeeded()
    }

    /// Invalidates presentation immediately, including operations suspended on the old root.
    func invalidateStorageCache(resolvedStorageURL: URL? = nil) {
        storageGeneration = UUID()
        loadRequestID = UUID()
        cachedDirectory = resolvedStorageURL
        didLoad = false
        loadTask?.cancel()
        loadTask = nil
        events = []
    }

    func loadIfNeeded() async {
        if didLoad { return }
        if let loadTask {
            await loadTask.value
            return
        }

        let requestID = UUID()
        loadRequestID = requestID
        let root = eventsRootDirectory
        let task = Task { @MainActor [weak self, persistence] in
            let result = await persistence.load(from: root, requestID: requestID)
            guard let self else { return }
            switch result {
            case .loaded(let snapshot):
                snapshot.cleanupCommitURLs.forEach(self.stampLocalWrite)
            case .cancelledAfterPrefix(_, _, let cleanupCommitURLs):
                cleanupCommitURLs.forEach(self.stampLocalWrite)
            case .cancelledBeforeAccess, .failed:
                break
            }
            guard self.loadRequestID == requestID else { return }
            self.loadTask = nil
            switch result {
            case .loaded(let snapshot) where snapshot.requestID == requestID:
                self.events = snapshot.events
                self.didLoad = true
                NotificationCenter.default.post(name: .eventsLibraryDidChange, object: nil)
            case .cancelledBeforeAccess, .cancelledAfterPrefix, .failed, .loaded:
                break
            }
        }
        loadTask = task
        await task.value
    }

    private func scheduleLoadIfNeeded() {
        guard !didLoad, loadTask == nil else { return }
        Task { @MainActor [weak self] in
            await self?.loadIfNeeded()
        }
    }

    /// Returns the current immutable in-memory snapshot. First access schedules its disk load.
    /// The library once loaded, for background work (caption variables) that must not read an
    /// empty list just because the first load hasn't finished.
    func loadedEvents() async -> [PhotoEvent] {
        await loadIfNeeded()
        return events
    }

    func allEvents() -> [PhotoEvent] {
        scheduleLoadIfNeeded()
        return events
    }

    func event(byID id: UUID) -> PhotoEvent? {
        scheduleLoadIfNeeded()
        return events.first { $0.id == id }
    }

    private func sortAndNotify() {
        Self.sort(&events)
        NotificationCenter.default.post(name: .eventsLibraryDidChange, object: nil)
    }

    /// Insert a new event or overwrite an existing one with the same id. Returns the event as
    /// persisted (its revision bumped; a fresh id if the old one was tombstoned), or nil when the
    /// library root changed underneath the write.
    @discardableResult
    func upsert(_ event: PhotoEvent, expectedRevision: Int? = nil) async throws -> PhotoEvent? {
        let generation = storageGeneration
        await loadIfNeeded()
        guard storageGeneration == generation else { return nil }
        var updated = event
        updated.modifiedAt = Date()
        let result = try await persistence.upsert(
            updated,
            expectedRevision: expectedRevision,
            in: eventsRootDirectory,
            requestID: UUID()
        )
        guard case .committed(let commit) = result else { return nil }
        stampLocalWrite(commit.recordURL)
        guard storageGeneration == generation else { return nil }
        if let index = events.firstIndex(where: { $0.id == commit.event.id || $0.id == updated.id }) {
            events[index] = commit.event
        } else {
            events.append(commit.event)
        }
        sortAndNotify()
        return commit.event
    }

    /// Adds guests to an event through the shared bulk-add path and saves it, refusing the write if
    /// the event changed since `expectedRevision`. Used by drag/copy between events.
    @discardableResult
    func addGuests(
        _ candidates: [EventGuestCandidate],
        toEventID eventID: UUID,
        expectedRevision: Int,
        provenance: GuestProvenance,
        needsReview: Bool,
        resolutions: [Int: EventGuestBulkAdd.Resolution] = [:]
    ) async throws -> EventGuestBulkAdd.Result {
        await loadIfNeeded()
        guard var event = events.first(where: { $0.id == eventID }) else {
            throw EventStoreError.eventNotFound
        }
        guard event.revision == expectedRevision else { throw EventStoreError.staleRevision }
        let result = EventGuestBulkAdd.apply(
            candidates,
            to: event.guests,
            provenance: provenance,
            needsReview: needsReview,
            resolutions: resolutions
        )
        guard result.changed else { return result }
        event.guests = result.guests
        try await upsert(event, expectedRevision: expectedRevision)
        return result
    }

    func delete(id: UUID) async throws {
        let generation = storageGeneration
        await loadIfNeeded()
        guard storageGeneration == generation else { return }
        let result = try await persistence.delete(
            eventID: id,
            in: eventsRootDirectory,
            requestID: UUID(),
            io: injectedDeletionIO ?? Self.deletionIO
        )
        guard case .committed(let commit) = result else { return }
        stampLocalWrite(commit.markerURL)
        guard storageGeneration == generation else { return }
        events.removeAll { $0.id == id }
        NotificationCenter.default.post(name: .eventsLibraryDidChange, object: nil)
    }

    /// Remote notifications are filtered on MainActor, then collapsed into one complete actor-owned
    /// snapshot. This avoids publishing a mixture of old and newly coordinated record reads.
    func applyRemoteChanges(_ changes: [(url: URL, contentChangeDate: Date?)]) async {
        guard let cachedDirectory else { return }
        let directory = cachedDirectory.appendingPathComponent(
            EventLibraryPersistenceService.recordsDirectoryName, isDirectory: true
        )
        let prefix = directory.standardizedFileURL.path + "/"
        let hasExternalChange = changes.contains { change in
            change.url.standardizedFileURL.path.hasPrefix(prefix)
                && !shouldSkipRemoteReload(path: change.url.path, contentChangeDate: change.contentChangeDate)
        }
        guard hasExternalChange else { return }
        didLoad = false
        loadTask?.cancel()
        loadTask = nil
        await loadIfNeeded()
    }
}
