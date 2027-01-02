import Foundation
import os.log

nonisolated private let folderPreferencesLog = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "AagedalPhotoAgent",
    category: "FolderPreferencesService"
)

/// Small per-folder choices made in the face tools, stored at
/// `<folder>/.face_data/folder_preferences.json` so they travel with the folder (a card, a shared
/// drive) like the match and guest-list setups.
nonisolated struct FolderPreferences: Codable, Equatable, Sendable {
    /// The photographer hid the empty match row (shown because the photos have shirt numbers).
    var hidesMatchRow: Bool?
    /// The photographer dismissed the "these photos were taken during …" event suggestion.
    var hidesEventDateSuggestion: Bool?
    /// Face-group / guest name pairs one letter apart that the photographer said are different
    /// people, as `GuestSpellingMismatch.pairKey` values.
    var differentPeopleSpellings: [String]?

    init(hidesMatchRow: Bool? = nil, hidesEventDateSuggestion: Bool? = nil, differentPeopleSpellings: [String]? = nil) {
        self.hidesMatchRow = hidesMatchRow
        self.hidesEventDateSuggestion = hidesEventDateSuggestion
        self.differentPeopleSpellings = differentPeopleSpellings
    }

    var differentPeopleSpellingSet: Set<String> { Set(differentPeopleSpellings ?? []) }
}

nonisolated struct FolderPreferencesFileIO: Sendable {
    let fileExists: @Sendable (URL) -> Bool
    let readData: @Sendable (URL) throws -> Data
    let createDirectory: @Sendable (URL) throws -> Void
    let writeData: @Sendable (Data, URL) throws -> Void

    static let system = FolderPreferencesFileIO(
        fileExists: { FileManager.default.fileExists(atPath: $0.path) },
        readData: { try Data(contentsOf: $0) },
        createDirectory: { try FileManager.default.createDirectory(at: $0, withIntermediateDirectories: true) },
        writeData: { try $0.write(to: $1, options: .atomic) }
    )
}

/// Loads and saves a folder's `FolderPreferences` off MainActor, serializing overlapping access.
/// Mirrors `FolderEventSetupService`.
actor FolderPreferencesService {
    static let shared = FolderPreferencesService()

    nonisolated let filesystemQueue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        filesystemQueue.asUnownedSerialExecutor()
    }

    static let fileName = "folder_preferences.json"
    private let fileIO: FolderPreferencesFileIO

    init(
        fileIO: FolderPreferencesFileIO = .system,
        filesystemQueue: DispatchSerialQueue = DispatchSerialQueue(
            label: "com.aagedal.photo-agent.folder-preferences", qos: .utility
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

    /// The folder's preferences; empty when it has none or the file can't be read.
    func load(for folderURL: URL) -> FolderPreferences {
        let url = Self.fileURL(for: folderURL)
        guard fileIO.fileExists(url) else { return FolderPreferences() }
        do {
            return try JSONDecoder().decode(FolderPreferences.self, from: fileIO.readData(url))
        } catch {
            folderPreferencesLog.error("Failed to decode folder preferences at \(url.path, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)")
            return FolderPreferences()
        }
    }

    /// Reads, changes and writes the folder's preferences in one step, so two changes made at
    /// once don't overwrite each other. Returns what was saved.
    func update(for folderURL: URL, _ change: @Sendable (inout FolderPreferences) -> Void) throws -> FolderPreferences {
        var preferences = load(for: folderURL)
        change(&preferences)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(preferences)
        let destination = Self.fileURL(for: folderURL)
        try fileIO.createDirectory(destination.deletingLastPathComponent())
        try fileIO.writeData(data, destination)
        return preferences
    }
}
