import Foundation
import Observation
import os.log

nonisolated private let missionPlanLog = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "AagedalPhotoAgent",
    category: "MissionPlanStore"
)

extension Notification.Name {
    static let missionPlansDidChange = Notification.Name("missionPlansDidChange")
    static let folderMissionContextDidChange = Notification.Name("folderMissionContextDidChange")
}

// MARK: - Persistence Document

nonisolated private struct MissionPlanLibraryDocument: Codable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var missions: [PlannedMission]
    var quickPresets: [QuickMissionPreset]?

    init(missions: [PlannedMission], quickPresets: [QuickMissionPreset]? = nil) {
        self.schemaVersion = Self.currentSchemaVersion
        self.missions = missions
        self.quickPresets = quickPresets
    }
}

// MARK: - Off-MainActor Mission Library Persistence Actor

nonisolated enum MissionPlanLoadResult: Sendable {
    case loaded([PlannedMission], [QuickMissionPreset]?)
    case missing
    case failed(String)
}

actor MissionPlanPersistenceService {
    static let shared = MissionPlanPersistenceService()

    nonisolated let filesystemQueue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        filesystemQueue.asUnownedSerialExecutor()
    }

    init(
        filesystemQueue: DispatchSerialQueue = DispatchSerialQueue(
            label: "com.aagedal.photo-agent.mission-plans.persistence",
            qos: .utility
        )
    ) {
        self.filesystemQueue = filesystemQueue
    }

    nonisolated static var defaultStorageURL: URL {
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("AagedalPhotoAgent", isDirectory: true)
            .appendingPathComponent("mission_plans.json")
    }

    /// Acquires the cross-process folder flock shared with `MCPPlanningLibrary`, retrying briefly
    /// on transient contention and failing closed rather than clobbering `mission_plans.json`.
    private func acquireFolderReservation(at directory: URL) throws -> MCPProcessReservationLease {
        let maxAttempts = 20
        for attempt in 0..<maxAttempts {
            do {
                return try MCPProcessReservation.acquireFolder(directory)
            } catch let error as MCPProcessReservationError where error == .busy && attempt + 1 < maxAttempts {
                Thread.sleep(forTimeInterval: 0.015)
            }
        }
        return try MCPProcessReservation.acquireFolder(directory)
    }

    func load(from url: URL) -> MissionPlanLoadResult {
        let directory = url.deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .missing
        }
        let reservation: MCPProcessReservationLease
        do {
            reservation = try acquireFolderReservation(at: directory)
        } catch {
            missionPlanLog.error("Failed to reserve mission plans for read: \(error.localizedDescription, privacy: .private)")
            return .failed(error.localizedDescription)
        }
        defer { reservation.release() }
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .missing
        }
        do {
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let doc = try decoder.decode(MissionPlanLibraryDocument.self, from: data)
            return .loaded(doc.missions.sorted { $0.startDate < $1.startDate }, doc.quickPresets)
        } catch {
            missionPlanLog.error("Failed to decode mission plans: \(error.localizedDescription, privacy: .private)")
            return .failed(error.localizedDescription)
        }
    }

    func save(
        _ missions: [PlannedMission],
        quickPresets: [QuickMissionPreset]? = nil,
        to url: URL,
        backupUnreadableExistingFile: Bool = false
    ) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let reservation = try acquireFolderReservation(at: directory)
        defer { reservation.release() }
        if backupUnreadableExistingFile, FileManager.default.fileExists(atPath: url.path) {
            let stamp = Int(Date().timeIntervalSince1970)
            let base = url.deletingPathExtension().lastPathComponent
            let ext = url.pathExtension
            let backupName = ext.isEmpty
                ? "\(base).corrupt-\(stamp)"
                : "\(base).corrupt-\(stamp).\(ext)"
            let backupURL = directory.appendingPathComponent(backupName)
            try? FileManager.default.copyItem(at: url, to: backupURL)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(MissionPlanLibraryDocument(missions: missions, quickPresets: quickPresets))
        try data.write(to: url, options: .atomic)
    }
}

/// Distributed notifications carry no mission content or paths; reload through the normal store.
nonisolated private final class MissionPlanExternalChangeObserver: @unchecked Sendable {
    let token: NSObjectProtocol
    init(onChange: @escaping @Sendable () -> Void) {
        token = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(MCPPlanningLibrary.didChangeNotification),
            object: nil,
            queue: .main
        ) { _ in onChange() }
    }
    deinit { DistributedNotificationCenter.default().removeObserver(token) }
}

// MARK: - MainActor Observable Mission Plan Store

@MainActor
@Observable
final class MissionPlanStore {
    static let shared = MissionPlanStore()

    private(set) var missions: [PlannedMission] = []
    private(set) var quickPresets: [QuickMissionPreset] = QuickMissionPreset.defaults
    private(set) var isLoaded = false
    private(set) var lastLoadError: String?
    private(set) var lastSaveError: String?

    private let storageURL: URL
    private let persistence: MissionPlanPersistenceService
    @ObservationIgnored private var externalChangeObserver: MissionPlanExternalChangeObserver?
    private var loadTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?
    private var linkedFolderSyncTasks: [UUID: Task<Void, Never>] = [:]
    private var sidecarRemovalTasks: [UUID: Task<Void, Never>] = [:]
    private var pendingUpsertsBeforeLoad: [UUID: PlannedMission] = [:]
    private var pendingDeletedIDsBeforeLoad: Set<UUID> = []
    private var pendingQuickPresetUpsertsBeforeLoad: [UUID: QuickMissionPreset] = [:]
    private var pendingQuickPresetUpsertOrderBeforeLoad: [UUID] = []
    private var pendingQuickPresetDeletedIDsBeforeLoad: Set<UUID> = []
    private var didResetQuickPresetsBeforeLoad = false
    private var needsCorruptBackupBeforeNextSave = false

    init(
        storageURL: URL = MissionPlanPersistenceService.defaultStorageURL,
        persistence: MissionPlanPersistenceService = .shared,
        observeExternalChanges: Bool = true
    ) {
        self.storageURL = storageURL
        self.persistence = persistence
        if observeExternalChanges && storageURL == MissionPlanPersistenceService.defaultStorageURL {
            externalChangeObserver = MissionPlanExternalChangeObserver { [weak self] in
                Task { @MainActor [weak self] in
                    await self?.reloadFromExternalChange()
                }
            }
        }
    }

    func loadIfNeeded() async {
        guard !isLoaded else { return }
        if let loadTask {
            await loadTask.value
            return
        }
        let task = Task { @MainActor in
            let result = await persistence.load(from: storageURL)
            switch result {
            case .loaded(let loaded, let loadedPresets):
                // Merge disk state with any mutations made before initial load finished so
                // early edits neither discard persisted missions nor get overwritten by disk.
                var mergedByID: [UUID: PlannedMission] = [:]
                for mission in loaded where !pendingDeletedIDsBeforeLoad.contains(mission.id) {
                    mergedByID[mission.id] = mission
                }
                for (id, localMission) in pendingUpsertsBeforeLoad {
                    mergedByID[id] = localMission
                }
                missions = mergedByID.values.sorted { $0.startDate < $1.startDate }
                if didResetQuickPresetsBeforeLoad {
                    quickPresets = Self.mergeQuickPresets(
                        base: QuickMissionPreset.defaults,
                        upserts: pendingQuickPresetUpsertsBeforeLoad,
                        upsertOrder: pendingQuickPresetUpsertOrderBeforeLoad,
                        deletedIDs: pendingQuickPresetDeletedIDsBeforeLoad
                    )
                } else if let loadedPresets {
                    quickPresets = Self.mergeQuickPresets(
                        base: loadedPresets,
                        upserts: pendingQuickPresetUpsertsBeforeLoad,
                        upsertOrder: pendingQuickPresetUpsertOrderBeforeLoad,
                        deletedIDs: pendingQuickPresetDeletedIDsBeforeLoad
                    )
                }
                lastLoadError = nil
                needsCorruptBackupBeforeNextSave = false
            case .missing:
                lastLoadError = nil
                needsCorruptBackupBeforeNextSave = false
            case .failed(let message):
                lastLoadError = message
                needsCorruptBackupBeforeNextSave = true
            }
            pendingUpsertsBeforeLoad.removeAll()
            pendingDeletedIDsBeforeLoad.removeAll()
            pendingQuickPresetUpsertsBeforeLoad.removeAll()
            pendingQuickPresetUpsertOrderBeforeLoad.removeAll()
            pendingQuickPresetDeletedIDsBeforeLoad.removeAll()
            didResetQuickPresetsBeforeLoad = false
            isLoaded = true
        }
        loadTask = task
        await task.value
        loadTask = nil
    }

    private static func mergeQuickPresets(
        base: [QuickMissionPreset],
        upserts: [UUID: QuickMissionPreset],
        upsertOrder: [UUID],
        deletedIDs: Set<UUID>
    ) -> [QuickMissionPreset] {
        var merged = base.filter { !deletedIDs.contains($0.id) }
        for id in upsertOrder {
            guard let localPreset = upserts[id] else { continue }
            if let idx = merged.firstIndex(where: { $0.id == id }) {
                merged[idx] = localPreset
            } else {
                merged.append(localPreset)
            }
        }
        return merged
    }

    func reload() async {
        await flushPendingSave()
        await reloadFromDisk()
    }

    /// Reloads after an out-of-process MCP mutation without flushing a stale local snapshot
    /// back over the freshly written disk file.
    private func reloadFromExternalChange() async {
        saveTask?.cancel()
        saveTask = nil
        await reloadFromDisk()
    }

    private func reloadFromDisk() async {
        let result = await persistence.load(from: storageURL)
        switch result {
        case .loaded(let loaded, let loadedPresets):
            missions = loaded
            quickPresets = loadedPresets ?? QuickMissionPreset.defaults
            lastLoadError = nil
            needsCorruptBackupBeforeNextSave = false
        case .missing:
            missions = []
            quickPresets = QuickMissionPreset.defaults
            lastLoadError = nil
            needsCorruptBackupBeforeNextSave = false
        case .failed(let message):
            lastLoadError = message
            needsCorruptBackupBeforeNextSave = true
        }
        pendingUpsertsBeforeLoad.removeAll()
        pendingDeletedIDsBeforeLoad.removeAll()
        pendingQuickPresetUpsertsBeforeLoad.removeAll()
        pendingQuickPresetUpsertOrderBeforeLoad.removeAll()
        pendingQuickPresetDeletedIDsBeforeLoad.removeAll()
        didResetQuickPresetsBeforeLoad = false
        isLoaded = true
    }

    func quickPreset(withID id: UUID) -> QuickMissionPreset? {
        quickPresets.first { $0.id == id }
    }

    func upsertQuickPreset(_ preset: QuickMissionPreset) {
        if !isLoaded {
            pendingQuickPresetDeletedIDsBeforeLoad.remove(preset.id)
            if pendingQuickPresetUpsertsBeforeLoad[preset.id] == nil {
                pendingQuickPresetUpsertOrderBeforeLoad.append(preset.id)
            }
            pendingQuickPresetUpsertsBeforeLoad[preset.id] = preset
        }
        if let idx = quickPresets.firstIndex(where: { $0.id == preset.id }) {
            quickPresets[idx] = preset
        } else {
            quickPresets.append(preset)
        }
        persistAsync()
    }

    func deleteQuickPreset(id: UUID) {
        let before = quickPresets.count
        quickPresets.removeAll { $0.id == id }
        if !isLoaded {
            pendingQuickPresetUpsertsBeforeLoad.removeValue(forKey: id)
            pendingQuickPresetUpsertOrderBeforeLoad.removeAll { $0 == id }
            pendingQuickPresetDeletedIDsBeforeLoad.insert(id)
        } else if quickPresets.count == before {
            return
        }
        persistAsync()
    }

    func resetQuickPresetsToDefaults() {
        quickPresets = QuickMissionPreset.defaults
        if !isLoaded {
            didResetQuickPresetsBeforeLoad = true
            pendingQuickPresetUpsertsBeforeLoad.removeAll()
            pendingQuickPresetUpsertOrderBeforeLoad.removeAll()
            pendingQuickPresetDeletedIDsBeforeLoad.removeAll()
        }
        persistAsync()
    }

    func mission(withID id: UUID) -> PlannedMission? {
        missions.first { $0.id == id }
    }

    @discardableResult
    func upsert(
        _ mission: PlannedMission,
        syncLinkedFolders: Bool = true,
        touchUpdatedAt: Bool = true,
        excludingSyncPath: String? = nil
    ) -> PlannedMission {
        var updated = mission
        if touchUpdatedAt {
            updated.updatedAt = Date()
        }
        if !isLoaded {
            pendingDeletedIDsBeforeLoad.remove(updated.id)
            pendingUpsertsBeforeLoad[updated.id] = updated
        }
        if let idx = missions.firstIndex(where: { $0.id == updated.id }) {
            missions[idx] = updated
        } else {
            missions.append(updated)
        }
        missions.sort { $0.startDate < $1.startDate }
        persistAsync()
        if syncLinkedFolders, !updated.linkedFolderPaths.isEmpty {
            scheduleLinkedFolderSync(for: updated, excludingPath: excludingSyncPath)
        }
        return updated
    }

    func delete(id: UUID) {
        let before = missions.count
        missions.removeAll { $0.id == id }
        linkedFolderSyncTasks[id]?.cancel()
        linkedFolderSyncTasks.removeValue(forKey: id)
        if !isLoaded {
            pendingUpsertsBeforeLoad.removeValue(forKey: id)
            pendingDeletedIDsBeforeLoad.insert(id)
        } else if missions.count == before {
            return
        }
        persistAsync()
    }

    func recordIngestedFolder(_ folderURL: URL, for missionID: UUID) {
        guard var mission = mission(withID: missionID) else { return }
        let standardized = folderURL.standardizedFileURL
        let path = standardized.path
        let bookmark = try? standardized.bookmarkData(
            options: .minimalBookmark,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        var changed = false
        if !mission.linkedFolderPaths.contains(path) {
            mission.linkedFolderPaths.append(path)
            changed = true
        }
        if let bookmark {
            var bookmarks = mission.linkedFolderBookmarks ?? [:]
            if bookmarks[path] != bookmark {
                bookmarks[path] = bookmark
                mission.linkedFolderBookmarks = bookmarks
                changed = true
            }
        }
        if changed {
            upsert(mission, syncLinkedFolders: false, touchUpdatedAt: false)
        }
    }

    func unlinkFolder(_ path: String, from missionID: UUID, removeFolderSidecar: Bool = false) {
        // Cancel any debounced sync for this mission so it cannot re-create the folder sidecar
        // after unlinking.
        linkedFolderSyncTasks[missionID]?.cancel()
        linkedFolderSyncTasks.removeValue(forKey: missionID)
        guard var mission = mission(withID: missionID) else { return }
        let standardizedPath = URL(fileURLWithPath: path).standardizedFileURL.path
        let bookmarkData = mission.linkedFolderBookmarks?[path]
            ?? mission.linkedFolderBookmarks?[standardizedPath]
            ?? mission.linkedFolderBookmarks?.first(where: {
                URL(fileURLWithPath: $0.key).standardizedFileURL.path == standardizedPath
            })?.value
        let resolved = Self.resolveLinkedFolder(path: path, bookmarkData: bookmarkData)
        let resolvedPath = resolved.url.standardizedFileURL.path

        mission.linkedFolderPaths.removeAll {
            let normalized = URL(fileURLWithPath: $0).standardizedFileURL.path
            return normalized == standardizedPath || normalized == resolvedPath
        }
        if var bookmarks = mission.linkedFolderBookmarks {
            for key in Array(bookmarks.keys) {
                let normalizedKey = URL(fileURLWithPath: key).standardizedFileURL.path
                if normalizedKey == standardizedPath || normalizedKey == resolvedPath {
                    bookmarks.removeValue(forKey: key)
                }
            }
            mission.linkedFolderBookmarks = bookmarks.isEmpty ? nil : bookmarks
        }
        upsert(mission, syncLinkedFolders: false, touchUpdatedAt: false)
        if removeFolderSidecar {
            var targets: [URL] = [resolved.url.standardizedFileURL]
            let fallbackURL = URL(fileURLWithPath: standardizedPath, isDirectory: true).standardizedFileURL
            if fallbackURL.path != resolvedPath {
                targets.append(fallbackURL)
            }
            let removalID = UUID()
            sidecarRemovalTasks[removalID] = Task { @MainActor [weak self] in
                defer { self?.sidecarRemovalTasks.removeValue(forKey: removalID) }
                for folderURL in targets {
                    try? await FolderMissionContextService.shared.remove(from: folderURL)
                    NotificationCenter.default.post(name: .folderMissionContextDidChange, object: folderURL)
                }
            }
        }
    }

    func relocateLinkedFolder(oldPath: String, to newURL: URL, for missionID: UUID) async throws {
        guard let mission = mission(withID: missionID) else { return }
        let standardizedOld = URL(fileURLWithPath: oldPath).standardizedFileURL.path
        let standardizedNew = newURL.standardizedFileURL
        let newPath = standardizedNew.path

        let context = mission.makeFolderContext()
        try await FolderMissionContextService.shared.save(context, to: standardizedNew)
        if let roster = mission.matchConfiguration?.makeMatchRoster(for: standardizedNew) {
            _ = try? await MatchRosterService.shared.save(roster, requestID: UUID())
        }

        // Re-fetch latest mission after the async save so concurrent edits are preserved.
        guard var latest = self.mission(withID: missionID) else { return }
        latest.linkedFolderPaths.removeAll {
            let normalized = URL(fileURLWithPath: $0).standardizedFileURL.path
            return normalized == standardizedOld || normalized == newPath
        }
        latest.linkedFolderPaths.append(newPath)
        var bookmarks = latest.linkedFolderBookmarks ?? [:]
        for key in Array(bookmarks.keys) {
            let normalizedKey = URL(fileURLWithPath: key).standardizedFileURL.path
            if normalizedKey == standardizedOld || normalizedKey == newPath {
                bookmarks.removeValue(forKey: key)
            }
        }
        if let bookmark = try? standardizedNew.bookmarkData(
            options: .minimalBookmark,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            bookmarks[newPath] = bookmark
        }
        latest.linkedFolderBookmarks = bookmarks.isEmpty ? nil : bookmarks
        upsert(latest, syncLinkedFolders: false, touchUpdatedAt: false)
        NotificationCenter.default.post(name: .folderMissionContextDidChange, object: standardizedNew)
    }

    /// Resolves a linked folder path (falling back to macOS bookmark resolution if the folder
    /// was renamed or moved on disk). Returns the resolved URL and whether it exists.
    nonisolated static func resolveLinkedFolder(path: String, bookmarkData: Data?) -> (url: URL, moved: Bool, exists: Bool) {
        let directURL = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: directURL.path, isDirectory: &isDir), isDir.boolValue {
            return (directURL, false, true)
        }
        if let bookmarkData {
            var stale = false
            if let resolved = try? URL(
                resolvingBookmarkData: bookmarkData,
                options: [.withoutUI, .withoutMounting],
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            ) {
                let standardized = resolved.standardizedFileURL
                if FileManager.default.fileExists(atPath: standardized.path, isDirectory: &isDir), isDir.boolValue {
                    return (standardized, standardized.path != directURL.path, true)
                }
            }
        }
        return (directURL, false, false)
    }

    /// Called when the browser opens a folder that has a hidden `mission_context.json`.
    /// Repairs moved/renamed folder paths in `MissionPlanStore` and reconciles newer Planning
    /// updates down into the folder sidecar without clobbering newer external folder edits.
    func reconcileOpenedFolder(_ folderURL: URL, loadedContext: FolderMissionContext) async -> FolderMissionContext {
        await loadIfNeeded()
        let standardized = folderURL.standardizedFileURL
        guard var mission = mission(withID: loadedContext.missionID) else {
            return loadedContext
        }

        // Self-heal moved/renamed folder links: drop only the old path whose bookmark resolves
        // to `currentPath` (preserving other linked folders on unmounted external drives), and
        // ensure the current path + fresh bookmark are recorded.
        let currentPath = standardized.path
        var pathsChanged = false
        if !mission.linkedFolderPaths.contains(currentPath) {
            let keptPaths = mission.linkedFolderPaths.filter { existingPath in
                guard existingPath != currentPath else { return false }
                let resolved = Self.resolveLinkedFolder(
                    path: existingPath,
                    bookmarkData: mission.linkedFolderBookmarks?[existingPath]
                )
                return !(resolved.exists && resolved.url.path == currentPath)
            }
            mission.linkedFolderPaths = keptPaths + [currentPath]
            pathsChanged = true
        }
        var bookmarks = mission.linkedFolderBookmarks ?? [:]
        let activePathSet = Set(mission.linkedFolderPaths)
        let beforePruneCount = bookmarks.count
        bookmarks = bookmarks.filter { activePathSet.contains($0.key) }
        if bookmarks.count != beforePruneCount {
            pathsChanged = true
        }
        if let bookmark = try? standardized.bookmarkData(
            options: .minimalBookmark,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            if bookmarks[currentPath] != bookmark {
                bookmarks[currentPath] = bookmark
                pathsChanged = true
            }
        }
        let normalizedBookmarks = bookmarks.isEmpty ? nil : bookmarks
        if mission.linkedFolderBookmarks != normalizedBookmarks {
            mission.linkedFolderBookmarks = normalizedBookmarks
            pathsChanged = true
        }
        if pathsChanged {
            upsert(mission, syncLinkedFolders: false, touchUpdatedAt: false)
        }

        // If Planning was updated more recently than the folder sidecar (compared at whole-second
        // precision matching `.iso8601` persistence) and content differs, propagate the newer
        // snapshot without clobbering genuinely newer external folder edits.
        let sidecarUpdatedAt = loadedContext.effectiveUpdatedAt
        let scheduleDiffers = loadedContext.scheduledStart.map { floor($0.timeIntervalSince1970) } != floor(mission.startDate.timeIntervalSince1970)
            || loadedContext.scheduledEnd.map { floor($0.timeIntervalSince1970) } != floor(mission.endDate.timeIntervalSince1970)
        let contentDiffers = mission.prioritizedPeople != loadedContext.prioritizedPeople
            || mission.eventID != loadedContext.eventID
            || mission.shootNotes != loadedContext.shootNotes
            || mission.displayTitle != loadedContext.missionTitle
            || scheduleDiffers
            || !MissionContact.hasSameContent(mission.nonEmptyContacts, loadedContext.effectiveContacts)
        let planningIsNewer = floor(mission.updatedAt.timeIntervalSince1970) > floor(sidecarUpdatedAt.timeIntervalSince1970)
        if contentDiffers, planningIsNewer {
            let refreshed = mission.makeFolderContext(linkedAt: loadedContext.linkedAt)
            if (try? await FolderMissionContextService.shared.save(refreshed, to: standardized)) != nil {
                return refreshed
            }
        }
        return loadedContext
    }

    /// Updates prioritized people directly from a photo folder tab: writes the folder's hidden
    /// `mission_context.json` immediately AND syncs back to the linked `PlannedMission` if present.
    @discardableResult
    func updateFolderPrioritizedPeople(
        for folderURL: URL,
        existingContext: FolderMissionContext?,
        folderTitleFallback: String,
        mutate: (inout [MissionPerson]) -> Void
    ) async -> FolderMissionContext? {
        await loadIfNeeded()
        let standardized = folderURL.standardizedFileURL
        var context = existingContext ?? FolderMissionContext(
            missionID: UUID(),
            missionTitle: folderTitleFallback,
            prioritizedPeople: [],
            linkedAt: Date(),
            updatedAt: Date()
        )
        mutate(&context.prioritizedPeople)
        let writeTimestamp = Date()
        context.updatedAt = writeTimestamp

        do {
            try await FolderMissionContextService.shared.save(context, to: standardized)
        } catch {
            missionPlanLog.error("Failed to save quick-edited mission context: \(error.localizedDescription, privacy: .private)")
            return nil
        }

        // Re-fetch latest mission after the async disk write so concurrent edits or deletions
        // are never overwritten or resurrected.
        if var latestMission = mission(withID: context.missionID) {
            latestMission.prioritizedPeople = context.prioritizedPeople
            latestMission.updatedAt = writeTimestamp
            upsert(
                latestMission,
                syncLinkedFolders: true,
                touchUpdatedAt: false,
                excludingSyncPath: standardized.path
            )
        }

        NotificationCenter.default.post(name: .folderMissionContextDidChange, object: standardized)
        return context
    }

    private func scheduleLinkedFolderSync(for mission: PlannedMission, excludingPath: String? = nil) {
        let missionID = mission.id
        linkedFolderSyncTasks[missionID]?.cancel()
        linkedFolderSyncTasks[missionID] = Task { @MainActor [weak self] in
            // Coalesce rapid typing / chip edits before touching disk.
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self else { return }
            guard let latest = self.mission(withID: missionID),
                  !latest.linkedFolderPaths.isEmpty else { return }

            let paths = latest.linkedFolderPaths
            let bookmarks = latest.linkedFolderBookmarks ?? [:]
            let matchConfig = latest.matchConfiguration

            let resolvedEntries: [(rawPath: String, url: URL, moved: Bool, exists: Bool)] = await Task.detached(priority: .utility) {
                paths.map { rawPath in
                    let resolved = MissionPlanStore.resolveLinkedFolder(
                        path: rawPath,
                        bookmarkData: bookmarks[rawPath]
                    )
                    return (rawPath, resolved.url, resolved.moved, resolved.exists)
                }
            }.value
            guard !Task.isCancelled else { return }

            var repairedPaths: [String: URL] = [:]
            var syncedFolders: [URL] = []

            for entry in resolvedEntries {
                guard !Task.isCancelled else { return }
                guard entry.exists else { continue }
                let targetURL = entry.url
                if entry.moved {
                    repairedPaths[entry.rawPath] = targetURL
                }
                if let excludingPath, targetURL.standardizedFileURL.path == excludingPath {
                    continue
                }
                let existing = await FolderMissionContextService.shared.load(for: targetURL)
                let context = latest.makeFolderContext(linkedAt: existing?.linkedAt ?? Date())
                do {
                    try await FolderMissionContextService.shared.save(context, to: targetURL)
                    if let roster = matchConfig?.makeMatchRoster(for: targetURL) {
                        _ = try? await MatchRosterService.shared.save(roster, requestID: UUID())
                    }
                    syncedFolders.append(targetURL)
                } catch {
                    missionPlanLog.error("Failed to sync mission context to linked folder: \(error.localizedDescription, privacy: .private)")
                }
            }

            guard !Task.isCancelled else { return }

            if !repairedPaths.isEmpty, var current = self.mission(withID: missionID) {
                var updatedBookmarks = current.linkedFolderBookmarks ?? [:]
                for (oldPath, newURL) in repairedPaths {
                    let newPath = newURL.standardizedFileURL.path
                    if let idx = current.linkedFolderPaths.firstIndex(of: oldPath) {
                        current.linkedFolderPaths[idx] = newPath
                    }
                    updatedBookmarks.removeValue(forKey: oldPath)
                    if let freshBookmark = try? newURL.bookmarkData(
                        options: .minimalBookmark,
                        includingResourceValuesForKeys: nil,
                        relativeTo: nil
                    ) {
                        updatedBookmarks[newPath] = freshBookmark
                    }
                }
                // Deduplicate paths while preserving order
                var seen = Set<String>()
                current.linkedFolderPaths = current.linkedFolderPaths.filter { seen.insert($0).inserted }
                current.linkedFolderBookmarks = updatedBookmarks.isEmpty ? nil : updatedBookmarks
                self.upsert(current, syncLinkedFolders: false, touchUpdatedAt: false)
            }

            for folderURL in syncedFolders {
                NotificationCenter.default.post(name: .folderMissionContextDidChange, object: folderURL)
            }
            self.linkedFolderSyncTasks.removeValue(forKey: missionID)
        }
    }

    func missions(onDay day: Date, calendar: Calendar = .current) -> [PlannedMission] {
        let dayStart = calendar.startOfDay(for: day)
        guard let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart) else { return [] }
        return missions.filter { $0.startDate < dayEnd && $0.endDate > dayStart }
    }

    func missions(inDayRange startDay: Date, dayCount: Int, calendar: Calendar = .current) -> [PlannedMission] {
        let rangeStart = calendar.startOfDay(for: startDay)
        guard let rangeEnd = calendar.date(byAdding: .day, value: dayCount, to: rangeStart) else { return [] }
        return missions.filter { $0.startDate < rangeEnd && $0.endDate > rangeStart }
    }

    func hasMissions(onDay day: Date, calendar: Calendar = .current) -> Bool {
        let dayStart = calendar.startOfDay(for: day)
        guard let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart) else { return false }
        return missions.contains { $0.startDate < dayEnd && $0.endDate > dayStart }
    }

    func registerRedoForPeople(
        missionID: UUID,
        actionName: String,
        people: [MissionPerson],
        undoManager: UndoManager?
    ) {
        undoManager?.registerUndo(withTarget: self) { [weak undoManager] target in
            guard var current = target.mission(withID: missionID) else { return }
            let nextPeople = current.prioritizedPeople
            current.prioritizedPeople = people
            target.upsert(current)
            target.registerRedoForPeople(
                missionID: missionID,
                actionName: actionName,
                people: nextPeople,
                undoManager: undoManager
            )
        }
        undoManager?.setActionName(actionName)
    }

    func flushPendingSave() async {
        await saveTask?.value
        let syncTasks = Array(linkedFolderSyncTasks.values)
        for task in syncTasks {
            await task.value
        }
        let removalTasks = Array(sidecarRemovalTasks.values)
        for task in removalTasks {
            await task.value
        }
        await saveTask?.value
    }

    private func persistAsync() {
        let destination = storageURL
        let service = persistence
        let previousSave = saveTask
        previousSave?.cancel()
        saveTask = Task { @MainActor in
            // Chain behind the prior save so rapid edits can never write a stale snapshot out of
            // order; intermediate superseded tasks bail out before touching disk.
            await previousSave?.value
            guard !Task.isCancelled else { return }
            // Wait for initial disk load to finish and merge before ever writing so an early
            // edit can never clobber persisted missions on disk.
            if !self.isLoaded {
                await self.loadIfNeeded()
                guard !Task.isCancelled else { return }
            }
            let snapshot = self.missions
            let presetSnapshot = self.quickPresets
            let backupCorrupt = self.needsCorruptBackupBeforeNextSave
            do {
                try await service.save(
                    snapshot,
                    quickPresets: presetSnapshot,
                    to: destination,
                    backupUnreadableExistingFile: backupCorrupt
                )
                // Clear corrupt-backup flag immediately on successful write even if a newer edit
                // superseded this task while saving, so the valid file isn't backed up as corrupt.
                self.needsCorruptBackupBeforeNextSave = false
                guard !Task.isCancelled else { return }
                self.lastSaveError = nil
                NotificationCenter.default.post(name: .missionPlansDidChange, object: nil)
            } catch is CancellationError {
                return
            } catch {
                self.lastSaveError = error.localizedDescription
                missionPlanLog.error("Failed to save mission plans: \(error.localizedDescription, privacy: .private)")
            }
        }
    }
}

// MARK: - Per-Folder Mission Context Persistence Actor

/// Loads and saves `<folder>/.photo_metadata/mission_context.json` off-MainActor.
/// Keeps private mission notes, contact details, and prioritized people lists tied to a folder
/// in an open, hidden JSON file that survives folder renames/moves and face-data cleanup,
/// without ever writing private data into IPTC/XMP.
actor FolderMissionContextService {
    static let shared = FolderMissionContextService()

    nonisolated let filesystemQueue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        filesystemQueue.asUnownedSerialExecutor()
    }

    nonisolated static let directoryName = ".photo_metadata"
    nonisolated static let fileName = "mission_context.json"

    init(
        filesystemQueue: DispatchSerialQueue = DispatchSerialQueue(
            label: "com.aagedal.photo-agent.folder-mission-context",
            qos: .utility
        )
    ) {
        self.filesystemQueue = filesystemQueue
    }

    nonisolated static func fileURL(for folderURL: URL) -> URL {
        folderURL
            .appendingPathComponent(directoryName, isDirectory: true)
            .appendingPathComponent(fileName)
    }

    nonisolated static func legacyFileURL(for folderURL: URL) -> URL {
        folderURL
            .appendingPathComponent(FaceDataStorageService.faceDataDirectoryName, isDirectory: true)
            .appendingPathComponent(fileName)
    }

    private func decode(at url: URL) -> FolderMissionContext? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(FolderMissionContext.self, from: data)
        } catch {
            missionPlanLog.error("Failed to decode folder mission context: \(error.localizedDescription, privacy: .private)")
            return nil
        }
    }

    /// Resolves the shoot folder owning a folder's mission context. For `RAW`/`JPEG` subfolders
    /// that lack their own sidecar, falls back to the parent shoot folder.
    func loadWithOwnerFolder(for folderURL: URL) -> (context: FolderMissionContext, ownerFolderURL: URL)? {
        let standardized = folderURL.standardizedFileURL
        if let direct = loadDirect(for: standardized) {
            return (direct, standardized)
        }
        let folderName = standardized.lastPathComponent.lowercased()
        if folderName == "raw" || folderName == "jpeg" || folderName == "jpg" {
            let parent = standardized.deletingLastPathComponent().standardizedFileURL
            if parent.path != standardized.path, let inherited = loadDirect(for: parent) {
                return (inherited, parent)
            }
        }
        return nil
    }

    func load(for folderURL: URL) -> FolderMissionContext? {
        loadWithOwnerFolder(for: folderURL)?.context
    }

    private func loadDirect(for folderURL: URL) -> FolderMissionContext? {
        let primaryURL = Self.fileURL(for: folderURL)
        if let loaded = decode(at: primaryURL) {
            return loaded
        }
        // Transparently read and migrate legacy `.face_data/mission_context.json` sidecars.
        let legacyURL = Self.legacyFileURL(for: folderURL)
        if let legacy = decode(at: legacyURL) {
            try? save(legacy, to: folderURL)
            return legacy
        }
        return nil
    }

    func save(_ context: FolderMissionContext, to folderURL: URL) throws {
        let url = Self.fileURL(for: folderURL)
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(context)
        try data.write(to: url, options: .atomic)
    }

    func remove(from folderURL: URL) throws {
        for url in [Self.fileURL(for: folderURL), Self.legacyFileURL(for: folderURL)] {
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        }
    }
}
