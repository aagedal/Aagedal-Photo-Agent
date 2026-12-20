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

    func load(from url: URL) -> [PlannedMission] {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return []
        }
        do {
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let doc = try decoder.decode(MissionPlanLibraryDocument.self, from: data)
            return doc.missions.sorted { $0.startDate < $1.startDate }
        } catch {
            missionPlanLog.error("Failed to decode mission plans: \(error.localizedDescription, privacy: .private)")
            return []
        }
    }

    func save(_ missions: [PlannedMission], to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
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
    private(set) var lastSaveError: String?

    private let storageURL: URL
    private let persistence: MissionPlanPersistenceService
    private var loadTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?
    private var hasLocalMutations = false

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
            let loaded = await persistence.load(from: storageURL)
            // Preserve edits made before the initial disk load completed.
            if !hasLocalMutations {
                missions = loaded
            }
            isLoaded = true
        }
        loadTask = task
        await task.value
        loadTask = nil
    }

    func reload() async {
        await flushPendingSave()
        let loaded = await persistence.load(from: storageURL)
        missions = loaded
        isLoaded = true
    }

    func mission(withID id: UUID) -> PlannedMission? {
        missions.first { $0.id == id }
    }

    @discardableResult
    func upsert(_ mission: PlannedMission) -> PlannedMission {
        hasLocalMutations = true
        var updated = mission
        updated.updatedAt = Date()
        if let idx = missions.firstIndex(where: { $0.id == updated.id }) {
            missions[idx] = updated
        } else {
            missions.append(updated)
        }
        missions.sort { $0.startDate < $1.startDate }
        persistAsync()
        return updated
    }

    func delete(id: UUID) {
        let before = missions.count
        missions.removeAll { $0.id == id }
        guard missions.count != before else { return }
        hasLocalMutations = true
        persistAsync()
    }

    func recordIngestedFolder(_ folderURL: URL, for missionID: UUID) {
        guard var mission = mission(withID: missionID) else { return }
        let path = folderURL.standardizedFileURL.path
        if !mission.linkedFolderPaths.contains(path) {
            mission.linkedFolderPaths.append(path)
            upsert(mission)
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

    func flushPendingSave() async {
        await saveTask?.value
    }

    private func persistAsync() {
        let snapshot = missions
        let destination = storageURL
        let service = persistence
        let previousSave = saveTask
        previousSave?.cancel()
        saveTask = Task {
            // Chain behind the prior save so rapid edits can never write a stale snapshot out of
            // order; intermediate superseded tasks bail out before touching disk.
            await previousSave?.value
            guard !Task.isCancelled else { return }
            do {
                try await service.save(snapshot, to: destination)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self.lastSaveError = nil
                    NotificationCenter.default.post(name: .missionPlansDidChange, object: nil)
                }
            } catch is CancellationError {
                return
            } catch {
                await MainActor.run {
                    self.lastSaveError = error.localizedDescription
                }
                missionPlanLog.error("Failed to save mission plans: \(error.localizedDescription, privacy: .private)")
            }
        }
    }
}

// MARK: - Per-Folder Mission Context Persistence Actor

/// Loads and saves `<folder>/.face_data/mission_context.json` off-MainActor.
/// Keeps private mission notes, contact details, and prioritized people lists tied to a folder
/// without ever writing private data into IPTC/XMP.
actor FolderMissionContextService {
    static let shared = FolderMissionContextService()

    nonisolated let filesystemQueue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        filesystemQueue.asUnownedSerialExecutor()
    }

    private static let fileName = "mission_context.json"

    init(
        filesystemQueue: DispatchSerialQueue = DispatchSerialQueue(
            label: "com.aagedal.photo-agent.folder-mission-context",
            qos: .utility
        )
    ) {
        self.filesystemQueue = filesystemQueue
    }

    private func fileURL(for folderURL: URL) -> URL {
        folderURL
            .appendingPathComponent(FaceDataStorageService.faceDataDirectoryName, isDirectory: true)
            .appendingPathComponent(Self.fileName)
    }

    func load(for folderURL: URL) -> FolderMissionContext? {
        let url = fileURL(for: folderURL)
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

    func save(_ context: FolderMissionContext, to folderURL: URL) throws {
        let url = fileURL(for: folderURL)
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(context)
        try data.write(to: url, options: .atomic)
    }

    func remove(from folderURL: URL) throws {
        let url = fileURL(for: folderURL)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }
}
