import Foundation
import os.log

nonisolated private let rosterLog = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "AagedalPhotoAgent",
    category: "RosterStore"
)

extension Notification.Name {
    /// Posted whenever the Teams library changes (local edit or remote sync).
    static let teamsLibraryDidChange = Notification.Name("teamsLibraryDidChange")
}

nonisolated struct TeamTombstone: Codable, Sendable {
    let id: UUID
    let deletedAt: Date
}

nonisolated struct RosterLibrarySnapshot: Sendable {
    let requestID: UUID
    let teams: [Team]
    let inspectedEntryCount: Int
    /// Cleanup can durably remove expired tombstones, corrupt filenames, or records shadowed
    /// by tombstones even when cancellation prevents publication of the final snapshot.
    let cleanupCommitURLs: [URL]
}

nonisolated enum RosterLibraryLoadResult: Sendable {
    case loaded(RosterLibrarySnapshot)
    case failed(requestID: UUID)
    case cancelledBeforeAccess(requestID: UUID)
    case cancelledAfterPrefix(
        requestID: UUID,
        inspectedEntryCount: Int,
        cleanupCommitURLs: [URL]
    )
}

nonisolated struct RosterLibraryUpsertCommit: Sendable {
    let requestID: UUID
    let team: Team
    let recordURL: URL
    let cancellationRequestedAfterCommit: Bool
}

nonisolated enum RosterLibraryUpsertResult: Sendable {
    case committed(RosterLibraryUpsertCommit)
    case cancelledBeforeCommit(requestID: UUID)
}

nonisolated struct RosterLibraryDeleteCommit: Sendable {
    let requestID: UUID
    let teamID: UUID
    let markerURL: URL
    let cancellationRequestedAfterCommit: Bool
}

nonisolated enum RosterLibraryDeleteResult: Sendable {
    case committed(RosterLibraryDeleteCommit)
    case cancelledBeforeCommit(requestID: UUID, teamID: UUID)
}

nonisolated struct RosterLibraryFileAccess: @unchecked Sendable {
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

    static let system = RosterLibraryFileAccess(
        ensureDirectory: { try CloudCoordinatedIO.ensureDirectory($0) },
        contentsOfDirectory: { try CloudCoordinatedIO.contentsOfDirectory(at: $0) },
        readData: { try CloudCoordinatedIO.readData(at: $0) },
        writeData: { try CloudCoordinatedIO.writeData($0, to: $1) },
        removeItem: { try CloudCoordinatedIO.removeItem(at: $0) },
        itemExists: { CloudCoordinatedIO.itemExists(at: $0) }
    )
}

/// A captured conflict handle is consumed only by the persistence actor after a durable write.
nonisolated struct RosterLibraryConflictVersion: Sendable {
    let url: URL
    let resolve: @Sendable () throws -> Void
}

nonisolated struct RosterLibraryConflictAccess: Sendable {
    let versions: @Sendable (URL) -> [RosterLibraryConflictVersion]
    let readVersion: @Sendable (URL) throws -> Data

    static let system = RosterLibraryConflictAccess(
        versions: { url in
            (NSFileVersion.unresolvedConflictVersionsOfItem(at: url) ?? []).map { version in
                let handle = RosterLibrarySystemConflict(version: version)
                return RosterLibraryConflictVersion(url: version.url) {
                    try handle.resolve()
                }
            }
        },
        readVersion: { try Data(contentsOf: $0) }
    )
}

/// Foundation version handles remain inside the persistence actor's serial transaction.
nonisolated private final class RosterLibrarySystemConflict: @unchecked Sendable {
    let version: NSFileVersion
    init(version: NSFileVersion) { self.version = version }
    func resolve() throws {
        version.isResolved = true
        try version.remove()
    }
}

/// Owns every coordinated Teams-library filesystem operation. Its immutable results are the
/// only values published by ``RosterStore`` on MainActor. Foundation coordination is not
/// preemptible, so each mutation result records whether cancellation arrived after durability.
actor RosterLibraryPersistenceService {
    static let shared = RosterLibraryPersistenceService()

    /// Coordinated reads, writes, and conflict handling can block. Keep the caller's task on a
    /// retained Dispatch executor, preserving task locals, cancellation, and transaction ordering
    /// without occupying Swift's cooperative pool.
    nonisolated let filesystemQueue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        filesystemQueue.asUnownedSerialExecutor()
    }

    private let access: RosterLibraryFileAccess
    private let conflictAccess: RosterLibraryConflictAccess
    private let deletionIO: DurableDeletionIO?
    private let now: @Sendable () -> Date

    private static let tombstoneRetention: TimeInterval = 30 * 24 * 60 * 60

    init(
        access: RosterLibraryFileAccess = .system,
        conflictAccess: RosterLibraryConflictAccess = .system,
        deletionIO: DurableDeletionIO? = nil,
        now: @escaping @Sendable () -> Date = Date.init,
        filesystemQueue: DispatchSerialQueue = DispatchSerialQueue(
            label: "com.aagedal.photo-agent.roster.persistence", qos: .utility
        )
    ) {
        self.filesystemQueue = filesystemQueue
        self.access = access
        self.conflictAccess = conflictAccess
        self.deletionIO = deletionIO
        self.now = now
    }

    func load(from rootDirectory: URL, requestID: UUID) -> RosterLibraryLoadResult {
        guard !Task.isCancelled else {
            return .cancelledBeforeAccess(requestID: requestID)
        }

        let directory = teamsDirectory(in: rootDirectory)
        do {
            try access.ensureDirectory(rootDirectory)
            try access.ensureDirectory(directory)
        } catch {
            rosterLog.error("Failed to prepare Teams library: \(error.localizedDescription, privacy: .private)")
            return .failed(requestID: requestID)
        }
        guard !Task.isCancelled else {
            return .cancelledAfterPrefix(
                requestID: requestID,
                inspectedEntryCount: 0,
                cleanupCommitURLs: []
            )
        }

        let entries: [URL]
        do {
            entries = try access.contentsOfDirectory(directory)
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
        } catch {
            rosterLog.error("Failed to enumerate Teams library: \(error.localizedDescription, privacy: .private)")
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
                  let tombstone = try? decoder.decode(TeamTombstone.self, from: data) else {
                if let id = teamID(fromFileURL: url) {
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

        var loaded: [Team] = []
        for url in entries where url.pathExtension == "json" {
            guard !Task.isCancelled else {
                return .cancelledAfterPrefix(
                    requestID: requestID,
                    inspectedEntryCount: inspected,
                    cleanupCommitURLs: cleanupCommits
                )
            }
            inspected += 1
            guard let id = teamID(fromFileURL: url) else { continue }
            if tombstoned.contains(id) {
                if removeIfPresent(url) { cleanupCommits.append(url) }
                continue
            }
            if let team = loadTeamFile(at: url, cleanupCommits: &cleanupCommits) {
                loaded.append(team)
            }
        }

        guard !Task.isCancelled else {
            return .cancelledAfterPrefix(
                requestID: requestID,
                inspectedEntryCount: inspected,
                cleanupCommitURLs: cleanupCommits
            )
        }
        loaded.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return .loaded(RosterLibrarySnapshot(
            requestID: requestID,
            teams: loaded,
            inspectedEntryCount: inspected,
            cleanupCommitURLs: cleanupCommits
        ))
    }

    func upsert(
        _ team: Team,
        in rootDirectory: URL,
        requestID: UUID
    ) throws -> RosterLibraryUpsertResult {
        guard !Task.isCancelled else {
            return .cancelledBeforeCommit(requestID: requestID)
        }
        let directory = teamsDirectory(in: rootDirectory)
        try access.ensureDirectory(rootDirectory)
        try access.ensureDirectory(directory)
        guard !Task.isCancelled else {
            return .cancelledBeforeCommit(requestID: requestID)
        }

        // A team ID that already has a `.deleted` tombstone on disk (or an undownloaded
        // iCloud tombstone placeholder) would be purged on the next reload or by an iCloud
        // peer still holding the tombstone. Mint a fresh UUID so re-imported teams survive
        // safely across both local and iCloud libraries without racing tombstones.
        var persistedTeam = team
        if access.itemExists(tombstoneURL(for: team.id, in: directory)) {
            persistedTeam = Team(
                id: UUID(),
                name: team.name,
                primaryColor: team.primaryColor,
                secondaryColor: team.secondaryColor,
                goalkeeperColor: team.goalkeeperColor,
                sport: team.sport,
                category: team.category,
                taggingKey: team.effectiveTaggingKey,
                roster: team.roster,
                staff: team.staff,
                emblem: team.emblem,
                createdAt: team.createdAt,
                updatedAt: team.updatedAt
            )
        }

        let recordURL = teamFileURL(for: persistedTeam.id, in: directory)
        try writeTeam(persistedTeam, to: recordURL)
        return .committed(RosterLibraryUpsertCommit(
            requestID: requestID,
            team: persistedTeam,
            recordURL: recordURL,
            cancellationRequestedAfterCommit: Task.isCancelled
        ))
    }

    /// New imports never overwrite an existing team or resurrect a tombstone. The coordinated
    /// missing-only write also treats undownloaded iCloud placeholders as existing records.
    func createReviewedTeam(_ team: Team, in rootDirectory: URL, requestID: UUID,
                            validate: @Sendable () throws -> Void) throws -> RosterLibraryUpsertCommit {
        try Task.checkCancellation()
        let directory = teamsDirectory(in: rootDirectory)
        try CloudCoordinatedIO.ensureDirectory(directory)
        guard !CloudCoordinatedIO.itemExists(at: tombstoneURL(for: team.id, in: directory)) else {
            throw MCPTeamLibrary.Failure.teamAlreadyExists
        }
        let record = teamFileURL(for: team.id, in: directory)
        let data = try JSONEncoder().encode(team)
        let text = String(decoding: data, as: UTF8.self)
        let written = try CloudCoordinatedIO.writeTextIfMissing(text, to: record) {
            try Task.checkCancellation()
            try validate()
            guard !CloudCoordinatedIO.itemExists(at: self.tombstoneURL(for: team.id, in: directory)) else {
                throw MCPTeamLibrary.Failure.teamAlreadyExists
            }
        }
        if !written {
            let saved = try JSONDecoder().decode(Team.self, from: CloudCoordinatedIO.readData(at: record))
            // A retry after a committed write may finish its receipt, but never replace a record.
            guard saved.id == team.id, saved.name == team.name, saved.sport == team.sport,
                  saved.effectiveTaggingKey == team.effectiveTaggingKey,
                  saved.primaryColor == team.primaryColor, saved.secondaryColor == team.secondaryColor,
                  saved.goalkeeperColor == team.goalkeeperColor, saved.roster == team.roster,
                  saved.effectiveStaff == team.effectiveStaff else {
                throw MCPTeamLibrary.Failure.teamAlreadyExists
            }
        }
        return RosterLibraryUpsertCommit(requestID: requestID, team: team, recordURL: record,
                                        cancellationRequestedAfterCommit: Task.isCancelled)
    }

    /// Updates an existing team record during reviewed MCP update acceptance, preserving
    /// any local `knownPersonID` face links on the current stored team.
    func updateReviewedTeam(_ updatedTeam: Team, changesStaff: Bool = false, changesCategory: Bool = true,
                            changesEmblem: Bool = true, in rootDirectory: URL, requestID: UUID,
                            validate: @Sendable () throws -> Void) throws -> RosterLibraryUpsertCommit {
        try Task.checkCancellation()
        let directory = teamsDirectory(in: rootDirectory)
        try CloudCoordinatedIO.ensureDirectory(directory)
        guard !CloudCoordinatedIO.itemExists(at: tombstoneURL(for: updatedTeam.id, in: directory)) else {
            throw MCPTeamLibrary.Failure.teamNotFound
        }
        let record = teamFileURL(for: updatedTeam.id, in: directory)
        guard CloudCoordinatedIO.itemExists(at: record) else {
            throw MCPTeamLibrary.Failure.teamNotFound
        }
        try validate()
        let existing = try JSONDecoder().decode(Team.self, from: CloudCoordinatedIO.readData(at: record))
        guard existing.id == updatedTeam.id else {
            throw MCPTeamLibrary.Failure.teamNotFound
        }
        let mergedRoster = Team.preservingFaceLinks(in: updatedTeam.roster, from: existing.roster)
        let merged = Team(
            id: existing.id,
            name: updatedTeam.name,
            primaryColor: updatedTeam.primaryColor,
            secondaryColor: updatedTeam.secondaryColor,
            goalkeeperColor: updatedTeam.goalkeeperColor,
            sport: updatedTeam.sport ?? existing.sport,
            // Like staff: keep a category or emblem set while the proposal waited, unless it changes them.
            category: changesCategory ? updatedTeam.category : existing.category,
            taggingKey: updatedTeam.effectiveTaggingKey ?? existing.effectiveTaggingKey,
            roster: mergedRoster,
            // Unless the proposal changes staff, keep anyone added while it was waiting.
            staff: changesStaff ? updatedTeam.staff : existing.staff,
            emblem: changesEmblem ? updatedTeam.emblem : existing.emblem,
            createdAt: existing.createdAt,
            updatedAt: now()
        )
        try validate()
        try writeTeam(merged, to: record)
        return RosterLibraryUpsertCommit(requestID: requestID, team: merged, recordURL: record,
                                        cancellationRequestedAfterCommit: Task.isCancelled)
    }

    func delete(
        teamID: UUID,
        in rootDirectory: URL,
        requestID: UUID,
        io overrideIO: DurableDeletionIO? = nil
    ) throws -> RosterLibraryDeleteResult {
        guard !Task.isCancelled else {
            return .cancelledBeforeCommit(requestID: requestID, teamID: teamID)
        }
        let directory = teamsDirectory(in: rootDirectory)
        try access.ensureDirectory(rootDirectory)
        try access.ensureDirectory(directory)
        guard !Task.isCancelled else {
            return .cancelledBeforeCommit(requestID: requestID, teamID: teamID)
        }

        let marker = TeamTombstone(id: teamID, deletedAt: now())
        let markerURL = tombstoneURL(for: teamID, in: directory)
        let recordURL = teamFileURL(for: teamID, in: directory)
        try DurableDeletionTransaction.execute(
            marker: marker,
            markerURL: markerURL,
            recordURL: recordURL,
            markerMatches: { $0.id == teamID },
            io: overrideIO ?? deletionIO ?? .live
        )
        return .committed(RosterLibraryDeleteCommit(
            requestID: requestID,
            teamID: teamID,
            markerURL: markerURL,
            cancellationRequestedAfterCommit: Task.isCancelled
        ))
    }

    private func teamsDirectory(in rootDirectory: URL) -> URL {
        rootDirectory.appendingPathComponent("teams", isDirectory: true)
    }

    private func teamFileURL(for id: UUID, in directory: URL) -> URL {
        directory.appendingPathComponent("\(id.uuidString).json")
    }

    private func tombstoneURL(for id: UUID, in directory: URL) -> URL {
        directory.appendingPathComponent("\(id.uuidString).deleted")
    }

    private func teamID(fromFileURL url: URL) -> UUID? {
        UUID(uuidString: url.deletingPathExtension().lastPathComponent)
    }

    private func removeIfPresent(_ url: URL) -> Bool {
        do {
            try access.removeItem(url)
            return true
        } catch {
            rosterLog.error("Failed to clean Teams item \(url.lastPathComponent, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)")
            return false
        }
    }

    private func loadTeamFile(at url: URL, cleanupCommits: inout [URL]) -> Team? {
        if let resolved = resolveConflicts(at: url, cleanupCommits: &cleanupCommits) {
            return resolved
        }
        do {
            let data = try access.readData(url)
            let team = try JSONDecoder().decode(Team.self, from: data)
            guard team.id == teamID(fromFileURL: url) else { return nil }
            return team
        } catch {
            rosterLog.error("Failed to load team file \(url.lastPathComponent, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)")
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
            rosterLog.error("Failed to back up corrupt team file: \(error.localizedDescription, privacy: .private)")
        }
    }

    private func writeTeam(_ team: Team, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try access.writeData(try encoder.encode(team), url)
    }

    /// Conflict versions are inspected and rewritten on this actor, never by the UI owner.
    private func resolveConflicts(at url: URL, cleanupCommits: inout [URL]) -> Team? {
        let conflicts = conflictAccess.versions(url)
        guard !conflicts.isEmpty, let expectedID = teamID(fromFileURL: url) else { return nil }
        let decoder = JSONDecoder()
        var records: [Team] = []
        do {
            let current = try decoder.decode(Team.self, from: access.readData(url))
            guard current.id == expectedID else { return nil }
            records.append(current)
            for version in conflicts {
                let team = try decoder.decode(Team.self, from: conflictAccess.readVersion(version.url))
                guard team.id == expectedID else { return nil }
                records.append(team)
            }
        } catch {
            // An unreadable version may contain the newest roster. Preserve every input for retry.
            rosterLog.error("Preserving unreadable Teams conflicts: \(error.localizedDescription, privacy: .private)")
            return nil
        }
        guard let merged = records.max(by: { $0.updatedAt < $1.updatedAt }) else { return nil }
        guard !Task.isCancelled else { return nil }
        do {
            try writeTeam(merged, to: url)
            cleanupCommits.append(url)
        } catch {
            rosterLog.error("Failed to write merged team: \(error.localizedDescription, privacy: .private)")
            return nil
        }
        do {
            // Only captured versions may be removed; newly arriving conflicts remain for another load.
            for version in conflicts { try version.resolve() }
        } catch {
            rosterLog.error("Failed to resolve Teams conflicts: \(error.localizedDescription, privacy: .private)")
        }
        return merged
    }
}

/// Distributed notifications carry no roster content or paths; reload through the normal store.
nonisolated private final class TeamCreationObserver: @unchecked Sendable {
    let token: NSObjectProtocol
    init(onChange: @escaping @Sendable () -> Void) {
        token = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(MCPTeamLibrary.didCreateNotification), object: nil, queue: .main
        ) { _ in onChange() }
    }
    deinit { DistributedNotificationCenter.default().removeObserver(token) }
}

/// Global, optionally iCloud-synced library of teams (name, kit colour, roster).
///
/// The observable object owns only UI-facing state and request identity. Directory scans,
/// coordinated reads/writes, tombstone cleanup, and conflict resolution are serialized by
/// ``RosterLibraryPersistenceService`` away from MainActor.
@MainActor
@Observable
final class RosterStore {

    static let shared = RosterStore()

    private(set) var teams: [Team] = []
    private var reviewedImportCount = 0
    var isImportingReviewedTeam: Bool { reviewedImportCount > 0 }

    @ObservationIgnored static var storageOverrideURL: URL?
    @ObservationIgnored static var deletionIO = DurableDeletionIO.live

    @ObservationIgnored private var automationObserver: TeamCreationObserver?
    @ObservationIgnored private var didLoad = false
    @ObservationIgnored private var cachedDirectory: URL?
    @ObservationIgnored private var recentLocalWrites: [String: Date] = [:]
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var loadRequestID = UUID()
    @ObservationIgnored private var storageGeneration = UUID()
    @ObservationIgnored private let persistence: RosterLibraryPersistenceService
    @ObservationIgnored private let injectedStorageRoot: URL?
    @ObservationIgnored private let injectedDeletionIO: DurableDeletionIO?

    private static let selfWriteWindow: TimeInterval = 10
    private static let selfWriteTolerance: TimeInterval = 3

    init(
        persistence: RosterLibraryPersistenceService = .shared,
        storageRoot: URL? = nil,
        deletionIO: DurableDeletionIO? = nil
    ) {
        self.persistence = persistence
        injectedStorageRoot = storageRoot
        injectedDeletionIO = deletionIO
        if storageRoot == nil {
            automationObserver = TeamCreationObserver { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, !AppDefaults.store.bool(forKey: UserDefaultsKeys.teamsICloudEnabled) else { return }
                    await self.refreshFromDisk()
                }
            }
        }
    }

    nonisolated static var localTeamsDirectory: URL {
        AppPaths.applicationSupport.appendingPathComponent("Teams", isDirectory: true)
    }

    private var teamsRootDirectory: URL {
        if let cachedDirectory { return cachedDirectory }
        let url: URL
        if let injectedStorageRoot {
            url = injectedStorageRoot
        } else if let override = Self.storageOverrideURL {
            url = override
        } else if AppDefaults.store.bool(forKey: UserDefaultsKeys.teamsICloudEnabled),
                  let cloud = AppPaths.iCloudTeamsURL {
            url = cloud
        } else {
            url = Self.localTeamsDirectory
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

    /// Reloads the library from disk without clearing in-memory teams while reading.
    /// Falls back to a full storage-change reload if `resolvedStorageURL` differs from the active root.
    func refreshFromDisk(resolvedStorageURL: URL? = nil) async {
        if let resolvedStorageURL,
           resolvedStorageURL.standardizedFileURL != teamsRootDirectory.standardizedFileURL {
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
        teams = []
    }

    func loadIfNeeded() async {
        if didLoad { return }
        if let loadTask {
            await loadTask.value
            return
        }

        let requestID = UUID()
        loadRequestID = requestID
        let root = teamsRootDirectory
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
                self.teams = snapshot.teams
                self.didLoad = true
                NotificationCenter.default.post(name: .teamsLibraryDidChange, object: nil)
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
    func allTeams() -> [Team] {
        scheduleLoadIfNeeded()
        return teams
    }

    func team(byID id: UUID) -> Team? {
        scheduleLoadIfNeeded()
        return teams.first { $0.id == id }
    }

    private func sortAndNotify() {
        teams.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        NotificationCenter.default.post(name: .teamsLibraryDidChange, object: nil)
    }

    /// Insert a new team or overwrite an existing one with the same id.
    func upsert(_ team: Team) async throws {
        let generation = storageGeneration
        await loadIfNeeded()
        guard storageGeneration == generation else { return }
        var updated = team
        updated.updatedAt = Date()
        let result = try await persistence.upsert(
            updated,
            in: teamsRootDirectory,
            requestID: UUID()
        )
        guard case .committed(let commit) = result else { return }
        stampLocalWrite(commit.recordURL)
        guard storageGeneration == generation else { return }
        if let index = teams.firstIndex(where: { $0.id == commit.team.id || $0.id == updated.id }) {
            teams[index] = commit.team
        } else {
            teams.append(commit.team)
        }
        sortAndNotify()
    }

    /// The UI captures the selected destination before displaying confirmation. Refuse a route
    /// change instead of quietly putting the reviewed roster into a different library.
    func importReviewedTeam(_ team: Team, destination: URL, cloudEnabled: Bool,
                            authorizationStore: MCPAuthorizationStore = MCPAuthorizationStore()) async throws {
        reviewedImportCount += 1
        defer { reviewedImportCount -= 1 }
        let generation = storageGeneration
        let configuration = try authorizationStore.load()
        guard configuration.isEnabled, configuration.allowsTeamCreation == true else {
            throw MCPTeamLibrary.Failure.teamCreationDisabled
        }
        await loadIfNeeded()
        guard storageGeneration == generation,
              injectedStorageRoot != nil || (AppDefaults.store.bool(forKey: UserDefaultsKeys.teamsICloudEnabled) == cloudEnabled
                  && !ICloudSyncCoordinator.shared.isTeamsRouting),
              teamsRootDirectory.standardizedFileURL == destination.standardizedFileURL,
              try authorizationStore.load() == configuration else {
            throw MCPTeamLibrary.Failure.storageUnavailable
        }
        let usesInjectedStorage = injectedStorageRoot != nil
        let commit = try await persistence.createReviewedTeam(team, in: destination, requestID: UUID()) {
            guard try authorizationStore.load() == configuration else { throw MCPTeamLibrary.Failure.teamCreationDisabled }
            guard usesInjectedStorage || AppDefaults.store.bool(forKey: UserDefaultsKeys.teamsICloudEnabled) == cloudEnabled else {
                throw MCPTeamLibrary.Failure.storageUnavailable
            }
        }
        stampLocalWrite(commit.recordURL)
        if storageGeneration == generation {
            if !teams.contains(where: { $0.id == team.id }) { teams.append(commit.team) }
            sortAndNotify()
        }
    }

    /// Insert or update multiple teams in sequence, publishing a single library update at the end.
    /// Returns the persisted teams (whose IDs may be newly minted if an incoming ID had a tombstone).
    @discardableResult
    func upsertBatch(_ teamsToSave: [Team]) async throws -> [Team] {
        guard !teamsToSave.isEmpty else { return [] }
        let generation = storageGeneration
        await loadIfNeeded()
        guard storageGeneration == generation else { return [] }
        let root = teamsRootDirectory
        var committed: [Team] = []
        defer {
            if storageGeneration == generation, !committed.isEmpty {
                for team in committed {
                    if let index = teams.firstIndex(where: { $0.id == team.id }) {
                        teams[index] = team
                    } else {
                        teams.append(team)
                    }
                }
                sortAndNotify()
            }
        }
        for team in teamsToSave {
            guard storageGeneration == generation else { break }
            var updated = team
            updated.updatedAt = Date()
            let result = try await persistence.upsert(
                updated,
                in: root,
                requestID: UUID()
            )
            if case .committed(let commit) = result {
                stampLocalWrite(commit.recordURL)
                committed.append(commit.team)
            }
        }
        return committed
    }

    /// Applies a reviewed MCP update to an existing team, preserving its face links.
    func applyReviewedTeamUpdate(_ team: Team, changesStaff: Bool = false, changesCategory: Bool = true,
                                 changesEmblem: Bool = true, destination: URL, cloudEnabled: Bool,
                                 authorizationStore: MCPAuthorizationStore = MCPAuthorizationStore()) async throws {
        reviewedImportCount += 1
        defer { reviewedImportCount -= 1 }
        let generation = storageGeneration
        let configuration = try authorizationStore.load()
        guard configuration.isEnabled, configuration.allowsTeamCreation == true else {
            throw MCPTeamLibrary.Failure.teamCreationDisabled
        }
        await loadIfNeeded()
        guard storageGeneration == generation,
              injectedStorageRoot != nil || (AppDefaults.store.bool(forKey: UserDefaultsKeys.teamsICloudEnabled) == cloudEnabled
                  && !ICloudSyncCoordinator.shared.isTeamsRouting),
              teamsRootDirectory.standardizedFileURL == destination.standardizedFileURL,
              try authorizationStore.load() == configuration else {
            throw MCPTeamLibrary.Failure.storageUnavailable
        }
        let usesInjectedStorage = injectedStorageRoot != nil
        let commit = try await persistence.updateReviewedTeam(team, changesStaff: changesStaff, changesCategory: changesCategory,
                                                               changesEmblem: changesEmblem, in: destination, requestID: UUID()) {
            guard try authorizationStore.load() == configuration else { throw MCPTeamLibrary.Failure.teamCreationDisabled }
            guard usesInjectedStorage || AppDefaults.store.bool(forKey: UserDefaultsKeys.teamsICloudEnabled) == cloudEnabled else {
                throw MCPTeamLibrary.Failure.storageUnavailable
            }
        }
        stampLocalWrite(commit.recordURL)
        if storageGeneration == generation {
            if let index = teams.firstIndex(where: { $0.id == commit.team.id }) {
                teams[index] = commit.team
            } else {
                teams.append(commit.team)
            }
            sortAndNotify()
        }
    }

    func delete(id: UUID) async throws {
        let generation = storageGeneration
        await loadIfNeeded()
        guard storageGeneration == generation else { return }
        let result = try await persistence.delete(
            teamID: id,
            in: teamsRootDirectory,
            requestID: UUID(),
            io: injectedDeletionIO ?? Self.deletionIO
        )
        guard case .committed(let commit) = result else { return }
        stampLocalWrite(commit.markerURL)
        guard storageGeneration == generation else { return }
        teams.removeAll { $0.id == id }
        NotificationCenter.default.post(name: .teamsLibraryDidChange, object: nil)
    }

    func linkKnownPerson(
        _ knownPersonID: UUID,
        toPlayerNumber number: Int,
        teamID: UUID
    ) async throws {
        let generation = storageGeneration
        await loadIfNeeded()
        guard storageGeneration == generation else { return }
        guard var team = teams.first(where: { $0.id == teamID }),
              let playerIndex = team.roster.firstIndex(where: { $0.number == number }) else { return }
        team.roster[playerIndex].knownPersonID = knownPersonID
        try await upsert(team)
    }

    /// Remote notifications are filtered on MainActor, then collapsed into one complete actor-owned
    /// snapshot. This avoids publishing a mixture of old and newly coordinated record reads.
    func applyRemoteChanges(_ changes: [(url: URL, contentChangeDate: Date?)]) async {
        guard let cachedDirectory else { return }
        let directory = cachedDirectory.appendingPathComponent("teams", isDirectory: true)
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
