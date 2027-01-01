import Foundation
import os.log

nonisolated private let folderEventSetupLog = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "AagedalPhotoAgent",
    category: "FolderEventSetupService"
)

/// A folder's link to an event in the Events library, stored at
/// `<folder>/.face_data/event_setup.json`. Kept separate from `match_roster.json`: a folder can
/// have both (a sports gala). The snapshot keeps old folders' names if the event is later edited
/// or deleted, as `MatchRoster` does for teams.
nonisolated struct FolderEventSetup: Codable, Equatable, Sendable {
    var folderURL: URL
    var eventID: UUID
    var eventSnapshot: PhotoEvent
    var setUpAt: Date

    init(folderURL: URL, event: PhotoEvent, setUpAt: Date = Date()) {
        self.folderURL = folderURL
        self.eventID = event.id
        self.eventSnapshot = event
        self.setUpAt = setUpAt
    }

    /// The event to use for this folder: the live library copy when it still exists, else the
    /// snapshot taken when the folder was set up.
    func resolvedEvent(in library: [PhotoEvent]) -> PhotoEvent {
        library.first { $0.id == eventID } ?? eventSnapshot
    }
}

nonisolated struct FolderEventSetupFileIO: Sendable {
    let fileExists: @Sendable (URL) -> Bool
    let readData: @Sendable (URL) throws -> Data
    let createDirectory: @Sendable (URL) throws -> Void
    let writeData: @Sendable (Data, URL) throws -> Void
    let removeItem: @Sendable (URL) throws -> Void

    static let system = FolderEventSetupFileIO(
        fileExists: { FileManager.default.fileExists(atPath: $0.path) },
        readData: { try Data(contentsOf: $0) },
        createDirectory: { try FileManager.default.createDirectory(at: $0, withIntermediateDirectories: true) },
        writeData: { try $0.write(to: $1, options: .atomic) },
        removeItem: { try FileManager.default.removeItem(at: $0) }
    )
}

/// Loads and saves a folder's `FolderEventSetup` off MainActor, serializing overlapping access.
/// Mirrors `MatchRosterService`.
actor FolderEventSetupService {
    static let shared = FolderEventSetupService()

    nonisolated let filesystemQueue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        filesystemQueue.asUnownedSerialExecutor()
    }

    static let fileName = "event_setup.json"
    private let fileIO: FolderEventSetupFileIO

    init(
        fileIO: FolderEventSetupFileIO = .system,
        filesystemQueue: DispatchSerialQueue = DispatchSerialQueue(
            label: "com.aagedal.photo-agent.folder-event-setup", qos: .utility
        )
    ) {
        self.fileIO = fileIO
        self.filesystemQueue = filesystemQueue
    }

    nonisolated static func fileURL(for folderURL: URL) -> URL {
        folderURL
            .appendingPathComponent(FaceDataStorageService.faceDataDirectoryName, isDirectory: true)
            .appendingPathComponent(fileName)
    }

    /// nil when the folder has no event set up, or the file can't be read.
    func load(for folderURL: URL) -> FolderEventSetup? {
        guard !Task.isCancelled else { return nil }
        let url = Self.fileURL(for: folderURL)
        guard fileIO.fileExists(url) else { return nil }
        do {
            return try JSONDecoder().decode(FolderEventSetup.self, from: fileIO.readData(url))
        } catch {
            folderEventSetupLog.error("Failed to decode event setup at \(url.path, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)")
            return nil
        }
    }

    /// The folder's own setup, or — for a `RAW`/`JPEG` sub-folder — its parent's, like the match roster.
    func loadWithOwnerFolder(for folderURL: URL) -> FolderEventSetup? {
        if let own = load(for: folderURL) { return own }
        let name = folderURL.lastPathComponent.lowercased()
        guard ["raw", "jpeg", "jpg"].contains(name) else { return nil }
        return load(for: folderURL.deletingLastPathComponent())
    }

    func save(_ setup: FolderEventSetup) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(setup)
        let destination = Self.fileURL(for: setup.folderURL)
        try fileIO.createDirectory(destination.deletingLastPathComponent())
        try fileIO.writeData(data, destination)
    }

    func remove(for folderURL: URL) throws {
        let url = Self.fileURL(for: folderURL)
        guard fileIO.fileExists(url) else { return }
        try fileIO.removeItem(url)
    }
}

/// Picks the event whose guest list applies to a folder. A folder-level setup (chosen from the
/// face tools) wins over the event a linked mission references; the mission's event is read live
/// from the library, so it drops out if the event was deleted.
nonisolated enum FolderEventResolver {
    static func event(
        setup: FolderEventSetup?,
        missionEventID: UUID?,
        library: [PhotoEvent]
    ) -> PhotoEvent? {
        if let setup {
            return setup.resolvedEvent(in: library)
        }
        guard let missionEventID else { return nil }
        return library.first { $0.id == missionEventID }
    }
}

/// Finds a photo folder's event for background work (caption variables), reading the folder's
/// own setup and its mission link from disk rather than from a view model.
nonisolated enum FolderEventLookup {
    static func event(forPhotoFolder folder: URL) async -> PhotoEvent? {
        let standardized = folder.standardizedFileURL
        let setup = await FolderEventSetupService.shared.loadWithOwnerFolder(for: standardized)
        let missionEventID = await FolderMissionContextService.shared
            .loadWithOwnerFolder(for: standardized)?.context.eventID
        guard setup != nil || missionEventID != nil else { return nil }
        let library = await EventStore.shared.loadedEvents()
        return FolderEventResolver.event(setup: setup, missionEventID: missionEventID, library: library)
    }
}
