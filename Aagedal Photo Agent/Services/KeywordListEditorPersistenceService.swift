import Foundation
import os.log

/// Shared ownership of managed keyword-list filesystem transactions. Every service below keeps
/// its read/merge/write work synchronous on this executor, so archive imports, backup restores,
/// migrations, and routing reconciliation cannot interleave with editor or Quick List mutations.
/// Captured URLs and durable cancellation results remain owned by each request. External iCloud
/// writers still require CloudCoordinatedIO; this boundary orders the app's asynchronous services.
@globalActor
actor KeywordListsFilesystemActor {
    static let shared = KeywordListsFilesystemActor()

    /// Coordinated provider reads can block for an unbounded duration. Run the original Swift
    /// task on a Dispatch worker instead of occupying a cooperative-pool thread. Retaining the
    /// queue here keeps the unowned executor alive for every service using this global actor.
    /// There are deliberately no new suspension points inside read/merge/write transactions:
    /// all managed roots still serialize, and cancellation and task-local routing stay intact.
    nonisolated let filesystemQueue = DispatchSerialQueue(
        label: "com.aagedal.photo-agent.keyword-lists.filesystem",
        qos: .utility
    )

    nonisolated var unownedExecutor: UnownedSerialExecutor {
        filesystemQueue.asUnownedSerialExecutor()
    }
}

nonisolated struct QuickListCacheSource: Equatable, Sendable {
    let type: QuickListType
    let url: URL
}

nonisolated struct QuickListCacheSnapshot: Equatable, Sendable {
    let requestID: UUID
    let requestedSources: [QuickListCacheSource]
    let processedSources: [QuickListCacheSource]
    let entriesByType: [QuickListType: [String]]
    let availableTypes: Set<QuickListType>
    let failedTypes: Set<QuickListType>

    var isComplete: Bool {
        processedSources.count == requestedSources.count
    }
}

nonisolated enum QuickListCacheLoadResult: Equatable, Sendable {
    case complete(QuickListCacheSnapshot)
    case cancelledBeforeAccess(requestID: UUID, requestedSources: [QuickListCacheSource])
    case cancelledAfterPartialAccess(QuickListCacheSnapshot)
    case cancelledAfterCompleteAccess(QuickListCacheSnapshot)
}

nonisolated struct KeywordListEditorLoadSnapshot: Equatable, Sendable {
    let requestID: UUID
    let sourceURL: URL
    let entries: [String]
    let byteCount: Int
}

nonisolated enum KeywordListEditorLoadResult: Equatable, Sendable {
    case loaded(KeywordListEditorLoadSnapshot)
    case missing(requestID: UUID, sourceURL: URL)
    case cancelledBeforeAccess(requestID: UUID)
    case cancelledBeforeRead(requestID: UUID, sourceURL: URL)
    case cancelledAfterRead(requestID: UUID, sourceURL: URL, byteCount: Int)
}

nonisolated enum KeywordListTextLoadResult: Equatable, Sendable {
    case loaded(requestID: UUID, sourceURL: URL, text: String)
    case missing(requestID: UUID, sourceURL: URL)
    case cancelled(requestID: UUID)
}

nonisolated struct KeywordListEditorSaveCommit: Equatable, Sendable {
    let requestID: UUID
    let destinationURL: URL
    let entries: [String]
    let byteCount: Int
    /// Coordinated atomic writes cannot be interrupted after they begin. Cancellation observed
    /// afterward therefore describes a durable commit, not an abandoned save.
    let cancellationRequestedAfterCommit: Bool
}

nonisolated enum KeywordListEditorSaveResult: Equatable, Sendable {
    case committed(KeywordListEditorSaveCommit)
    case cancelledBeforeCommit(
        requestID: UUID,
        destinationURL: URL,
        entryCount: Int,
        byteCount: Int
    )
}

nonisolated struct KeywordListTextSaveCommit: Equatable, Sendable {
    let requestID: UUID
    let destinationURL: URL
    let text: String
    let byteCount: Int
    let cancellationRequestedAfterCommit: Bool
}

nonisolated enum KeywordListTextSaveResult: Equatable, Sendable {
    case committed(KeywordListTextSaveCommit)
    case cancelledBeforeCommit(
        requestID: UUID,
        destinationURL: URL,
        byteCount: Int
    )
}

nonisolated struct QuickListMutationCommit: Equatable, Sendable {
    let requestID: UUID
    let destinationURL: URL
    let entries: [String]
    let addedEntries: [String]
    let byteCount: Int
    /// Coordinated writes are non-preemptible after entry. A cancelled caller must still publish
    /// this durable mutation so every list observer invalidates its in-memory snapshot.
    let cancellationRequestedAfterCommit: Bool
}

nonisolated enum QuickListMutationResult: Equatable, Sendable {
    /// The managed list has not been created yet. Callers may present the existing first-use file
    /// picker without performing a synchronous existence probe on MainActor.
    case missingDestination(requestID: UUID, destinationURL: URL)
    case committed(QuickListMutationCommit)
    case unchanged(requestID: UUID, destinationURL: URL, entries: [String])
    case cancelledBeforeAccess(requestID: UUID)
    case cancelledAfterRead(
        requestID: UUID,
        destinationURL: URL,
        byteCount: Int
    )
    case cancelledBeforeCommit(
        requestID: UUID,
        destinationURL: URL,
        entryCount: Int,
        byteCount: Int
    )
}

nonisolated enum QuickListDeletionResult: Equatable, Sendable {
    case missing(requestID: UUID, destinationURL: URL)
    case removed(
        requestID: UUID,
        destinationURL: URL,
        cancellationRequestedAfterCommit: Bool
    )
    case cancelledBeforeAccess(requestID: UUID)
    case cancelledBeforeCommit(requestID: UUID, destinationURL: URL)
}

/// An editor saved against a baseline the list file no longer matches: it changed elsewhere
/// (another window, MCP, or another Mac via iCloud) after the editor loaded it. Nothing was
/// written; the editor offers Reload, or Overwrite to save its version deliberately.
nonisolated struct KeywordListBaselineConflictError: LocalizedError, Equatable, Sendable {
    var errorDescription: String? {
        String(localized: "This list was changed elsewhere after you opened it (for example on another Mac).")
    }
}

nonisolated struct KeywordListEditorFileAccess: Sendable {
    let itemExists: @Sendable (URL) -> Bool
    let readData: @Sendable (URL) throws -> Data
    let writeData: @Sendable (Data, URL) throws -> Void
    let removeItem: @Sendable (URL) throws -> Void
    let startAccessingSecurityScopedResource: @Sendable (URL) -> Bool
    let stopAccessingSecurityScopedResource: @Sendable (URL) -> Void

    init(
        itemExists: @escaping @Sendable (URL) -> Bool,
        readData: @escaping @Sendable (URL) throws -> Data,
        writeData: @escaping @Sendable (Data, URL) throws -> Void,
        removeItem: @escaping @Sendable (URL) throws -> Void = {
            try CloudCoordinatedIO.removeItem(at: $0)
        },
        startAccessingSecurityScopedResource: @escaping @Sendable (URL) -> Bool = {
            $0.startAccessingSecurityScopedResource()
        },
        stopAccessingSecurityScopedResource: @escaping @Sendable (URL) -> Void = {
            $0.stopAccessingSecurityScopedResource()
        }
    ) {
        self.itemExists = itemExists
        self.readData = readData
        self.writeData = writeData
        self.removeItem = removeItem
        self.startAccessingSecurityScopedResource = startAccessingSecurityScopedResource
        self.stopAccessingSecurityScopedResource = stopAccessingSecurityScopedResource
    }

    static let system = KeywordListEditorFileAccess(
        itemExists: { CloudCoordinatedIO.itemExists(at: $0) },
        readData: { try CloudCoordinatedIO.readData(at: $0) },
        writeData: { try CloudCoordinatedIO.writeData($0, to: $1) },
        removeItem: { try CloudCoordinatedIO.removeItem(at: $0) }
    )
}

/// Owns flat keyword-list editor reads and instant-save commits away from MainActor.
///
/// The actor serializes overlapping loads and writes against iCloud-backed list URLs. Foundation
/// and coordinated filesystem calls are synchronous once entered, so cancellation is sampled only
/// at stable boundaries. A completed write always returns immutable commit evidence, allowing the
/// editor to distinguish a durable older save from the latest result it is allowed to publish.
@KeywordListsFilesystemActor
final class KeywordListEditorPersistenceService {
    nonisolated static let shared = KeywordListEditorPersistenceService()

    private let access: KeywordListEditorFileAccess
    private let signposter = OSSignposter(
        subsystem: "com.aagedal.photo-agent",
        category: "QuickListCacheLoad"
    )

    nonisolated init(access: KeywordListEditorFileAccess = .system) {
        self.access = access
    }

    /// Loads the Settings/Metadata Quick List cache as one serialized transaction. Every
    /// processed source is an exact prefix of the request, and individual read failures are
    /// represented without discarding the other lists. MainActor callers publish only complete
    /// snapshots, keeping SwiftUI body evaluation entirely in memory.
    func loadQuickListCache(
        from sources: [QuickListCacheSource],
        requestID: UUID
    ) -> QuickListCacheLoadResult {
        let signpostID = signposter.makeSignpostID()
        let interval = signposter.beginInterval("Load", id: signpostID)

        guard !Task.isCancelled else {
            signposter.endInterval("Load", interval, "result=cancelled processed=0")
            return .cancelledBeforeAccess(requestID: requestID, requestedSources: sources)
        }

        var processed: [QuickListCacheSource] = []
        processed.reserveCapacity(sources.count)
        var entriesByType: [QuickListType: [String]] = [:]
        var availableTypes: Set<QuickListType> = []
        var failedTypes: Set<QuickListType> = []

        for source in sources {
            guard !Task.isCancelled else {
                return cancelledQuickListCacheResult(
                    requestID: requestID,
                    requestedSources: sources,
                    processedSources: processed,
                    entriesByType: entriesByType,
                    availableTypes: availableTypes,
                    failedTypes: failedTypes,
                    interval: interval
                )
            }

            let exists = access.itemExists(source.url)
            guard !Task.isCancelled else {
                return cancelledQuickListCacheResult(
                    requestID: requestID,
                    requestedSources: sources,
                    processedSources: processed,
                    entriesByType: entriesByType,
                    availableTypes: availableTypes,
                    failedTypes: failedTypes,
                    interval: interval
                )
            }
            if exists {
                availableTypes.insert(source.type)
                do {
                    let data = try access.readData(source.url)
                    entriesByType[source.type] = ApprovedListParser.parseString(
                        try KeywordListsStore.decodeManagedText(data),
                        csv: false
                    )
                } catch {
                    failedTypes.insert(source.type)
                }
            } else {
                entriesByType[source.type] = []
            }
            processed.append(source)

            guard !Task.isCancelled else {
                return cancelledQuickListCacheResult(
                    requestID: requestID,
                    requestedSources: sources,
                    processedSources: processed,
                    entriesByType: entriesByType,
                    availableTypes: availableTypes,
                    failedTypes: failedTypes,
                    interval: interval
                )
            }
        }

        let snapshot = QuickListCacheSnapshot(
            requestID: requestID,
            requestedSources: sources,
            processedSources: processed,
            entriesByType: entriesByType,
            availableTypes: availableTypes,
            failedTypes: failedTypes
        )
        signposter.endInterval(
            "Load",
            interval,
            "result=complete processed=\(processed.count) failed=\(failedTypes.count)"
        )
        return .complete(snapshot)
    }

    private func cancelledQuickListCacheResult(
        requestID: UUID,
        requestedSources: [QuickListCacheSource],
        processedSources: [QuickListCacheSource],
        entriesByType: [QuickListType: [String]],
        availableTypes: Set<QuickListType>,
        failedTypes: Set<QuickListType>,
        interval: OSSignpostIntervalState
    ) -> QuickListCacheLoadResult {
        let snapshot = QuickListCacheSnapshot(
            requestID: requestID,
            requestedSources: requestedSources,
            processedSources: processedSources,
            entriesByType: entriesByType,
            availableTypes: availableTypes,
            failedTypes: failedTypes
        )
        let state = snapshot.isComplete ? "cancelled-complete" : "cancelled-partial"
        signposter.endInterval(
            "Load",
            interval,
            "result=\(state) processed=\(processedSources.count) failed=\(failedTypes.count)"
        )
        return snapshot.isComplete
            ? .cancelledAfterCompleteAccess(snapshot)
            : .cancelledAfterPartialAccess(snapshot)
    }

    func loadEntries(
        from sourceURL: URL,
        requestID: UUID
    ) throws -> KeywordListEditorLoadResult {
        guard !Task.isCancelled else {
            return .cancelledBeforeAccess(requestID: requestID)
        }

        let exists = access.itemExists(sourceURL)
        guard !Task.isCancelled else {
            return .cancelledBeforeRead(requestID: requestID, sourceURL: sourceURL)
        }
        guard exists else {
            return .missing(requestID: requestID, sourceURL: sourceURL)
        }

        let data = try access.readData(sourceURL)
        guard !Task.isCancelled else {
            return .cancelledAfterRead(
                requestID: requestID,
                sourceURL: sourceURL,
                byteCount: data.count
            )
        }

        let text = try KeywordListsStore.decodeManagedText(data)
        return .loaded(KeywordListEditorLoadSnapshot(
            requestID: requestID,
            sourceURL: sourceURL,
            entries: ApprovedListParser.parseString(text, csv: false),
            byteCount: data.count
        ))
    }

    /// Structured text retains indentation and shares ordering with managed saves/deletions.
    func loadText(from sourceURL: URL, requestID: UUID) throws -> KeywordListTextLoadResult {
        guard !Task.isCancelled else { return .cancelled(requestID: requestID) }
        let exists = access.itemExists(sourceURL)
        guard !Task.isCancelled else { return .cancelled(requestID: requestID) }
        guard exists else { return .missing(requestID: requestID, sourceURL: sourceURL) }
        let data = try access.readData(sourceURL)
        guard !Task.isCancelled else { return .cancelled(requestID: requestID) }
        return .loaded(requestID: requestID, sourceURL: sourceURL,
                       text: try KeywordListsStore.decodeManagedText(data))
    }

    /// `expectedEntries` is the list as the editor loaded (or last saved) it; when given, the
    /// save is refused with `KeywordListBaselineConflictError` if the file no longer matches.
    /// A missing file matches an empty baseline. `nil` saves unconditionally (Overwrite).
    func saveEntries(
        _ entries: [String],
        to destinationURL: URL,
        expectedEntries: [String]? = nil,
        requestID: UUID
    ) throws -> KeywordListEditorSaveResult {
        let normalized = Self.normalizedEntries(entries)
        let text = normalized.joined(separator: "\n") + (normalized.isEmpty ? "" : "\n")
        let data = Data(text.utf8)

        guard !Task.isCancelled else {
            return .cancelledBeforeCommit(
                requestID: requestID,
                destinationURL: destinationURL,
                entryCount: normalized.count,
                byteCount: data.count
            )
        }

        let reservation = try MCPKeywordListReservation.acquire(for: [destinationURL])
        defer { reservation.release() }
        try reservation.validate(for: destinationURL)
        if let expectedEntries {
            let current = try currentText(at: destinationURL)
                .map { ApprovedListParser.parseString($0, csv: false) } ?? []
            guard Self.normalizedEntries(current) == Self.normalizedEntries(expectedEntries) else {
                throw KeywordListBaselineConflictError()
            }
        }
        try access.writeData(data, destinationURL)
        return .committed(KeywordListEditorSaveCommit(
            requestID: requestID,
            destinationURL: destinationURL,
            entries: normalized,
            byteCount: data.count,
            cancellationRequestedAfterCommit: Task.isCancelled
        ))
    }

    /// Persists structured-list source text without flattening its tab-indented hierarchy.
    /// The immutable commit result distinguishes cancellation before the coordinated write from
    /// cancellation observed after the destination is already durable.
    /// `expectedText` is the file text the editor loaded; when given, the save is refused with
    /// `KeywordListBaselineConflictError` if the file changed since. A missing file matches "".
    func saveText(
        _ text: String,
        to destinationURL: URL,
        expectedText: String? = nil,
        requestID: UUID
    ) throws -> KeywordListTextSaveResult {
        let data = Data(text.utf8)
        guard !Task.isCancelled else {
            return .cancelledBeforeCommit(
                requestID: requestID,
                destinationURL: destinationURL,
                byteCount: data.count
            )
        }

        let reservation = try MCPKeywordListReservation.acquire(for: [destinationURL])
        defer { reservation.release() }
        try reservation.validate(for: destinationURL)
        if let expectedText, (try currentText(at: destinationURL) ?? "") != expectedText {
            throw KeywordListBaselineConflictError()
        }
        try access.writeData(data, destinationURL)
        return .committed(KeywordListTextSaveCommit(
            requestID: requestID,
            destinationURL: destinationURL,
            text: text,
            byteCount: data.count,
            cancellationRequestedAfterCommit: Task.isCancelled
        ))
    }

    /// Appends values to an existing managed Quick List, optionally merging a user-selected file
    /// first. Imports never replace the managed list: existing entries keep their order and the
    /// file's new entries are appended, de-duplicated, like the list editor's Import from File.
    /// The read/merge/write transaction shares this actor with editor saves, preventing an editor
    /// save and a Caption-panel append from overwriting each other.
    func appendEntries(
        _ entries: [String],
        to destinationURL: URL,
        importing sourceURL: URL? = nil,
        createDestinationIfMissing: Bool = false,
        requestID: UUID
    ) throws -> QuickListMutationResult {
        guard !Task.isCancelled else {
            return .cancelledBeforeAccess(requestID: requestID)
        }
        let reservation = try MCPKeywordListReservation.acquire(for: [destinationURL])
        defer { reservation.release() }

        let importedData: Data?
        let destinationExists: Bool
        if let sourceURL {
            let didStart = access.startAccessingSecurityScopedResource(sourceURL)
            defer {
                if didStart {
                    access.stopAccessingSecurityScopedResource(sourceURL)
                }
            }
            importedData = try access.readData(sourceURL)
            guard !Task.isCancelled else {
                return .cancelledAfterRead(
                    requestID: requestID,
                    destinationURL: destinationURL,
                    byteCount: importedData?.count ?? 0
                )
            }
            destinationExists = access.itemExists(destinationURL)
        } else {
            destinationExists = access.itemExists(destinationURL)
            guard !Task.isCancelled else {
                return .cancelledAfterRead(
                    requestID: requestID,
                    destinationURL: destinationURL,
                    byteCount: 0
                )
            }
            guard destinationExists || createDestinationIfMissing else {
                return .missingDestination(
                    requestID: requestID,
                    destinationURL: destinationURL
                )
            }
            importedData = nil
        }

        var imported: [String] = []
        if let importedData, let sourceURL {
            guard importedData.count <= ApprovedListParser.maxFileSizeBytes else {
                throw ApprovedListParserError.fileTooLarge(
                    bytes: Int64(importedData.count),
                    limit: ApprovedListParser.maxFileSizeBytes
                )
            }
            imported = try ApprovedListParser.parse(
                importedData,
                csv: sourceURL.pathExtension.lowercased() == "csv"
            )
        }
        let existing: [String]
        if destinationExists {
            let existingData = try access.readData(destinationURL)
            guard !Task.isCancelled else {
                return .cancelledAfterRead(
                    requestID: requestID,
                    destinationURL: destinationURL,
                    byteCount: existingData.count
                )
            }
            existing = ApprovedListParser.parseString(
                try KeywordListsStore.decodeManagedText(existingData),
                csv: false
            )
        } else {
            existing = []
        }
        let incoming = Self.normalizedEntries(imported + entries)
        // Case-insensitive like the list editor's own import: "oslo" doesn't duplicate "Oslo".
        var seen = Set(existing.map { $0.lowercased() })
        let added = incoming.filter { seen.insert($0.lowercased()).inserted }
        let combined = existing + added

        // A merge that adds nothing leaves the managed file untouched.
        guard !added.isEmpty else {
            return .unchanged(
                requestID: requestID,
                destinationURL: destinationURL,
                entries: existing
            )
        }

        let text = combined.joined(separator: "\n") + (combined.isEmpty ? "" : "\n")
        let data = Data(text.utf8)
        guard !Task.isCancelled else {
            return .cancelledBeforeCommit(
                requestID: requestID,
                destinationURL: destinationURL,
                entryCount: combined.count,
                byteCount: data.count
            )
        }

        try reservation.validate(for: destinationURL)
        try access.writeData(data, destinationURL)
        return .committed(QuickListMutationCommit(
            requestID: requestID,
            destinationURL: destinationURL,
            entries: combined,
            addedEntries: added,
            byteCount: data.count,
            cancellationRequestedAfterCommit: Task.isCancelled
        ))
    }

    func deleteQuickList(
        at destinationURL: URL,
        requestID: UUID
    ) throws -> QuickListDeletionResult {
        guard !Task.isCancelled else {
            return .cancelledBeforeAccess(requestID: requestID)
        }
        let reservation = try MCPKeywordListReservation.acquire(for: [destinationURL])
        defer { reservation.release() }
        let exists = access.itemExists(destinationURL)
        guard !Task.isCancelled else {
            return .cancelledBeforeCommit(
                requestID: requestID,
                destinationURL: destinationURL
            )
        }
        guard exists else {
            return .missing(requestID: requestID, destinationURL: destinationURL)
        }
        try reservation.validate(for: destinationURL)
        try access.removeItem(destinationURL)
        return .removed(
            requestID: requestID,
            destinationURL: destinationURL,
            cancellationRequestedAfterCommit: Task.isCancelled
        )
    }

    private func currentText(at url: URL) throws -> String? {
        guard access.itemExists(url) else { return nil }
        return try KeywordListsStore.decodeManagedText(access.readData(url))
    }

    private static func normalizedEntries(_ entries: [String]) -> [String] {
        var seen = Set<String>()
        var ordered: [String] = []
        for entry in entries {
            let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            ordered.append(trimmed)
        }
        return ordered
    }
}
