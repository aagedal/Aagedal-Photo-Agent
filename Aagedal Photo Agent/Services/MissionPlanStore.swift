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

    init(missions: [PlannedMission]) {
        self.schemaVersion = Self.currentSchemaVersion
        self.missions = missions
    }
}

// MARK: - Off-MainActor Mission Library Persistence Actor

nonisolated enum MissionPlanLoadResult: Sendable {
    case loaded([PlannedMission])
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

    func load(from url: URL) -> MissionPlanLoadResult {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .missing
        }
        do {
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let doc = try decoder.decode(MissionPlanLibraryDocument.self, from: data)
            return .loaded(doc.missions.sorted { $0.startDate < $1.startDate })
        } catch {
            missionPlanLog.error("Failed to decode mission plans: \(error.localizedDescription, privacy: .private)")
            return .failed(error.localizedDescription)
        }
    }

    func save(_ missions: [PlannedMission], to url: URL, backupUnreadableExistingFile: Bool = false) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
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
        let data = try encoder.encode(MissionPlanLibraryDocument(missions: missions))
        try data.write(to: url, options: .atomic)
    }
}

// MARK: - MainActor Observable Mission Plan Store

@MainActor
@Observable
final class MissionPlanStore {
    static let shared = MissionPlanStore()

    private(set) var missions: [PlannedMission] = []
    private(set) var isLoaded = false
    private(set) var lastLoadError: String?
    private(set) var lastSaveError: String?

    private let storageURL: URL
    private let persistence: MissionPlanPersistenceService
    private var loadTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?
    private var linkedFolderSyncTasks: [UUID: Task<Void, Never>] = [:]
    private var pendingUpsertsBeforeLoad: [UUID: PlannedMission] = [:]
    private var pendingDeletedIDsBeforeLoad: Set<UUID> = []
    private var needsCorruptBackupBeforeNextSave = false

    init(
        storageURL: URL = MissionPlanPersistenceService.defaultStorageURL,
        persistence: MissionPlanPersistenceService = .shared
    ) {
        self.storageURL = storageURL
        self.persistence = persistence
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
            case .loaded(let loaded):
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
            isLoaded = true
        }
        loadTask = task
        await task.value
        loadTask = nil
    }

    func reload() async {
        await flushPendingSave()
        let result = await persistence.load(from: storageURL)
        switch result {
        case .loaded(let loaded):
            missions = loaded
            lastLoadError = nil
            needsCorruptBackupBeforeNextSave = false
        case .missing:
            missions = []
            lastLoadError = nil
            needsCorruptBackupBeforeNextSave = false
        case .failed(let message):
            lastLoadError = message
            needsCorruptBackupBeforeNextSave = true
        }
        pendingUpsertsBeforeLoad.removeAll()
        pendingDeletedIDsBeforeLoad.removeAll()
        isLoaded = true
    }

    func mission(withID id: UUID) -> PlannedMission? {
        missions.first { $0.id == id }
    }

    @discardableResult
    func upsert(_ mission: PlannedMission, syncLinkedFolders: Bool = true) -> PlannedMission {
        var updated = mission
        updated.updatedAt = Date()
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
            scheduleLinkedFolderSync(for: updated)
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
            upsert(mission, syncLinkedFolders: false)
        }
    }

    func unlinkFolder(_ path: String, from missionID: UUID, removeFolderSidecar: Bool = false) {
        guard var mission = mission(withID: missionID) else { return }
        let standardizedPath = URL(fileURLWithPath: path).standardizedFileURL.path
        mission.linkedFolderPaths.removeAll {
            URL(fileURLWithPath: $0).standardizedFileURL.path == standardizedPath
        }
        mission.linkedFolderBookmarks?.removeValue(forKey: path)
        mission.linkedFolderBookmarks?.removeValue(forKey: standardizedPath)
        if mission.linkedFolderBookmarks?.isEmpty == true {
            mission.linkedFolderBookmarks = nil
        }
        upsert(mission, syncLinkedFolders: false)
        if removeFolderSidecar {
            let folderURL = URL(fileURLWithPath: standardizedPath, isDirectory: true)
            Task {
                try? await FolderMissionContextService.shared.remove(from: folderURL)
                await MainActor.run {
                    NotificationCenter.default.post(name: .folderMissionContextDidChange, object: folderURL)
                }
            }
        }
    }

    func relocateLinkedFolder(oldPath: String, to newURL: URL, for missionID: UUID) {
        guard var mission = mission(withID: missionID) else { return }
        let standardizedOld = URL(fileURLWithPath: oldPath).standardizedFileURL.path
        let standardizedNew = newURL.standardizedFileURL
        let newPath = standardizedNew.path
        mission.linkedFolderPaths.removeAll {
            let normalized = URL(fileURLWithPath: $0).standardizedFileURL.path
            return normalized == standardizedOld || normalized == newPath
        }
        mission.linkedFolderPaths.append(newPath)
        var bookmarks = mission.linkedFolderBookmarks ?? [:]
        bookmarks.removeValue(forKey: oldPath)
        bookmarks.removeValue(forKey: standardizedOld)
        if let bookmark = try? standardizedNew.bookmarkData(
            options: .minimalBookmark,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            bookmarks[newPath] = bookmark
        }
        mission.linkedFolderBookmarks = bookmarks.isEmpty ? nil : bookmarks
        let saved = upsert(mission, syncLinkedFolders: false)
        Task {
            let context = saved.makeFolderContext()
            try? await FolderMissionContextService.shared.save(context, to: standardizedNew)
            if let roster = saved.matchConfiguration?.makeMatchRoster(for: standardizedNew) {
                _ = try? await MatchRosterService.shared.save(roster, requestID: UUID())
            }
            await MainActor.run {
                NotificationCenter.default.post(name: .folderMissionContextDidChange, object: standardizedNew)
            }
        }
    }

    /// Resolves a linked folder path (falling back to macOS bookmark resolution if the folder
    /// was renamed or moved on disk). Returns the resolved URL and whether it exists.
    static func resolveLinkedFolder(path: String, bookmarkData: Data?) -> (url: URL, moved: Bool, exists: Bool) {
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

        // Self-heal moved/renamed folder links: drop dead paths that were replaced by this move,
        // and ensure the current path + fresh bookmark are recorded.
        let currentPath = standardized.path
        var pathsChanged = false
        if !mission.linkedFolderPaths.contains(currentPath) {
            let livePaths = mission.linkedFolderPaths.filter { existingPath in
                let resolved = Self.resolveLinkedFolder(
                    path: existingPath,
                    bookmarkData: mission.linkedFolderBookmarks?[existingPath]
                )
                return resolved.exists && resolved.url.path != currentPath
            }
            mission.linkedFolderPaths = livePaths + [currentPath]
            pathsChanged = true
        }
        if let bookmark = try? standardized.bookmarkData(
            options: .minimalBookmark,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            var bookmarks = mission.linkedFolderBookmarks ?? [:]
            if bookmarks[currentPath] != bookmark {
                bookmarks[currentPath] = bookmark
                mission.linkedFolderBookmarks = bookmarks
                pathsChanged = true
            }
        }
        if pathsChanged {
            upsert(mission, syncLinkedFolders: false)
        }

        // If Planning was updated more recently than the folder sidecar (e.g., user edited
        // prioritized people while this folder was moved/offline) and content differs, propagate
        // the newer snapshot without clobbering genuinely newer external folder edits.
        let sidecarUpdatedAt = loadedContext.effectiveUpdatedAt
        let contentDiffers = mission.prioritizedPeople != loadedContext.prioritizedPeople
            || mission.shootNotes != loadedContext.shootNotes
            || mission.displayTitle != loadedContext.missionTitle
            || (mission.contact.isEmpty ? nil : mission.contact) != loadedContext.contact
        if contentDiffers, mission.updatedAt > sidecarUpdatedAt {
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
        context.updatedAt = Date()

        do {
            try await FolderMissionContextService.shared.save(context, to: standardized)
        } catch {
            missionPlanLog.error("Failed to save quick-edited mission context: \(error.localizedDescription, privacy: .private)")
            return nil
        }

        if var linkedMission = mission(withID: context.missionID) {
            linkedMission.prioritizedPeople = context.prioritizedPeople
            let saved = upsert(linkedMission, syncLinkedFolders: true)
            context.updatedAt = saved.updatedAt
            try? await FolderMissionContextService.shared.save(context, to: standardized)
        }

        NotificationCenter.default.post(name: .folderMissionContextDidChange, object: standardized)
        return context
    }

    private func scheduleLinkedFolderSync(for mission: PlannedMission) {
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

            var repairedPaths: [String: URL] = [:]
            var syncedFolders: [URL] = []

            for rawPath in paths {
                guard !Task.isCancelled else { return }
                let resolved = Self.resolveLinkedFolder(path: rawPath, bookmarkData: bookmarks[rawPath])
                guard resolved.exists else { continue }
                let targetURL = resolved.url
                if resolved.moved {
                    repairedPaths[rawPath] = targetURL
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
                self.upsert(current, syncLinkedFolders: false)
            }

            for folderURL in syncedFolders {
                NotificationCenter.default.post(name: .folderMissionContextDidChange, object: folderURL)
            }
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
        keywords: [String],
        undoManager: UndoManager?
    ) {
        undoManager?.registerUndo(withTarget: self) { target in
            guard var current = target.mission(withID: missionID) else { return }
            let nextPeople = current.prioritizedPeople
            let nextKeywords = current.metadata.keywords
            current.prioritizedPeople = people
            current.metadata.keywords = keywords
            target.upsert(current)
            target.registerRedoForPeople(
                missionID: missionID,
                actionName: actionName,
                people: nextPeople,
                keywords: nextKeywords,
                undoManager: undoManager
            )
        }
        undoManager?.setActionName(actionName)
    }

    func flushPendingSave() async {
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
            let backupCorrupt = self.needsCorruptBackupBeforeNextSave
            do {
                try await service.save(
                    snapshot,
                    to: destination,
                    backupUnreadableExistingFile: backupCorrupt
                )
                guard !Task.isCancelled else { return }
                self.needsCorruptBackupBeforeNextSave = false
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
