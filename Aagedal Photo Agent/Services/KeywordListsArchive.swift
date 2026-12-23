import Foundation
import os

nonisolated private let logger = Logger(subsystem: "com.aagedal.photo-agent", category: "KeywordListsArchive")

/// Sendable archive facts produced by the blocking unzip/manifest inspection. Logical list-key
/// resolution stays on MainActor because those keys are presentation/store types; the filesystem
/// actor only transports stable strings, counts, and dates.
nonisolated struct KeywordListsArchivePreviewPayload: Equatable, Sendable {
    nonisolated struct Entry: Equatable, Sendable {
        let path: String
        let kind: String
        let entryCount: Int
    }

    let entries: [Entry]
    let schemaVersion: Int
    let exportedAt: Date
}

nonisolated struct KeywordListsArchivePreviewSnapshot: Equatable, Sendable {
    let requestID: UUID
    let sourceURL: URL
    let payload: KeywordListsArchivePreviewPayload
}

nonisolated enum KeywordListsArchivePreviewResult: Equatable, Sendable {
    case loaded(KeywordListsArchivePreviewSnapshot)
    case cancelledBeforeInspection(requestID: UUID)
    case cancelledAfterInspection(requestID: UUID, sourceURL: URL, discoveredEntryCount: Int)
}

nonisolated struct KeywordListsArchivePreviewReader: Sendable {
    let inspect: @Sendable (URL) throws -> KeywordListsArchivePreviewPayload

    static let system = KeywordListsArchivePreviewReader { sourceURL in
        try KeywordListsArchive.readPreviewPayload(from: sourceURL)
    }
}

/// Serializes archive extraction and manifest reads away from MainActor. `ditto` and Foundation
/// reads cannot be preempted once entered, so cancellation on either side of inspection is
/// represented explicitly and a superseded payload is never returned as loaded.
actor KeywordListsArchivePreviewService {
    static let shared = KeywordListsArchivePreviewService()

    nonisolated let filesystemQueue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        filesystemQueue.asUnownedSerialExecutor()
    }

    private let reader: KeywordListsArchivePreviewReader

    init(reader: KeywordListsArchivePreviewReader = .system,
         filesystemQueue: DispatchSerialQueue = DispatchSerialQueue(
            label: "com.aagedal.photo-agent.keyword-archive.preview", qos: .utility
         )) {
        self.reader = reader
        self.filesystemQueue = filesystemQueue
    }

    func loadPreview(
        from sourceURL: URL,
        requestID: UUID
    ) throws -> KeywordListsArchivePreviewResult {
        guard !Task.isCancelled else {
            return .cancelledBeforeInspection(requestID: requestID)
        }

        let didStartAccessing = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if didStartAccessing {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        guard !Task.isCancelled else {
            return .cancelledBeforeInspection(requestID: requestID)
        }

        let payload = try reader.inspect(sourceURL)
        guard !Task.isCancelled else {
            return .cancelledAfterInspection(
                requestID: requestID,
                sourceURL: sourceURL,
                discoveredEntryCount: payload.entries.count
            )
        }

        return .loaded(KeywordListsArchivePreviewSnapshot(
            requestID: requestID,
            sourceURL: sourceURL,
            payload: payload
        ))
    }
}

// MARK: - Managed-list inventory boundary

/// One stable managed-list route whose existence and contents can be inspected away from
/// MainActor. Logical `KeywordListKey` values stay in the settings owner; this transport value
/// carries only the path, archive kind, and count format needed by the filesystem actor.
nonisolated struct KeywordListsArchiveInventoryCandidate: Equatable, Sendable {
    nonisolated enum Format: Equatable, Sendable {
        case flat
        case structured
        case library
    }

    let identifier: String
    let sourceURL: URL
    let kind: String
    let format: Format
}

nonisolated struct KeywordListsArchiveInventorySnapshot: Equatable, Sendable {
    nonisolated struct Item: Equatable, Sendable {
        let identifier: String
        let sourceURL: URL
        let kind: String
        let entryCount: Int
        let byteCount: Int
    }

    let requestID: UUID
    let items: [Item]
}

/// A cancelled inventory carries the exact fully inspected prefix. Settings never publishes a
/// partial prefix, but the evidence makes cancellation and slow-volume behavior deterministic.
nonisolated enum KeywordListsArchiveInventoryResult: Equatable, Sendable {
    case loaded(KeywordListsArchiveInventorySnapshot)
    case cancelled(KeywordListsArchiveInventorySnapshot)
}

nonisolated struct KeywordListsArchiveInventoryFileAccess: Sendable {
    let itemExists: @Sendable (URL) -> Bool
    let readData: @Sendable (URL) throws -> Data

    static let system = KeywordListsArchiveInventoryFileAccess(
        itemExists: { CloudCoordinatedIO.itemExists(at: $0) },
        readData: { try CloudCoordinatedIO.readData(at: $0) }
    )
}

/// Serializes Settings archive inventory reads away from MainActor. Each coordinated existence
/// probe and read is synchronous once entered, so cancellation is sampled between candidates and
/// immediately after a read. Only immutable counts and source routes return to the view.
@KeywordListsFilesystemActor
final class KeywordListsArchiveInventoryService {
    nonisolated static let shared = KeywordListsArchiveInventoryService()

    private let access: KeywordListsArchiveInventoryFileAccess

    nonisolated init(access: KeywordListsArchiveInventoryFileAccess = .system) {
        self.access = access
    }

    func loadInventory(
        candidates: [KeywordListsArchiveInventoryCandidate],
        requestID: UUID
    ) throws -> KeywordListsArchiveInventoryResult {
        var items: [KeywordListsArchiveInventorySnapshot.Item] = []

        func snapshot() -> KeywordListsArchiveInventorySnapshot {
            KeywordListsArchiveInventorySnapshot(requestID: requestID, items: items)
        }

        guard !Task.isCancelled else { return .cancelled(snapshot()) }
        for candidate in candidates {
            guard !Task.isCancelled else { return .cancelled(snapshot()) }
            let exists = access.itemExists(candidate.sourceURL)
            guard !Task.isCancelled else { return .cancelled(snapshot()) }
            guard exists else { continue }

            let data = try access.readData(candidate.sourceURL)
            let entryCount: Int
            switch candidate.format {
            case .flat:
                entryCount = ApprovedListParser.parseString(try KeywordListsStore.decodeManagedText(data), csv: false).count
            case .library:
                entryCount = try StructuredKeywordLibraryDocument.decode(KeywordListsStore.decodeManagedText(data)).lists.count
            case .structured:
                entryCount = try Self.structuredKeywordCount(in: data)
            }
            items.append(KeywordListsArchiveInventorySnapshot.Item(
                identifier: candidate.identifier,
                sourceURL: candidate.sourceURL,
                kind: candidate.kind,
                entryCount: entryCount,
                byteCount: data.count
            ))
            guard !Task.isCancelled else { return .cancelled(snapshot()) }
        }
        return .loaded(snapshot())
    }

    /// Mirrors the parser's keyword/container syntax without constructing UI-owned tree nodes.
    nonisolated private static func structuredKeywordCount(in data: Data) throws -> Int {
        let text = try KeywordListsStore.decodeManagedText(data)
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
        var count = 0
        text.enumerateLines { line, _ in
            let payload = line.drop { $0 == "\t" || $0 == " " }
            let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            if trimmed.hasPrefix("{"), trimmed.hasSuffix("}"), trimmed.count >= 2,
               !trimmed.dropFirst().dropLast()
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return
            }
            if trimmed.hasPrefix("#"), trimmed.count >= 2,
               !trimmed.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return
            }
            if trimmed.hasPrefix("["), trimmed.hasSuffix("]"), trimmed.count >= 2,
               !trimmed.dropFirst().dropLast()
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return
            }
            count += 1
        }
        return count
    }
}

// MARK: - Export commit boundary

/// An immutable snapshot of one managed keyword-list file selected for export. Store lookup stays
/// on MainActor; the archive actor receives only stable paths and manifest facts.
nonisolated struct KeywordListsArchiveExportItem: Equatable, Sendable {
    let sourceURL: URL
    let relativePath: String
    let kind: String
    let entryCount: Int
}

nonisolated struct KeywordListsArchiveExportRequest: Equatable, Sendable {
    let requestID: UUID
    let destinationURL: URL
    let items: [KeywordListsArchiveExportItem]
}

nonisolated struct KeywordListsArchiveExportCommit: Equatable, Sendable {
    let requestID: UUID
    let destinationURL: URL
    let exportedFileCount: Int
    /// Archive creation cannot be preempted once `ditto` or the final replacement has started.
    /// A late cancellation therefore accompanies durable-success evidence instead of hiding it.
    let cancellationObservedAfterCommit: Bool
}

/// Export is a single atomic destination transaction, so cancellation before commit leaves the
/// previous destination untouched. There is no partial-destination state to publish.
nonisolated enum KeywordListsArchiveExportResult: Equatable, Sendable {
    case exported(KeywordListsArchiveExportCommit)
    case cancelledBeforeCommit(
        requestID: UUID,
        destinationURL: URL,
        preparedFileCount: Int
    )
}

nonisolated struct KeywordListsArchiveExporter: Sendable {
    let perform: @KeywordListsFilesystemActor @Sendable (KeywordListsArchiveExportRequest) async throws -> KeywordListsArchiveExportResult

    static let system = KeywordListsArchiveExporter { request in
        try await KeywordListsArchive.performExport(request)
    }
}

/// Captures managed files on the shared filesystem actor, then yields to private packaging.
/// Immutable evidence lets the sheet reject stale feedback without confusing a
/// late cancellation with a destination that was never written.
@KeywordListsFilesystemActor
final class KeywordListsArchiveExportService {
    nonisolated static let shared = KeywordListsArchiveExportService()

    private let exporter: KeywordListsArchiveExporter

    nonisolated init(exporter: KeywordListsArchiveExporter = .system) {
        self.exporter = exporter
    }

    func export(
        _ request: KeywordListsArchiveExportRequest
    ) async throws -> KeywordListsArchiveExportResult {
        guard !Task.isCancelled else {
            return .cancelledBeforeCommit(
                requestID: request.requestID,
                destinationURL: request.destinationURL,
                preparedFileCount: 0
            )
        }

        let didStartAccessing = request.destinationURL.startAccessingSecurityScopedResource()
        defer {
            if didStartAccessing {
                request.destinationURL.stopAccessingSecurityScopedResource()
            }
        }

        guard !Task.isCancelled else {
            return .cancelledBeforeCommit(
                requestID: request.requestID,
                destinationURL: request.destinationURL,
                preparedFileCount: 0
            )
        }

        let result = try await exporter.perform(request)
        guard Task.isCancelled, case .exported(let commit) = result else {
            return result
        }
        return .exported(KeywordListsArchiveExportCommit(
            requestID: commit.requestID,
            destinationURL: commit.destinationURL,
            exportedFileCount: commit.exportedFileCount,
            cancellationObservedAfterCommit: true
        ))
    }
}

/// Only private extraction files live on this actor; managed-list reads and mutations remain
/// one uninterrupted transaction on KeywordListsFilesystemActor.
nonisolated struct KeywordListsArchivePreparedImport: Sendable {
    let stagingRoot: URL
    let payloadRoot: URL
    let manifest: KeywordListsArchive.Manifest
}

actor KeywordListsArchivePreparationService {
    static let shared = KeywordListsArchivePreparationService()

    // Process waits and provider reads must not occupy Swift's cooperative pool. The retained
    // executor runs the caller's original task, including cancellation and task-local routes.
    nonisolated let filesystemQueue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        filesystemQueue.asUnownedSerialExecutor()
    }

    private let extract: @Sendable (URL, URL) throws -> Void

    init(filesystemQueue: DispatchSerialQueue = DispatchSerialQueue(
        label: "com.aagedal.photo-agent.keyword-archive.preparation", qos: .utility
    ), extract: @escaping @Sendable (URL, URL) throws -> Void = {
        try KeywordListsArchive.ditto(unzip: $0, into: $1)
    }) {
        self.extract = extract
        self.filesystemQueue = filesystemQueue
    }

    func prepare(_ sourceURL: URL) throws -> KeywordListsArchivePreparedImport {
        try Task.checkCancellation()
        let stagingRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("klists-import-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
            try extract(sourceURL, stagingRoot)
            try Task.checkCancellation()
            let payloadRoot = KeywordListsArchive.resolvePayloadRoot(in: stagingRoot)
            let manifest = try KeywordListsArchive.readManifest(in: payloadRoot)
            return KeywordListsArchivePreparedImport(
                stagingRoot: stagingRoot, payloadRoot: payloadRoot, manifest: manifest
            )
        } catch {
            try? FileManager.default.removeItem(at: stagingRoot)
            throw error
        }
    }

    func discard(_ payload: KeywordListsArchivePreparedImport) {
        try? FileManager.default.removeItem(at: payload.stagingRoot)
    }
}

/// Owns only immutable private export copies and destination archives. Compression and destination
/// replacement are serialized here without holding the managed-list filesystem actor.
actor KeywordListsArchivePackagingService {
    static let shared = KeywordListsArchivePackagingService()
    nonisolated let filesystemQueue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        filesystemQueue.asUnownedSerialExecutor()
    }
    private let compress: @Sendable (URL, URL) throws -> Void

    init(filesystemQueue: DispatchSerialQueue = DispatchSerialQueue(
        label: "com.aagedal.photo-agent.keyword-archive.packaging", qos: .utility
    ), compress: @escaping @Sendable (URL, URL) throws -> Void = {
        try KeywordListsArchive.ditto(zip: $0, into: $1)
    }) {
        self.compress = compress
        self.filesystemQueue = filesystemQueue
    }

    func package(
        _ request: KeywordListsArchiveExportRequest,
        stagingRoot: URL,
        files: [KeywordListsArchive.Manifest.File]
    ) throws -> KeywordListsArchiveExportResult {
        defer { try? FileManager.default.removeItem(at: stagingRoot) }
        guard !Task.isCancelled else {
            return .cancelledBeforeCommit(requestID: request.requestID,
                destinationURL: request.destinationURL, preparedFileCount: files.count)
        }
        let manifest = KeywordListsArchive.Manifest(
            schemaVersion: KeywordListsArchive.currentSchemaVersion,
            exportedAt: Date(),
            files: files
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let manifestData = try encoder.encode(manifest)
        try manifestData.write(to: stagingRoot.appendingPathComponent("manifest.json"))

        guard !Task.isCancelled else {
            return .cancelledBeforeCommit(
                requestID: request.requestID,
                destinationURL: request.destinationURL,
                preparedFileCount: files.count
            )
        }

        let stagedArchive = request.destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".\(request.destinationURL.lastPathComponent).\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: stagedArchive) }
        try compress(stagingRoot, stagedArchive)

        guard !Task.isCancelled else {
            return .cancelledBeforeCommit(
                requestID: request.requestID,
                destinationURL: request.destinationURL,
                preparedFileCount: files.count
            )
        }

        if FileManager.default.fileExists(atPath: request.destinationURL.path) {
            _ = try FileManager.default.replaceItemAt(
                request.destinationURL,
                withItemAt: stagedArchive
            )
        } else {
            try FileManager.default.moveItem(at: stagedArchive, to: request.destinationURL)
        }
        return .exported(KeywordListsArchiveExportCommit(
            requestID: request.requestID,
            destinationURL: request.destinationURL,
            exportedFileCount: files.count,
            cancellationObservedAfterCommit: Task.isCancelled
        ))
    }
}

// MARK: - Import commit boundary

nonisolated enum KeywordListsArchiveImportMode: Equatable, Sendable {
    case replace
    case append
}

/// A transport-only route from an archive manifest kind to one managed-list file. Keeping the
/// actor request free of `KeywordListKey` lets the blocking extraction/read/write work remain
/// outside the app's default MainActor isolation.
nonisolated struct KeywordListsArchiveImportRoute: Equatable, Sendable {
    let identifier: String
    let kind: String
    let destinationURL: URL
    let mode: KeywordListsArchiveImportMode
}

nonisolated struct KeywordListsArchiveImportRequest: Equatable, Sendable {
    let requestID: UUID
    let sourceURL: URL
    let routes: [KeywordListsArchiveImportRoute]
}

nonisolated struct KeywordListsArchiveImportCommit: Equatable, Sendable {
    nonisolated struct Item: Equatable, Sendable {
        let identifier: String
        let destinationURL: URL
        let entryCount: Int
    }

    let requestID: UUID
    let sourceURL: URL
    /// Every destination for which the coordinated atomic write returned successfully. These
    /// files are durable even if a later list fails or task cancellation arrives in flight.
    let items: [Item]
}

nonisolated struct KeywordListsArchiveImportFailure: LocalizedError, Equatable, Sendable {
    let identifier: String?
    let reason: String

    var errorDescription: String? { reason }
}

/// Explicitly distinguishes work that never changed the store from cancellation/failure after
/// one or more durable list commits. Callers must publish every item carried by a commit before
/// deciding whether the originating view request is still current.
nonisolated enum KeywordListsArchiveImportResult: Equatable, Sendable {
    case committed(KeywordListsArchiveImportCommit)
    case cancelledBeforeAccess(requestID: UUID)
    case cancelledBeforeCommit(requestID: UUID, sourceURL: URL, discoveredEntryCount: Int)
    case cancelledAfterCommit(KeywordListsArchiveImportCommit)
    case failedBeforeCommit(
        requestID: UUID,
        sourceURL: URL,
        failure: KeywordListsArchiveImportFailure
    )
    case partiallyCommitted(
        KeywordListsArchiveImportCommit,
        failure: KeywordListsArchiveImportFailure
    )

    var durableCommit: KeywordListsArchiveImportCommit? {
        switch self {
        case .committed(let commit),
             .cancelledAfterCommit(let commit),
             .partiallyCommitted(let commit, _):
            return commit
        case .cancelledBeforeAccess, .cancelledBeforeCommit, .failedBeforeCommit:
            return nil
        }
    }
}

nonisolated struct KeywordListsArchiveImporter: Sendable {
    let perform: @KeywordListsFilesystemActor @Sendable (KeywordListsArchiveImportRequest) async -> KeywordListsArchiveImportResult

    static let system = KeywordListsArchiveImporter { request in
        await KeywordListsArchive.performImport(request)
    }
}

/// Prepares archives outside the shared managed-list transaction actor. The unzip subprocess and coordinated
/// writes cannot be preempted once entered. Cancellation is therefore observed only at stable
/// boundaries, and a result never describes an already-written destination as merely cancelled.
@KeywordListsFilesystemActor
final class KeywordListsArchiveImportService {
    nonisolated static let shared = KeywordListsArchiveImportService()

    private let importer: KeywordListsArchiveImporter

    nonisolated init(importer: KeywordListsArchiveImporter = .system) {
        self.importer = importer
    }

    func importArchive(
        _ request: KeywordListsArchiveImportRequest
    ) async -> KeywordListsArchiveImportResult {
        guard !Task.isCancelled else {
            return .cancelledBeforeAccess(requestID: request.requestID)
        }

        let didStartAccessing = request.sourceURL.startAccessingSecurityScopedResource()
        defer {
            if didStartAccessing {
                request.sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        guard !Task.isCancelled else {
            return .cancelledBeforeAccess(requestID: request.requestID)
        }

        let result = await importer.perform(request)
        guard Task.isCancelled, case .committed(let commit) = result else {
            return result
        }
        guard !commit.items.isEmpty else {
            return .cancelledBeforeCommit(
                requestID: request.requestID,
                sourceURL: request.sourceURL,
                discoveredEntryCount: 0
            )
        }
        return .cancelledAfterCommit(commit)
    }
}

/// Bundles every keyword list managed by `KeywordListsStore` into a single .zip
/// for backup, migration, or sharing. Layout inside the archive:
///
/// ```
/// manifest.json
/// quick/<type>.txt
/// approved/<field>.txt
/// structured/keywords.txt
/// ```
///
/// `manifest.json` records the schema version, the list of files, and an entry
/// count per file so import can pre-flight the contents.
enum KeywordListsArchive {
    /// Per-list policy when importing.
    enum ImportMode: Equatable {
        /// Replace the existing list with the imported one.
        case replace
        /// Append imported entries to the existing list, preserving local order
        /// and adding only entries not already present (case-insensitive).
        case append
        /// Leave the existing list untouched. Used to opt a specific list out of
        /// the import even when it's present in the archive.
        case skip

        /// Legacy alias retained for the original "merge" naming used in tests
        /// and any external callers. `.merge` behaves identically to `.append`.
        static let merge: ImportMode = .append
    }

    /// What's inside an archive, surfaced ahead of import so the UI can render a
    /// per-list picker and the user can decide what to do with each entry.
    struct ManifestPreview {
        struct Entry: Identifiable {
            let key: KeywordListKey
            let entryCount: Int
            var id: String { key.relativePath }
        }
        let entries: [Entry]
        let schemaVersion: Int
        let exportedAt: Date
    }

    nonisolated struct Manifest: Codable, Sendable {
        let schemaVersion: Int
        let exportedAt: Date
        let files: [File]

        nonisolated struct File: Codable, Sendable {
            /// Relative path inside the archive (e.g. `quick/keywords.txt`).
            let path: String
            /// Logical list key, used by importers to route content even if we
            /// rename the on-disk path in a future schema version.
            let kind: String
            let entryCount: Int
        }
    }

    nonisolated enum ArchiveError: LocalizedError {
        case dittoFailed(Int32)
        case manifestMissing
        case manifestDecodeFailed(String)
        case unsupportedSchemaVersion(Int)

        var errorDescription: String? {
            switch self {
            case .dittoFailed(let code):
                return "ditto exited with status \(code)"
            case .manifestMissing:
                return "Archive does not contain a manifest.json"
            case .manifestDecodeFailed(let reason):
                return "Could not parse manifest.json: \(reason)"
            case .unsupportedSchemaVersion(let v):
                return "Archive schema version \(v) is newer than this app supports."
            }
        }
    }

    nonisolated static let currentSchemaVersion = 1

    /// Writes every list currently in the managed store to `destination`.
    /// Returns the number of files included in the archive.
    @discardableResult
    static func exportAll(to destination: URL) async throws -> Int {
        try await exportSelected(Set(enumerateKeys()), to: destination)
    }

    /// Resolves one root, then inventories and exports through the shared filesystem owner.
    @discardableResult
    static func exportSelected(_ keys: Set<KeywordListKey>, to destination: URL) async throws -> Int {
        let root = try await KeywordListsStore.shared.resolveRootURL()
        let requestID = UUID()
        let inventory = try await KeywordListsArchiveInventoryService.shared.loadInventory(
            candidates: inventoryCandidates(for: enumerateKeys().filter { keys.contains($0) }, rootURL: root),
            requestID: requestID
        )
        guard case .loaded(let snapshot) = inventory else { throw CancellationError() }
        let request = exportRequest(
            from: snapshot, selecting: keys, destinationURL: destination, requestID: requestID
        )
        switch try await KeywordListsArchiveExportService.shared.export(request) {
        case .exported(let commit):
            return commit.exportedFileCount
        case .cancelledBeforeCommit:
            throw CancellationError()
        }
    }

    /// Captures a consistent managed-file snapshot, then yields for private packaging. The zip is
    /// built beside the requested destination and installed only after staging succeeds, so an
    /// error or cancellation before replacement cannot expose a partial archive.
    @KeywordListsFilesystemActor
    static func performExport(
        _ request: KeywordListsArchiveExportRequest,
        packagingService: KeywordListsArchivePackagingService = .shared
    ) async throws -> KeywordListsArchiveExportResult {
        let stagingRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("klists-\(UUID().uuidString)", isDirectory: true)
        var handedOff = false
        defer { if !handedOff { try? FileManager.default.removeItem(at: stagingRoot) } }
        try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)

        var files: [Manifest.File] = []
        for item in request.items {
            guard !Task.isCancelled else {
                return .cancelledBeforeCommit(
                    requestID: request.requestID,
                    destinationURL: request.destinationURL,
                    preparedFileCount: files.count
                )
            }
            let stagedURL = stagingRoot.appendingPathComponent(item.relativePath)
            try FileManager.default.createDirectory(
                at: stagedURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try FileManager.default.copyItem(at: item.sourceURL, to: stagedURL)
            files.append(Manifest.File(
                path: item.relativePath,
                kind: item.kind,
                entryCount: item.entryCount
            ))
        }

        // Copies above form one uninterrupted managed-files snapshot. The packaging actor owns
        // cleanup after the handoff, including cancellation and compression/replacement errors.
        handedOff = true
        return try await packagingService.package(request, stagingRoot: stagingRoot, files: files)
    }

    /// Reads `source`'s manifest without importing anything, so the UI can
    /// render a per-list picker before the user commits.
    static func inspect(_ source: URL) async throws -> ManifestPreview {
        let result = try await KeywordListsArchivePreviewService.shared.loadPreview(
            from: source, requestID: UUID()
        )
        guard case .loaded(let snapshot) = result else { throw CancellationError() }
        return manifestPreview(from: snapshot.payload)
    }

    /// Blocking, transport-only half of archive inspection. This is nonisolated so the dedicated
    /// preview actor can own extraction and manifest I/O without moving store/UI types off their
    /// actor. Callers on MainActor convert the payload with `manifestPreview(from:)`.
    nonisolated fileprivate static func readPreviewPayload(
        from source: URL
    ) throws -> KeywordListsArchivePreviewPayload {
        let stagingRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("klists-inspect-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: stagingRoot) }
        try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        try ditto(unzip: source, into: stagingRoot)
        let payloadRoot = resolvePayloadRoot(in: stagingRoot)

        let manifest = try readManifest(in: payloadRoot)
        return KeywordListsArchivePreviewPayload(
            entries: manifest.files.map {
                KeywordListsArchivePreviewPayload.Entry(
                    path: $0.path,
                    kind: $0.kind,
                    entryCount: $0.entryCount
                )
            },
            schemaVersion: manifest.schemaVersion,
            exportedAt: manifest.exportedAt
        )
    }

    static func manifestPreview(
        from payload: KeywordListsArchivePreviewPayload
    ) -> ManifestPreview {
        ManifestPreview(
            entries: payload.entries.compactMap { entry in
                guard let key = resolveKey(forKind: entry.kind, path: entry.path) else { return nil }
                return ManifestPreview.Entry(key: key, entryCount: entry.entryCount)
            },
            schemaVersion: payload.schemaVersion,
            exportedAt: payload.exportedAt
        )
    }

    /// Captures the MainActor-owned logical choices as a transport-only request. The actor can
    /// subsequently read/merge/write using only stable identifiers and destination URLs.
    /// Callers supply an asynchronously resolved root; request construction never resolves storage.
    static func importRequest(
        from source: URL,
        choices: [KeywordListKey: ImportMode],
        requestID: UUID,
        rootURL: URL
    ) -> KeywordListsArchiveImportRequest {
        let root = rootURL
        let routes = choices.compactMap { key, mode -> KeywordListsArchiveImportRoute? in
            let transportMode: KeywordListsArchiveImportMode
            switch mode {
            case .replace:
                transportMode = .replace
            case .append:
                transportMode = .append
            case .skip:
                return nil
            }
            return KeywordListsArchiveImportRoute(
                identifier: key.relativePath,
                kind: kindString(for: key),
                destinationURL: root.appendingPathComponent(key.relativePath),
                mode: transportMode
            )
        }
        return KeywordListsArchiveImportRequest(
            requestID: requestID,
            sourceURL: source,
            routes: routes
        )
    }

    /// Prepares a private payload, then commits managed lists without suspension. Every durable
    /// write is appended to the immutable result immediately, so later failure or cancellation
    /// reports partial success instead of presenting the whole import as rolled back.
    @KeywordListsFilesystemActor
    static func performImport(
        _ request: KeywordListsArchiveImportRequest,
        preparationService: KeywordListsArchivePreparationService = .shared
    ) async -> KeywordListsArchiveImportResult {
        let payload: KeywordListsArchivePreparedImport
        do {
            payload = try await preparationService.prepare(request.sourceURL)
        } catch is CancellationError {
            return .cancelledBeforeCommit(
                requestID: request.requestID, sourceURL: request.sourceURL, discoveredEntryCount: 0
            )
        } catch {
            return .failedBeforeCommit(
                requestID: request.requestID,
                sourceURL: request.sourceURL,
                failure: KeywordListsArchiveImportFailure(identifier: nil, reason: error.localizedDescription)
            )
        }
        // No suspension is permitted inside the read/merge/write transaction. Extraction and
        // cleanup own only private staging files and can yield the shared filesystem actor.
        let result = commitPreparedImport(request, payload: payload)
        await preparationService.discard(payload)
        return result
    }

    @KeywordListsFilesystemActor
    private static func commitPreparedImport(
        _ request: KeywordListsArchiveImportRequest,
        payload: KeywordListsArchivePreparedImport
    ) -> KeywordListsArchiveImportResult {
        let manifest = payload.manifest
        let payloadRoot = payload.payloadRoot
        guard !Task.isCancelled else {
            return .cancelledBeforeCommit(
                requestID: request.requestID,
                sourceURL: request.sourceURL,
                discoveredEntryCount: manifest.files.count
            )
        }

        let routesByKind = Dictionary(
            request.routes.map { ($0.kind, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var committedItems: [KeywordListsArchiveImportCommit.Item] = []

        func commitSnapshot() -> KeywordListsArchiveImportCommit {
            KeywordListsArchiveImportCommit(
                requestID: request.requestID,
                sourceURL: request.sourceURL,
                items: committedItems
            )
        }

        for entry in manifest.files {
            guard !Task.isCancelled else {
                if committedItems.isEmpty {
                    return .cancelledBeforeCommit(
                        requestID: request.requestID,
                        sourceURL: request.sourceURL,
                        discoveredEntryCount: manifest.files.count
                    )
                }
                return .cancelledAfterCommit(commitSnapshot())
            }
            guard let route = routesByKind[entry.kind] else { continue }
            guard let fileURL = safeEntryURL(for: entry.path, in: payloadRoot) else {
                logger.warning("Skipping keyword-list import entry with unsafe path: \(entry.path, privacy: .private(mask: .hash))")
                continue
            }
            guard FileManager.default.fileExists(atPath: fileURL.path) else { continue }

            do {
                let reservation = try MCPKeywordListReservation.acquire(for: [route.destinationURL])
                defer { reservation.release() }
                let importedText = try String(contentsOf: fileURL, encoding: .utf8)
                let committedText: String
                let committedEntryCount: Int
                if entry.kind == "structuredLibrary" {
                    let imported = try StructuredKeywordLibraryDocument.decode(importedText)
                    if route.mode == .append, CloudCoordinatedIO.itemExists(at: route.destinationURL) {
                        let existing = try StructuredKeywordLibraryDocument.decode(
                            KeywordListsStore.decodeManagedText(CloudCoordinatedIO.readData(at: route.destinationURL)))
                        committedText = try existing.appending(imported).encoded()
                    } else {
                        committedText = try imported.encoded()
                    }
                    committedEntryCount = try StructuredKeywordLibraryDocument.decode(committedText).lists.count
                } else if entry.kind == "structured" || entry.kind == "structuredPersonShown" {
                    // Append has historically meant replace for structured trees.
                    committedText = importedText
                    committedEntryCount = entry.entryCount
                } else {
                    let importedEntries = importedText
                        .components(separatedBy: .newlines)
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    let finalEntries: [String]
                    switch route.mode {
                    case .replace:
                        finalEntries = sanitizeFlatEntries(importedEntries)
                    case .append:
                        let existingEntries = try appendEntries(at: route.destinationURL)
                        var seen = Set(existingEntries.map { $0.lowercased() })
                        var combined = existingEntries
                        for importedEntry in importedEntries
                        where seen.insert(importedEntry.lowercased()).inserted {
                            combined.append(importedEntry)
                        }
                        finalEntries = sanitizeFlatEntries(combined)
                    }
                    committedText = finalEntries.joined(separator: "\n")
                        + (finalEntries.isEmpty ? "" : "\n")
                    committedEntryCount = finalEntries.count
                }
                try reservation.validate(for: route.destinationURL)
                try CloudCoordinatedIO.writeText(committedText, to: route.destinationURL)
                committedItems.append(KeywordListsArchiveImportCommit.Item(
                    identifier: route.identifier,
                    destinationURL: route.destinationURL,
                    entryCount: committedEntryCount
                ))
            } catch {
                let failure = KeywordListsArchiveImportFailure(
                    identifier: route.identifier,
                    reason: error.localizedDescription
                )
                if committedItems.isEmpty {
                    return .failedBeforeCommit(
                        requestID: request.requestID,
                        sourceURL: request.sourceURL,
                        failure: failure
                    )
                }
                return .partiallyCommitted(commitSnapshot(), failure: failure)
            }
        }

        let commit = commitSnapshot()
        if Task.isCancelled {
            return committedItems.isEmpty
                ? .cancelledBeforeCommit(
                    requestID: request.requestID,
                    sourceURL: request.sourceURL,
                    discoveredEntryCount: manifest.files.count
                )
                : .cancelledAfterCommit(commit)
        }
        return .committed(commit)
    }

    /// Reads `source` and applies a per-list policy. Lists with `.skip` (or
    /// missing from `choices`) are left untouched. Returns the number of lists
    /// actually written.
    @discardableResult
    static func importSelected(from source: URL, choices: [KeywordListKey: ImportMode]) async throws -> Int {
        let store = KeywordListsStore.shared
        let root = try await store.resolveRootURL()
        let request = importRequest(from: source, choices: choices, requestID: UUID(), rootURL: root)
        let result = await KeywordListsArchiveImportService.shared.importArchive(request)
        let keysByIdentifier = Dictionary(uniqueKeysWithValues: choices.keys.map { ($0.relativePath, $0) })
        // Publish durable progress even when a later list fails or cancellation arrives after a
        // write. The store rejects old-route payloads while still invalidating affected observers.
        for item in result.durableCommit?.items ?? [] {
            guard let key = keysByIdentifier[item.identifier] else { continue }
            store.recordExternalWrite(to: key, destinationURL: item.destinationURL)
        }
        switch result {
        case .committed(let commit):
            return commit.items.count
        case .failedBeforeCommit(_, _, let failure), .partiallyCommitted(_, let failure):
            throw failure
        case .cancelledBeforeAccess, .cancelledBeforeCommit, .cancelledAfterCommit:
            throw CancellationError()
        }
    }

    /// Missing lists can be seeded; failed reads (including cloud placeholders) must abort
    /// the affected import before replacement, preserving existing content and prior commits.
    nonisolated private static func appendEntries(at url: URL) throws -> [String] {
        guard CloudCoordinatedIO.itemExists(at: url) else { return [] }
        let data = try CloudCoordinatedIO.readData(at: url)
        return ApprovedListParser.parseString(try KeywordListsStore.decodeManagedText(data), csv: false)
    }

    /// Convenience for the old "import every list in the archive with the same
    /// mode" entry point. Retained so existing callers and tests keep working.
    @discardableResult
    static func importAll(from source: URL, mode: ImportMode = .replace) async throws -> Int {
        let preview = try await inspect(source)
        var choices: [KeywordListKey: ImportMode] = [:]
        for entry in preview.entries {
            choices[entry.key] = mode
        }
        return try await importSelected(from: source, choices: choices)
    }

    nonisolated fileprivate static func readManifest(in payloadRoot: URL) throws -> Manifest {
        let manifestURL = payloadRoot.appendingPathComponent("manifest.json")
        guard FileManager.default.fileExists(atPath: manifestURL.path) else {
            throw ArchiveError.manifestMissing
        }
        let manifestData = try Data(contentsOf: manifestURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            let manifest = try decoder.decode(Manifest.self, from: manifestData)
            guard manifest.schemaVersion <= currentSchemaVersion else {
                throw ArchiveError.unsupportedSchemaVersion(manifest.schemaVersion)
            }
            return manifest
        } catch let archiveError as ArchiveError {
            throw archiveError
        } catch {
            throw ArchiveError.manifestDecodeFailed(error.localizedDescription)
        }
    }

    // MARK: - Internals

    static func enumerateKeys() -> [KeywordListKey] {
        var keys: [KeywordListKey] = []
        keys.append(contentsOf: QuickListType.allCases.map { KeywordListKey.quick($0) })
        keys.append(contentsOf: ApprovedListField.allCases.map { KeywordListKey.approved($0) })
        keys.append(.structured)
        keys.append(.structuredPersonShown)
        keys.append(.structuredLibrary)
        return keys
    }

    static func kindString(for key: KeywordListKey) -> String {
        switch key {
        case .quick(let type): return "quick.\(type.rawValue)"
        case .approved(let field): return "approved.\(field.rawValue)"
        case .structuredLibrary: return "structuredLibrary"
        case .structured: return "structured"
        case .structuredPersonShown: return "structuredPersonShown"
        }
    }

    /// Captures logical store routes only; the inventory actor performs every existence probe and
    /// content read. Callers must supply a root obtained with `resolveRootURL()` so request
    /// construction cannot perform a synchronous ubiquity-container lookup.
    static func inventoryCandidates(
        for keys: some Sequence<KeywordListKey>,
        rootURL: URL
    ) -> [KeywordListsArchiveInventoryCandidate] {
        let root = rootURL
        return keys.map { key in
            KeywordListsArchiveInventoryCandidate(
                identifier: key.relativePath,
                sourceURL: root.appendingPathComponent(key.relativePath),
                kind: kindString(for: key),
                format: {
                    switch key {
                    case .structuredLibrary: .library
                    case .quick, .approved: .flat
                    case .structured, .structuredPersonShown: .structured
                    }
                }()
            )
        }
    }

    /// Builds an export request exclusively from a completed immutable inventory snapshot.
    static func exportRequest(
        from snapshot: KeywordListsArchiveInventorySnapshot,
        selecting keys: Set<KeywordListKey>,
        destinationURL: URL,
        requestID: UUID
    ) -> KeywordListsArchiveExportRequest {
        let selectedIdentifiers = Set(keys.map(\.relativePath))
        return KeywordListsArchiveExportRequest(
            requestID: requestID,
            destinationURL: destinationURL,
            items: snapshot.items.compactMap { item in
                guard selectedIdentifiers.contains(item.identifier) else { return nil }
                return KeywordListsArchiveExportItem(
                    sourceURL: item.sourceURL,
                    relativePath: item.identifier,
                    kind: item.kind,
                    entryCount: item.entryCount
                )
            }
        )
    }

    private static func resolveKey(forKind kind: String, path: String) -> KeywordListKey? {
        if kind == "structuredLibrary" { return .structuredLibrary }
        if kind == "structured" { return .structured }
        if kind == "structuredPersonShown" { return .structuredPersonShown }
        if kind.hasPrefix("quick.") {
            let raw = String(kind.dropFirst("quick.".count))
            return QuickListType(rawValue: raw).map { .quick($0) }
        }
        if kind.hasPrefix("approved.") {
            let raw = String(kind.dropFirst("approved.".count))
            return ApprovedListField(rawValue: raw).map { .approved($0) }
        }
        return nil
    }

    /// Resolves a manifest entry's relative `path` to a file inside `payloadRoot`,
    /// returning `nil` if it would escape that root. `manifest.json` is fully
    /// attacker-controlled when a user imports a shared `.klists` archive, so its
    /// `path` values are untrusted: a crafted entry like `../../../../etc/passwd`
    /// — or a symlink planted inside the archive — would otherwise make us read an
    /// arbitrary file and copy it into one of the user's keyword lists. Mirrors the
    /// containment guard in `MetadataSidecarService`.
    nonisolated private static func safeEntryURL(for path: String, in payloadRoot: URL) -> URL? {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("..") else { return nil }

        let candidate = payloadRoot.appendingPathComponent(path)
        // Resolve symlinks (and macOS's /var -> /private/var aliasing) on both
        // sides so a symlink inside the archive can't redirect the read outside
        // the payload, then confirm the resolved path is still contained.
        let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPath = payloadRoot.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        guard resolved.hasPrefix(rootPrefix) else { return nil }
        return candidate
    }

    nonisolated private static func sanitizeFlatEntries(_ entries: [String]) -> [String] {
        var seen = Set<String>()
        var ordered: [String] = []
        for entry in entries {
            let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if seen.insert(trimmed).inserted {
                ordered.append(trimmed)
            }
        }
        return ordered
    }

    nonisolated fileprivate static func resolvePayloadRoot(in stagingRoot: URL) -> URL {
        // ditto's --keepParent wraps the source dir as the archive's top-level
        // entry. After unzip the staging root contains exactly that one folder.
        if let children = try? FileManager.default.contentsOfDirectory(
            at: stagingRoot, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]
        ),
           children.count == 1,
           let first = children.first,
           let values = try? first.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
           values.isDirectory == true,
           values.isSymbolicLink != true
        {
            return first
        }
        return stagingRoot
    }

    nonisolated fileprivate static func ditto(zip source: URL, into destination: URL) throws {
        try Task.checkCancellation()
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-c", "-k", "--keepParent", source.path, destination.path]
        try process.run()
        ActiveSubprocessRegistry.shared.register(process)
        defer { ActiveSubprocessRegistry.shared.unregister(process) }
        while process.isRunning {
            if Task.isCancelled {
                process.terminate()
                let deadline = Date().addingTimeInterval(2.0)
                while process.isRunning && Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.02)
                }
                if process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                }
                process.waitUntilExit()
                throw CancellationError()
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        process.waitUntilExit()
        try Task.checkCancellation()
        if process.terminationStatus != 0 {
            throw ArchiveError.dittoFailed(process.terminationStatus)
        }
    }

    nonisolated fileprivate static func ditto(unzip source: URL, into destination: URL) throws {
        do {
            try GuardedZipExtraction.extract(source, into: destination, limits: .keywordLists)
        } catch GuardedZipExtraction.ExtractionError.commandFailed(let status) {
            throw ArchiveError.dittoFailed(status)
        }
    }
}
