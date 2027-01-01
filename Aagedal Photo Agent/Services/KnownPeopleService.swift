import Foundation
import Observation
import Vision
import AppKit
import Darwin
import os
import os.log

private let knownPeopleLog = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "AagedalPhotoAgent",
    category: "KnownPeopleService"
)

nonisolated struct KnownPeopleThumbnailLoadSnapshot: Sendable, Equatable {
    let requestID: UUID
    let fileURL: URL
    let data: Data?
}

/// Captures only the versions that participate in a merge. New conflicts arriving
/// while the merged record is written must remain unresolved for the next load.
struct KnownPeopleConflictVersion {
    let url: URL
    let resolve: () throws -> Void
}

struct KnownPeopleConflictAccess {
    let versions: (URL) -> [KnownPeopleConflictVersion]
    let readCurrent: (URL) throws -> Data
    let readVersion: (URL) throws -> Data
    let writePerson: (KnownPerson) throws -> Void
}

nonisolated enum KnownPeopleThumbnailLoadResult: Sendable, Equatable {
    case loaded(KnownPeopleThumbnailLoadSnapshot)
    case cancelledBeforeRead(requestID: UUID, fileURL: URL)
    case cancelledAfterRead(requestID: UUID, fileURL: URL)
}

nonisolated struct KnownPeopleThumbnailFileAccess: Sendable {
    let readData: @Sendable (URL) -> Data?
    var prepareJPEGData: @Sendable (Data) -> Data? = { data in
        guard let image = NSImage(data: data),
              let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff) else { return nil }
        return bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.85])
    }

    static let system = KnownPeopleThumbnailFileAccess(readData: { url in
        try? CloudCoordinatedIO.readData(at: url)
    })
}

/// Serializes coordinated Known People thumbnail reads away from MainActor. The underlying
/// Foundation/iCloud read cannot be interrupted once entered, so cancellation is sampled on both
/// sides and callers publish only a complete snapshot for their current storage revision.
actor KnownPeopleThumbnailLoadService {
    static let shared = KnownPeopleThumbnailLoadService()

    // Provider reads and image decoding can block; retain the original task on a
    // Dispatch worker so cancellation and task-local values survive the hop.
    nonisolated let filesystemQueue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        filesystemQueue.asUnownedSerialExecutor()
    }

    private let access: KnownPeopleThumbnailFileAccess
    private let signposter = OSSignposter(
        subsystem: "com.aagedal.photo-agent",
        category: "KnownPeopleThumbnailLoad"
    )

    init(access: KnownPeopleThumbnailFileAccess = .system,
         filesystemQueue: DispatchSerialQueue = DispatchSerialQueue(
            label: "com.aagedal.photo-agent.known-people.thumbnail-read", qos: .utility
         )) {
        self.access = access
        self.filesystemQueue = filesystemQueue
    }

    func load(fileURL: URL, requestID: UUID, prepareForReplacement: Bool = false) -> KnownPeopleThumbnailLoadResult {
        let interval = signposter.beginInterval(
            "Read",
            id: signposter.makeSignpostID()
        )
        guard !Task.isCancelled else {
            signposter.endInterval("Read", interval, "result=cancelled stage=before-read")
            return .cancelledBeforeRead(requestID: requestID, fileURL: fileURL)
        }
        var data = access.readData(fileURL)
        if prepareForReplacement, !Task.isCancelled {
            data = data.flatMap(access.prepareJPEGData)
        }
        guard !Task.isCancelled else {
            signposter.endInterval("Read", interval, "result=cancelled stage=after-read")
            return .cancelledAfterRead(requestID: requestID, fileURL: fileURL)
        }
        signposter.endInterval("Read", interval, "result=complete found=\(data != nil)")
        return .loaded(KnownPeopleThumbnailLoadSnapshot(
            requestID: requestID,
            fileURL: fileURL,
            data: data
        ))
    }
}

nonisolated struct KnownPeopleThumbnailReplacementResult: Sendable {
    let thumbnailWritten: Bool
    let personWritten: Bool
    let completion: Result<Void, any Error>
}

nonisolated struct KnownPeopleAdditionResult: Sendable {
    let personWritten: Bool
    let writtenThumbnailURLs: [URL]
    let completion: Result<Void, any Error>
}

nonisolated struct KnownPeopleLegacyMigrationResult: Sendable {
    let writtenPersonURLs: [URL]
    let legacyRemoved: Bool
    let completion: Result<Void, any Error>
}

nonisolated struct KnownPeoplePersonRemovalResult: Sendable {
    let personRemoved: Bool
    let markerRollbackFailed: Bool
    let removedThumbnailURLs: [URL]
    let completion: Result<Void, any Error>
}

nonisolated struct KnownPeopleDatabaseClearResult: Sendable {
    // Recursive removal may delete a prefix before throwing. Even an unsuccessful
    // attempt invalidates snapshots, while rootRemoved proves the entire reset.
    let removalAttempted: Bool
    let rootRemoved: Bool
    let recreatedDirectoryURLs: [URL]
    let completion: Result<Void, any Error>
}

nonisolated struct KnownPeopleMergeResult: Sendable {
    let targetWritten: Bool
    let sourceRemoved: Bool
    let markerRollbackFailed: Bool
    let removedThumbnailURLs: [URL]
    let completion: Result<Void, any Error>
}

nonisolated struct KnownPeopleEmbeddingRemovalResult: Sendable {
    let personWritten: Bool
    let changedThumbnailURLs: [URL]
    let thumbnailFailures: [URL: String]
    let completion: Result<Void, any Error>
}

nonisolated struct KnownPeopleArchiveImportPayload: Sendable {
    let people: [KnownPerson]
    let personThumbnails: [UUID: Data]
    let embeddingThumbnails: [UUID: Data]
}

nonisolated struct KnownPeopleArchiveImportCommitRequest: Sendable {
    let requestID: UUID
    let storageRoot: URL
    let people: [KnownPerson]
    let personThumbnails: [UUID: Data]
    let embeddingThumbnails: [UUID: Data]
}

nonisolated struct KnownPeopleArchiveImportCommitEvidence: Sendable {
    let requestID: UUID
    let storageRoot: URL
    let requestedPersonCount: Int
    let committedPeople: [KnownPerson]
    let committedFileURLs: [URL]
    let committedThumbnailURLs: [URL]
    let failedThumbnailCount: Int
}

nonisolated enum KnownPeopleArchiveImportCommitResult: Sendable {
    case complete(KnownPeopleArchiveImportCommitEvidence)
    case cancelled(KnownPeopleArchiveImportCommitEvidence)
    case failed(KnownPeopleArchiveImportCommitEvidence, message: String)
}

nonisolated struct KnownPeopleArchiveFileAccess: Sendable {
    let temporaryDirectory: URL
    let createDirectory: @Sendable (URL) throws -> Void
    let removeItem: @Sendable (URL) throws -> Void
    let contentsOfDirectory: @Sendable (URL) throws -> [URL]
    let isDirectory: @Sendable (URL) -> Bool
    let itemExists: @Sendable (URL) -> Bool
    let readData: @Sendable (URL) throws -> Data
    let readCoordinatedData: @Sendable (URL) throws -> Data
    let writeData: @Sendable (Data, URL) throws -> Void
    let writeCoordinatedData: @Sendable (Data, URL) throws -> Void
    let runDitto: @Sendable ([String]) async throws -> Void
    var destinationExists: @Sendable (URL) -> Bool = { CloudCoordinatedIO.itemExists(at: $0) }
    var removeCoordinatedItem: @Sendable (URL) throws -> Void = { try CloudCoordinatedIO.removeItem(at: $0) }

    var ensureCoordinatedDirectory: @Sendable (URL) throws -> Void = { try CloudCoordinatedIO.ensureDirectory($0) }

    static let system = KnownPeopleArchiveFileAccess(
        temporaryDirectory: FileManager.default.temporaryDirectory,
        createDirectory: {
            try FileManager.default.createDirectory(at: $0, withIntermediateDirectories: true)
        },
        removeItem: { try FileManager.default.removeItem(at: $0) },
        contentsOfDirectory: {
            try FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)
        },
        isDirectory: {
            let values = try? $0.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return values?.isDirectory == true && values?.isSymbolicLink != true
        },
        itemExists: { FileManager.default.fileExists(atPath: $0.path) },
        readData: { try Data(contentsOf: $0) },
        readCoordinatedData: { try CloudCoordinatedIO.readData(at: $0) },
        writeData: { try $0.write(to: $1) },
        writeCoordinatedData: { try CloudCoordinatedIO.writeData($0, to: $1) },
        runDitto: { try await KnownPeopleArchiveProcess.run(arguments: $0) }
    )
}

nonisolated private enum KnownPeopleArchiveProcess {
    static func run(arguments: [String]) async throws {
        try Task.checkCancellation()
        // Imports unzip a user-picked file: extract with zip-bomb limits; cancelling stops ditto.
        if arguments.count == 4, arguments[0] == "-x", arguments[1] == "-k" {
            do {
                try await GuardedZipExtraction.extract(
                    URL(fileURLWithPath: arguments[2]),
                    into: URL(fileURLWithPath: arguments[3]),
                    limits: .knownPeople
                )
                return
            } catch GuardedZipExtraction.ExtractionError.commandFailed(let status) {
                throw failure(status)
            }
        }
        do {
            _ = try await Process.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/ditto"),
                arguments: arguments
            )
        } catch let error as NSError where error.domain == "Process+Async" {
            throw failure(Int32(error.code))
        }
        try Task.checkCancellation()
    }

    private static func failure(_ status: Int32) -> NSError {
        NSError(
            domain: "KnownPeopleService",
            code: Int(status),
            userInfo: [NSLocalizedDescriptionKey: String(localized: "The Known People archive command failed.")]
        )
    }
}

/// Serializes ZIP preparation away from MainActor. The actor owns the temporary directory for
/// the complete operation, samples cancellation around every synchronous Foundation/iCloud read,
/// and returns an immutable import payload. Destination persistence is serialized by this actor;
/// the Known People state owner keeps duplicate filtering and in-memory publication on MainActor.
actor KnownPeopleArchiveService {
    static let shared = KnownPeopleArchiveService()

    private let deletionLog = Logger(
        subsystem: "com.aagedal.photo-agent", category: "KnownPeopleDeletion"
    )

    private let access: KnownPeopleArchiveFileAccess
    private let signposter = OSSignposter(
        subsystem: "com.aagedal.photo-agent",
        category: "KnownPeopleArchiveImportCommit"
    )
    private var hasExclusiveAccess = false
    private var accessWaiters: [CheckedContinuation<Void, Never>] = []

    // Coordinated reads and writes can block on providers. Retain a Dispatch worker
    // while preserving the original task's cancellation and task-local context.
    nonisolated let filesystemQueue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        filesystemQueue.asUnownedSerialExecutor()
    }

    init(access: KnownPeopleArchiveFileAccess = .system,
         filesystemQueue: DispatchSerialQueue = DispatchSerialQueue(
            label: "com.aagedal.photo-agent.known-people.archive", qos: .utility
         )) {
        self.access = access
        self.filesystemQueue = filesystemQueue
    }

    /// Cleanup is part of an admitted import transaction and must finish even when its
    /// caller was cancelled. Keep it ordered with archive reads and commits.
    func removeDeferredThumbnails(at urls: Set<URL>) async {
        await beginExclusiveAccess()
        defer { endExclusiveAccess() }
        for url in urls {
            try? access.removeCoordinatedItem(url)
        }
    }

    /// Preserve newer per-person records and retire the legacy file only after every
    /// missing record is durable. Once reading starts, finish the admitted migration even
    /// if cancellation arrives; a failed prefix keeps database.json available for retry.
    func migrateLegacyDatabase(root: URL) async -> KnownPeopleLegacyMigrationResult {
        await beginExclusiveAccess()
        defer { endExclusiveAccess() }
        var writtenPersonURLs: [URL] = []
        var legacyRemoved = false
        let completion = Result { () throws -> Void in
            try Task.checkCancellation()
            let legacyURL = root.appendingPathComponent("database.json")
            guard access.destinationExists(legacyURL) else { return }
            try Task.checkCancellation()
            let legacy = try JSONDecoder().decode(KnownPeopleDatabase.self,
                from: access.readCoordinatedData(legacyURL))
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            for person in legacy.people {
                let destination = root.appendingPathComponent("people", isDirectory: true)
                    .appendingPathComponent("\(person.id.uuidString).json")
                guard !access.destinationExists(destination) else { continue }
                try access.writeCoordinatedData(encoder.encode(person), destination)
                writtenPersonURLs.append(destination)
            }
            try access.removeCoordinatedItem(legacyURL)
            legacyRemoved = true
        }
        return KnownPeopleLegacyMigrationResult(writtenPersonURLs: writtenPersonURLs,
            legacyRemoved: legacyRemoved, completion: completion)
    }

    /// Finish the admitted thumbnail/record pair once the image write starts. Cancellation
    /// before admission writes nothing; cancellation during I/O still returns durable evidence.
    func replaceThumbnail(data: Data, thumbnailURL: URL, person: KnownPerson?, personURL: URL) async -> KnownPeopleThumbnailReplacementResult {
        await beginExclusiveAccess()
        defer { endExclusiveAccess() }
        var thumbnailWritten = false
        var personWritten = false
        let completion = Result { () throws -> Void in
            try Task.checkCancellation()
            try access.writeCoordinatedData(data, thumbnailURL)
            thumbnailWritten = true
            if let person {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                try access.writeCoordinatedData(encoder.encode(person), personURL)
                personWritten = true
            }
        }
        return KnownPeopleThumbnailReplacementResult(
            thumbnailWritten: thumbnailWritten, personWritten: personWritten, completion: completion
        )
    }

    /// Preserve ordinary add/merge write ordering and return every durable change on failure.
    /// Once admitted, complete the transaction even if its caller is cancelled during I/O.
    func addOrMerge(person: KnownPerson, personURL: URL, thumbnails: [URL: Data],
                    recordFirst: Bool) async -> KnownPeopleAdditionResult {
        await beginExclusiveAccess()
        defer { endExclusiveAccess() }
        var personWritten = false
        var writtenThumbnailURLs: [URL] = []
        let completion = Result { () throws -> Void in
            try Task.checkCancellation()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(person)
            if recordFirst {
                try access.writeCoordinatedData(data, personURL)
                personWritten = true
            }
            for (url, thumbnail) in thumbnails.sorted(by: { $0.key.path < $1.key.path }) {
                try access.writeCoordinatedData(thumbnail, url)
                writtenThumbnailURLs.append(url)
            }
            if !recordFirst {
                try access.writeCoordinatedData(data, personURL)
                personWritten = true
            }
        }
        return KnownPeopleAdditionResult(personWritten: personWritten,
            writtenThumbnailURLs: writtenThumbnailURLs, completion: completion)
    }

    /// Complete the marker/record transition once admitted, including rollback on failure.
    /// Derived files are disposable and may only be removed after the durable delete succeeds.
    func removePerson(id: UUID, markerURL: URL, recordURL: URL,
                      thumbnailURLs: [URL], deletionIO: DurableDeletionIO) async -> KnownPeoplePersonRemovalResult {
        await beginExclusiveAccess()
        defer { endExclusiveAccess() }
        var personRemoved = false
        var removedThumbnailURLs: [URL] = []
        let completion = Result { () throws -> Void in
            try Task.checkCancellation()
            try DurableDeletionTransaction.execute(
                marker: KnownPersonTombstone(id: id), markerURL: markerURL,
                recordURL: recordURL, markerMatches: { $0.id == id }, io: deletionIO
            )
            personRemoved = true
            for url in thumbnailURLs {
                do {
                    try access.removeCoordinatedItem(url)
                    removedThumbnailURLs.append(url)
                } catch {
                    // A failed derived-file cleanup does not undo the authoritative deletion.
                    deletionLog.debug("Could not remove deleted person's thumbnail: \(url.path, privacy: .private)")
                }
            }
        }
        let markerRollbackFailed: Bool
        if case .failure(let error) = completion,
           case .markerRollbackFailed = error as? DurableDeletionError {
            markerRollbackFailed = true
        } else {
            markerRollbackFailed = false
        }
        return KnownPeoplePersonRemovalResult(personRemoved: personRemoved,
            markerRollbackFailed: markerRollbackFailed, removedThumbnailURLs: removedThumbnailURLs, completion: completion)
    }

    /// Root entries that identify a managed (replaced) library; Clear keeps them.
    private static let managedStateEntryNames: Set<String> = [
        KnownPeopleManagedStoreState.fileName, ".admitted-package",
    ]

    /// Finish an admitted reset even if cancellation arrives during recursive removal.
    /// Report partial removal/recreation so callers cannot publish a false empty snapshot.
    func clearDatabase(root: URL) async -> KnownPeopleDatabaseClearResult {
        await beginExclusiveAccess()
        defer { endExclusiveAccess() }
        var removalAttempted = false
        var rootRemoved = false
        var recreatedDirectoryURLs: [URL] = []
        let completion = Result { () throws -> Void in
            try Task.checkCancellation()
            removalAttempted = true
            let stateURL = root.appendingPathComponent(KnownPeopleManagedStoreState.fileName)
            // iCloud may have evicted the state file to a `.<name>.icloud` placeholder; it still
            // marks a managed library, and missing it here would remove the whole root.
            let evictedStateURL = root.appendingPathComponent(".\(KnownPeopleManagedStoreState.fileName).icloud")
            if access.itemExists(stateURL) || access.itemExists(evictedStateURL) {
                // A managed (replaced) library: every Mac validates the iCloud generation
                // pointer against this state and its admitted package. Removing the whole root
                // would leave the pointer dangling and stop sync on all of them, so clear only
                // the people content.
                for entry in try access.contentsOfDirectory(root) {
                    var name = entry.lastPathComponent
                    if name.hasPrefix("."), name.hasSuffix(".icloud") {
                        name = String(name.dropFirst().dropLast(".icloud".count))
                    }
                    if Self.managedStateEntryNames.contains(name) { continue }
                    try access.removeCoordinatedItem(root.appendingPathComponent(name))
                }
            } else {
                try access.removeCoordinatedItem(root)
            }
            rootRemoved = true
            for name in ["people", "thumbnails", "embedding_thumbnails"] {
                let url = root.appendingPathComponent(name, isDirectory: true)
                try access.ensureCoordinatedDirectory(url)
                recreatedDirectoryURLs.append(url)
            }
        }
        return KnownPeopleDatabaseClearResult(removalAttempted: removalAttempted,
            rootRemoved: rootRemoved, recreatedDirectoryURLs: recreatedDirectoryURLs,
            completion: completion)
    }

    /// Preserve the target-first recovery contract across the entire admitted merge. Once
    /// writing starts, cancellation cannot skip source deletion or lose durable evidence.
    func mergePeople(target: KnownPerson?, targetURL: URL, sourceID: UUID,
                     sourceURL: URL, markerURL: URL, thumbnailURLs: [URL],
                     deletionIO: DurableDeletionIO) async -> KnownPeopleMergeResult {
        await beginExclusiveAccess()
        defer { endExclusiveAccess() }
        var targetWritten = false
        var sourceRemoved = false
        var removedThumbnailURLs: [URL] = []
        let completion = Result { () throws -> Void in
            try Task.checkCancellation()
            if let target {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                try access.writeCoordinatedData(encoder.encode(target), targetURL)
                targetWritten = true
            }
            try DurableDeletionTransaction.execute(
                marker: KnownPersonTombstone(id: sourceID), markerURL: markerURL,
                recordURL: sourceURL, markerMatches: { $0.id == sourceID }, io: deletionIO
            )
            sourceRemoved = true
            for url in thumbnailURLs {
                do {
                    try access.removeCoordinatedItem(url)
                    removedThumbnailURLs.append(url)
                } catch {
                    deletionLog.debug("Could not remove merged person's thumbnail: \(url.path, privacy: .private)")
                }
            }
        }
        let markerRollbackFailed: Bool
        if case .failure(let error) = completion,
           case .markerRollbackFailed = error as? DurableDeletionError {
            markerRollbackFailed = true
        } else {
            markerRollbackFailed = false
        }
        return KnownPeopleMergeResult(targetWritten: targetWritten, sourceRemoved: sourceRemoved,
            markerRollbackFailed: markerRollbackFailed, removedThumbnailURLs: removedThumbnailURLs,
            completion: completion)
    }

    /// The record is authoritative: only remove its image after the record commits. Once
    /// admitted, finish the companion image changes even if cancellation arrives during I/O.
    func removeEmbedding(person: KnownPerson, personURL: URL, embeddingURL: URL,
                         replacementData: Data?, thumbnailURL: URL) async -> KnownPeopleEmbeddingRemovalResult {
        await beginExclusiveAccess()
        defer { endExclusiveAccess() }
        var personWritten = false
        var changedThumbnailURLs: [URL] = []
        var thumbnailFailures: [URL: String] = [:]
        let completion = Result { () throws -> Void in
            try Task.checkCancellation()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try access.writeCoordinatedData(encoder.encode(person), personURL)
            personWritten = true
            // Thumbnail cleanup/replacement remains best effort, as in synchronous CRUD.
            do {
                try access.removeCoordinatedItem(embeddingURL)
                changedThumbnailURLs.append(embeddingURL)
            } catch {
                let failure = error as NSError
                if failure.domain != NSCocoaErrorDomain ||
                    ![NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(failure.code) {
                    thumbnailFailures[embeddingURL] = error.localizedDescription
                }
            }
            if let replacementData {
                do {
                    try access.writeCoordinatedData(replacementData, thumbnailURL)
                    changedThumbnailURLs.append(thumbnailURL)
                } catch { thumbnailFailures[thumbnailURL] = error.localizedDescription }
            }
        }
        return KnownPeopleEmbeddingRemovalResult(personWritten: personWritten,
            changedThumbnailURLs: changedThumbnailURLs, thumbnailFailures: thumbnailFailures, completion: completion)
    }

    func export(
        people: [KnownPerson],
        thumbnailsDirectory: URL,
        embeddingThumbnailsDirectory: URL,
        destinationURL: URL,
        exportedBy: String?
    ) async throws {
        await beginExclusiveAccess()
        defer { endExclusiveAccess() }
        try Task.checkCancellation()
        let tempDirectory = access.temporaryDirectory.appendingPathComponent(
            UUID().uuidString,
            isDirectory: true
        )
        defer { try? access.removeItem(tempDirectory) }

        let temporaryThumbnails = tempDirectory.appendingPathComponent("thumbnails", isDirectory: true)
        let temporaryEmbeddingThumbnails = tempDirectory.appendingPathComponent(
            "embedding_thumbnails",
            isDirectory: true
        )
        try access.createDirectory(temporaryThumbnails)
        try access.createDirectory(temporaryEmbeddingThumbnails)

        let embeddingCount = people.reduce(0) { $0 + $1.embeddings.count }
        let manifest = KnownPeopleManifest(
            exportedBy: exportedBy,
            peopleCount: people.count,
            embeddingCount: embeddingCount
        )
        try access.writeData(
            JSONEncoder().encode(manifest),
            tempDirectory.appendingPathComponent("manifest.json")
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try access.writeData(
            encoder.encode(people),
            tempDirectory.appendingPathComponent("people.json")
        )

        for person in people {
            try Task.checkCancellation()
            let thumbnail = thumbnailsDirectory.appendingPathComponent("\(person.id.uuidString).jpg")
            if access.itemExists(thumbnail),
               let data = try? access.readCoordinatedData(thumbnail) {
                try access.writeData(
                    data,
                    temporaryThumbnails.appendingPathComponent("\(person.id.uuidString).jpg")
                )
            }
            try Task.checkCancellation()

            for embedding in person.embeddings {
                try Task.checkCancellation()
                let thumbnail = embeddingThumbnailsDirectory.appendingPathComponent(
                    "\(embedding.id.uuidString).jpg"
                )
                if access.itemExists(thumbnail),
                   let data = try? access.readCoordinatedData(thumbnail) {
                    try access.writeData(
                        data,
                        temporaryEmbeddingThumbnails.appendingPathComponent(
                            "\(embedding.id.uuidString).jpg"
                        )
                    )
                }
                try Task.checkCancellation()
            }
        }

        let parentDir = destinationURL.deletingLastPathComponent()
        let stagedArchive = parentDir.appendingPathComponent(
            ".\(destinationURL.lastPathComponent).\(UUID().uuidString).partial"
        )
        defer { try? access.removeItem(stagedArchive) }

        try await access.runDitto([
            "-c", "-k", "--keepParent", tempDirectory.path, stagedArchive.path
        ])
        try Task.checkCancellation()

        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: destinationURL.path) {
            _ = try fileManager.replaceItemAt(destinationURL, withItemAt: stagedArchive)
        } else {
            try fileManager.moveItem(at: stagedArchive, to: destinationURL)
        }
        try Task.checkCancellation()
    }

    func prepareImport(sourceURL: URL) async throws -> KnownPeopleArchiveImportPayload {
        await beginExclusiveAccess()
        defer { endExclusiveAccess() }
        try Task.checkCancellation()
        let tempDirectory = access.temporaryDirectory.appendingPathComponent(
            UUID().uuidString,
            isDirectory: true
        )
        defer { try? access.removeItem(tempDirectory) }
        try access.createDirectory(tempDirectory)

        try await access.runDitto(["-x", "-k", sourceURL.path, tempDirectory.path])
        try Task.checkCancellation()

        // Flat archives contain thumbnail directories too, so a directory alone does not
        // identify the payload. Prefer the root; otherwise require one unambiguous wrapper.
        let extractedDirectory: URL
        let hasRootPeople = access.itemExists(tempDirectory.appendingPathComponent("people.json"))
        try Task.checkCancellation()
        if hasRootPeople {
            extractedDirectory = tempDirectory
        } else {
            let contents = try access.contentsOfDirectory(tempDirectory)
            try Task.checkCancellation()
            var candidates: [URL] = []
            for entry in contents {
                try Task.checkCancellation()
                let isDirectory = access.isDirectory(entry)
                try Task.checkCancellation()
                if isDirectory {
                    let hasPeople = access.itemExists(entry.appendingPathComponent("people.json"))
                    try Task.checkCancellation()
                    if hasPeople { candidates.append(entry) }
                }
            }
            try Task.checkCancellation()
            guard candidates.count == 1, let candidate = candidates.first else {
                throw NSError(domain: "KnownPeopleService", code: candidates.isEmpty ? 3 : 4, userInfo: [
                    NSLocalizedDescriptionKey: candidates.isEmpty
                        ? String(localized: "Invalid archive: missing people.json")
                        : String(localized: "Invalid archive: multiple folders contain people.json")
                ])
            }
            extractedDirectory = candidate
        }

        let peopleURL = extractedDirectory.appendingPathComponent("people.json")
        guard SafePathComponent.isContained(peopleURL, in: tempDirectory),
              (try? peopleURL.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else {
            throw GuardedZipExtraction.ExtractionError.unsafeEntry
        }
        try Task.checkCancellation()
        let peopleData = try access.readData(peopleURL)
        try Task.checkCancellation()
        let people = try JSONDecoder().decode([KnownPerson].self, from: peopleData)
        let thumbnailsDirectory = extractedDirectory.appendingPathComponent("thumbnails", isDirectory: true)
        let embeddingThumbnailsDirectory = extractedDirectory.appendingPathComponent(
            "embedding_thumbnails",
            isDirectory: true
        )
        var personThumbnails: [UUID: Data] = [:]
        var embeddingThumbnails: [UUID: Data] = [:]

        for person in people {
            try Task.checkCancellation()
            let thumbnail = thumbnailsDirectory.appendingPathComponent("\(person.id.uuidString).jpg")
            if access.itemExists(thumbnail),
               SafePathComponent.isContained(thumbnail, in: tempDirectory),
               (try? thumbnail.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true,
               let data = try? access.readData(thumbnail) {
                personThumbnails[person.id] = data
            }
            try Task.checkCancellation()

            for embedding in person.embeddings {
                try Task.checkCancellation()
                let thumbnail = embeddingThumbnailsDirectory.appendingPathComponent(
                    "\(embedding.id.uuidString).jpg"
                )
                if access.itemExists(thumbnail),
                   SafePathComponent.isContained(thumbnail, in: tempDirectory),
                   (try? thumbnail.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true,
                   let data = try? access.readData(thumbnail) {
                    embeddingThumbnails[embedding.id] = data
                }
                try Task.checkCancellation()
            }
        }

        return KnownPeopleArchiveImportPayload(
            people: people,
            personThumbnails: personThumbnails,
            embeddingThumbnails: embeddingThumbnails
        )
    }

    /// Persists the filtered archive payload on the actor after preparation. Each person file is
    /// the durable commit boundary; thumbnail failures retain the historical best-effort behavior,
    /// while cancellation and person-write failures return the exact committed prefix.
    func commitImport(
        _ request: KnownPeopleArchiveImportCommitRequest
    ) async -> KnownPeopleArchiveImportCommitResult {
        await beginExclusiveAccess()
        defer { endExclusiveAccess() }
        let interval = signposter.beginInterval(
            "Commit",
            id: signposter.makeSignpostID()
        )
        let peopleDirectory = request.storageRoot.appendingPathComponent("people", isDirectory: true)
        let thumbnailsDirectory = request.storageRoot.appendingPathComponent("thumbnails", isDirectory: true)
        let embeddingThumbnailsDirectory = request.storageRoot.appendingPathComponent(
            "embedding_thumbnails",
            isDirectory: true
        )
        var committedPeople: [KnownPerson] = []
        var committedFileURLs: [URL] = []
        var committedThumbnailURLs: [URL] = []
        var failedThumbnailCount = 0

        func evidence() -> KnownPeopleArchiveImportCommitEvidence {
            KnownPeopleArchiveImportCommitEvidence(
                requestID: request.requestID,
                storageRoot: request.storageRoot,
                requestedPersonCount: request.people.count,
                committedPeople: committedPeople,
                committedFileURLs: committedFileURLs,
                committedThumbnailURLs: committedThumbnailURLs,
                failedThumbnailCount: failedThumbnailCount
            )
        }

        func cancelled() -> KnownPeopleArchiveImportCommitResult {
            let snapshot = evidence()
            signposter.endInterval(
                "Commit",
                interval,
                "result=cancelled requested=\(snapshot.requestedPersonCount) committed=\(snapshot.committedPeople.count) thumbnails=\(snapshot.committedThumbnailURLs.count) thumbnailFailures=\(snapshot.failedThumbnailCount)"
            )
            return .cancelled(snapshot)
        }

        guard !Task.isCancelled else { return cancelled() }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        for person in request.people {
            guard !Task.isCancelled else { return cancelled() }
            let personURL = peopleDirectory.appendingPathComponent("\(person.id.uuidString).json")
            let markerURL = peopleDirectory.appendingPathComponent("\(person.id.uuidString).deleted")
            // The cache omits unreadable records and deleted people. Neither is a
            // vacant destination: preserve the original bytes and deletion intent.
            // Probe under serialized commit ownership, off MainActor and before thumbnails.
            let recordExists = access.destinationExists(personURL)
            guard !Task.isCancelled else { return cancelled() }
            if recordExists { continue }
            let markerExists = access.destinationExists(markerURL)
            guard !Task.isCancelled else { return cancelled() }
            if markerExists { continue }

            if let data = request.personThumbnails[person.id] {
                let url = thumbnailsDirectory.appendingPathComponent("\(person.id.uuidString).jpg")
                do {
                    try access.writeCoordinatedData(data, url)
                    committedThumbnailURLs.append(url)
                } catch {
                    failedThumbnailCount += 1
                }
                guard !Task.isCancelled else { return cancelled() }
            }

            for embedding in person.embeddings {
                guard !Task.isCancelled else { return cancelled() }
                guard let data = request.embeddingThumbnails[embedding.id] else { continue }
                let url = embeddingThumbnailsDirectory.appendingPathComponent(
                    "\(embedding.id.uuidString).jpg"
                )
                do {
                    try access.writeCoordinatedData(data, url)
                    committedThumbnailURLs.append(url)
                } catch {
                    failedThumbnailCount += 1
                }
                guard !Task.isCancelled else { return cancelled() }
            }

            do {
                try access.writeCoordinatedData(try encoder.encode(person), personURL)
            } catch {
                let snapshot = evidence()
                signposter.endInterval(
                    "Commit",
                    interval,
                    "result=failed requested=\(snapshot.requestedPersonCount) committed=\(snapshot.committedPeople.count) thumbnails=\(snapshot.committedThumbnailURLs.count) thumbnailFailures=\(snapshot.failedThumbnailCount)"
                )
                return .failed(snapshot, message: error.localizedDescription)
            }
            committedPeople.append(person)
            committedFileURLs.append(personURL)
            guard !Task.isCancelled else { return cancelled() }
        }

        let snapshot = evidence()
        signposter.endInterval(
            "Commit",
            interval,
            "result=complete requested=\(snapshot.requestedPersonCount) committed=\(snapshot.committedPeople.count) thumbnails=\(snapshot.committedThumbnailURLs.count) thumbnailFailures=\(snapshot.failedThumbnailCount)"
        )
        return .complete(snapshot)
    }

    private func beginExclusiveAccess() async {
        if !hasExclusiveAccess {
            hasExclusiveAccess = true
            return
        }
        await withCheckedContinuation { continuation in
            accessWaiters.append(continuation)
        }
    }

    private func endExclusiveAccess() {
        guard !accessWaiters.isEmpty else {
            hasExclusiveAccess = false
            return
        }
        accessWaiters.removeFirst().resume()
    }
}

/// File operations used by the one-shot embedding-space migration. Keeping the
/// whole transaction behind one seam lets tests prove that backup verification
/// and reset failures never advance the migration stamp.
struct KnownPeopleEmbeddingMigrationIO {
    var contentsOfDirectory: (URL) throws -> [URL]
    var mergeCopy: (URL, URL) throws -> Void
    var readData: (URL) throws -> Data
    var removeItem: (URL) throws -> Void
    var ensureDirectory: (URL) throws -> Void
    var backupURL: (URL, Int?, Int, Date) -> URL

    static let live = KnownPeopleEmbeddingMigrationIO(
        contentsOfDirectory: CloudCoordinatedIO.contentsOfDirectory,
        mergeCopy: CloudCoordinatedIO.mergeCopy,
        readData: CloudCoordinatedIO.readData,
        removeItem: CloudCoordinatedIO.removeItem,
        ensureDirectory: CloudCoordinatedIO.ensureDirectory,
        backupURL: { source, stored, _, date in
            let timestamp = ISO8601DateFormatter().string(from: date)
                .replacingOccurrences(of: ":", with: "-")
            return source.deletingLastPathComponent()
                .appendingPathComponent(
                    "\(source.lastPathComponent).backup-embv\(stored.map(String.init) ?? "1")-\(timestamp)",
                    isDirectory: true
                )
        }
    )
}

private enum KnownPeopleEmbeddingMigrationError: LocalizedError {
    case backupDoesNotMatch(String)

    var errorDescription: String? {
        switch self {
        case .backupDoesNotMatch(let relativePath):
            return String(localized: "The Known People backup could not be verified at \(relativePath).")
        }
    }
}

nonisolated struct KnownPeopleLocalInterchangePreparationResult: Sendable {
    let capture: KnownPeopleLocalStoreSnapshotCapture?
    let identityAssignment: KnownPeopleManagedStoreReplacementResult?
    let failure: String?
    let wasCancelled: Bool

    var isReady: Bool { capture != nil && failure == nil && !wasCancelled }
}

nonisolated struct KnownPeopleLocalInterchangePreparationAccess: Sendable {
    var initialCapture = KnownPeopleLocalStoreSnapshotAccess()
    var identityAssignment = KnownPeopleLocalIdentityAssignmentAccess()
    var replacement = KnownPeopleManagedStoreReplacementAccess()
    var beforeFinalRecapture: @Sendable () throws -> Void = {}
    var finalCapture = KnownPeopleLocalStoreSnapshotAccess()
}

@MainActor
final class KnownPeopleService {

    // MARK: - Singleton

    static let shared = KnownPeopleService()

    // MARK: - Storage Paths

    /// Local fallback location: `<App Support>/Aagedal Photo Agent/KnownPeople`.
    nonisolated static var localKnownPeopleDirectory: URL {
        AppPaths.applicationSupport.appendingPathComponent("KnownPeople", isDirectory: true)
    }

    /// True when `root` is the shared iCloud library (legacy root or a generation), not the
    /// local store or a test override. Mirrors `knownPeopleDirectory`'s resolution order.
    static func isICloudKnownPeopleRoot(_ root: URL) -> Bool {
        if let override = storageOverrideURL {
            return isICloudKnownPeopleRootOverrideForTesting
                && override.standardizedFileURL == root.standardizedFileURL
        }
        guard testProcessFallbackDirectory == nil else { return false }
        return root.standardizedFileURL != localKnownPeopleDirectory.standardizedFileURL
    }

    /// Test-only: lets a test mark its `storageOverrideURL` as an iCloud root.
    static var isICloudKnownPeopleRootOverrideForTesting = false

    /// Test-only seam: when set, overrides the resolved storage root so unit
    /// tests can point the singleton at a temp directory without touching the
    /// iCloud/local preference. Production code never sets this. After changing
    /// it, call `reloadAfterStorageChange()` to drop the cache.
    static var storageOverrideURL: URL?

    /// Process-wide fallback used by the test host whenever a focused test has
    /// not installed its own override. This prevents teardown/reload code and
    /// unrelated suites from ever resolving the user's live local or iCloud
    /// Known People store.
    private static let testProcessFallbackDirectory: URL? = {
        guard AppPaths.isTestProcess else { return nil }
        return FileManager.default.temporaryDirectory.appendingPathComponent(
            "KnownPeople-TestFallback-\(ProcessInfo.processInfo.processIdentifier)",
            isDirectory: true
        )
    }()

    /// Test-only failure injection for the shared durable deletion transaction.
    /// Production always uses coordinated iCloud-safe file operations.
    static var deletionIO = DurableDeletionIO.live

    /// Test-only failure injection for the embedding-space migration.
    static var embeddingMigrationIO = KnownPeopleEmbeddingMigrationIO.live

    /// Embeddings must remain untouched until the corresponding model is present and
    /// verified. The on-demand installer re-triggers loading only after its atomic commit.
    static var embeddingMigrationModelReadiness: () -> Bool = {
        CoreMLFaceEmbedder.shared.availability.isAvailable
    }

    /// Injectable so focused migration tests do not mutate launch UI state.
    static var migrationRecoveryNotices = MigrationRecoveryNoticeCenter.shared

    /// How long a deletion tombstone is honored before it is garbage-collected.
    /// While present, a person's file is suppressed so a peer that still holds
    /// the person can't resurrect it; after the window a re-synced file could
    /// reappear (accepted as rare — a peer offline longer than this).
    private static let tombstoneRetention: TimeInterval = 30 * 24 * 60 * 60

    /// Resolved storage root, cached after first use. Resolving it does a
    /// ubiquity-container lookup plus coordinated `ensureDirectory` calls (root +
    /// people + both thumbnail subfolders), all of which are wasted if repeated
    /// on every access — and these accessors are hit per-cell in the face grids.
    /// Cleared by `reloadAfterStorageChange()` when the backing store toggles.
    private var cachedDirectory: URL?
    private var storageRevision: UInt64 = 0
    // Local thumbnail mutations invalidate suspended reads without cancelling archive imports,
    // which also use storageRevision to reject stale publication.
    private var thumbnailContentRevision: UInt64 = 0
    private let thumbnailLoader: KnownPeopleThumbnailLoadService
    private let archiveService: KnownPeopleArchiveService
    private final class WeakService {
        weak var value: KnownPeopleService?
        init(_ value: KnownPeopleService) { self.value = value }
    }
    private static var instances: [WeakService] = []

    /// Only already-resolved peers can have cached images or an admitted read. Avoid resolving
    /// cold peers here: doing so would create directories and perform routing work on MainActor.
    private func invalidatePeerThumbnails(at root: URL) {
        Self.instances.removeAll { $0.value == nil }
        for instance in Self.instances {
            guard let peer = instance.value, peer !== self,
                  peer.cachedDirectory?.standardizedFileURL == root.standardizedFileURL else { continue }
            peer.thumbnailContentRevision &+= 1
            peer.personThumbnailCache.removeAllObjects()
            peer.embeddingThumbnailCache.removeAllObjects()
        }
    }

    /// Invalidate derived record state only after a durable transition. Do not change storage
    /// revisions: unrelated CRUD must not cancel an admitted archive import. Peers reload on
    /// their next access, and unresolved services remain cold (no routing or disk work here).
    private func invalidatePeerDatabases(at root: URL) {
        Self.instances.removeAll { $0.value == nil }
        for instance in Self.instances {
            guard let peer = instance.value, peer !== self,
                  peer.cachedDirectory?.standardizedFileURL == root.standardizedFileURL else { continue }
            peer.database = nil
            peer.clearFeaturePrintCache()
            // A peer's in-flight background read may predate this write: read again.
            if peer.backgroundReloadID != nil { peer.scheduleBackgroundDatabaseReload() }
        }
    }

    /// A whole-root replacement invalidates every read generation, including suspended
    /// thumbnail work and imports admitted against the displaced tree.
    static func invalidateAfterManagedStoreReplacement(at root: URL) {
        let normalizedRoot = root.standardizedFileURL
        managedStoreGenerations[normalizedRoot, default: 0] &+= 1
        instances.removeAll { $0.value == nil }
        for instance in instances {
            guard let service = instance.value,
                  service.cachedDirectory?.standardizedFileURL == root.standardizedFileURL else { continue }
            service.storageRevision &+= 1
            service.thumbnailContentRevision &+= 1
            service.database = nil
            service.peopleIndex = [:]
            service.clearFeaturePrintCache()
            service.personThumbnailCache.removeAllObjects()
            service.embeddingThumbnailCache.removeAllObjects()
            service.recentLocalWrites.removeAll()
        }
    }

    // Process-wide ownership covers every KnownPeopleService instance, including injected
    // archive actors. Keep admission, duplicate filtering, commit and publication ordered.
    // The archive actor serializes file work but yields back to MainActor between these stages.
    private static var importInProgress = false
    private enum ImportWaiter {
        case ordinary(CheckedContinuation<Void, Never>)
        case cancellable(UUID, CheckedContinuation<Void, any Error>)

        func resume() {
            switch self {
            case .ordinary(let continuation): continuation.resume()
            case .cancellable(_, let continuation): continuation.resume()
            }
        }
    }
    private static var importWaiters: [ImportWaiter] = []
    // Reserve destination paths before yielding to the archive actor. Synchronous local
    // writers cannot wait for that actor without blocking MainActor, so overlapping writes
    // return a retryable error; unrelated records remain editable.
    private static weak var importCommitOwner: KnownPeopleService?
    private static var importCommitRoot: URL?
    private static var importReservedURLs: Set<URL> = []
    // Whole-store deletion and legacy migration exclude new identities as well as existing paths.
    private static var clearReservedRoot: URL?
    // Managed replacements retain independent whole-root ownership so cleanup from an older
    // import cannot clear their reservation while the replacement actor is suspended.
    private static var managedReplacementReservedRoots: Set<URL> = []
    private static var managedStoreGenerations: [URL: UInt64] = [:]

    private static func isReservedDestination(_ url: URL) -> Bool {
        let destinationCandidates = [url.standardizedFileURL.pathComponents,
                                     canonicalPathComponents(url)]
        for root in ([clearReservedRoot].compactMap { $0 } + Array(managedReplacementReservedRoots)) {
            let rootCandidates = [root.standardizedFileURL.pathComponents,
                                  canonicalPathComponents(root)]
            if destinationCandidates.contains(where: { destination in
                rootCandidates.contains(where: { root in
                    destination.count >= root.count
                        && Array(destination.prefix(root.count)) == root
                })
            }) { return true }
        }
        return importReservedURLs.contains(url.standardizedFileURL)
    }

    /// Resolve aliases in the longest existing prefix while retaining missing descendants.
    private static func canonicalPathComponents(_ url: URL) -> [String] {
        var existing = url.standardizedFileURL
        var suffix: [String] = []
        while true {
            if let pointer = realpath(existing.path, nil) {
                defer { free(pointer) }
                let base = URL(fileURLWithPath: String(cString: pointer), isDirectory: true).pathComponents
                return base + suffix
            }
            let parent = existing.deletingLastPathComponent()
            guard parent.path != existing.path else { return url.standardizedFileURL.pathComponents }
            suffix.insert(existing.lastPathComponent, at: 0)
            existing = parent
        }
    }
    static func replacementReservationCovers(_ url: URL) -> Bool {
        isReservedDestination(url)
    }
    /// Focused test observation for cancellation/FIFO behavior. No waiter identity escapes.
    static var cancellableImportWaiterCount: Int {
        importWaiters.reduce(into: 0) { count, waiter in
            if case .cancellable = waiter { count += 1 }
        }
    }
    private static var deferredThumbnailDeletions: [URL: UInt64] = [:]
    private struct DeferredImportAction {
        let root: URL
        let generation: UInt64
        let action: () -> Void
    }
    private static var deferredImportActions: [DeferredImportAction] = []

    private static func managedStoreGeneration(for root: URL) -> UInt64 {
        managedStoreGenerations[root.standardizedFileURL, default: 0]
    }

    private func requireLocalWriteAdmission(to url: URL) throws {
        guard !Self.isReservedDestination(url) else {
            throw importBusyError()
        }
    }

    private func importBusyError() -> NSError {
        NSError(domain: "KnownPeopleService", code: 11, userInfo: [
            NSLocalizedDescriptionKey: String(localized: "A Known People update is in progress. Try again when it finishes.")
        ])
    }

    private func reserveImportDestinations(_ people: [KnownPerson], root: URL) {
        Self.importCommitOwner = self
        Self.importCommitRoot = root.standardizedFileURL
        for person in people {
            for path in ["people/\(person.id.uuidString).json", "people/\(person.id.uuidString).deleted",
                         "thumbnails/\(person.id.uuidString).jpg"] {
                Self.importReservedURLs.insert(root.appendingPathComponent(path).standardizedFileURL)
            }
            for embedding in person.embeddings {
                Self.importReservedURLs.insert(root.appendingPathComponent(
                    "embedding_thumbnails/\(embedding.id.uuidString).jpg"
                ).standardizedFileURL)
            }
        }
    }

    private func releaseImportDestinations() async {
        // Keep reservations until all queued removals finish. MainActor may admit more
        // deletion requests while the worker is suspended; drain those in another batch.
        while !Self.deferredThumbnailDeletions.isEmpty {
            let entries = Self.deferredThumbnailDeletions
            Self.deferredThumbnailDeletions.removeAll()
            let urls = Set(entries.compactMap { url, generation in
                generation == Self.managedStoreGeneration(for:
                    url.deletingLastPathComponent().deletingLastPathComponent()) ? url : nil
            })
            await archiveService.removeDeferredThumbnails(at: urls)
            for url in urls {
                invalidatePeerThumbnails(at: url.deletingLastPathComponent().deletingLastPathComponent())
            }
            // Reads can start during cleanup, including on a different service instance.
            // Invalidate after durable removal so none can republish removed bytes.
            thumbnailContentRevision &+= 1
            personThumbnailCache.removeAllObjects()
            embeddingThumbnailCache.removeAllObjects()
        }
        Self.importCommitOwner = nil
        Self.importCommitRoot = nil
        Self.importReservedURLs.removeAll()
        Self.clearReservedRoot = nil
        let actions = Self.deferredImportActions
        Self.deferredImportActions.removeAll()
        // Replay each originating instance's invalidation/events after durable publication.
        // The callbacks retain the original URL; remote changes recheck the current root.
        for action in actions where action.generation == Self.managedStoreGeneration(for: action.root) {
            action.action()
        }
    }

    private func deferThumbnailDeletion(at url: URL) {
        let root = url.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL
        let generation = Self.managedStoreGeneration(for: root)
        Self.deferredThumbnailDeletions[url.standardizedFileURL] = generation
        Self.deferredImportActions.append(DeferredImportAction(root: root, generation: generation) { [weak self] in
            guard let self else { return }
            self.thumbnailContentRevision &+= 1
            self.personThumbnailCache.removeAllObjects()
            self.embeddingThumbnailCache.removeAllObjects()
        })
    }

    /// Off-main snapshot assembly used by `reloadAfterStorageChange`. Injectable so tests can
    /// hold a read open while a remote change lands.
    typealias SnapshotReader = @Sendable (URL) async -> KnownPeopleDatabaseSnapshotReader.Outcome
    private let snapshotReader: SnapshotReader

    init(
        thumbnailLoader: KnownPeopleThumbnailLoadService = .shared,
        archiveService: KnownPeopleArchiveService = .shared,
        snapshotReader: @escaping SnapshotReader = { await KnownPeopleDatabaseSnapshotReader.read(root: $0) }
    ) {
        self.thumbnailLoader = thumbnailLoader
        self.archiveService = archiveService
        self.snapshotReader = snapshotReader
        Self.instances.removeAll { $0.value == nil }
        Self.instances.append(WeakService(self))
    }

    private var knownPeopleDirectory: URL {
        if let cached = cachedDirectory { return cached }
        let url: URL
        if let override = Self.storageOverrideURL {
            url = override
        } else if let testFallback = Self.testProcessFallbackDirectory {
            url = testFallback
        } else if AppDefaults.store.bool(forKey: UserDefaultsKeys.knownPeopleICloudEnabled),
                  let cloud = AppPaths.iCloudKnownPeopleURL {
            if let text = AppDefaults.store.string(
                forKey: UserDefaultsKeys.knownPeopleICloudGenerationID
            ), text == text.lowercased(), let generationID = UUID(uuidString: text),
               generationID.uuidString.lowercased() == text {
                url = cloud.appendingPathComponent(
                    KnownPeopleCloudGenerationPointer.generationsDirectory,
                    isDirectory: true
                ).appendingPathComponent(text, isDirectory: true)
            } else {
                url = cloud
            }
        } else {
            url = Self.localKnownPeopleDirectory
        }
        // Ensure the root and all subfolders once, here, so the per-access
        // accessors below can stay coordination-free. (Writes additionally
        // ensure their own parent via CloudCoordinatedIO.writeData.)
        if !Self.isReservedDestination(url) {
            try? CloudCoordinatedIO.ensureDirectory(url)
            try? CloudCoordinatedIO.ensureDirectory(url.appendingPathComponent("people", isDirectory: true))
            try? CloudCoordinatedIO.ensureDirectory(url.appendingPathComponent("thumbnails", isDirectory: true))
            try? CloudCoordinatedIO.ensureDirectory(url.appendingPathComponent("embedding_thumbnails", isDirectory: true))
        }
        cachedDirectory = url
        return url
    }

    /// Drops in-memory state after the backing directory changes (iCloud sync toggled on/off,
    /// the cloud watcher resolving the container, a model install) and re-reads the store.
    ///
    /// The re-read no longer runs synchronously here: coordinated reads + decode of every person
    /// file blocked the main thread (at launch, via the cloud watcher). The snapshot is assembled
    /// off-main and published with `.knownPeopleDatabaseDidChange` when it lands. The previous
    /// snapshot is still dropped immediately: serving it during the read window would let a
    /// synchronous mutation write a stale record over newer synced data. A caller that needs the
    /// data before the background read finishes therefore falls back to the synchronous load
    /// (exactly the old behaviour), and the background result is discarded in that case.
    /// Stores that need repair writes (legacy migration, conflict merges, embedding migration,
    /// tombstone GC) are left cold and repaired by that first synchronous load.
    ///
    /// `.knownPeopleDatabaseDidChange` is posted when the background read lands (or fails), not
    /// here: posting while the database is cold made every open People view run the synchronous
    /// load on the main thread, which then also discarded the background result.
    func reloadAfterStorageChange(resolvedStorageURL: URL? = nil) {
        storageRevision &+= 1
        cachedDirectory = resolvedStorageURL
        database = nil
        peopleIndex = [:]
        featurePrintCache.removeAllObjects()
        personThumbnailCache.removeAllObjects()
        embeddingThumbnailCache.removeAllObjects()
        scheduleBackgroundDatabaseReload()
    }

    /// In-flight off-main reload started by `reloadAfterStorageChange`.
    private var backgroundReloadTask: Task<Void, Never>?
    /// Identity of the current background read; a replaced or finished read clears nothing
    /// that belongs to its successor.
    private var backgroundReloadID: UUID?
    /// Bumped on every `database` assignment, and by remote record events that arrive while the
    /// database is cold, so a background snapshot never publishes records that were loaded,
    /// mutated, invalidated or remotely changed after its read began.
    private var databaseGeneration: UInt64 = 0

    /// Whether an off-main reload is still pending (tests/diagnostics).
    var isBackgroundDatabaseReloadPending: Bool { backgroundReloadID != nil }

    /// Awaits the in-flight background reload, including any re-read it was replaced by.
    func waitForBackgroundDatabaseReload() async {
        while let task = backgroundReloadTask, backgroundReloadID != nil {
            await task.value
            if backgroundReloadTask == task { return }
        }
    }

    private func scheduleBackgroundDatabaseReload() {
        backgroundReloadTask?.cancel()
        let id = UUID()
        backgroundReloadID = id
        let revision = storageRevision
        // Captured while `database` is known to be nil (dropped by the caller).
        let generation = databaseGeneration
        backgroundReloadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var outcome: KnownPeopleDatabaseSnapshotReader.Outcome?
            var root: URL?
            if let resolved = try? await self.resolveDirectoryInBackground(),
               !Task.isCancelled, revision == self.storageRevision,
               generation == self.databaseGeneration {
                root = resolved
                // Repairs (embedding-space migration included) stay on the existing lazy path.
                outcome = self.embeddingVersionNeedsMigration
                    ? .needsRepair
                    : await self.snapshotReader(resolved)
            }
            // Superseded by a newer reload or a re-read: that one publishes.
            guard self.backgroundReloadID == id else { return }
            self.backgroundReloadID = nil
            self.backgroundReloadTask = nil
            // A whole-store replacement moved the revision; its owner publishes.
            guard !Task.isCancelled, revision == self.storageRevision else { return }
            // A synchronous load or mutation already installed fresher state (and posted).
            guard generation == self.databaseGeneration else { return }
            if let root, case .clean(let loaded) = outcome,
               // Mirror loadDatabase(): never cache a listing while an import, reset or
               // migration owns this root.
               !Self.isReservedDestination(root),
               Self.importCommitRoot != root.standardizedFileURL {
                self.database = loaded
            }
            // Clean result, repair needed (left cold, repaired by the next synchronous load,
            // exactly as before) or failure: observers re-read now.
            NotificationCenter.default.post(name: .knownPeopleDatabaseDidChange, object: nil)
        }
    }

    /// A remote record event reached this service while its database was cold. A background read
    /// in flight may already have read the old file, so invalidate it and read again.
    private func invalidateColdSnapshotForRemoteChange() {
        databaseGeneration &+= 1
        if backgroundReloadID != nil {
            scheduleBackgroundDatabaseReload()
        }
    }

    private var embeddingVersionNeedsMigration: Bool {
        AppDefaults.store.object(forKey: UserDefaultsKeys.knownPeopleEmbeddingVersion) as? Int
            != FaceRecognitionDefaults.embeddingVersion
    }

    // MARK: - Per-person file layout

    /// Directory holding one `<uuid>.json` per person (and `<uuid>.deleted`
    /// tombstones). This is the source of truth; the "database" is its listing.
    private var peopleDirectory: URL {
        knownPeopleDirectory.appendingPathComponent("people", isDirectory: true)
    }

    private func personFileURL(for personID: UUID) -> URL {
        peopleDirectory.appendingPathComponent("\(personID.uuidString).json")
    }

    private func tombstoneURL(for personID: UUID) -> URL {
        peopleDirectory.appendingPathComponent("\(personID.uuidString).deleted")
    }

    /// Legacy single-file store, retired after the one-shot migration in
    /// `migrateLegacyDatabaseIfNeeded()`.
    private var legacyDatabaseFileURL: URL {
        knownPeopleDirectory.appendingPathComponent("database.json")
    }

    // MARK: - Self-write filtering

    /// Paths this device wrote recently, mapped to the write time. The remote
    /// watcher consults this so it doesn't react to our own saves. Entries are
    /// pruned by age (`selfWriteWindow`); the map only ever holds a handful.
    private var recentLocalWrites: [String: Date] = [:]
    private static let selfWriteWindow: TimeInterval = 10
    /// Tolerance between our recorded write time and the change date the
    /// metadata query reports for the same write.
    private static let selfWriteTolerance: TimeInterval = 3

    private func stampLocalWrite(_ url: URL) {
        let now = Date()
        recentLocalWrites[url.standardizedFileURL.path] = now
        // Opportunistic prune so the map can't grow unbounded.
        recentLocalWrites = recentLocalWrites.filter { now.timeIntervalSince($0.value) < Self.selfWriteWindow }
    }

    /// Whether a remote-change notification for `path` (with the file's reported
    /// `contentChangeDate`) is just an echo of a write this device made.
    func shouldSkipRemoteReload(path: String, contentChangeDate: Date?) -> Bool {
        let key = URL(fileURLWithPath: path).standardizedFileURL.path
        guard let stamped = recentLocalWrites[key] else { return false }
        let now = Date()
        if now.timeIntervalSince(stamped) >= Self.selfWriteWindow {
            recentLocalWrites[key] = nil
            return false
        }
        // If the watcher reports a change time at/just-after our write, treat it
        // as our echo. Without a change date, fall back to the recency window.
        guard let changeDate = contentChangeDate else { return true }
        return abs(changeDate.timeIntervalSince(stamped)) <= Self.selfWriteTolerance
    }

    private var thumbnailsDirectory: URL {
        knownPeopleDirectory.appendingPathComponent("thumbnails", isDirectory: true)
    }

    private func thumbnailURL(for personID: UUID) -> URL {
        thumbnailsDirectory.appendingPathComponent("\(personID.uuidString).jpg")
    }

    // MARK: - Embedding Thumbnail Storage

    private var embeddingThumbnailsDirectory: URL {
        knownPeopleDirectory.appendingPathComponent("embedding_thumbnails", isDirectory: true)
    }

    private func embeddingThumbnailURL(for embeddingID: UUID) -> URL {
        embeddingThumbnailsDirectory.appendingPathComponent("\(embeddingID.uuidString).jpg")
    }

    // MARK: - In-Memory Cache

    private var database: KnownPeopleDatabase? {
        didSet {
            databaseGeneration &+= 1
            rebuildPeopleIndex()
        }
    }
    private var peopleIndex: [UUID: Int] = [:]
    /// Boxed decoded embedding for `NSCache` (which requires class values).
    private final class CachedEmbedding { let vector: [Float]; init(_ v: [Float]) { self.vector = v } }
    private let featurePrintCache: NSCache<NSUUID, CachedEmbedding> = {
        let cache = NSCache<NSUUID, CachedEmbedding>()
        cache.countLimit = 4000
        return cache
    }()

    private let embeddingThumbnailCache: NSCache<NSUUID, NSImage> = {
        let cache = NSCache<NSUUID, NSImage>()
        cache.countLimit = 500
        cache.totalCostLimit = 5 * 1024 * 1024 // 5 MB
        return cache
    }()

    private let personThumbnailCache: NSCache<NSUUID, NSImage> = {
        let cache = NSCache<NSUUID, NSImage>()
        cache.countLimit = 500
        cache.totalCostLimit = 20 * 1024 * 1024
        return cache
    }()

    private func rebuildPeopleIndex() {
        guard let db = database else { peopleIndex = [:]; return }
        peopleIndex = Dictionary(uniqueKeysWithValues: db.people.enumerated().map { ($1.id, $0) })
    }

    // MARK: - Load

    /// Assembles the in-memory database from the per-person files in `people/`.
    /// The directory listing *is* the database — there is no single index file.
    /// Different people live in different files, so two devices editing unrelated
    /// people never clobber each other (the whole-file race this store had).
    func loadDatabase() -> KnownPeopleDatabase {
        if let cached = database {
            return cached
        }

        // A cold peer must not run repair/GC writes or cache an intermediate listing
        // while a whole-root reset or migration owns the filesystem. Existing snapshots remain
        // available until its durable result invalidates them.
        guard !Self.isReservedDestination(knownPeopleDirectory) else {
            return KnownPeopleDatabase()
        }
        let migratedLegacy = migrateLegacyDatabaseIfNeeded(notify: false)
        migrateEmbeddingVersionIfNeeded()

        let entries: [URL]
        if CloudCoordinatedIO.itemExists(at: peopleDirectory) {
            do {
                entries = try CloudCoordinatedIO.contentsOfDirectory(at: peopleDirectory)
            } catch {
                if isNoSuchFileError(error) {
                    entries = []
                } else {
                    knownPeopleLog.error("Failed to enumerate Known People directory: \(error.localizedDescription, privacy: .private)")
                    // Do not cache an empty database on transient I/O or coordinator errors.
                    return KnownPeopleDatabase()
                }
            }
        } else {
            entries = []
        }

        // Collect tombstones first so suppressed people are skipped on assembly.
        // GC expired markers in the same pass.
        let tombstoned = collectTombstones(in: entries)

        var resolvedAnyConflict = false
        var people: [KnownPerson] = []
        for url in entries where url.pathExtension == "json" {
            guard let person = loadPersonFile(
                at: url,
                notifyOnConflictWrite: false,
                didWriteConflictResolution: &resolvedAnyConflict
            ) else { continue }

            if tombstoned.contains(person.id) {
                // A peer re-synced a person we deleted. Honor the delete and
                // clean up the stray file so it doesn't keep reappearing.
                try? CloudCoordinatedIO.removeItem(at: url)
                continue
            }
            people.append(person)
        }

        let loaded = KnownPeopleDatabase(
            people: people,
            lastModified: people.map(\.updatedAt).max() ?? Date()
        )
        database = loaded
        if migratedLegacy || resolvedAnyConflict {
            NotificationCenter.default.post(name: .knownPeopleDatabaseDidChange, object: nil)
        }
        return loaded
    }

    private func isNoSuchFileError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain, nsError.code == NSFileReadNoSuchFileError {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain, nsError.code == Int(ENOENT) {
            return true
        }
        return false
    }

    /// Reads and decodes one person file, resolving any iCloud conflict versions
    /// first. Corrupt files are backed up and skipped (rather than aborting the
    /// whole load), mirroring `TemplateStorageService.loadAll`.
    private func loadPersonFile(at url: URL) -> KnownPerson? {
        var resolvedConflict = false
        return loadPersonFile(
            at: url,
            notifyOnConflictWrite: true,
            didWriteConflictResolution: &resolvedConflict
        )
    }

    private func loadPersonFile(
        at url: URL,
        notifyOnConflictWrite: Bool,
        didWriteConflictResolution: inout Bool
    ) -> KnownPerson? {
        if let resolved = resolveConflicts(at: url, notify: notifyOnConflictWrite) {
            didWriteConflictResolution = true
            return resolved
        }
        do {
            let data = try CloudCoordinatedIO.readData(at: url)
            let person = try JSONDecoder().decode(KnownPerson.self, from: data)
            guard person.id == personID(fromFileURL: url) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return person
        } catch {
            knownPeopleLog.error("Failed to load person file \(url.lastPathComponent, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)")
            backupCorruptFile(at: url)
            return nil
        }
    }

    private func backupCorruptFile(at url: URL) {
        guard let corrupt = try? CloudCoordinatedIO.readData(at: url) else { return }
        let directory = url.deletingLastPathComponent()
        let backupPrefix = "\(url.lastPathComponent).corrupt."
        if let siblings = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: []
        ) {
            for sibling in siblings where sibling.lastPathComponent.hasPrefix(backupPrefix) {
                if let existing = try? Data(contentsOf: sibling), existing == corrupt {
                    return
                }
            }
        }
        let timestamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        let backupURL = directory
            .appendingPathComponent("\(backupPrefix)\(timestamp)")
        try? CloudCoordinatedIO.writeData(corrupt, to: backupURL)
        knownPeopleLog.warning("Backed up corrupted file to \(backupURL.lastPathComponent, privacy: .private(mask: .hash))")
    }

    // MARK: - Write

    /// Persists ordinary synchronous CRUD and publishes self-write/change evidence.
    /// Worker-owned archive and thumbnail transactions publish their durable results separately.
    private func writePerson(_ person: KnownPerson, notify: Bool = true) throws {
        try requireLocalWriteAdmission(to: personFileURL(for: person.id))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(person)
        let url = personFileURL(for: person.id)
        try CloudCoordinatedIO.writeData(data, to: url)
        stampLocalWrite(url)
        invalidatePeerDatabases(at: knownPeopleDirectory)
        if notify {
            NotificationCenter.default.post(name: .knownPeopleDatabaseDidChange, object: nil)
        }
    }

    /// Load → mutate one person → write that one file → update cache. Replaces
    /// the old whole-file `mutateDatabase`. The transform may no-op (e.g. the
    /// person vanished); in that case nothing is written.
    /// - Returns: whether a write happened.
    @discardableResult
    private func mutatePerson(id personID: UUID, _ transform: (inout KnownPerson) throws -> Bool) throws -> Bool {
        try requireLocalWriteAdmission(to: personFileURL(for: personID))
        guard durablePerson(byID: personID) != nil,
              let index = peopleIndex[personID],
              var db = database,
              db.people.indices.contains(index) else {
            return false
        }
        var person = db.people[index]
        let changed = try transform(&person)
        guard changed else { return false }
        person.updatedAt = Date()
        try writePerson(person)
        db.people[index] = person
        db.lastModified = person.updatedAt
        database = db
        return true
    }

    // MARK: - Conflict resolution

    /// Deterministically merges several records of the *same* person (the local
    /// copy plus iCloud conflict versions): scalar fields come from the record
    /// with the highest `updatedAt`; `createdAt` keeps the earliest; embeddings
    /// are unioned by `id` and then deduped by `featurePrintData`.
    func mergePersonRecords(_ records: [KnownPerson]) -> KnownPerson {
        precondition(!records.isEmpty, "mergePersonRecords requires at least one record")
        let newest = records.max { $0.updatedAt < $1.updatedAt }!

        // Union embeddings by id (later-seen wins on id collision is irrelevant —
        // embeddings are immutable), preserving first-seen order, then dedup by
        // feature-print bytes.
        var byID: [UUID: PersonEmbedding] = [:]
        var orderedIDs: [UUID] = []
        for record in records {
            for embedding in record.embeddings where byID[embedding.id] == nil {
                byID[embedding.id] = embedding
                orderedIDs.append(embedding.id)
            }
        }
        let unioned = orderedIDs.compactMap { byID[$0] }
        let merged = dedupeEmbeddings(unioned)

        return KnownPerson(
            id: newest.id,
            name: newest.name,
            role: newest.role,
            notes: newest.notes,
            embeddings: merged,
            representativeThumbnailID: newest.representativeThumbnailID,
            createdAt: records.map(\.createdAt).min() ?? newest.createdAt,
            updatedAt: records.map(\.updatedAt).max() ?? newest.updatedAt,
            // Older app versions drop the note when they rewrite a record; keep any copy's.
            personNamesLink: newest.personNamesLink ?? records.lazy.compactMap(\.personNamesLink).first,
            negativeExamples: Self.normalizedNegatives(
                KnownPersonNegativeExample.merged(records.map { $0.negativeExamples ?? [] },
                    excludingGalleryData: Set(merged.map(\.featurePrintData)))
            )
        )
    }

    /// Nil instead of an empty list, so a record without negatives has no key for them.
    nonisolated static func normalizedNegatives(_ examples: [KnownPersonNegativeExample]) -> [KnownPersonNegativeExample]? {
        examples.isEmpty ? nil : examples
    }

    /// Drops embeddings whose `featurePrintData` duplicates an earlier one,
    /// keeping first occurrence. Shared by merge and the dedup-add paths.
    private func dedupeEmbeddings(_ embeddings: [PersonEmbedding]) -> [PersonEmbedding] {
        var seenData = Set<Data>()
        var result: [PersonEmbedding] = []
        for embedding in embeddings where seenData.insert(embedding.featurePrintData).inserted {
            result.append(embedding)
        }
        return result
    }

    /// If the file has unresolved iCloud conflict versions, merge them all into
    /// one record, rewrite the file, and clear only the captured conflict versions.
    /// Returns the durable merged person, or nil if there were no conflicts or any
    /// input/write failed (the caller then decodes the durable current file).
    /// No-op on local stores, which never have conflict versions.
    func resolveConflicts(
        at url: URL,
        access injectedAccess: KnownPeopleConflictAccess? = nil,
        notify: Bool = true
    ) -> KnownPerson? {
        let access = injectedAccess ?? KnownPeopleConflictAccess(
            versions: { url in
                (NSFileVersion.unresolvedConflictVersionsOfItem(at: url) ?? []).map { version in
                    KnownPeopleConflictVersion(url: version.url) {
                        version.isResolved = true
                        try version.remove()
                    }
                }
            },
            readCurrent: { try CloudCoordinatedIO.readData(at: $0) },
            readVersion: { try Data(contentsOf: $0) },
            writePerson: { try self.writePerson($0, notify: notify) }
        )
        let conflicts = access.versions(url)
        guard !conflicts.isEmpty,
              let expectedID = UUID(uuidString: url.deletingPathExtension().lastPathComponent) else {
            return nil
        }

        let decoder = JSONDecoder()
        var records: [KnownPerson] = []
        do {
            let current = try decoder.decode(KnownPerson.self, from: access.readCurrent(url))
            guard current.id == expectedID else { return nil }
            records.append(current)
            for version in conflicts {
                let person = try decoder.decode(KnownPerson.self, from: access.readVersion(version.url))
                guard person.id == expectedID else { return nil }
                records.append(person)
            }
        } catch {
            // Even one unavailable/corrupt version may contain unique data. Keep
            // all originals untouched until every input can be merged safely.
            knownPeopleLog.error("Preserving unreadable conflicts for \(url.lastPathComponent, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)")
            return nil
        }

        let merged = mergePersonRecords(records)
        do {
            try access.writePerson(merged)
        } catch {
            knownPeopleLog.error("Failed to write merged person \(url.lastPathComponent, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)")
            // The caller must keep displaying the durable current record.
            return nil
        }
        do {
            for version in conflicts { try version.resolve() }
            knownPeopleLog.info("Resolved \(conflicts.count, privacy: .public) conflict version(s) for \(url.lastPathComponent, privacy: .private(mask: .hash))")
        } catch {
            knownPeopleLog.error("Failed to resolve conflicts for \(url.lastPathComponent, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)")
        }
        return merged
    }

    // MARK: - Tombstones

    /// Returns the set of tombstoned person IDs, garbage-collecting any markers
    /// older than `tombstoneRetention` in the same pass.
    private func collectTombstones(in entries: [URL]) -> Set<UUID> {
        let decoder = JSONDecoder()
        let now = Date()
        var tombstoned = Set<UUID>()
        for url in entries where url.pathExtension == "deleted" {
            guard let data = try? CloudCoordinatedIO.readData(at: url),
                  let tombstone = try? decoder.decode(KnownPersonTombstone.self, from: data) else {
                // Unreadable marker — drop the id parsed from the filename if we
                // can, else just remove the junk file.
                if let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) {
                    tombstoned.insert(id)
                } else {
                    try? CloudCoordinatedIO.removeItem(at: url)
                }
                continue
            }
            // A marker belongs to its filename, just like a person record. Never let
            // mismatched payload bytes delete another identity or expire the marker.
            guard let fileID = personID(fromFileURL: url) else { continue }
            guard tombstone.id == fileID else {
                tombstoned.insert(fileID)
                continue
            }
            if now.timeIntervalSince(tombstone.deletedAt) >= Self.tombstoneRetention {
                try? CloudCoordinatedIO.removeItem(at: url)
            } else {
                tombstoned.insert(tombstone.id)
            }
        }
        return tombstoned
    }

    private func deleteRecordDurably(for personID: UUID) throws {
        try requireLocalWriteAdmission(to: personFileURL(for: personID))
        let tombstone = KnownPersonTombstone(id: personID)
        let url = tombstoneURL(for: personID)
        try DurableDeletionTransaction.execute(
            marker: tombstone,
            markerURL: url,
            recordURL: personFileURL(for: personID),
            markerMatches: { $0.id == personID },
            io: Self.deletionIO
        )
        stampLocalWrite(url)
        invalidatePeerDatabases(at: knownPeopleDirectory)
    }

    // MARK: - Migration

    /// One-shot migration of the legacy single `database.json` into per-person
    /// files. Idempotent by construction: it returns immediately when no legacy
    /// file exists, writes each person only if its file isn't already present
    /// (so it never clobbers newer per-person data synced from a peer), then
    /// retires `database.json`. The file-existence guard is more robust than a
    /// UserDefaults version stamp here, because the legacy file can live in
    /// either the local or the iCloud root depending on the sync toggle.
    @discardableResult
    func migrateLegacyDatabaseIfNeeded(notify: Bool = true) -> Bool {
        guard Self.importCommitRoot != knownPeopleDirectory.standardizedFileURL else { return false }
        let legacyURL = legacyDatabaseFileURL
        guard CloudCoordinatedIO.itemExists(at: legacyURL) else { return false }

        do {
            let data = try CloudCoordinatedIO.readData(at: legacyURL)
            let legacy = try JSONDecoder().decode(KnownPeopleDatabase.self, from: data)
            var wroteAny = false
            for person in legacy.people where !CloudCoordinatedIO.itemExists(at: personFileURL(for: person.id)) {
                try writePerson(person, notify: notify)
                wroteAny = true
            }
            try CloudCoordinatedIO.removeItem(at: legacyURL)
            knownPeopleLog.info("Migrated \(legacy.people.count, privacy: .public) people from legacy database.json to per-person files")
            return wroteAny
        } catch {
            knownPeopleLog.error("Legacy database migration failed: \(error.localizedDescription, privacy: .private)")
            return false
        }
    }

    /// The caller holds process-wide mutation admission. Reserve the entire root while
    /// its legacy records are read and copied, since synchronous peers cannot await the
    /// archive worker and must not create, remove or repair those destinations meanwhile.
    /// Embedding-space migration and per-person assembly remain with loadDatabase().
    private func prepareLegacyDatabaseForBackgroundMutation(expectedStorageRevision revision: UInt64) async throws {
        try Task.checkCancellation()
        guard revision == storageRevision else { throw CancellationError() }
        guard database == nil else { return }
        let root = try await resolveDirectoryInBackground()
        guard database == nil else { return }
        reserveImportDestinations([], root: root)
        Self.clearReservedRoot = root.standardizedFileURL
        let result = await archiveService.migrateLegacyDatabase(root: root)
        if !result.writtenPersonURLs.isEmpty {
            invalidatePeerDatabases(at: root)
            if revision == storageRevision {
                database = nil
                clearFeaturePrintCache()
                for url in result.writtenPersonURLs { stampLocalWrite(url) }
            }
        }
        if result.legacyRemoved, revision == storageRevision {
            stampLocalWrite(root.appendingPathComponent("database.json"))
        }
        await releaseImportDestinations()
        guard revision == storageRevision else { throw CancellationError() }
        if !result.writtenPersonURLs.isEmpty {
            NotificationCenter.default.post(name: .knownPeopleDatabaseDidChange, object: nil)
        }
        guard revision == storageRevision else { throw CancellationError() }
        try result.completion.get()
        try Task.checkCancellation()
    }

    // MARK: - Remote changes

    /// Applies remote changes to individual person files (from the iCloud
    /// metadata-query watcher) without dropping the whole in-memory database.
    /// Each entry is the changed file's URL and the change date the query
    /// reported (used to skip echoes of this device's own writes). For each file
    /// we resolve conflicts, re-read it, and update just that cache entry — or
    /// remove it for a tombstone / deleted file.
    func applyRemoteChanges(_ changes: [(url: URL, contentChangeDate: Date?)]) {
        applyRemoteChanges(changes, ignoringLocalWriteEchoes: false)
    }

    private func applyRemoteChanges(
        _ changes: [(url: URL, contentChangeDate: Date?)],
        ignoringLocalWriteEchoes: Bool
    ) {
        // Thumbnail caches can be populated before the database loads. Invalidate those
        // independently, while leaving a cold database cold for its next complete load.
        let hadDatabase = database != nil
        var db = database ?? KnownPeopleDatabase()

        var didChange = false
        for change in changes {
            let url = change.url
            guard KnownPeopleCloudCoordinator.acceptsChange(at: url, root: knownPeopleDirectory) else { continue }
            if Self.isReservedDestination(url) {
                let importOwner = Self.importCommitOwner
                let root = knownPeopleDirectory.standardizedFileURL
                let generation = Self.managedStoreGeneration(for: root)
                Self.deferredImportActions.append(DeferredImportAction(root: root, generation: generation) { [weak self, weak importOwner] in
                    self?.applyRemoteChanges([change], ignoringLocalWriteEchoes: true)
                    // The owner just published the durable prefix. A change received by another
                    // instance must also remove or refresh that newly published cached record.
                    if let importOwner, importOwner !== self {
                        importOwner.applyRemoteChanges([change], ignoringLocalWriteEchoes: true)
                    }
                })
                continue
            }
            guard ignoringLocalWriteEchoes || !shouldSkipRemoteReload(
                path: url.path, contentChangeDate: change.contentChangeDate
            ) else { continue }
            guard let personID = personID(fromFileURL: url) else { continue }

            if url.pathExtension.lowercased() == "jpg" {
                switch url.deletingLastPathComponent().lastPathComponent {
                case "thumbnails":
                    personThumbnailCache.removeObject(forKey: personID as NSUUID)
                case "embedding_thumbnails":
                    embeddingThumbnailCache.removeObject(forKey: personID as NSUUID)
                default:
                    continue
                }
                invalidatePeerThumbnails(at: knownPeopleDirectory)
                // Reject a read that began against the previous thumbnail contents.
                thumbnailContentRevision &+= 1
                didChange = true
                continue
            }

            // Even a receiver with no loaded database can invalidate warm peers. Re-reading
            // on demand also avoids copying this receiver's possibly partial snapshot.
            invalidatePeerDatabases(at: knownPeopleDirectory)
            didChange = true
            guard hadDatabase else {
                // A JSON event can also represent deletion (a missing record or a surviving
                // tombstone). Peer database invalidation may have made this receiver cold
                // since the event was queued. Invalidate images conservatively without loading
                // records merely to recover the embedding ownership map; this also rejects
                // reads admitted before deferred remote events replay after archive commits.
                // A background snapshot read before this event must not publish its record.
                invalidateColdSnapshotForRemoteChange()
                invalidatePeerThumbnails(at: knownPeopleDirectory)
                thumbnailContentRevision &+= 1
                personThumbnailCache.removeObject(forKey: personID as NSUUID)
                embeddingThumbnailCache.removeAllObjects()
                continue
            }
            if url.pathExtension == "deleted" {
                // A peer deleted this person — drop it and clean its file.
                invalidateRemotePersonThumbnails(personID, in: db)
                if db.people.contains(where: { $0.id == personID }) {
                    db.people.removeAll { $0.id == personID }
                    didChange = true
                }
                try? CloudCoordinatedIO.removeItem(at: personFileURL(for: personID))
                featurePrintCache.removeAllObjects()
                continue
            }

            guard url.pathExtension == "json" else { continue }

            // Suppress a resurrected file if we hold a live tombstone for it.
            if CloudCoordinatedIO.itemExists(at: tombstoneURL(for: personID)) {
                invalidateRemotePersonThumbnails(personID, in: db)
                if db.people.contains(where: { $0.id == personID }) {
                    db.people.removeAll { $0.id == personID }
                    didChange = true
                }
                featurePrintCache.removeAllObjects()
                try? CloudCoordinatedIO.removeItem(at: url)
                continue
            }

            if let person = loadPersonFile(at: url) {
                featurePrintCache.removeAllObjects()
                if let index = db.people.firstIndex(where: { $0.id == person.id }) {
                    db.people[index] = person
                } else {
                    db.people.append(person)
                }
                didChange = true
            } else if !CloudCoordinatedIO.itemExists(at: url) {
                // File vanished (deleted remotely without a tombstone reaching us yet).
                invalidateRemotePersonThumbnails(personID, in: db)
                if db.people.contains(where: { $0.id == personID }) {
                    db.people.removeAll { $0.id == personID }
                    didChange = true
                }
            }
        }

        if didChange {
            db.lastModified = db.people.map(\.updatedAt).max() ?? Date()
            if hadDatabase { database = db }
            NotificationCenter.default.post(name: .knownPeopleDatabaseDidChange, object: nil)
        }
    }

    private func personID(fromFileURL url: URL) -> UUID? {
        UUID(uuidString: url.deletingPathExtension().lastPathComponent)
    }

    private func invalidateRemotePersonThumbnails(_ personID: UUID, in db: KnownPeopleDatabase) {
        invalidatePeerThumbnails(at: knownPeopleDirectory)
        thumbnailContentRevision &+= 1
        personThumbnailCache.removeObject(forKey: personID as NSUUID)
        for embedding in db.people.first(where: { $0.id == personID })?.embeddings ?? [] {
            embeddingThumbnailCache.removeObject(forKey: embedding.id as NSUUID)
        }
    }

    // MARK: - Thumbnails

    func cachedThumbnail(for personID: UUID) -> NSImage? {
        personThumbnailCache.object(forKey: personID as NSUUID)
    }

    func loadThumbnail(for personID: UUID) async -> NSImage? {
        if let cached = cachedThumbnail(for: personID) { return cached }
        guard let request = await thumbnailReadRequest(
            itemID: personID,
            directoryName: "thumbnails"
        ) else { return nil }
        guard case .loaded(let snapshot) = await thumbnailLoader.load(
            fileURL: request.fileURL,
            requestID: request.requestID
        ), request.storageRevision == storageRevision,
           request.contentRevision == thumbnailContentRevision,
           !Task.isCancelled,
           snapshot.requestID == request.requestID,
           snapshot.fileURL == request.fileURL,
           let data = snapshot.data,
           let image = NSImage(data: data) else { return nil }
        personThumbnailCache.setObject(image, forKey: personID as NSUUID, cost: data.count)
        return image
    }

    func saveThumbnail(_ imageData: Data, for personID: UUID) throws {
        let url = thumbnailURL(for: personID)
        try requireLocalWriteAdmission(to: url)
        try CloudCoordinatedIO.writeData(imageData, to: url)
        invalidatePeerThumbnails(at: url.deletingLastPathComponent().deletingLastPathComponent())
        thumbnailContentRevision &+= 1
        if let image = NSImage(data: imageData) {
            personThumbnailCache.setObject(image, forKey: personID as NSUUID, cost: imageData.count)
        } else {
            personThumbnailCache.removeObject(forKey: personID as NSUUID)
        }
    }

    private func deleteThumbnail(for personID: UUID) {
        thumbnailContentRevision &+= 1
        personThumbnailCache.removeObject(forKey: personID as NSUUID)
        let url = thumbnailURL(for: personID)
        if Self.isReservedDestination(url) {
            deferThumbnailDeletion(at: url)
            return
        }
        invalidatePeerThumbnails(at: url.deletingLastPathComponent().deletingLastPathComponent())
        do {
            try CloudCoordinatedIO.removeItem(at: url)
        } catch {
            knownPeopleLog.warning("Failed to delete thumbnail for \(personID, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)")
        }
    }

    // MARK: - Embedding Thumbnails

    func saveEmbeddingThumbnail(_ imageData: Data, for embeddingID: UUID) throws {
        let url = embeddingThumbnailURL(for: embeddingID)
        try requireLocalWriteAdmission(to: url)
        try CloudCoordinatedIO.writeData(imageData, to: url)
        invalidatePeerThumbnails(at: url.deletingLastPathComponent().deletingLastPathComponent())
        thumbnailContentRevision &+= 1
        if let image = NSImage(data: imageData) {
            embeddingThumbnailCache.setObject(image, forKey: embeddingID as NSUUID, cost: imageData.count)
        } else {
            embeddingThumbnailCache.removeObject(forKey: embeddingID as NSUUID)
        }
    }

    func saveEmbeddingThumbnails(_ thumbnails: [UUID: Data]) throws {
        for embeddingID in thumbnails.keys {
            try requireLocalWriteAdmission(to: embeddingThumbnailURL(for: embeddingID))
        }
        for (embeddingID, data) in thumbnails {
            try saveEmbeddingThumbnail(data, for: embeddingID)
        }
    }

    func cachedEmbeddingThumbnail(for embeddingID: UUID) -> NSImage? {
        let key = embeddingID as NSUUID
        return embeddingThumbnailCache.object(forKey: key)
    }

    func loadEmbeddingThumbnail(for embeddingID: UUID) async -> NSImage? {
        let key = embeddingID as NSUUID
        if let cached = embeddingThumbnailCache.object(forKey: key) { return cached }
        guard let request = await thumbnailReadRequest(
            itemID: embeddingID,
            directoryName: "embedding_thumbnails"
        ) else { return nil }
        guard case .loaded(let snapshot) = await thumbnailLoader.load(
            fileURL: request.fileURL,
            requestID: request.requestID
        ), request.storageRevision == storageRevision,
           request.contentRevision == thumbnailContentRevision,
           !Task.isCancelled,
           snapshot.requestID == request.requestID,
           snapshot.fileURL == request.fileURL,
           let data = snapshot.data,
           let image = NSImage(data: data) else { return nil }
        embeddingThumbnailCache.setObject(image, forKey: key, cost: data.count)
        return image
    }

    /// Capture preference state on MainActor; provider lookup and fallback directory
    /// creation stay on the retained routing worker. Never cache a superseded root.
    private func resolveDirectoryInBackground() async throws -> URL {
        try Task.checkCancellation()
        let revision = storageRevision
        let root: URL
        if let cachedDirectory {
            root = cachedDirectory
        } else if let override = Self.storageOverrideURL {
            root = override
        } else if let testFallback = Self.testProcessFallbackDirectory {
            root = testFallback
        } else {
            let syncEnabled = AppDefaults.store.bool(
                forKey: UserDefaultsKeys.knownPeopleICloudEnabled
            )
            root = await KnownPeopleICloudRoutingService.shared.storageURL(syncEnabled: syncEnabled)
        }
        try Task.checkCancellation()
        guard revision == storageRevision else { throw CancellationError() }
        cachedDirectory = root
        return root
    }

    private struct ThumbnailReadRequest {
        let requestID: UUID
        let fileURL: URL
        let storageRevision: UInt64
        let contentRevision: UInt64
    }

    private func thumbnailReadRequest(
        itemID: UUID,
        directoryName: String
    ) async -> ThumbnailReadRequest? {
        let revision = storageRevision
        guard let root = try? await resolveDirectoryInBackground() else { return nil }
        let fileURL = root
            .appendingPathComponent(directoryName, isDirectory: true)
            .appendingPathComponent("\(itemID.uuidString).jpg")
        return ThumbnailReadRequest(
            requestID: UUID(),
            fileURL: fileURL,
            storageRevision: revision,
            contentRevision: thumbnailContentRevision
        )
    }

    func deleteEmbeddingThumbnail(for embeddingID: UUID) {
        thumbnailContentRevision &+= 1
        embeddingThumbnailCache.removeObject(forKey: embeddingID as NSUUID)
        let url = embeddingThumbnailURL(for: embeddingID)
        if Self.isReservedDestination(url) {
            deferThumbnailDeletion(at: url)
            return
        }
        invalidatePeerThumbnails(at: url.deletingLastPathComponent().deletingLastPathComponent())
        try? CloudCoordinatedIO.removeItem(at: url)
    }

    private func deleteAllEmbeddingThumbnails(for person: KnownPerson) {
        for embedding in person.embeddings {
            deleteEmbeddingThumbnail(for: embedding.id)
        }
    }

    // MARK: - CRUD Operations

    func addPerson(
        name: String,
        role: String? = nil,
        embeddings: [PersonEmbedding],
        thumbnailData: Data? = nil,
        embeddingThumbnails: [UUID: Data] = [:]
    ) throws -> KnownPerson {
        // Finish cold-cache assembly and any storage migrations before writing
        // new data. Loading after the write would discover this person on disk
        // and append it twice, or migrate away its newly written thumbnails.
        var db = loadDatabase()
        for embeddingID in embeddingThumbnails.keys {
            try requireLocalWriteAdmission(to: embeddingThumbnailURL(for: embeddingID))
        }
        let person = KnownPerson(
            name: name,
            role: role,
            embeddings: embeddings,
            representativeThumbnailID: embeddings.first?.id
        )

        if let thumbData = thumbnailData {
            try saveThumbnail(thumbData, for: person.id)
        }

        if !embeddingThumbnails.isEmpty {
            try saveEmbeddingThumbnails(embeddingThumbnails)
        }

        try writePerson(person)
        db.people.append(person)
        db.lastModified = person.updatedAt
        database = db

        return person
    }

    func updatePerson(_ person: KnownPerson) throws {
        _ = loadDatabase()
        guard peopleIndex[person.id] != nil else {
            throw NSError(domain: "KnownPeopleService", code: 10,
                          userInfo: [NSLocalizedDescriptionKey: String(localized: "Person not found: \(person.name)")])
        }

        try mutatePerson(id: person.id) { existing in
            // Carry over the caller's edited fields, preserving identity/createdAt.
            existing.name = person.name
            existing.role = person.role
            existing.notes = person.notes
            existing.embeddings = person.embeddings
            existing.representativeThumbnailID = person.representativeThumbnailID
            existing.personNamesLink = person.personNamesLink
            return true
        }
    }

    /// Edit only the form's fields against the current admitted record. Face samples may
    /// have changed since the editor opened or while this request waited for another writer.
    func updatePersonDetailsInBackground(_ edited: KnownPerson) async throws {
        try await persistPersonEditInBackground(id: edited.id) { current in
            current.name = edited.name
            current.role = edited.role
            current.notes = edited.notes
        }
    }

    /// Stores where the person was found in Person Names. A quiet update (the link resolved on
    /// its own) leaves `updatedAt` alone, so it neither reorders "Date Updated" nor wins an
    /// iCloud conflict against a real edit made on another Mac. A choice the user made does
    /// count as an edit.
    func updatePersonNamesLinkInBackground(
        _ note: PersonNamesLinkNote?, for personID: UUID, userConfirmed: Bool
    ) async throws {
        guard let current = durablePerson(byID: personID), current.personNamesLink != note else { return }
        try await persistPersonEditInBackground(id: personID, touchesUpdatedAt: userConfirmed) { person in
            person.personNamesLink = note
        }
    }

    func updateRepresentativeInBackground(_ embeddingID: UUID, for personID: UUID) async throws {
        try await persistPersonEditInBackground(id: personID) { current in
            guard current.embeddings.contains(where: { $0.id == embeddingID }) else {
                throw NSError(domain: "KnownPeopleService", code: 10,
                    userInfo: [NSLocalizedDescriptionKey: String(localized: "The selected face sample no longer exists.")])
            }
            current.representativeThumbnailID = embeddingID
        }
    }

    private func persistPersonEditInBackground(
        id: UUID, touchesUpdatedAt: Bool = true, edit: (inout KnownPerson) throws -> Void
    ) async throws {
        let revision = storageRevision
        await beginImport()
        defer { endImport() }
        try Task.checkCancellation()
        guard revision == storageRevision else { throw CancellationError() }
        try await prepareLegacyDatabaseForBackgroundMutation(expectedStorageRevision: revision)
        guard var current = durablePerson(byID: id) else {
            throw NSError(domain: "KnownPeopleService", code: 10,
                userInfo: [NSLocalizedDescriptionKey: String(localized: "Person no longer exists.")])
        }
        let originalName = current.name
        try edit(&current)
        if touchesUpdatedAt { current.updatedAt = Date() }
        // Linked folder face groups follow a rename (FaceRecognitionViewModel listens).
        let identityChange: [String: Any]? = current.name != originalName
            ? KnownPeopleIdentityChange.renamed(personID: id, newName: current.name).userInfo : nil
        let root = knownPeopleDirectory
        let recordURL = personFileURL(for: id)
        reserveImportDestinations([current], root: root)
        let result = await archiveService.addOrMerge(person: current, personURL: recordURL,
            thumbnails: [:], recordFirst: true)
        if result.personWritten {
            invalidatePeerDatabases(at: root)
            if revision == storageRevision {
                // Another record may have changed while the worker was writing.
                database = nil
                clearFeaturePrintCache()
                stampLocalWrite(recordURL)
                NotificationCenter.default.post(name: .knownPeopleDatabaseDidChange, object: nil,
                    userInfo: identityChange)
            }
        }
        await releaseImportDestinations()
        guard revision == storageRevision else { throw CancellationError() }
        try result.completion.get()
        try Task.checkCancellation()
    }

    /// Production deletion keeps coordinated tombstone, record and thumbnail I/O off MainActor.
    func removePersonInBackground(id: UUID) async throws {
        let revision = storageRevision
        await beginImport()
        defer { endImport() }
        try Task.checkCancellation()
        guard revision == storageRevision else { throw CancellationError() }
        try await prepareLegacyDatabaseForBackgroundMutation(expectedStorageRevision: revision)
        let person = person(byID: id)
        let root = knownPeopleDirectory
        let recordURL = personFileURL(for: id)
        let markerURL = tombstoneURL(for: id)
        let thumbnailURLs = [thumbnailURL(for: id)] + (person?.embeddings.map {
            embeddingThumbnailURL(for: $0.id)
        } ?? [])
        reserveImportDestinations([person ?? KnownPerson(id: id, name: "")], root: root)
        let result = await archiveService.removePerson(id: id, markerURL: markerURL,
            recordURL: recordURL, thumbnailURLs: thumbnailURLs, deletionIO: Self.deletionIO)
        if result.markerRollbackFailed {
            // A surviving marker suppresses the record on disk, even though deletion failed.
            invalidatePeerDatabases(at: root)
            if revision == storageRevision {
                database = nil
                clearFeaturePrintCache()
                NotificationCenter.default.post(name: .knownPeopleDatabaseDidChange, object: nil)
            }
        }
        if result.personRemoved {
            invalidatePeerDatabases(at: root)
            invalidatePeerThumbnails(at: root)
            if revision == storageRevision {
                // Unrelated records may have changed while deletion was suspended.
                database = nil
                clearFeaturePrintCache()
                thumbnailContentRevision &+= 1
                personThumbnailCache.removeObject(forKey: id as NSUUID)
                for embedding in person?.embeddings ?? [] {
                    embeddingThumbnailCache.removeObject(forKey: embedding.id as NSUUID)
                }
                stampLocalWrite(markerURL)
                stampLocalWrite(recordURL)
                for url in result.removedThumbnailURLs { stampLocalWrite(url) }
                NotificationCenter.default.post(name: .knownPeopleDatabaseDidChange, object: nil,
                    userInfo: KnownPeopleIdentityChange.deleted(personID: id).userInfo)
            }
        }
        var upgradeCleanupError: (any Error)?
        if result.personRemoved {
            do {
                try await KnownPeopleUpgradeSourceStore.shared.remove(
                    person?.embeddings.map(\.id) ?? [], knownPeopleRoot: root
                )
            } catch { upgradeCleanupError = error }
        }
        await releaseImportDestinations()
        try result.completion.get()
        if let upgradeCleanupError { throw upgradeCleanupError }
        try Task.checkCancellation()
        guard revision == storageRevision else { throw CancellationError() }
    }

    func removePerson(id: UUID) throws {
        try requireLocalWriteAdmission(to: personFileURL(for: id))
        // Capture cache keys, but leave every derived file and in-memory entry
        // untouched until the marker + record transition has completed.
        let personToCleanUp = person(byID: id)

        // Tombstone first so the delete propagates and can't be resurrected by a
        // peer. The shared transaction verifies the installed marker and rolls it
        // back if record removal fails, preserving a usable original on failure.
        try deleteRecordDurably(for: id)
        if var db = database {
            db.people.removeAll { $0.id == id }
            database = db
        }

        // Derived caches are disposable, but only after the durable transition.
        if let personToCleanUp {
            deleteAllEmbeddingThumbnails(for: personToCleanUp)
            for embedding in personToCleanUp.embeddings {
                featurePrintCache.removeObject(forKey: embedding.id as NSUUID)
            }
            try KnownPeopleUpgradeSourceStore.removeSynchronously(
                personToCleanUp.embeddings.map(\.id), knownPeopleRoot: knownPeopleDirectory
            )
        }
        deleteThumbnail(for: id)
        NotificationCenter.default.post(name: .knownPeopleDatabaseDidChange, object: nil,
            userInfo: KnownPeopleIdentityChange.deleted(personID: id).userInfo)
    }

    func addEmbedding(_ embedding: PersonEmbedding, toPersonID personID: UUID, thumbnailData: Data? = nil) throws {
        try requireLocalWriteAdmission(to: personFileURL(for: personID))
        guard person(byID: personID) != nil else {
            throw NSError(domain: "KnownPeopleService", code: 10,
                          userInfo: [NSLocalizedDescriptionKey: String(localized: "Person not found with ID: \(personID.uuidString)")])
        }

        if let thumbData = thumbnailData {
            try saveEmbeddingThumbnail(thumbData, for: embedding.id)
        }

        try mutatePerson(id: personID) { person in
            person.embeddings.append(embedding)
            // A face added to the gallery is no longer "not this person".
            person.negativeExamples = Self.normalizedNegatives(
                (person.negativeExamples ?? []).filter { $0.featurePrintData != embedding.featurePrintData })
            return true
        }
    }

    // MARK: - Duplicate Detection

    /// Result of checking for duplicate people before adding
    enum DuplicateCheckResult {
        /// No duplicate found - safe to create new person
        case noDuplicate
        /// Found person with matching name (case-insensitive)
        case nameMatch(person: KnownPerson)
        /// Found person with similar face embedding
        case faceMatch(person: KnownPerson, confidence: Float)
        /// Found both name and face match (same person)
        case bothMatch(person: KnownPerson, confidence: Float)
    }

    /// Check if a person with this name or similar face already exists.
    /// Set allowFaceMatch to false to only check name matches.
    /// Use this before adding to avoid duplicates.
    func checkForDuplicate(
        name: String,
        representativeFaceData: Data,
        threshold: Float = FaceRecognitionDefaults.knownPeopleMatchThreshold,
        allowFaceMatch: Bool = true
    ) -> DuplicateCheckResult {
        let db = loadDatabase()
        let trimmedName = name.trimmingCharacters(in: .whitespaces)

        // Check for name match (case-insensitive)
        let nameMatch = db.people.first { person in
            person.name.trimmingCharacters(in: .whitespaces)
                .caseInsensitiveCompare(trimmedName) == .orderedSame
        }

        // Check for face match if allowed
        let faceMatch: KnownPersonMatch?
        if allowFaceMatch {
            let faceMatches = matchFace(featurePrintData: representativeFaceData, threshold: threshold, maxResults: 1)
            faceMatch = faceMatches.first
        } else {
            faceMatch = nil
        }

        // Determine result
        if let nameMatch, let faceMatch, nameMatch.id == faceMatch.person.id {
            // Same person matched by both name and face
            return .bothMatch(person: nameMatch, confidence: faceMatch.confidence)
        } else if let nameMatch {
            return .nameMatch(person: nameMatch)
        } else if let faceMatch {
            return .faceMatch(person: faceMatch.person, confidence: faceMatch.confidence)
        }

        return .noDuplicate
    }

    /// Smart add that checks for duplicates and either creates new or adds to existing.
    /// Returns the person (new or existing) and whether embeddings were added to existing.
    @discardableResult
    func addOrMergePerson(
        name: String,
        role: String? = nil,
        embeddings: [PersonEmbedding],
        thumbnailData: Data?,
        embeddingThumbnails: [UUID: Data] = [:],
        upgradeSources: [UUID: Data] = [:],
        duplicateCheck: DuplicateCheckResult
    ) async throws -> (person: KnownPerson, addedToExisting: Bool) {
        let revision = storageRevision
        await beginImport()
        defer { endImport() }
        try Task.checkCancellation()
        guard revision == storageRevision else { throw CancellationError() }
        try await prepareLegacyDatabaseForBackgroundMutation(expectedStorageRevision: revision)
        // Assemble cold storage before reserving paths; migrations must finish first.
        _ = loadDatabase()
        let root = knownPeopleDirectory
        var person: KnownPerson
        let addedToExisting: Bool
        var thumbnails: [URL: Data] = [:]
        let admittedDuplicate: DuplicateCheckResult
        if case .noDuplicate = duplicateCheck, let existing = self.person(byName: name) {
            // A preceding queued add may have created this name since the UI checked it.
            admittedDuplicate = .nameMatch(person: existing)
        } else {
            admittedDuplicate = duplicateCheck
        }
        switch admittedDuplicate {
        case .noDuplicate:
            person = KnownPerson(name: name, role: role, embeddings: embeddings,
                                 representativeThumbnailID: embeddings.first?.id)
            addedToExisting = false
            if let thumbnailData { thumbnails[thumbnailURL(for: person.id)] = thumbnailData }
            for (id, data) in embeddingThumbnails {
                thumbnails[embeddingThumbnailURL(for: id)] = data
            }
        case .nameMatch(let existing), .faceMatch(let existing, _), .bothMatch(let existing, _):
            // Admission may suspend behind another edit. Merge into the latest durable cache.
            guard let current = self.durablePerson(byID: existing.id) else {
                throw NSError(domain: "KnownPeopleService", code: 10,
                    userInfo: [NSLocalizedDescriptionKey: String(localized: "Person no longer exists.")])
            }
            person = current
            addedToExisting = true
            let existingData = Set(person.embeddings.map(\.featurePrintData))
            let added = embeddings.filter { !existingData.contains($0.featurePrintData) }
            guard !added.isEmpty else { return (person, true) }
            person.embeddings.append(contentsOf: added)
            // Faces added to the gallery are no longer "not this person".
            let addedData = Set(added.map(\.featurePrintData))
            person.negativeExamples = Self.normalizedNegatives(
                (person.negativeExamples ?? []).filter { !addedData.contains($0.featurePrintData) })
            person.updatedAt = Date()
            for embedding in added {
                if let data = embeddingThumbnails[embedding.id] {
                    thumbnails[embeddingThumbnailURL(for: embedding.id)] = data
                }
            }
        }
        let recordURL = personFileURL(for: person.id)
        reserveImportDestinations([person], root: root)
        Self.importReservedURLs.formUnion(thumbnails.keys.map(\.standardizedFileURL))
        let result = await archiveService.addOrMerge(person: person, personURL: recordURL,
            thumbnails: thumbnails, recordFirst: addedToExisting)
        if !result.writtenThumbnailURLs.isEmpty {
            invalidatePeerThumbnails(at: root)
            if revision == storageRevision {
                thumbnailContentRevision &+= 1
                personThumbnailCache.removeAllObjects()
                embeddingThumbnailCache.removeAllObjects()
                for url in result.writtenThumbnailURLs { stampLocalWrite(url) }
            }
        }
        if result.personWritten {
            invalidatePeerDatabases(at: root)
            if revision == storageRevision {
                // Reload on demand to preserve unrelated edits made while the worker ran.
                database = nil
                clearFeaturePrintCache()
                stampLocalWrite(recordURL)
                NotificationCenter.default.post(name: .knownPeopleDatabaseDidChange, object: nil)
            }
        }
        if case .success = result.completion, !upgradeSources.isEmpty {
            do {
                _ = try await KnownPeopleUpgradeSourceStore.shared.saveIfEnabled(
                    upgradeSources, admittedIDs: Set(person.embeddings.map(\.id)),
                    knownPeopleRoot: root
                )
            } catch {
                // The authoritative person write already committed. A crop failure must not be
                // reported as a failed enrollment; affected examples need manual re-enrollment.
                knownPeopleLog.error("Could not retain optional upgrade face crops: \(error.localizedDescription, privacy: .private)")
            }
        }
        await releaseImportDestinations()
        try result.completion.get()
        try Task.checkCancellation()
        guard revision == storageRevision else { throw CancellationError() }
        return (person, addedToExisting)
    }

    /// Add embeddings to a person, skipping any that are duplicates (same featurePrintData).
    func addEmbeddingsDeduped(_ embeddings: [PersonEmbedding], toPersonID personID: UUID, embeddingThumbnails: [UUID: Data] = [:]) throws {
        guard person(byID: personID) != nil else {
            throw NSError(domain: "KnownPeopleService", code: 10,
                          userInfo: [NSLocalizedDescriptionKey: String(localized: "Person not found with ID: \(personID.uuidString)")])
        }

        // Admission must precede the person write: a later busy thumbnail error
        // must not leave the new embedding installed without its requested image.
        if let person = person(byID: personID) {
            let existingData = Set(person.embeddings.map(\.featurePrintData))
            for embedding in embeddings where !existingData.contains(embedding.featurePrintData)
                && embeddingThumbnails[embedding.id] != nil {
                try requireLocalWriteAdmission(to: embeddingThumbnailURL(for: embedding.id))
            }
        }
        var addedEmbeddingIDs: Set<UUID> = []

        try mutatePerson(id: personID) { person in
            let existingData = Set(person.embeddings.map { $0.featurePrintData })
            let newEmbeddings = embeddings.filter { !existingData.contains($0.featurePrintData) }
            guard !newEmbeddings.isEmpty else { return false }

            addedEmbeddingIDs = Set(newEmbeddings.map(\.id))
            person.embeddings.append(contentsOf: newEmbeddings)
            // Faces added to the gallery are no longer "not this person".
            let added = Set(newEmbeddings.map(\.featurePrintData))
            person.negativeExamples = Self.normalizedNegatives(
                (person.negativeExamples ?? []).filter { !added.contains($0.featurePrintData) })
            return true
        }

        // Save thumbnails only for embeddings that were actually added
        if !embeddingThumbnails.isEmpty {
            let thumbnailsToSave = embeddingThumbnails.filter { addedEmbeddingIDs.contains($0.key) }
            if !thumbnailsToSave.isEmpty {
                try saveEmbeddingThumbnails(thumbnailsToSave)
            }
        }
    }

    /// Find a person by name (case-insensitive).
    func person(byName name: String) -> KnownPerson? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        return loadDatabase().people.first { person in
            person.name.trimmingCharacters(in: .whitespaces)
                .caseInsensitiveCompare(trimmed) == .orderedSame
        }
    }

    /// Keep a multi-selection merge bound to one storage revision across every suspension.
    func mergePeople(sourceIDs: [UUID], intoTargetID: UUID) async throws {
        let revision = storageRevision
        for sourceID in sourceIDs {
            try Task.checkCancellation()
            guard revision == storageRevision else { throw CancellationError() }
            do {
                try await mergePeople(sourceID: sourceID, intoTargetID: intoTargetID)
            } catch {
                guard revision == storageRevision else { throw CancellationError() }
                throw error
            }
            guard revision == storageRevision else { throw CancellationError() }
        }
    }

    /// Merge people: combine embeddings from source into target, delete source.
    /// Deduplicates embeddings to avoid storing the same face data multiple times.
    ///
    /// Touches two person files (target update + source delete) with no portable
    /// cross-file atomic rename. The target is updated first so source data is
    /// never destroyed before its embeddings are durable. If marker creation or
    /// source removal then fails, the source stays usable while the target may
    /// already contain a deduplicated copy; retrying the merge is the documented
    /// recovery path and is idempotent by feature-print bytes.
    func mergePeople(sourceID: UUID, intoTargetID: UUID) async throws {
        guard sourceID != intoTargetID else { return }
        let revision = storageRevision
        await beginImport()
        defer { endImport() }
        try Task.checkCancellation()
        guard revision == storageRevision else { throw CancellationError() }
        try await prepareLegacyDatabaseForBackgroundMutation(expectedStorageRevision: revision)
        // Admission may wait behind another mutation. Resolve both people from current storage.
        guard let source = durablePerson(byID: sourceID), var target = durablePerson(byID: intoTargetID) else { return }
        let existingData = Set(target.embeddings.map(\.featurePrintData))
        let newEmbeddings = source.embeddings.filter { !existingData.contains($0.featurePrintData) }
        if !newEmbeddings.isEmpty {
            target.embeddings.append(contentsOf: newEmbeddings)
            target.updatedAt = Date()
        }
        // Both people's "not this person" faces now describe the one person.
        let mergedNegatives = Self.normalizedNegatives(KnownPersonNegativeExample.merged(
            [target.negativeExamples ?? [], source.negativeExamples ?? []],
            excludingGalleryData: Set(target.embeddings.map(\.featurePrintData))))
        let negativesChanged = mergedNegatives != target.negativeExamples
        if negativesChanged {
            target.negativeExamples = mergedNegatives
            target.updatedAt = Date()
        }
        let targetChanged = !newEmbeddings.isEmpty || negativesChanged
        // Include embeddings retained by an earlier partial merge, so retrying does not delete
        // thumbnails that the target already references.
        let keptEmbeddingIDs = Set(target.embeddings.map(\.id))
        let removedEmbeddings = source.embeddings.filter { !keptEmbeddingIDs.contains($0.id) }
        let root = knownPeopleDirectory
        let sourceURL = personFileURL(for: sourceID)
        let targetURL = personFileURL(for: intoTargetID)
        let markerURL = tombstoneURL(for: sourceID)
        let thumbnailURLs = [thumbnailURL(for: sourceID)] + removedEmbeddings.map {
            embeddingThumbnailURL(for: $0.id)
        }
        reserveImportDestinations([source, target], root: root)
        let result = await archiveService.mergePeople(target: targetChanged ? target : nil,
            targetURL: targetURL, sourceID: sourceID, sourceURL: sourceURL,
            markerURL: markerURL, thumbnailURLs: thumbnailURLs, deletionIO: Self.deletionIO)
        if result.targetWritten || result.sourceRemoved || result.markerRollbackFailed {
            invalidatePeerDatabases(at: root)
            if revision == storageRevision {
                // Reload on demand to retain unrelated writes admitted while the worker ran.
                database = nil
                clearFeaturePrintCache()
                if result.targetWritten { stampLocalWrite(targetURL) }
                if result.sourceRemoved {
                    stampLocalWrite(sourceURL)
                    stampLocalWrite(markerURL)
                }
                NotificationCenter.default.post(name: .knownPeopleDatabaseDidChange, object: nil,
                    userInfo: result.sourceRemoved ? KnownPeopleIdentityChange.merged(sourceID: sourceID,
                        targetID: intoTargetID, targetName: target.name).userInfo : nil)
            }
        }
        if result.sourceRemoved {
            invalidatePeerThumbnails(at: root)
            if revision == storageRevision {
                thumbnailContentRevision &+= 1
                personThumbnailCache.removeObject(forKey: sourceID as NSUUID)
                for embedding in removedEmbeddings {
                    embeddingThumbnailCache.removeObject(forKey: embedding.id as NSUUID)
                }
                for url in result.removedThumbnailURLs { stampLocalWrite(url) }
            }
        }
        var upgradeCleanupError: (any Error)?
        if result.sourceRemoved {
            do {
                try await KnownPeopleUpgradeSourceStore.shared.remove(
                    removedEmbeddings.map(\.id), knownPeopleRoot: root
                )
            } catch { upgradeCleanupError = error }
        }
        await releaseImportDestinations()
        // Durable evidence above belongs to the captured root. Suppress its error as well as
        // success presentation if the caller has since switched to another storage revision.
        guard revision == storageRevision else { throw CancellationError() }
        try result.completion.get()
        if let upgradeCleanupError { throw upgradeCleanupError }
        try Task.checkCancellation()
    }

    /// Replace the thumbnail for a known person
    func replaceThumbnail(for personID: UUID, newThumbnailData: Data) async throws {
        let revision = storageRevision
        await beginImport()
        defer { endImport() }
        try Task.checkCancellation()
        guard revision == storageRevision else { throw CancellationError() }
        try await prepareLegacyDatabaseForBackgroundMutation(expectedStorageRevision: revision)
        var person = durablePerson(byID: personID)
        person?.updatedAt = Date()
        let root = knownPeopleDirectory
        let thumbnailURL = thumbnailURL(for: personID)
        let recordURL = personFileURL(for: personID)
        // Reuse process-wide storage ownership so imports, synchronous writers and whole-store
        // resets cannot overlap this suspended mutation, even across injected service instances.
        reserveImportDestinations([person ?? KnownPerson(id: personID, name: "")], root: root)
        let result = await archiveService.replaceThumbnail(
            data: newThumbnailData, thumbnailURL: thumbnailURL, person: person, personURL: recordURL
        )
        if result.thumbnailWritten {
            invalidatePeerThumbnails(at: root)
            if revision == storageRevision {
                thumbnailContentRevision &+= 1
                personThumbnailCache.removeObject(forKey: personID as NSUUID)
                stampLocalWrite(thumbnailURL)
            }
        }
        if result.personWritten {
            invalidatePeerDatabases(at: root)
            if revision == storageRevision {
                // Reload on demand so unrelated writes admitted during suspension survive.
                database = nil
                clearFeaturePrintCache()
                stampLocalWrite(recordURL)
                NotificationCenter.default.post(name: .knownPeopleDatabaseDidChange, object: nil)
            }
        }
        await releaseImportDestinations()
        try result.completion.get()
        try Task.checkCancellation()
        guard revision == storageRevision else { throw CancellationError() }
    }

    /// Delete a single embedding from a person
    func removeEmbedding(_ embeddingID: UUID, fromPersonID personID: UUID) async throws {
        try Task.checkCancellation()
        let expectedStorageRevision = storageRevision
        // Cold lookups can migrate the entire legacy store. Prepare them under mutation
        // admission before the initial thumbnail lookup, then release admission so thumbnail
        // decoding cannot hold up unrelated edits. Revalidate the record after reacquiring it.
        try await prepareLegacyDatabaseBeforeBackgroundRead(expectedStorageRevision: expectedStorageRevision)
        try Task.checkCancellation()
        guard expectedStorageRevision == storageRevision else { throw CancellationError() }
        guard let currentPerson = person(byID: personID) else { return }
        var replacementThumbnail: (id: UUID, data: Data, revision: UInt64)?
        if currentPerson.representativeThumbnailID == embeddingID,
           let replacementID = currentPerson.embeddings.first(where: { $0.id != embeddingID })?.id,
           let request = await thumbnailReadRequest(itemID: replacementID, directoryName: "embedding_thumbnails") {
            // Both coordinated reading and image conversion belong to the worker. Only immutable
            // JPEG bytes cross back to MainActor, where revisions gate their eventual publication.
            let result = await thumbnailLoader.load(
                fileURL: request.fileURL, requestID: request.requestID, prepareForReplacement: true
            )
            try Task.checkCancellation()
            if case .loaded(let snapshot) = result,
               request.storageRevision == storageRevision,
               request.contentRevision == thumbnailContentRevision,
               snapshot.requestID == request.requestID, snapshot.fileURL == request.fileURL,
               let data = snapshot.data {
                replacementThumbnail = (id: replacementID, data: data, revision: thumbnailContentRevision)
            }
        }
        try Task.checkCancellation()
        guard expectedStorageRevision == storageRevision else { throw CancellationError() }
        await beginImport()
        defer { endImport() }
        try Task.checkCancellation()
        guard expectedStorageRevision == storageRevision else { throw CancellationError() }
        try await prepareLegacyDatabaseForBackgroundMutation(expectedStorageRevision: expectedStorageRevision)
        // Reload after admission: a peer or a preceding async mutation may have edited
        // this person while either thumbnail preparation or transaction admission suspended.
        guard var person = durablePerson(byID: personID) else { return }
        let root = knownPeopleDirectory
        let recordURL = personFileURL(for: personID)
        let embeddingURL = embeddingThumbnailURL(for: embeddingID)
        let personThumbnailURL = thumbnailURL(for: personID)
        reserveImportDestinations([person], root: root)
        Self.importReservedURLs.insert(embeddingURL.standardizedFileURL)
        let wasRepresentative = person.representativeThumbnailID == embeddingID
        person.embeddings.removeAll { $0.id == embeddingID }
        if wasRepresentative { person.representativeThumbnailID = person.embeddings.first?.id }
        person.updatedAt = Date()
        let replacementData = wasRepresentative && person.representativeThumbnailID == replacementThumbnail?.id
            && replacementThumbnail?.revision == thumbnailContentRevision
            ? replacementThumbnail?.data : nil
        let result = await archiveService.removeEmbedding(person: person, personURL: recordURL,
            embeddingURL: embeddingURL, replacementData: replacementData, thumbnailURL: personThumbnailURL)
        if result.personWritten {
            invalidatePeerDatabases(at: root)
            if expectedStorageRevision == storageRevision {
                database = nil
                clearFeaturePrintCache()
                stampLocalWrite(recordURL)
            }
        }
        // A committed removal invalidates the embedding itself, even when its file was
        // already absent or cleanup failed. Cached bytes and suspended reads must expire.
        if result.personWritten {
            invalidatePeerThumbnails(at: root)
            if expectedStorageRevision == storageRevision {
                thumbnailContentRevision &+= 1
                embeddingThumbnailCache.removeObject(forKey: embeddingID as NSUUID)
                personThumbnailCache.removeObject(forKey: personID as NSUUID)
                for url in result.changedThumbnailURLs { stampLocalWrite(url) }
            }
        }
        for (url, message) in result.thumbnailFailures {
            knownPeopleLog.error("Embedding removal committed its record but could not update thumbnail: \(url.path, privacy: .private); \(message, privacy: .private)")
        }
        if result.personWritten, expectedStorageRevision == storageRevision {
            NotificationCenter.default.post(name: .knownPeopleDatabaseDidChange, object: nil)
        }
        var upgradeCleanupError: (any Error)?
        if result.personWritten {
            do {
                try await KnownPeopleUpgradeSourceStore.shared.remove(
                    [embeddingID], knownPeopleRoot: root
                )
            } catch { upgradeCleanupError = error }
        }
        await releaseImportDestinations()
        try result.completion.get()
        if let upgradeCleanupError { throw upgradeCleanupError }
        try Task.checkCancellation()
        guard expectedStorageRevision == storageRevision else { throw CancellationError() }
    }

    /// Get a person by ID
    func person(byID personID: UUID) -> KnownPerson? {
        let db = loadDatabase()
        guard let index = peopleIndex[personID],
              db.people.indices.contains(index) else { return nil }
        return db.people[index]
    }

    /// The person as currently stored on disk, for read-modify-write edits. The cached record
    /// can lag a peer's synced write by the watcher's debounce; editing it would overwrite the
    /// peer's new face samples. A newer durable record replaces the cached one first. When the
    /// file can't be read (absent, corrupt, mid-sync) the cached record stands, and remote
    /// change handling deals with deletions.
    func durablePerson(byID personID: UUID) -> KnownPerson? {
        guard let cached = person(byID: personID) else { return nil }
        let url = personFileURL(for: personID)
        guard CloudCoordinatedIO.itemExists(at: url),
              let stored = loadPersonFile(at: url), stored.id == personID else { return cached }
        guard stored.updatedAt != cached.updatedAt
                || stored.embeddings.map(\.id) != cached.embeddings.map(\.id) else { return cached }
        guard var db = database, let index = peopleIndex[personID],
              db.people.indices.contains(index) else { return cached }
        db.people[index] = stored
        db.lastModified = db.people.map(\.updatedAt).max() ?? stored.updatedAt
        database = db
        featurePrintCache.removeAllObjects()
        return stored
    }

    /// Preserve ArcFace-era Known People examples across future model upgrades. The v2 -> v3
    /// replacement remains a verified-backup/start-fresh migration; matching never compares
    /// examples with a known, different model provenance against the active model.
    private func migrateEmbeddingVersionIfNeeded() {
        guard Self.importCommitRoot != knownPeopleDirectory.standardizedFileURL else { return }
        let key = UserDefaultsKeys.knownPeopleEmbeddingVersion
        let stored = AppDefaults.store.object(forKey: key) as? Int
        let current = FaceRecognitionDefaults.embeddingVersion
        guard stored != current else {
            Self.migrationRecoveryNotices.clear(.knownPeople)
            return
        }
        if FaceRecognitionDefaults.preservesKnownPeopleOnUpgrade(
            storedVersion: stored, currentVersion: current
        ) {
            AppDefaults.store.set(current, forKey: key)
            Self.migrationRecoveryNotices.clear(.knownPeople)
            return
        }
        // An admitted managed replacement carries its model contract in the root itself.
        // Honor it only while the managed projection still matches the recorded digest.
        if KnownPeopleManagedStoreState.protectsCurrentEmbeddingStore(at: knownPeopleDirectory) {
            AppDefaults.store.set(current, forKey: key)
            Self.migrationRecoveryNotices.clear(.knownPeople)
            return
        }
        // The stamp is per Mac, the iCloud library is shared. A Mac that has never stamped
        // (new Mac, or never loaded while the model was ready) says nothing about the library's
        // age, and every app since 2.0 writes the current space — resetting here would delete
        // every other Mac's people through the coordinated remove.
        if stored == nil, Self.isICloudKnownPeopleRoot(knownPeopleDirectory) {
            knownPeopleLog.info("Known People: unstamped Mac on the shared iCloud library; keeping it")
            AppDefaults.store.set(current, forKey: key)
            Self.migrationRecoveryNotices.clear(.knownPeople)
            return
        }
        guard Self.embeddingMigrationModelReadiness() else {
            knownPeopleLog.info("Known People embedding migration deferred until the current face model is verified")
            return
        }

        let existingEntries: [URL]
        if CloudCoordinatedIO.itemExists(at: peopleDirectory) {
            do {
                existingEntries = try CloudCoordinatedIO.contentsOfDirectory(at: peopleDirectory)
            } catch {
                if isNoSuchFileError(error) {
                    existingEntries = []
                } else {
                    knownPeopleLog.error("Known People embedding migration deferred because people directory could not be enumerated: \(error.localizedDescription, privacy: .private)")
                    return
                }
            }
        } else {
            existingEntries = []
        }
        let hasExisting = existingEntries.contains { $0.pathExtension == "json" }

        if hasExisting {
            let io = Self.embeddingMigrationIO
            let backup = io.backupURL(knownPeopleDirectory, stored, current, Date())
            do {
                try io.mergeCopy(knownPeopleDirectory, backup)
                try verifyEmbeddingMigrationBackup(
                    source: knownPeopleDirectory,
                    backup: backup,
                    io: io
                )
                knownPeopleLog.warning("Backed up pre-v\(current) Known People store to \(backup.lastPathComponent, privacy: .private(mask: .hash)) before reset")
                try resetDatabaseForEmbeddingMigration(io: io)
            } catch {
                knownPeopleLog.error("Known People embedding migration was not completed: \(error.localizedDescription, privacy: .private)")
                Self.migrationRecoveryNotices.recordFailure(in: .knownPeople)
                return
            }
        }

        AppDefaults.store.set(current, forKey: key)
        Self.migrationRecoveryNotices.clear(.knownPeople)
    }

    private func verifyEmbeddingMigrationBackup(
        source: URL,
        backup: URL,
        io: KnownPeopleEmbeddingMigrationIO
    ) throws {
        let sourceFiles = try embeddingMigrationFileInventory(at: source, relativeTo: source, io: io)
        let backupFiles = try embeddingMigrationFileInventory(at: backup, relativeTo: backup, io: io)
        let sourcePaths = Set(sourceFiles.keys)
        let backupPaths = Set(backupFiles.keys)
        guard sourcePaths == backupPaths else {
            let mismatch = sourcePaths.symmetricDifference(backupPaths).sorted().first ?? "."
            throw KnownPeopleEmbeddingMigrationError.backupDoesNotMatch(mismatch)
        }
        for path in sourceFiles.keys.sorted() where sourceFiles[path] != backupFiles[path] {
            throw KnownPeopleEmbeddingMigrationError.backupDoesNotMatch(path)
        }
    }

    private func embeddingMigrationFileInventory(
        at directory: URL,
        relativeTo root: URL,
        io: KnownPeopleEmbeddingMigrationIO
    ) throws -> [String: Data] {
        var result: [String: Data] = [:]
        for entry in try io.contentsOfDirectory(directory) {
            let values = try entry.resourceValues(forKeys: [.isDirectoryKey])
            if values.isDirectory == true {
                result.merge(
                    try embeddingMigrationFileInventory(at: entry, relativeTo: root, io: io),
                    uniquingKeysWith: { _, rhs in rhs }
                )
            } else {
                let rootPath = root.standardizedFileURL.path
                let entryPath = entry.standardizedFileURL.path
                let relativePath = entryPath.hasPrefix(rootPath + "/")
                    ? String(entryPath.dropFirst(rootPath.count + 1))
                    : entry.lastPathComponent
                result[relativePath] = try io.readData(entry)
            }
        }
        return result
    }

    private func resetDatabaseForEmbeddingMigration(io: KnownPeopleEmbeddingMigrationIO) throws {
        try io.removeItem(knownPeopleDirectory)
        database = nil
        invalidatePeerDatabases(at: knownPeopleDirectory)
        thumbnailContentRevision &+= 1
        invalidatePeerThumbnails(at: knownPeopleDirectory)
        try io.ensureDirectory(peopleDirectory)
        try io.ensureDirectory(thumbnailsDirectory)
        try io.ensureDirectory(embeddingThumbnailsDirectory)

        featurePrintCache.removeAllObjects()
        personThumbnailCache.removeAllObjects()
        embeddingThumbnailCache.removeAllObjects()
        recentLocalWrites.removeAll()
        database = KnownPeopleDatabase()
        NotificationCenter.default.post(name: .knownPeopleDatabaseDidChange, object: nil)
    }

    /// Settings uses this entry point so recursive deletion and recreation run on the
    /// serialized filesystem worker, with process-wide exclusion for the entire root.
    func deleteRetainedUpgradeSourcesInBackground() async throws {
        let root = knownPeopleDirectory
        try await KnownPeopleUpgradeSourceStore.shared.clearAll(knownPeopleRoot: root)
    }

    func retainedUpgradeSourceInventory() async throws -> KnownPeopleUpgradeSourceInventory {
        let ids = Set(getAllPeople().flatMap { $0.embeddings.map(\.id) })
        let root = knownPeopleDirectory
        return try await KnownPeopleUpgradeSourceStore.shared.inventory(
            admittedIDs: ids, knownPeopleRoot: root
        )
    }

    func clearDatabaseInBackground() async throws {
        let revision = storageRevision
        await beginImport()
        defer { endImport() }
        try Task.checkCancellation()
        guard revision == storageRevision else { throw CancellationError() }
        let root = try await resolveDirectoryInBackground()
        reserveImportDestinations([], root: root)
        Self.clearReservedRoot = root.standardizedFileURL
        let result = await archiveService.clearDatabase(root: root)
        if result.removalAttempted {
            invalidatePeerDatabases(at: root)
            invalidatePeerThumbnails(at: root)
            if revision == storageRevision, cachedDirectory?.standardizedFileURL == root.standardizedFileURL {
                invalidateClearedDatabaseState()
                // Keep the cache cold on partial failure; the next load observes disk.
                if result.rootRemoved, result.recreatedDirectoryURLs.count == 3 {
                    database = KnownPeopleDatabase()
                }
            }
        }
        var upgradeCleanupError: (any Error)?
        if result.rootRemoved {
            do {
                try await KnownPeopleUpgradeSourceStore.shared.clear(knownPeopleRoot: root)
            } catch { upgradeCleanupError = error }
        }
        await releaseImportDestinations()
        if result.removalAttempted, revision == storageRevision {
            NotificationCenter.default.post(name: .knownPeopleDatabaseDidChange, object: nil)
        }
        try result.completion.get()
        if let upgradeCleanupError { throw upgradeCleanupError }
        // An admitted clear completes its destructive transaction despite cancellation.
        // Report that durable success to Settings instead of claiming the clear failed.
        guard revision == storageRevision else { throw CancellationError() }
    }

    private func invalidateClearedDatabaseState() {
        database = nil
        clearFeaturePrintCache()
        thumbnailContentRevision &+= 1
        personThumbnailCache.removeAllObjects()
        embeddingThumbnailCache.removeAllObjects()
        recentLocalWrites.removeAll()
    }

    /// Synchronous compatibility entry point. Production callers use the worker above.
    func clearDatabase() throws {
        let root = knownPeopleDirectory
        guard Self.importCommitRoot != root.standardizedFileURL else { throw importBusyError() }
        // A recursive removal can partially succeed before throwing. Always invalidate
        // derived state after an attempted reset, including recreation failures.
        defer {
            invalidateClearedDatabaseState()
            invalidatePeerDatabases(at: root)
            invalidatePeerThumbnails(at: root)
            NotificationCenter.default.post(name: .knownPeopleDatabaseDidChange, object: nil)
        }
        try CloudCoordinatedIO.removeItem(at: root)
        for name in ["people", "thumbnails", "embedding_thumbnails"] {
            try CloudCoordinatedIO.ensureDirectory(root.appendingPathComponent(name, isDirectory: true))
        }
        try KnownPeopleUpgradeSourceStore.clearSynchronously(knownPeopleRoot: root)
    }

    // MARK: - Matching

    struct MatchPolicy: Sendable {
        let threshold: Float
        let minConfidence: Float
        let minConfidenceGap: Float
    }

    func currentAutoMatchPolicy() -> MatchPolicy {
        let minConfidence = Float(AppDefaults.store.object(forKey: UserDefaultsKeys.knownPeopleMinConfidence) as? Double
            ?? Double(FaceRecognitionDefaults.knownPeopleMinConfidence))
        return MatchPolicy(
            threshold: FaceRecognitionDefaults.knownPeopleMatchThreshold,
            minConfidence: minConfidence,
            minConfidenceGap: FaceRecognitionDefaults.knownPeopleMinConfidenceGap
        )
    }

    private func clearFeaturePrintCache() {
        featurePrintCache.removeAllObjects()
    }

    private func getFeaturePrint(
        for embedding: PersonEmbedding,
        queryProvenance: FaceEmbeddingProvenance
    ) -> [Float]? {
        // FEM2 encodes vector shape, not model identity. Never compare a known foreign model
        // space against the active one, even when both models produce 512-dimensional vectors.
        if let provenance = embedding.provenance {
            guard provenance == queryProvenance else { return nil }
        } else if queryProvenance != .current || FaceRecognitionDefaults.embeddingVersion != 3 {
            // Legacy/foreign examples have no reliable provenance. Preserve today's v3 local
            // matching behavior, but do not guess their model after a future upgrade.
            return nil
        }
        let key = embedding.id as NSUUID
        if let cached = featurePrintCache.object(forKey: key) {
            return cached.vector
        }
        guard let vector = EmbeddingCodec.decode(embedding.featurePrintData) else {
            return nil
        }
        featurePrintCache.setObject(CachedEmbedding(vector), forKey: key, cost: embedding.featurePrintData.count)
        return vector
    }

    /// Core matching loop: compare a query embedding against a pre-loaded database snapshot
    /// using cosine distance. Extracted so callers can load the database once and reuse it.
    private func matchFaceAgainstDatabase(
        queryFP: [Float],
        queryProvenance: FaceEmbeddingProvenance,
        database: KnownPeopleDatabase,
        threshold: Float,
        maxResults: Int
    ) -> [KnownPersonMatch] {
        var matches: [KnownPersonMatch] = []

        for person in database.people {
            var bestDistance: Float = .infinity
            var bestEmbeddingID: UUID?

            for embedding in person.embeddings {
                guard let personFP = getFeaturePrint(
                    for: embedding, queryProvenance: queryProvenance
                ),
                      let distance = EmbeddingCodec.cosineDistance(queryFP, personFP) else { continue }
                if distance < bestDistance {
                    bestDistance = distance
                    bestEmbeddingID = embedding.id
                    if bestDistance < 0.05 { break }
                }
            }

            if let embeddingID = bestEmbeddingID, bestDistance < threshold {
                let confidence = max(0, 1.0 - bestDistance)
                matches.append(KnownPersonMatch(
                    person: person,
                    confidence: confidence,
                    matchedEmbeddingID: embeddingID
                ))
            }
        }

        return matches
            .sorted { $0.confidence > $1.confidence }
            .prefix(maxResults)
            .map { $0 }
    }

    /// Match a face embedding against all known people.
    /// Returns matches sorted by confidence (highest first).
    ///
    /// **Important:** This always performs face-only matching using Vision feature prints.
    /// Clothing features are intentionally NOT used here to ensure consistent matching
    /// across different contexts (same person in different clothing).
    func matchFace(
        featurePrintData: Data,
        queryProvenance: FaceEmbeddingProvenance = .current,
        threshold: Float = FaceRecognitionDefaults.knownPeopleMatchThreshold,
        maxResults: Int = 5
    ) -> [KnownPersonMatch] {
        guard let queryFP = EmbeddingCodec.decode(featurePrintData) else {
            return []
        }

        return matchFaceAgainstDatabase(
            queryFP: queryFP,
            queryProvenance: queryProvenance,
            database: loadDatabase(),
            threshold: threshold,
            maxResults: maxResults
        )
    }

    /// Returns the best match only if it clears a stricter auto-match policy.
    /// This is intended for auto-naming flows and is more conservative than raw `matchFace`.
    func bestAutoMatch(
        featurePrintData: Data,
        queryProvenance: FaceEmbeddingProvenance = .current,
        policy: MatchPolicy? = nil
    ) -> KnownPersonMatch? {
        let policy = policy ?? currentAutoMatchPolicy()
        let matches = matchFace(
            featurePrintData: featurePrintData,
            queryProvenance: queryProvenance,
            threshold: policy.threshold,
            maxResults: 2
        )

        guard let best = matches.first, best.confidence >= policy.minConfidence else {
            return nil
        }

        if let second = matches.dropFirst().first,
           best.confidence - second.confidence < policy.minConfidenceGap {
            return nil
        }

        return best
    }

    /// Batch version of `bestAutoMatch` — loads the database once and applies
    /// the same confidence + gap filtering per face.
    /// Returns a map of face ID → best match for faces that pass the policy.
    func bestAutoMatches(
        _ faces: [(id: UUID, featurePrintData: Data)],
        queryProvenance: FaceEmbeddingProvenance = .current,
        policy: MatchPolicy? = nil
    ) -> [UUID: KnownPersonMatch] {
        let db = loadDatabase()
        guard !db.people.isEmpty else { return [:] }

        let policy = policy ?? currentAutoMatchPolicy()
        var results: [UUID: KnownPersonMatch] = [:]

        for face in faces {
            guard let queryFP = EmbeddingCodec.decode(face.featurePrintData) else { continue }

            let matches = matchFaceAgainstDatabase(
                queryFP: queryFP,
                queryProvenance: queryProvenance,
                database: db,
                threshold: policy.threshold,
                maxResults: 2
            )

            guard let best = matches.first, best.confidence >= policy.minConfidence else {
                continue
            }

            if let second = matches.dropFirst().first,
               best.confidence - second.confidence < policy.minConfidenceGap {
                continue
            }

            results[face.id] = best
        }

        return results
    }

    /// Runs `bestAutoMatches` off the main actor: reads a cold database snapshot through
    /// `KnownPeopleDatabaseSnapshotReader` when no repair is needed, and executes the cosine
    /// matching loop on a background utility task so post-scan matching never stalls UI frames.
    func bestAutoMatchesAsync(
        _ faces: [(id: UUID, featurePrintData: Data)],
        queryProvenance: FaceEmbeddingProvenance = .current,
        policy: MatchPolicy? = nil
    ) async -> [UUID: KnownPersonMatch] {
        guard !faces.isEmpty else { return [:] }
        let resolvedPolicy = policy ?? currentAutoMatchPolicy()
        let snapshot = await matchingSnapshot()
        guard !snapshot.people.isEmpty else { return [:] }

        return await Task.detached(priority: .utility) {
            Self.computeBestAutoMatches(
                faces,
                in: snapshot,
                queryProvenance: queryProvenance,
                policy: resolvedPolicy
            )
        }.value
    }

    /// A database snapshot for matching, read off the main actor when no repair is needed.
    private func matchingSnapshot() async -> KnownPeopleDatabase {
        if let cached = database { return cached }
        if let root = try? await resolveDirectoryInBackground(),
           !Self.isReservedDestination(root),
           (AppDefaults.store.object(forKey: UserDefaultsKeys.knownPeopleEmbeddingVersion) as? Int)
               == FaceRecognitionDefaults.embeddingVersion,
           case .clean(let cleanDB) = await KnownPeopleDatabaseSnapshotReader.read(root: root) {
            return cleanDB
        }
        return loadDatabase()
    }

    /// Matches whole face groups against Known People off the main actor. See
    /// `KnownPeopleGroupMatcher` for how a group is scored.
    func groupMatchesAsync(
        _ groups: [KnownPeopleGroupMatcher.Group],
        queryProvenance: FaceEmbeddingProvenance = .current,
        policy: MatchPolicy? = nil
    ) async -> [UUID: KnownPeopleGroupMatcher.Match] {
        guard !groups.isEmpty else { return [:] }
        let resolvedPolicy = policy ?? currentAutoMatchPolicy()
        let snapshot = await matchingSnapshot()
        guard !snapshot.people.isEmpty else { return [:] }
        return await Task.detached(priority: .utility) {
            let people = snapshot.people.map { person in
                KnownPeopleGroupMatcher.Person(
                    id: person.id, name: person.name,
                    vectors: Self.comparableVectors(of: person, queryProvenance: queryProvenance),
                    negativeVectors: Self.comparableNegativeVectors(of: person, queryProvenance: queryProvenance)
                )
            }
            return KnownPeopleGroupMatcher.bestMatches(groups: groups, people: people, policy: resolvedPolicy)
        }.value
    }

    /// The person's gallery vectors that live in the same embedding space as the query.
    nonisolated static func comparableVectors(
        of person: KnownPerson, queryProvenance: FaceEmbeddingProvenance = .current
    ) -> [[Float]] {
        person.embeddings.compactMap { embedding in
            if let provenance = embedding.provenance {
                guard provenance == queryProvenance else { return nil }
            } else if queryProvenance != .current || FaceRecognitionDefaults.embeddingVersion != 3 {
                return nil
            }
            return EmbeddingCodec.decode(embedding.featurePrintData)
        }
    }

    /// The person's "not this person" vectors that live in the same embedding space as the query.
    /// Unlike gallery samples, a negative without provenance is never trusted.
    nonisolated static func comparableNegativeVectors(
        of person: KnownPerson, queryProvenance: FaceEmbeddingProvenance = .current
    ) -> [[Float]] {
        (person.negativeExamples ?? []).compactMap { example in
            guard example.provenance == queryProvenance else { return nil }
            return EmbeddingCodec.decode(example.featurePrintData)
        }
    }

    // MARK: - Negative examples

    /// Stores faces the user said are not this person. A face that is in the person's gallery
    /// is not stored: the gallery sample is the stronger statement, and removing it is left to
    /// the user in Known People (where such photos are flagged as possible outliers).
    func recordNegativeExamples(_ examples: [KnownPersonNegativeExample], forPersonID personID: UUID) throws {
        guard !examples.isEmpty else { return }
        try mutatePerson(id: personID) { person in
            let merged = Self.normalizedNegatives(KnownPersonNegativeExample.merged(
                [person.negativeExamples ?? [], examples],
                excludingGalleryData: Set(person.embeddings.map(\.featurePrintData))))
            guard merged != person.negativeExamples else { return false }
            person.negativeExamples = merged
            return true
        }
    }

    /// Forgets "not this person" faces (Known People's remove button, or undo in the review queue).
    func removeNegativeExamples(_ exampleIDs: Set<UUID>, fromPersonID personID: UUID) throws {
        guard !exampleIDs.isEmpty else { return }
        try mutatePerson(id: personID) { person in
            let before = person.negativeExamples ?? []
            let after = before.filter { !exampleIDs.contains($0.id) }
            guard after.count != before.count else { return false }
            person.negativeExamples = Self.normalizedNegatives(after)
            return true
        }
    }

    private nonisolated static func computeBestAutoMatches(
        _ faces: [(id: UUID, featurePrintData: Data)],
        in database: KnownPeopleDatabase,
        queryProvenance: FaceEmbeddingProvenance,
        policy: MatchPolicy
    ) -> [UUID: KnownPersonMatch] {
        var decodedByEmbeddingID: [UUID: [Float]] = [:]
        var results: [UUID: KnownPersonMatch] = [:]

        for face in faces {
            guard let queryFP = EmbeddingCodec.decode(face.featurePrintData) else { continue }
            var matches: [KnownPersonMatch] = []

            for person in database.people {
                var bestDistance: Float = .infinity
                var bestEmbeddingID: UUID?

                for embedding in person.embeddings {
                    if let provenance = embedding.provenance {
                        guard provenance == queryProvenance else { continue }
                    } else if queryProvenance != .current || FaceRecognitionDefaults.embeddingVersion != 3 {
                        continue
                    }
                    let personFP: [Float]
                    if let cached = decodedByEmbeddingID[embedding.id] {
                        personFP = cached
                    } else if let decoded = EmbeddingCodec.decode(embedding.featurePrintData) {
                        decodedByEmbeddingID[embedding.id] = decoded
                        personFP = decoded
                    } else {
                        continue
                    }
                    guard let distance = EmbeddingCodec.cosineDistance(queryFP, personFP) else { continue }
                    if distance < bestDistance {
                        bestDistance = distance
                        bestEmbeddingID = embedding.id
                        if bestDistance < 0.05 { break }
                    }
                }

                if let embeddingID = bestEmbeddingID, bestDistance < policy.threshold {
                    let confidence = max(0, 1.0 - bestDistance)
                    matches.append(KnownPersonMatch(
                        person: person,
                        confidence: confidence,
                        matchedEmbeddingID: embeddingID
                    ))
                }
            }

            matches.sort { $0.confidence > $1.confidence }
            guard let best = matches.first, best.confidence >= policy.minConfidence else {
                continue
            }
            if let second = matches.dropFirst().first,
               best.confidence - second.confidence < policy.minConfidenceGap {
                continue
            }
            results[face.id] = best
        }

        return results
    }

    /// Match multiple faces at once for efficiency.
    /// Loads the database once and reuses it for all faces, avoiding N redundant loads.
    /// Returns a dictionary mapping face IDs to their best match (if any).
    func matchFaces(
        _ faces: [(id: UUID, featurePrintData: Data)],
        queryProvenance: FaceEmbeddingProvenance = .current,
        threshold: Float = FaceRecognitionDefaults.knownPeopleMatchThreshold
    ) -> [UUID: KnownPersonMatch] {
        let db = loadDatabase()
        var results: [UUID: KnownPersonMatch] = [:]

        for face in faces {
            guard let queryFP = EmbeddingCodec.decode(face.featurePrintData) else { continue }

            if let bestMatch = matchFaceAgainstDatabase(
                queryFP: queryFP,
                queryProvenance: queryProvenance,
                database: db,
                threshold: threshold,
                maxResults: 1
            ).first {
                results[face.id] = bestMatch
            }
        }

        return results
    }

    /// Match multiple faces per group against the Known People database for suggestion generation.
    /// Loads the database once, checks up to N faces per group, and aggregates results.
    /// Returns ALL matches within threshold (not just strict auto-matches), enabling the caller
    /// to separate auto-matches from suggestions.
    ///
    /// For each group, the result contains matches sorted by confidence, with vote counts
    /// indicating how many sampled faces agreed on each person.
    func matchGroupsForSuggestions(
        groups: [(groupID: UUID, faceEmbeddings: [(faceID: UUID, featurePrintData: Data)])],
        queryProvenance: FaceEmbeddingProvenance = .current,
        threshold: Float = FaceRecognitionDefaults.knownPeopleMatchThreshold,
        maxResultsPerFace: Int = 3
    ) -> [UUID: [(match: KnownPersonMatch, matchedFaceCount: Int)]] {
        let db = loadDatabase()
        guard !db.people.isEmpty else { return [:] }

        var results: [UUID: [(match: KnownPersonMatch, matchedFaceCount: Int)]] = [:]

        for group in groups {
            // Track per-person: best match and how many sampled faces matched
            var personAggregation: [UUID: (bestMatch: KnownPersonMatch, matchCount: Int)] = [:]

            for faceEmbedding in group.faceEmbeddings {
                guard let queryFP = EmbeddingCodec.decode(faceEmbedding.featurePrintData) else { continue }

                let faceMatches = matchFaceAgainstDatabase(
                    queryFP: queryFP,
                    queryProvenance: queryProvenance,
                    database: db,
                    threshold: threshold,
                    maxResults: maxResultsPerFace
                )

                for match in faceMatches {
                    if let existing = personAggregation[match.person.id] {
                        let bestMatch = match.confidence > existing.bestMatch.confidence ? match : existing.bestMatch
                        personAggregation[match.person.id] = (bestMatch: bestMatch, matchCount: existing.matchCount + 1)
                    } else {
                        personAggregation[match.person.id] = (bestMatch: match, matchCount: 1)
                    }
                }
            }

            if !personAggregation.isEmpty {
                let sorted = personAggregation.values
                    .sorted { $0.bestMatch.confidence > $1.bestMatch.confidence }
                    .map { (match: $0.bestMatch, matchedFaceCount: $0.matchCount) }
                results[group.groupID] = sorted
            }
        }

        return results
    }

    // MARK: - Export

    func exportToZip(destinationURL: URL, exportedBy: String? = nil) async throws {
        let expectedStorageRevision = storageRevision
        try await prepareLegacyDatabaseBeforeBackgroundRead(expectedStorageRevision: expectedStorageRevision)
        try Task.checkCancellation()
        guard expectedStorageRevision == storageRevision else { throw CancellationError() }
        let db = loadDatabase()
        // Keep paths from the same route as the captured records. A storage toggle during
        // archive work cannot change this snapshot or turn its completed ZIP into a failure.
        let root = knownPeopleDirectory
        try await archiveService.export(
            people: db.people,
            thumbnailsDirectory: root.appendingPathComponent("thumbnails", isDirectory: true),
            embeddingThumbnailsDirectory: root.appendingPathComponent("embedding_thumbnails", isDirectory: true),
            destinationURL: destinationURL,
            exportedBy: exportedBy
        )
    }

    /// Read entry points also need migration admission: the first lookup is a write when
    /// database.json still exists. Later record assembly retains the compatibility load path.
    private func prepareLegacyDatabaseBeforeBackgroundRead(expectedStorageRevision revision: UInt64) async throws {
        await beginImport()
        defer { endImport() }
        try Task.checkCancellation()
        guard revision == storageRevision else { throw CancellationError() }
        try await prepareLegacyDatabaseForBackgroundMutation(expectedStorageRevision: revision)
    }

    // MARK: - Import

    /// Captures the resolved local route used for managed replacement planning. The caller
    /// supplies routing activity because the settings coordinator owns that transition state.
    func managedStoreRoute(routingActive: Bool) -> KnownPeopleManagedStoreRoute {
        KnownPeopleManagedStoreRoute(rootURL: knownPeopleDirectory,
            generation: storageRevision,
            iCloudSyncActive: AppDefaults.store.bool(forKey: UserDefaultsKeys.knownPeopleICloudEnabled),
            routingActive: routingActive)
    }

    func planManagedStoreReplacement(snapshot: KnownPeoplePackageSnapshot,
                                     routingActive: Bool) async throws -> KnownPeopleManagedStoreReplacementPlan {
        let route = managedStoreRoute(routingActive: routingActive)
        return try await KnownPeopleManagedStoreReplacement().plan(snapshot: snapshot, route: route)
    }

    /// Re-admits the plan after acquiring the existing process-wide import lane, then reserves
    /// the complete root so synchronous CRUD cannot overlap inventory, staging or the swap.
    func replaceManagedStore(plan: KnownPeopleManagedStoreReplacementPlan,
                             decision: KnownPeopleManagedStoreDecision,
                             routingActive: Bool,
                             routeMutationGate: KnownPeopleRouteMutationGate = .shared,
                             replacementAccess: KnownPeopleManagedStoreReplacementAccess = .init()) async -> KnownPeopleManagedStoreReplacementResult {
        do {
            return try await withManagedRootOwnership(routingActive: routingActive,
                routeMutationGate: routeMutationGate) { currentRoute in
                let replacement = KnownPeopleManagedStoreReplacement.integratedWithKnownPeopleService(
                    self, routingActive: routingActive, baseAccess: replacementAccess)
                let result = await replacement.replace(plan: plan, decision: decision,
                    currentRoute: currentRoute)
                if result.committed {
                    let admittedIDs = Set(plan.snapshot.people.flatMap { person in
                        person.embeddings.map(\.id)
                    })
                    do {
                        // A whole-library replacement makes the admitted package authoritative.
                        // Do not retain an old crop for a reused example UUID with new bytes.
                        try await KnownPeopleUpgradeSourceStore.shared.clear(
                            knownPeopleRoot: currentRoute.rootURL)
                        let sources = Dictionary(uniqueKeysWithValues: plan.snapshot.payload.people.flatMap { person in
                            person.examples.compactMap { example -> (UUID, Data)? in
                                guard let path = example.upgradeSourcePath,
                                      let bytes = plan.snapshot.files[path] else { return nil }
                                return (example.id, bytes)
                            }
                        })
                        _ = try await KnownPeopleUpgradeSourceStore.shared.saveIfEnabled(
                            sources, admittedIDs: admittedIDs, knownPeopleRoot: currentRoute.rootURL)
                    } catch {
                        knownPeopleLog.error("Could not restore retained upgrade crops after library replacement: \(error.localizedDescription, privacy: .private)")
                    }
                }
                return .init(value: result, publishChange: result.committed)
            } afterDeferredWork: { _, result in result }
        } catch {
            return .init(committed: false, revision: nil, recoveryDirectory: nil,
                installedState: nil, failure: error is CancellationError ? nil : error.localizedDescription,
                wasCancelled: error is CancellationError)
        }
    }

    /// Produces an interchange snapshot without entering compatibility migration paths. A
    /// previously unmanaged local root receives its identity through the same atomic owner
    /// gateway as managed replacement, and every success is a fresh strict capture made while
    /// the route, import lane, and complete root are still exclusively held.
    func prepareLocalInterchangeSnapshot(exportedAt: String,
                                         exporter: KnownPeoplePackageManifest.Exporter,
                                         routingActive: Bool,
                                         routeMutationGate: KnownPeopleRouteMutationGate = .shared,
                                         access: KnownPeopleLocalInterchangePreparationAccess = .init()) async -> KnownPeopleLocalInterchangePreparationResult {
        do {
            return try await withManagedRootOwnership(routingActive: routingActive,
                routeMutationGate: routeMutationGate) { route in
                let builder = KnownPeopleLocalStoreSnapshotBuilder(access: access.initialCapture)
                do {
                    _ = try await builder.capture(rootURL: route.rootURL, exportedAt: exportedAt,
                                                  exporter: exporter)
                    return .init(value: LocalInterchangePreparationWork(
                        assignment: nil, shouldRecapture: true, failure: nil,
                        wasCancelled: false), publishChange: false)
                } catch KnownPeopleLocalStoreSnapshotFailure.identityAssignmentRequired {
                    do {
                        let assignment = KnownPeopleLocalIdentityAssignment(access: access.identityAssignment)
                        let plan = try await assignment.prepare(route: route, exportedAt: exportedAt,
                                                                exporter: exporter)
                        let replacement = KnownPeopleManagedStoreReplacement.integratedWithKnownPeopleService(
                            self, routingActive: routingActive, baseAccess: access.replacement)
                        let result = await assignment.assign(plan: plan) { replacementPlan in
                            await replacement.replace(plan: replacementPlan, decision: .replaceUntracked,
                                                      currentRoute: route)
                        }
                        return .init(value: LocalInterchangePreparationWork(
                            assignment: result.transaction, shouldRecapture: true,
                            failure: result.transaction.failure,
                            wasCancelled: result.transaction.wasCancelled),
                            publishChange: result.transaction.committed)
                    } catch {
                        // A concurrent process may have assigned the identity after our first
                        // capture. Re-probe exactly once under ownership and accept only a now
                        // fully tracked root; no error text is used to decide this path.
                        return .init(value: LocalInterchangePreparationWork(
                            assignment: nil, shouldRecapture: true,
                            failure: Self.localInterchangeFailureDescription(error),
                            wasCancelled: error is CancellationError), publishChange: false)
                    }
                } catch {
                    return .init(value: LocalInterchangePreparationWork(
                        assignment: nil, shouldRecapture: false,
                        failure: Self.localInterchangeFailureDescription(error),
                        wasCancelled: error is CancellationError), publishChange: false)
                }
            } afterDeferredWork: { route, work in
                guard work.shouldRecapture else {
                    return .init(capture: nil, identityAssignment: work.assignment,
                                 failure: work.failure, wasCancelled: work.wasCancelled)
                }
                do {
                    try access.beforeFinalRecapture()
                    try Task.checkCancellation()
                    let final = try await KnownPeopleLocalStoreSnapshotBuilder(
                        access: access.finalCapture).capture(rootURL: route.rootURL,
                            exportedAt: exportedAt, exporter: exporter)
                    // A clean final capture supersedes a recoverable first-identity race. It
                    // never erases uncertainty reported by a transaction that actually committed.
                    let retainsTransactionUncertainty = work.assignment?.committed == true
                        && (work.failure != nil || work.wasCancelled)
                    return .init(capture: final, identityAssignment: work.assignment,
                        failure: retainsTransactionUncertainty ? work.failure : nil,
                        wasCancelled: retainsTransactionUncertainty && work.wasCancelled)
                } catch {
                    return .init(capture: nil, identityAssignment: work.assignment,
                        failure: work.failure ?? Self.localInterchangeFailureDescription(error),
                        wasCancelled: work.wasCancelled || error is CancellationError)
                }
            }
        } catch {
            return .init(capture: nil, identityAssignment: nil,
                failure: error is CancellationError ? nil : Self.localInterchangeFailureDescription(error),
                wasCancelled: error is CancellationError)
        }
    }

    /// Explicitly publishes the complete local managed library as a new immutable iCloud
    /// generation. The local projection is first refreshed through the normal whole-root
    /// replacement transaction, then the cloud pointer is committed, and only then is the
    /// local reconciliation gate cleared. A failure before pointer publication leaves iCloud's
    /// prior generation active; a failure afterward keeps local enablement blocked for retry.
    func reconcileLocalManagedStoreToCloud(
        exportedAt: String,
        exporter: KnownPeoplePackageManifest.Exporter,
        cloudRootURL: URL,
        routeMutationGate: KnownPeopleRouteMutationGate = .shared,
        publisher: KnownPeopleCloudGenerationPublisher = .shared,
        snapshotAccess: KnownPeopleLocalStoreSnapshotAccess = .init(),
        replacementAccess: KnownPeopleManagedStoreReplacementAccess = .init()
    ) async -> KnownPeopleCloudReconciliationResult {
        do {
            return try await withManagedRootOwnership(
                routingActive: false,
                routeMutationGate: routeMutationGate
            ) { route in
                var localRecovery: URL?
                do {
                    guard try KnownPeopleManagedStoreState.requiresCloudReconciliation(
                        at: route.rootURL
                    ) else {
                        throw KnownPeopleCloudGenerationFailure.invalidGeneration
                    }
                    let captured = try await KnownPeopleLocalStoreSnapshotBuilder(
                        access: snapshotAccess
                    ).capture(
                        rootURL: route.rootURL,
                        exportedAt: exportedAt,
                        exporter: exporter
                    )
                    let replacement = KnownPeopleManagedStoreReplacement
                        .integratedWithKnownPeopleService(
                            self,
                            routingActive: false,
                            baseAccess: replacementAccess
                        )
                    let plan = try await replacement.plan(
                        snapshot: captured.snapshot,
                        route: route
                    )
                    let installed = await replacement.replace(
                        plan: plan,
                        decision: plan.requiredDecision,
                        currentRoute: route
                    )
                    localRecovery = installed.recoveryDirectory
                    guard installed.committed, installed.failure == nil,
                          !installed.wasCancelled, installed.installedState != nil else {
                        return .init(value: KnownPeopleCloudReconciliationResult(
                            cloudPublished: false,
                            verified: false,
                            destinationURL: nil,
                            localRecoveryDirectory: localRecovery,
                            cloudRecoveryDirectory: nil,
                            failure: installed.failure,
                            wasCancelled: installed.wasCancelled
                        ), publishChange: installed.committed)
                    }

                    let publication = try await publisher.publish(
                        snapshot: captured.snapshot,
                        cloudRootURL: cloudRootURL
                    )
                    // Publication is now visible. Do not sample cancellation here: clearing the
                    // matching local gate completes the already-committed transaction truthfully.
                    try await publisher.markLocalStateReconciled(
                        rootURL: route.rootURL,
                        expected: publication.pointer
                    )
                    return .init(value: KnownPeopleCloudReconciliationResult(
                        cloudPublished: true,
                        verified: true,
                        destinationURL: publication.destinationURL,
                        localRecoveryDirectory: localRecovery,
                        cloudRecoveryDirectory: publication.recoveryDirectory,
                        failure: nil,
                        wasCancelled: false
                    ), publishChange: true)
                } catch {
                    return .init(value: KnownPeopleCloudReconciliationResult(
                        cloudPublished: false,
                        verified: false,
                        destinationURL: nil,
                        localRecoveryDirectory: localRecovery,
                        cloudRecoveryDirectory: nil,
                        failure: error is CancellationError ? nil : Self.localInterchangeFailureDescription(error),
                        wasCancelled: error is CancellationError
                    ), publishChange: localRecovery != nil)
                }
            } afterDeferredWork: { _, result in result }
        } catch {
            return .init(
                cloudPublished: false,
                verified: false,
                destinationURL: nil,
                localRecoveryDirectory: nil,
                cloudRecoveryDirectory: nil,
                failure: error is CancellationError ? nil : Self.localInterchangeFailureDescription(error),
                wasCancelled: error is CancellationError
            )
        }
    }

    private struct ManagedRootOwnershipValue<Value> {
        let value: Value
        let publishChange: Bool
    }

    private struct LocalInterchangePreparationWork {
        let assignment: KnownPeopleManagedStoreReplacementResult?
        let shouldRecapture: Bool
        let failure: String?
        let wasCancelled: Bool
    }

    /// The only service-local entrance to low-level whole-root work. The finalizer runs after
    /// deferred import work is drained but before the independent complete-root reservation is
    /// released, so callers cannot create a stale interval by awaiting cleanup.
    private func withManagedRootOwnership<Work, Output>(
        routingActive: Bool,
        routeMutationGate: KnownPeopleRouteMutationGate,
        operation: (KnownPeopleManagedStoreRoute) async -> ManagedRootOwnershipValue<Work>,
        afterDeferredWork: (KnownPeopleManagedStoreRoute, Work) async -> Output
    ) async throws -> Output {
        let routeLease = try await routeMutationGate.acquire()
        defer { routeLease.release() }
        try await beginCancellableImport()
        defer { endImport() }
        try Task.checkCancellation()

        // Route and root evidence are sampled only after both ownership domains are held.
        let currentRoute = managedStoreRoute(routingActive: routingActive)
        guard !currentRoute.iCloudSyncActive, !currentRoute.routingActive else {
            throw KnownPeopleManagedStoreFailure.activeICloudOrRouting
        }
        let root = currentRoute.rootURL.standardizedFileURL
        Self.importCommitOwner = self
        Self.importCommitRoot = root
        Self.clearReservedRoot = root
        Self.managedReplacementReservedRoots.insert(root)
        var managedReservationActive = true
        defer {
            if managedReservationActive { Self.managedReplacementReservedRoots.remove(root) }
        }

        let output = await operation(currentRoute)
        await releaseImportDestinations()
        let final = await afterDeferredWork(currentRoute, output.value)
        Self.managedReplacementReservedRoots.remove(root)
        managedReservationActive = false
        if output.publishChange {
            // Observers may synchronously reload. Publish only after all ownership is gone so
            // they see the installed projection rather than a reservation-induced empty cache.
            NotificationCenter.default.post(name: .knownPeopleDatabaseDidChange, object: nil)
        }
        return final
    }

    private static func localInterchangeFailureDescription(_ error: any Error) -> String {
        if let localized = error as? any LocalizedError,
           let description = localized.errorDescription { return description }
        if let failure = error as? KnownPeopleLocalStoreSnapshotFailure {
            return String(localized: "Known People local snapshot preparation failed (\(String(describing: failure))).")
        }
        return error.localizedDescription
    }

    func importFromZip(sourceURL: URL) async throws -> Int {
        let expectedStorageRevision = storageRevision
        await beginImport()
        defer { endImport() }
        try Task.checkCancellation()
        guard storageRevision == expectedStorageRevision else { throw CancellationError() }
        let payload = try await archiveService.prepareImport(sourceURL: sourceURL)
        try Task.checkCancellation()
        guard storageRevision == expectedStorageRevision else {
            throw CancellationError()
        }

        try await prepareLegacyDatabaseForBackgroundMutation(expectedStorageRevision: expectedStorageRevision)
        // Filter out people whose UUIDs already exist to prevent duplicates on re-import
        let db = loadDatabase()
        var admittedIDs = Set(db.people.map(\.id))
        let newPeople = payload.people.filter { admittedIDs.insert($0.id).inserted }
        let requestID = UUID()
        let storageRoot = knownPeopleDirectory
        reserveImportDestinations(newPeople, root: storageRoot)
        let result = await archiveService.commitImport(KnownPeopleArchiveImportCommitRequest(
            requestID: requestID,
            storageRoot: storageRoot,
            people: newPeople,
            personThumbnails: payload.personThumbnails,
            embeddingThumbnails: payload.embeddingThumbnails
        ))

        let outcome = Result { () throws -> Int in
            let evidence: KnownPeopleArchiveImportCommitEvidence
            let completionError: (any Error)?
            switch result {
            case .complete(let committed):
                evidence = committed
                completionError = nil
            case .cancelled(let committed):
                evidence = committed
                completionError = CancellationError()
            case .failed(let committed, let message):
                evidence = committed
                completionError = NSError(
                    domain: "KnownPeopleService",
                    code: 4,
                    userInfo: [NSLocalizedDescriptionKey: message]
                )
            }

            guard evidence.requestID == requestID,
                  evidence.storageRoot.standardizedFileURL == storageRoot.standardizedFileURL,
                  evidence.requestedPersonCount == newPeople.count else {
                throw CancellationError()
            }
            if !evidence.committedPeople.isEmpty {
                invalidatePeerDatabases(at: evidence.storageRoot)
            }
            if !evidence.committedThumbnailURLs.isEmpty {
                invalidatePeerThumbnails(at: evidence.storageRoot)
            }
            guard storageRevision == expectedStorageRevision else {
                throw CancellationError()
            }

            // Thumbnail writes precede the person commit and can survive a partial failure.
            // Invalidate from durable evidence even when no person was committed, so cached
            // images and reads suspended across the import cannot publish older bytes.
            if !evidence.committedThumbnailURLs.isEmpty {
                thumbnailContentRevision &+= 1
                for url in evidence.committedThumbnailURLs {
                    guard let id = personID(fromFileURL: url) else { continue }
                    switch url.deletingLastPathComponent().lastPathComponent {
                    case "thumbnails":
                        personThumbnailCache.removeObject(forKey: id as NSUUID)
                    case "embedding_thumbnails":
                        embeddingThumbnailCache.removeObject(forKey: id as NSUUID)
                    default:
                        break
                    }
                }
            }

            // Publish the durable import prefix into the latest cache. Local CRUD can run while
            // commitImport is suspended; its additions, edits and removals must not be replaced by
            // the pre-import snapshot. Existing IDs remain authoritative in the current cache.
            for url in evidence.committedFileURLs + evidence.committedThumbnailURLs {
                stampLocalWrite(url)
            }
            if !evidence.committedPeople.isEmpty {
                var current = loadDatabase()
                let currentIDs = Set(current.people.map(\.id))
                current.people.append(contentsOf: evidence.committedPeople.filter { !currentIDs.contains($0.id) })
                current.lastModified = max(
                    current.lastModified,
                    evidence.committedPeople.map(\.updatedAt).max() ?? current.lastModified
                )
                database = current
                clearFeaturePrintCache()
                NotificationCenter.default.post(name: .knownPeopleDatabaseDidChange, object: nil)
            }

            if let completionError { throw completionError }
            return evidence.committedPeople.count
        }
        await releaseImportDestinations()
        try Task.checkCancellation()
        guard storageRevision == expectedStorageRevision else { throw CancellationError() }
        return try outcome.get()
    }

    private func beginImport() async {
        if !Self.importInProgress {
            Self.importInProgress = true
            return
        }
        await withCheckedContinuation { Self.importWaiters.append(.ordinary($0)) }
    }

    /// Managed whole-root work already owns the route lease while it waits here. Removing an
    /// exact cancelled waiter promptly releases that outer lease without disturbing FIFO order
    /// or transferring import ownership to a task that will never run.
    private func beginCancellableImport() async throws {
        try Task.checkCancellation()
        if !Self.importInProgress {
            Self.importInProgress = true
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    Self.importWaiters.append(.cancellable(id, continuation))
                }
            }
        } onCancel: {
            Task { @MainActor in Self.cancelImportWaiter(id) }
        }
    }

    private static func cancelImportWaiter(_ id: UUID) {
        guard let index = importWaiters.firstIndex(where: {
            if case .cancellable(let waiterID, _) = $0 { return waiterID == id }
            return false
        }) else { return }
        guard case .cancellable(_, let continuation) = importWaiters.remove(at: index) else {
            return
        }
        continuation.resume(throwing: CancellationError())
    }

    private func endImport() {
        if Self.importWaiters.isEmpty {
            Self.importInProgress = false
        } else {
            Self.importWaiters.removeFirst().resume()
        }
    }

    // MARK: - Statistics

    func getStatistics() -> (peopleCount: Int, embeddingCount: Int) {
        let db = loadDatabase()
        let embeddingCount = db.people.reduce(0) { $0 + $1.embeddings.count }
        return (db.people.count, embeddingCount)
    }

    func getAllPeople() -> [KnownPerson] {
        return loadDatabase().people
    }

    /// `getAllPeople()` for views that reload on every `.knownPeopleDatabaseDidChange`. Each
    /// local mutation drops the cached database and posts, so the synchronous path re-read
    /// (coordinated reads + decode of every person file) on the main actor after every change,
    /// blocking until iCloud downloaded any evicted file. This waits for the off-main snapshot
    /// read instead, and only falls back to the synchronous load when that read could not
    /// publish (repairs pending, a reserved root, or a superseded read).
    ///
    /// Installing the snapshot posts nothing (unlike `scheduleBackgroundDatabaseReload`), so a
    /// view calling this from its change observer can never feed itself another notification.
    func allPeople() async -> [KnownPerson] {
        if let database { return database.people }
        if backgroundReloadID != nil {
            await waitForBackgroundDatabaseReload()
            if let database { return database.people }
        }
        let revision = storageRevision
        let generation = databaseGeneration
        if !embeddingVersionNeedsMigration,
           let root = try? await resolveDirectoryInBackground(),
           revision == storageRevision, generation == databaseGeneration,
           case .clean(let loaded) = await snapshotReader(root),
           // Nothing loaded, mutated or invalidated the database while the read ran.
           revision == storageRevision, generation == databaseGeneration, database == nil,
           // Mirror loadDatabase(): never cache a listing while an import, reset or migration
           // owns this root.
           !Self.isReservedDestination(root),
           Self.importCommitRoot != root.standardizedFileURL {
            database = loaded
            return loaded.people
        }
        return getAllPeople()
    }

    /// Lightweight `(id, name)` options for linking players to Known People without blocking
    /// the main actor or decoding face embeddings.
    func personOptionsForLinking() async -> [KnownPersonOption] {
        if let database {
            return database.people
                .map { KnownPersonOption(id: $0.id, name: $0.name) }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
        guard let root = try? await resolveDirectoryInBackground(),
              !Self.isReservedDestination(root) else { return [] }
        let peopleDir = root.appendingPathComponent("people", isDirectory: true)
        return await Self.readPersonSummaries(in: peopleDir, tombstoneRetention: Self.tombstoneRetention)
            .map { KnownPersonOption(id: $0.id, name: $0.name) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Person names for autocomplete without loading the full database on the caller.
    /// Uses the in-memory database when it is loaded; otherwise reads only names from the
    /// person files off the main actor (no repair, migration or GC writes — `loadDatabase`
    /// still owns those, and decoding every embedding is what made the cold read slow).
    func personNamesForSuggestions() async -> [String] {
        if let database { return database.people.map(\.name) }
        guard let root = try? await resolveDirectoryInBackground(),
              !Self.isReservedDestination(root) else { return [] }
        let peopleDir = root.appendingPathComponent("people", isDirectory: true)
        return await Self.readPersonSummaries(in: peopleDir, tombstoneRetention: Self.tombstoneRetention)
            .map(\.name)
    }

    /// People and sample counts for display (Settings) without `loadDatabase()` on the caller.
    /// Uses the in-memory database when loaded; otherwise counts from the person files off the
    /// main actor with the same read-only rules as `personNamesForSuggestions()`.
    func statisticsForDisplay() async -> (peopleCount: Int, embeddingCount: Int) {
        if let database {
            return (database.people.count, database.people.reduce(0) { $0 + $1.embeddings.count })
        }
        guard let root = try? await resolveDirectoryInBackground(),
              !Self.isReservedDestination(root) else { return (0, 0) }
        // An unmigrated legacy store, or a pending embedding-version reset, only shows its real
        // counts after the full load runs its one-time preparation; take that path once.
        let storedVersion = AppDefaults.store.object(forKey: UserDefaultsKeys.knownPeopleEmbeddingVersion) as? Int
        let legacyURL = root.appendingPathComponent("database.json")
        if FileManager.default.fileExists(atPath: legacyURL.path)
            || storedVersion != FaceRecognitionDefaults.embeddingVersion {
            return getStatistics()
        }
        let peopleDir = root.appendingPathComponent("people", isDirectory: true)
        let people = await Self.readPersonSummaries(in: peopleDir, tombstoneRetention: Self.tombstoneRetention)
        return (people.count, people.reduce(0) { $0 + $1.embeddingCount })
    }

    @concurrent
    nonisolated private static func readPersonSummaries(
        in directory: URL,
        tombstoneRetention: TimeInterval
    ) async -> [KnownPersonSummaryRecord] {
        let entries = (try? CloudCoordinatedIO.contentsOfDirectory(at: directory)) ?? []
        let decoder = JSONDecoder()
        let now = Date()
        var tombstoned = Set<UUID>()
        for url in entries where url.pathExtension == "deleted" {
            guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) else { continue }
            if let data = try? CloudCoordinatedIO.readData(at: url),
               let tombstone = try? decoder.decode(KnownPersonTombstone.self, from: data),
               tombstone.id == id, now.timeIntervalSince(tombstone.deletedAt) >= tombstoneRetention {
                continue
            }
            tombstoned.insert(id)
        }
        return entries.compactMap { url in
            guard url.pathExtension == "json",
                  let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                  !tombstoned.contains(id),
                  let data = try? CloudCoordinatedIO.readData(at: url),
                  let record = try? decoder.decode(KnownPersonSummaryRecord.self, from: data),
                  record.id == id else { return nil }
            return record
        }
    }
}

/// Lightweight Known Person reference for pickers (e.g., linking roster players to faces).
nonisolated struct KnownPersonOption: Identifiable, Hashable, Sendable {
    let id: UUID
    let name: String
}

/// Identity, name and sample count of a person file. Embedding entries are counted without
/// decoding their feature payloads.
private nonisolated struct KnownPersonSummaryRecord: Decodable, Sendable {
    let id: UUID
    let name: String
    let embeddingCount: Int

    private enum CodingKeys: String, CodingKey { case id, name, embeddings }
    private struct Skipped: Decodable { init(from decoder: any Decoder) throws {} }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        embeddingCount = try container.decodeIfPresent([Skipped].self, forKey: .embeddings)?.count ?? 0
    }
}

/// Cached Known People names for the metadata panel's Person Shown suggestions. SwiftUI
/// bodies read `currentNames` on every render, so it never touches disk: the first access
/// warms the list off the main actor, and database-change notifications refresh it.
@Observable
final class KnownPeopleNameSuggestions {
    static let shared = KnownPeopleNameSuggestions()

    private(set) var names: [String] = []
    @ObservationIgnored private let service: KnownPeopleService
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private nonisolated(unsafe) var observer: (any NSObjectProtocol)?

    init(service: KnownPeopleService = .shared) {
        self.service = service
    }

    deinit {
        refreshTask?.cancel()
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// Cached names; the first read starts the warm-up and change subscription.
    var currentNames: [String] {
        startIfNeeded()
        return names
    }

    func startIfNeeded() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: .knownPeopleDatabaseDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        refresh()
    }

    func refresh() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self, service] in
            let loaded = await service.personNamesForSuggestions()
            guard !Task.isCancelled, let self, self.names != loaded else { return }
            self.names = loaded
        }
    }

    /// Waits for the in-flight refresh (tests).
    func waitForRefresh() async { await refreshTask?.value }
}
