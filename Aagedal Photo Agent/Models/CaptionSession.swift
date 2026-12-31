import Foundation
import CryptoKit

/// An immutable caption-sidecar write captured before navigation changes the metadata selection.
///
/// Capturing the complete document lets navigation publish its new focus immediately while the
/// small JSON/XMP writes run on a serial background queue. Repeating `persistAsync()` is safe and is
/// used by the durable barrier to retry a previously failed write.
nonisolated struct CaptionDraftPersistence: Sendable {
    let request: MetadataSidecarReplayRequest
    var imageURL: URL { request.imageURL }
    var folderURL: URL { request.folderURL }
    var sidecar: MetadataSidecar { request.sidecar }

    @discardableResult
    func persistAsync() async throws -> MetadataSidecar {
        let persistence = await MetadataSidecarService().replayHistoryAndMirrorXMP(request)
        guard persistence.completed else {
            if let failure = persistence.failure, failure.kind == .replayConflict {
                throw CaptionWorkspaceFlushError.replayConflict(failure.message)
            }
            throw CaptionWorkspaceFlushError.persistenceFailed(
                persistence.failure?.message ?? String(localized: "The captured Caption draft did not finish saving.")
            )
        }
        guard let installed = persistence.installedSidecar else {
            throw CaptionWorkspaceFlushError.persistenceFailed(String(localized: "The captured metadata draft has no verified save receipt."))
        }
        return installed
    }
}

nonisolated struct CaptionQueueFailure: Identifiable, Sendable, Equatable {
    enum Kind: String, Codable, Sendable { case replayConflict, transient }
    let id: UUID
    let photoURL: URL?
    let message: String
    let kind: Kind
    let generation: UInt64
    let affectedRequestCount: Int
}

nonisolated struct CaptionConflictSnapshot: Identifiable, Sendable {
    let id: UUID
    let photoURL: URL
    let failure: CaptionQueueFailure
    let requestIDs: [UUID]
    let queueGeneration: UInt64
    fileprivate let exportData: Data
    var requestCount: Int { requestIDs.count }
}

nonisolated struct CaptionConflictExportReceipt: Sendable {
    let exportURL: URL
    let sha256: String
    let requestIDs: [UUID]
    let queueGeneration: UInt64
    let reviewID: UUID
}

nonisolated struct CaptionConflictDiscardResult: Sendable {
    let discardedCount: Int
    let remainingFailure: CaptionQueueFailure?
}

nonisolated enum CaptionConflictRecoveryError: LocalizedError, Sendable {
    case obsoleteReview, reviewInProgress, unsafeExport, exportVerificationFailed
    var errorDescription: String? {
        switch self {
        case .obsoleteReview: return String(localized: "The queued requests changed. Review and export the current conflict again.")
        case .reviewInProgress: return String(localized: "Queued edits for this photo are being reviewed. Finish or cancel the review first.")
        case .unsafeExport: return String(localized: "Choose a separate recovery JSON file outside the photo metadata folder. Existing photo and sidecar files must be preserved.")
        case .exportVerificationFailed: return String(localized: "The recovery export could not be verified. All queued edits were retained. Export again before discarding.")
        }
    }
}

/// Recovery carries the technical fields separately because ordinary editorial JSON omits them.
nonisolated private struct CaptionRecoveryMetadata: Codable {
    let editorial: IPTCMetadata
    let cameraRaw: CameraRawSettings?
    let orientation: Int?
    init(_ metadata: IPTCMetadata) {
        editorial = metadata
        cameraRaw = metadata.cameraRaw
        orientation = metadata.exifOrientation
    }
}

nonisolated private struct CaptionRecoveryRequest: Encodable {
    let requestID: UUID
    let imageURL: URL
    let folderURL: URL
    let sidecar: MetadataSidecar
    let capturedMetadata: CaptionRecoveryMetadata
    let originalImageSnapshot: CaptionRecoveryMetadata?
    let baselineMetadata: CaptionRecoveryMetadata
    let baselineHistory: [MetadataHistoryEntry]
    let baselineRecordExisted: Bool
    let changes: [MetadataHistoryEntry]
    let jsonWasCommitted: Bool
    let creationEvidence: MetadataSidecarReplayCreationEvidence?
    let creationEvidenceInvalidated: Bool
    let creationMirrorCompleted: Bool
    let creationInstalledXMPData: Data?
    init(id: UUID, persistence: CaptionDraftPersistence) {
        let request = persistence.request
        requestID = id
        imageURL = request.imageURL
        folderURL = request.folderURL
        sidecar = request.sidecar
        capturedMetadata = .init(request.sidecar.metadata)
        originalImageSnapshot = request.sidecar.imageMetadataSnapshot.map(CaptionRecoveryMetadata.init)
        baselineMetadata = .init(request.baselineMetadata)
        baselineHistory = request.baselineHistory
        baselineRecordExisted = request.baselineRecordExisted
        changes = request.changes
        jsonWasCommitted = request.receipt.hasCommitted
        creationEvidence = request.creationEvidence
        creationEvidenceInvalidated = request.receipt.creationEvidenceInvalidated
        creationMirrorCompleted = request.receipt.creationMirrorCompleted
        creationInstalledXMPData = request.receipt.creationInstalledXMPData
    }
}

nonisolated private struct CaptionRecoveryDocument: Encodable {
    let formatVersion = 1
    let reviewID: UUID
    let photoURL: URL
    let queueGeneration: UInt64
    let conflictReason: String
    let requests: [CaptionRecoveryRequest]
}

nonisolated struct CaptionConflictExportAccess: Sendable {
    var writeAtomic: @Sendable (Data, URL) throws -> Void = { data, url in
        let manager = FileManager.default
        let stage = url.deletingLastPathComponent().appendingPathComponent(".caption-recovery-\(UUID().uuidString).json")
        guard manager.createFile(atPath: stage.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { try? manager.removeItem(at: stage) }
        guard try Data(contentsOf: stage) == data else { throw CaptionConflictRecoveryError.exportVerificationFailed }
        if manager.fileExists(atPath: url.path) {
            _ = try manager.replaceItemAt(url, withItemAt: stage)
        } else {
            try manager.moveItem(at: stage, to: url)
        }
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    var read: @Sendable (URL) throws -> Data = { try Data(contentsOf: $0) }
}

nonisolated struct CaptionQueueFailureDelivery: Sendable {
    var schedule: @Sendable (@escaping @MainActor @Sendable () -> Void) -> Void = { callback in
        Task { @MainActor in callback() }
    }
}

/// FIFO queue with a retained request identity and an explicit, photo-scoped recovery boundary.
nonisolated final class CaptionDraftPersistenceQueue: @unchecked Sendable {
    private struct Item: @unchecked Sendable {
        let id: UUID
        let persistence: CaptionDraftPersistence?
        let operation: @Sendable () async throws -> MetadataSidecar?
        let onSuccess: @MainActor @Sendable (UUID, MetadataSidecar) -> Void
        let onFailure: @MainActor @Sendable (String) -> Void
        let photoURL: URL?
    }
    private let queue: DispatchQueue
    private let failureDelivery: CaptionQueueFailureDelivery
    private let canonicalPhotoURL: @Sendable (URL) -> URL
    private let operationQueue = DispatchQueue(label: "com.aagedal.photo-agent.caption-injected-operation", qos: .userInitiated)
    private var isProcessing = false
    private var idleActions: [@Sendable () -> Void] = []
    private var items: [Item] = []
    private var failure: (any Error)?
    private var failureID: UUID?
    private var generation: UInt64 = 0
    private var photoGenerations: [URL: UInt64] = [:]
    private var review: CaptionConflictSnapshot?
    private let publicationLock = NSLock()
    private var publishedFailure: CaptionQueueFailure?
    private var admittedPendingCount = 0
    private var stateHandler: (@MainActor @Sendable (CaptionQueueFailure?) -> Void)?

    init(label: String = "com.aagedal.photo-agent.caption-persistence",
         failureDelivery: CaptionQueueFailureDelivery = .init(),
         canonicalPhotoURL: @escaping @Sendable (URL) -> URL = {
             $0.standardizedFileURL.resolvingSymlinksInPath()
         }) {
        queue = DispatchQueue(label: label, qos: .userInitiated)
        self.failureDelivery = failureDelivery
        self.canonicalPhotoURL = canonicalPhotoURL
    }

    func observeFailure(_ handler: @escaping @MainActor @Sendable (CaptionQueueFailure?) -> Void) {
        publicationLock.withLock { stateHandler = handler }
        queue.async { [self] in publish() }
    }

    @discardableResult
    func enqueue(_ persistence: CaptionDraftPersistence,
                 onFailure: @escaping @MainActor @Sendable (String) -> Void,
                 onSuccess: @escaping @MainActor @Sendable (UUID, MetadataSidecar) -> Void = { _, _ in }) -> UUID {
        enqueueItem(persistence: persistence, operation: { try await persistence.persistAsync() },
            onFailure: onFailure, onSuccess: onSuccess)
    }

    /// Retained-request operation injection exercises recovery without relying on filesystem faults.
    @discardableResult
    func enqueue(persistence: CaptionDraftPersistence? = nil,
                 operation: @escaping @Sendable () throws -> Void,
                 onFailure: @escaping @MainActor @Sendable (String) -> Void = { _ in }) -> UUID {
        enqueueItem(persistence: persistence, operation: { [operationQueue] in
            try await withCheckedThrowingContinuation { continuation in
                operationQueue.async { continuation.resume(with: Result { try operation(); return nil }) }
            }
        }, onFailure: onFailure, onSuccess: { _, _ in })
    }

    /// Async operation injection also verifies that a suspended write retains FIFO ownership.
    @discardableResult
    func enqueueAsync(operation: @escaping @Sendable () async throws -> Void,
                      onFailure: @escaping @MainActor @Sendable (String) -> Void = { _ in }) -> UUID {
        enqueueItem(persistence: nil, operation: { try await operation(); return nil },
                    onFailure: onFailure, onSuccess: { _, _ in })
    }

    private func enqueueItem(persistence: CaptionDraftPersistence?,
                 operation: @escaping @Sendable () async throws -> MetadataSidecar?,
                 onFailure: @escaping @MainActor @Sendable (String) -> Void,
                 onSuccess: @escaping @MainActor @Sendable (UUID, MetadataSidecar) -> Void) -> UUID {
        let id = UUID()
        publicationLock.withLock { admittedPendingCount += 1 }
        queue.async { [self] in
            // Provider-backed identity lookup may block. Admission returns immediately; keep
            // lookup in FIFO order with recovery commands on the retained background queue.
            let item = Item(id: id, persistence: persistence, operation: operation,
                onSuccess: onSuccess, onFailure: onFailure,
                photoURL: persistence.map { canonicalPhotoURL($0.imageURL) })
            // Normal admission is frozen before editor capture by the coordinator. A previously
            // captured request arriving late must still be retained; it invalidates the export set.
            items.append(item)
            generation &+= 1
            if let photo = item.photoURL { photoGenerations[photo, default: 0] &+= 1 }
            process(retryingFailure: false)
            publish()
        }
        return id
    }

    /// Cancellation abandons the caller's transition, never an admitted durable write. Awaiting
    /// completion keeps retries/recovery serialized; the cancelled caller then receives cancellation.
    func drainAsync() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            queue.async { [self] in
                whenIdle { [self] in beginDrain { continuation.resume(with: $0) } }
            }
        }
        try Task.checkCancellation()
    }

    private func beginDrain(_ completion: @escaping @Sendable (Result<Void, any Error>) -> Void) {
        guard review == nil else { completion(.failure(CaptionConflictRecoveryError.reviewInProgress)); return }
        process(retryingFailure: true)
        completeAfterProcessing { [self] in completion(failure.map(Result.failure) ?? .success(())) }
    }

    /// Waits for the current admitted work to settle without blocking its caller's actor.
    /// Unlike `hasPendingWork`, this is an ordered queue observation, including a failed head.
    func pendingCountWhenIdle() async -> Int {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                whenIdle { [self] in continuation.resume(returning: items.count) }
            }
        }
    }
    /// Includes work admitted before its queue block starts and the in-flight head, without waiting for I/O.
    var hasPendingWork: Bool { publicationLock.withLock { admittedPendingCount > 0 } }
    var currentFailure: CaptionQueueFailure? { publicationLock.withLock { publishedFailure } }

    func beginReview(_ expected: CaptionQueueFailure) async throws -> CaptionConflictSnapshot {
        try await perform { [self] in
            guard review == nil, failureID == expected.id,
                  let current = failureRecord(), current.kind == .replayConflict,
                  let photo = current.photoURL else { throw CaptionConflictRecoveryError.obsoleteReview }
            let affected = items.filter { $0.photoURL == photo }
            let recoveryRequests: [CaptionRecoveryRequest] = affected.compactMap { item in
                guard let persistence = item.persistence else { return nil }
                return CaptionRecoveryRequest(id: item.id, persistence: persistence)
            }
            guard recoveryRequests.count == affected.count else { throw CaptionConflictRecoveryError.obsoleteReview }
            let id = UUID()
            let revision = photoGenerations[photo, default: 0]
            let document = CaptionRecoveryDocument(reviewID: id, photoURL: photo,
                queueGeneration: revision, conflictReason: current.message,
                requests: recoveryRequests)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .secondsSince1970
            let snapshot = CaptionConflictSnapshot(id: id, photoURL: photo, failure: current,
                requestIDs: affected.map(\.id), queueGeneration: revision, exportData: try encoder.encode(document))
            review = snapshot
            return snapshot
        }
    }

    func endReview(_ snapshot: CaptionConflictSnapshot) async {
        _ = try? await perform { [self] in
            if review?.id == snapshot.id { review = nil }
        }
    }

    func exportConflict(_ snapshot: CaptionConflictSnapshot, to url: URL,
                        access: CaptionConflictExportAccess = .init()) async throws -> CaptionConflictExportReceipt {
        try await perform { [self] in
            try validate(snapshot)
            try validateExportDestination(url)
            try access.writeAtomic(snapshot.exportData, url)
            let installed = try access.read(url)
            guard installed == snapshot.exportData else { throw CaptionConflictRecoveryError.exportVerificationFailed }
            return CaptionConflictExportReceipt(exportURL: url, sha256: Self.hash(installed),
                requestIDs: snapshot.requestIDs, queueGeneration: snapshot.queueGeneration, reviewID: snapshot.id)
        }
    }

    func discardExported(_ snapshot: CaptionConflictSnapshot,
                         receipt: CaptionConflictExportReceipt? = nil) async throws -> CaptionConflictDiscardResult {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                whenIdle { [self] in
                    do {
                        try validate(snapshot)
                        if let receipt {
                            guard receipt.reviewID == snapshot.id, receipt.requestIDs == snapshot.requestIDs,
                                  receipt.queueGeneration == snapshot.queueGeneration else { throw CaptionConflictRecoveryError.obsoleteReview }
                            try validateExportDestination(receipt.exportURL)
                            let exported = try Data(contentsOf: receipt.exportURL)
                            guard Self.hash(exported) == receipt.sha256, exported == snapshot.exportData else {
                                throw CaptionConflictRecoveryError.exportVerificationFailed
                            }
                        }
                        let ids = Set(snapshot.requestIDs)
                        items.removeAll { ids.contains($0.id) }
                        publicationLock.withLock { admittedPendingCount -= ids.count }
                        generation &+= 1
                        photoGenerations[snapshot.photoURL, default: 0] &+= 1
                        failure = nil
                        failureID = nil
                        review = nil
                        publish()
                        process(retryingFailure: false)
                        completeAfterProcessing { [self] in
                            continuation.resume(returning: CaptionConflictDiscardResult(
                                discardedCount: ids.count, remainingFailure: failureRecord()))
                        }
                    } catch { continuation.resume(throwing: error) }
                }
            }
        }
    }

    private func validate(_ snapshot: CaptionConflictSnapshot) throws {
        guard review?.id == snapshot.id, failureID == snapshot.failure.id,
              photoGenerations[snapshot.photoURL, default: 0] == snapshot.queueGeneration,
              items.filter({ $0.photoURL == snapshot.photoURL }).map(\.id) == snapshot.requestIDs else {
            throw CaptionConflictRecoveryError.obsoleteReview
        }
    }

    private func validateExportDestination(_ url: URL) throws {
        guard url.isFileURL, url.pathExtension.lowercased() == "json" else { throw CaptionConflictRecoveryError.unsafeExport }
        // Walk the spelling the caller selected. On macOS, standardizedFileURL can rewrite
        // a physical /private/var path to the logical /var symlink before this safety check.
        // Raw traversal both accepts physical paths and still observes actual linked components.
        var cursor = url
        while cursor.path != "/" {
            if cursor.lastPathComponent.lowercased() == MetadataSidecarService.sidecarDirectoryName { throw CaptionConflictRecoveryError.unsafeExport }
            if let attributes = try? FileManager.default.attributesOfItem(atPath: cursor.path),
               attributes[.type] as? FileAttributeType == .typeSymbolicLink { throw CaptionConflictRecoveryError.unsafeExport }
            cursor.deleteLastPathComponent()
        }
        let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
        guard !canonical.pathComponents.contains(where: {
            $0.lowercased() == MetadataSidecarService.sidecarDirectoryName
        }) else { throw CaptionConflictRecoveryError.unsafeExport }
        for item in items {
            guard let persistence = item.persistence else { continue }
            let image = persistence.imageURL.standardizedFileURL.resolvingSymlinksInPath()
            let xmp = XMPSidecarService().sidecarURL(for: persistence.imageURL).standardizedFileURL.resolvingSymlinksInPath()
            guard canonical != image, canonical != item.photoURL, canonical != xmp else { throw CaptionConflictRecoveryError.unsafeExport }
        }
        if let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
           attributes[.type] as? FileAttributeType != .typeRegular { throw CaptionConflictRecoveryError.unsafeExport }
    }

    private static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    private func perform<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in whenIdle { continuation.resume(with: Result { try body() }) } }
        }
    }

    private func failureRecord() -> CaptionQueueFailure? {
        guard let failure, let first = items.first, failureID == first.id else { return nil }
        let kind: CaptionQueueFailure.Kind
        if let typed = failure as? CaptionWorkspaceFlushError, case .replayConflict = typed { kind = .replayConflict }
        else { kind = .transient }
        return .init(id: first.id, photoURL: first.photoURL, message: failure.localizedDescription,
            kind: kind, generation: generation,
            affectedRequestCount: first.photoURL.map { photo in items.filter { $0.photoURL == photo }.count } ?? 1)
    }

    private func publish() {
        let state = failureRecord()
        let handler = publicationLock.withLock { publishedFailure = state; return stateHandler }
        failureDelivery.schedule { @MainActor [weak self] in
            guard let self, self.currentFailure == state else { return }
            handler?(state)
        }
    }

    /// State and recovery stay on the serial queue, but no queue thread waits on async I/O.
    private func whenIdle(_ action: @escaping @Sendable () -> Void) {
        dispatchPrecondition(condition: .onQueue(queue))
        if isProcessing { idleActions.append(action) }
        else { action() }
    }

    /// A barrier's result belongs ahead of later barriers/recovery commands, even when its
    /// retry suspends. Later commands must not change the result of this durability attempt.
    private func completeAfterProcessing(_ action: @escaping @Sendable () -> Void) {
        if isProcessing { idleActions.insert(action, at: 0) }
        else { action() }
    }

    private func finishIdleActions() {
        while !isProcessing, !idleActions.isEmpty {
            idleActions.removeFirst()()
        }
    }

    private func process(retryingFailure: Bool) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !isProcessing, review == nil else { return }
        if retryingFailure { failure = nil; failureID = nil }
        else if failure != nil { return }
        guard let item = items.first else { publish(); return }
        isProcessing = true
        // This independent task owns the admitted request. Cancelling a navigation/termination
        // waiter cannot interrupt a transaction between JSON and XMP or lose its replay receipt.
        Task.detached(priority: .userInitiated) { [self] in
            let result: Result<MetadataSidecar?, any Error>
            do { result = .success(try await item.operation()) }
            catch { result = .failure(error) }
            queue.async { [self] in
                isProcessing = false
                switch result {
                case .success(let installed):
                    items.removeFirst()
                    publicationLock.withLock { admittedPendingCount -= 1 }
                    generation &+= 1
                    if let photo = item.photoURL { photoGenerations[photo, default: 0] &+= 1 }
                    if let installed {
                        failureDelivery.schedule { @MainActor in item.onSuccess(item.id, installed) }
                    }
                    process(retryingFailure: false)
                case .failure(let error):
                    failure = error
                    failureID = item.id
                    generation &+= 1
                    publish()
                    let state = failureRecord()
                    failureDelivery.schedule { @MainActor [weak self] in
                        guard self?.currentFailure == state else { return }
                        item.onFailure(error.localizedDescription)
                    }
                }
                finishIdleActions()
            }
        }
    }

}

/// Readiness shown by the Caption Workspace for one image.
nonisolated enum CaptionReadiness: String, Codable, Sendable {
    case ready
    case warnings
    case blocked
}

/// Every operation that must first commit buffered editor text.
nonisolated enum CaptionSessionAction: Sendable, Equatable {
    case navigate
    case changeSelection
    case copyPrevious
    case codeReplacement
    case applyTemplate
    case write
    case send
    case workspaceExit
}

/// Identifies one asynchronous load of the currently focused image.
///
/// Consumers must call ``CaptionSession/accepts(load:)`` before publishing a result. Navigation,
/// selection changes, and an explicit reload all invalidate older tokens, preventing a slow load
/// for the previous image from replacing the current draft.
nonisolated struct CaptionLoadToken: Hashable, Sendable {
    let imageURL: URL
    fileprivate let generation: UUID
}

/// Owns the navigation and transient editing state for the Caption Workspace.
///
/// Metadata persistence remains in `MetadataViewModel`. This type deliberately coordinates only
/// ordered images, focus/selection, dirty state, validation readiness, and transition barriers so
/// the workspace cannot grow a second metadata save implementation.
@MainActor
@Observable
final class CaptionSession {
    private(set) var orderedImageURLs: [URL]
    private(set) var currentIndex: Int?
    private(set) var selectedURLs: Set<URL>
    private(set) var dirtyURLs: Set<URL> = []
    private(set) var readinessByURL: [URL: CaptionReadiness] = [:]
    private(set) var isTransitioning = false

    @ObservationIgnored private var loadGeneration = UUID()
    @ObservationIgnored private var previewGeneration = UUID()

    var currentURL: URL? {
        guard let currentIndex, orderedImageURLs.indices.contains(currentIndex) else { return nil }
        return orderedImageURLs[currentIndex]
    }

    var position: Int? {
        currentIndex.map { $0 + 1 }
    }

    var count: Int { orderedImageURLs.count }
    var canGoPrevious: Bool { (currentIndex ?? 0) > 0 }
    var previousURL: URL? {
        guard let currentIndex, currentIndex > 0 else { return nil }
        return orderedImageURLs[currentIndex - 1]
    }
    var canGoNext: Bool {
        guard let currentIndex else { return false }
        return currentIndex + 1 < orderedImageURLs.count
    }
    var isCurrentDirty: Bool { currentURL.map(dirtyURLs.contains) ?? false }
    var currentReadiness: CaptionReadiness? { currentURL.flatMap { readinessByURL[$0] } }

    init(imageURLs: [URL], currentURL: URL? = nil, selectedURLs: Set<URL> = []) {
        let ordered = Self.uniqueStandardizedURLs(imageURLs)
        self.orderedImageURLs = ordered

        let initialIndex: Int?
        if let currentURL,
           let index = ordered.firstIndex(of: currentURL.standardizedFileURL) {
            initialIndex = index
        } else {
            initialIndex = ordered.isEmpty ? nil : 0
        }
        self.currentIndex = initialIndex

        let available = Set(ordered)
        let normalizedSelection = Set(selectedURLs.map(\.standardizedFileURL))
            .intersection(available)
        if normalizedSelection.isEmpty, let focused = initialIndex.map({ ordered[$0] }) {
            self.selectedURLs = [focused]
        } else {
            self.selectedURLs = normalizedSelection
        }
    }

    /// Reconciles the session after the browser's visible/sorted image list changes.
    /// The same focused URL is retained when possible; otherwise the nearest surviving position is
    /// used. State for images no longer in the session is discarded.
    func replaceImages(_ imageURLs: [URL]) {
        let oldURL = currentURL
        let oldIndex = currentIndex ?? 0
        let ordered = Self.uniqueStandardizedURLs(imageURLs)
        orderedImageURLs = ordered

        if let oldURL, let retainedIndex = ordered.firstIndex(of: oldURL) {
            currentIndex = retainedIndex
        } else if ordered.isEmpty {
            currentIndex = nil
        } else {
            currentIndex = min(oldIndex, ordered.count - 1)
        }

        let available = Set(ordered)
        selectedURLs.formIntersection(available)
        dirtyURLs.formIntersection(available)
        readinessByURL = readinessByURL.filter { available.contains($0.key) }
        if selectedURLs.isEmpty, let currentURL {
            selectedURLs = [currentURL]
        }
        invalidateLoads()
        if currentURL != oldURL { previewGeneration = UUID() }
    }

    func markCurrentDirty() {
        guard let currentURL else { return }
        dirtyURLs.insert(currentURL)
    }

    func markCommitted(_ imageURL: URL? = nil) {
        guard let url = (imageURL ?? currentURL)?.standardizedFileURL else { return }
        dirtyURLs.remove(url)
    }

    func setReadiness(_ readiness: CaptionReadiness?, for imageURL: URL) {
        let url = imageURL.standardizedFileURL
        guard orderedImageURLs.contains(url) else { return }
        readinessByURL[url] = readiness
    }

    /// Starts a load for the currently focused image.
    func beginLoad() -> CaptionLoadToken? {
        guard let currentURL else { return nil }
        return CaptionLoadToken(imageURL: currentURL, generation: loadGeneration)
    }

    /// Returns true only while `load` still belongs to the focused image and latest generation.
    func accepts(load: CaptionLoadToken) -> Bool {
        load.generation == loadGeneration && load.imageURL == currentURL
    }

    func invalidateLoads() {
        loadGeneration = UUID()
    }

    /// Starts the preview/face load for the focused image. Unlike ``beginLoad()``, this token is
    /// only invalidated when focus moves to another image: an in-place action (Write, Apply
    /// Template, Copy Previous, code replacement) re-invalidates editor loads but must not strand
    /// the preview of the photo still on screen, whose `.task(id:)` would never rerun.
    func beginPreviewLoad() -> CaptionLoadToken? {
        guard let currentURL else { return nil }
        return CaptionLoadToken(imageURL: currentURL, generation: previewGeneration)
    }

    func acceptsPreview(load: CaptionLoadToken) -> Bool {
        load.generation == previewGeneration && load.imageURL == currentURL
    }

    /// Flushes buffered editor state before an action that does not itself change focus.
    /// A thrown flush error prevents the caller from proceeding.
    func prepare(
        for action: CaptionSessionAction,
        flush: @MainActor () async throws -> Void
    ) async throws {
        guard !isTransitioning else { throw CaptionSessionError.transitionInProgress }
        isTransitioning = true
        defer { isTransitioning = false }
        try await flush()
        if action == .copyPrevious || action == .codeReplacement || action == .applyTemplate || action == .write || action == .send {
            invalidateLoads()
        }
    }

    @discardableResult
    func goPrevious(flush: @MainActor () async throws -> Void) async throws -> Bool {
        guard let currentIndex, currentIndex > 0 else { return false }
        return try await focus(index: currentIndex - 1, flush: flush)
    }

    @discardableResult
    func goNext(flush: @MainActor () async throws -> Void) async throws -> Bool {
        guard let currentIndex, currentIndex + 1 < orderedImageURLs.count else { return false }
        return try await focus(index: currentIndex + 1, flush: flush)
    }

    /// Changes the selected set and focused image only after buffered text commits successfully.
    @discardableResult
    func select(
        _ urls: Set<URL>,
        focusedURL: URL? = nil,
        flush: @MainActor () async throws -> Void
    ) async throws -> Bool {
        let available = Set(orderedImageURLs)
        var selection = Set(urls.map(\.standardizedFileURL)).intersection(available)
        let requestedFocus = focusedURL?.standardizedFileURL
        let targetURL = requestedFocus.flatMap { available.contains($0) ? $0 : nil }
            ?? orderedImageURLs.first(where: selection.contains)
            ?? currentURL
        guard let targetURL, let index = orderedImageURLs.firstIndex(of: targetURL) else {
            return false
        }
        if selection.isEmpty { selection = [targetURL] }

        guard selection != selectedURLs || index != currentIndex else { return false }
        try await transition(flush: flush) {
            selectedURLs = selection
            currentIndex = index
        }
        return true
    }

    @discardableResult
    private func focus(
        index: Int,
        flush: @MainActor () async throws -> Void
    ) async throws -> Bool {
        guard orderedImageURLs.indices.contains(index), index != currentIndex else { return false }
        try await transition(flush: flush) {
            currentIndex = index
            selectedURLs = [orderedImageURLs[index]]
        }
        return true
    }

    private func transition(
        flush: @MainActor () async throws -> Void,
        mutation: () -> Void
    ) async throws {
        guard !isTransitioning else { throw CaptionSessionError.transitionInProgress }
        isTransitioning = true
        defer { isTransitioning = false }
        try await flush()
        let previousURL = currentURL
        mutation()
        invalidateLoads()
        if currentURL != previousURL { previewGeneration = UUID() }
    }

    private static func uniqueStandardizedURLs(_ urls: [URL]) -> [URL] {
        var seen: Set<URL> = []
        return urls.compactMap { candidate in
            let url = candidate.standardizedFileURL
            return seen.insert(url).inserted ? url : nil
        }
    }
}

nonisolated enum CaptionSessionError: LocalizedError, Equatable, Sendable {
    case transitionInProgress

    var errorDescription: String? {
        switch self {
        case .transitionInProgress:
            return String(localized: "Another caption action is already committing edits.")
        }
    }
}

/// The single flush registration used while the Caption Workspace is visible.
///
/// The metadata panel owns AppKit's buffered text editor state, while workspace navigation and
/// the parent `ContentView` own transitions. Registering the panel's flush closure here lets both
/// callers cross the same persistence barrier without duplicating metadata save logic.
@MainActor
@Observable
final class CaptionWorkspaceFlushCoordinator {
    static let shared = CaptionWorkspaceFlushCoordinator()

    private(set) var failure: CaptionQueueFailure?
    private(set) var activeConflictReview: CaptionConflictSnapshot?
    private var pendingReviewPhoto: URL?
    private var transitionOwner: UUID?

    var isTransitioning: Bool { transitionOwner != nil }

    /// Reserve before scheduling a task so rapid commands cannot admit overlapping transitions.
    func reserveTransition() throws -> UUID {
        guard transitionOwner == nil else { throw CaptionSessionError.transitionInProgress }
        let token = UUID()
        transitionOwner = token
        return token
    }

    /// Async preparation for callers that must continue in their own throwing workflow.
    /// Keep editor/command admission frozen until durability and target validation finish.
    func prepareForTransition(
        hasLiveEditor: Bool,
        isCurrent: @MainActor () -> Bool
    ) async throws {
        let token = try reserveTransition()
        defer { if transitionOwner == token { transitionOwner = nil } }
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
        // A workspace transition must not lose another mounted editor's buffers (two Review
        // panes, Review + Caption), so every registered owner is captured, not just the latest.
        if hasLiveEditor, hasRegisteredHandler { try await flushAllAsync() }
        else if hasLiveEditor { try await flushAsync() }
        else if hasPendingPersistence { try await flushQueuedPersistenceAsync() }
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
    }

    func performReservedTransition(
        _ token: UUID,
        flush: @MainActor () async throws -> Void,
        operation: @MainActor () -> Void
    ) async throws {
        guard transitionOwner == token else { throw CaptionSessionError.transitionInProgress }
        defer { if transitionOwner == token { transitionOwner = nil } }
        try Task.checkCancellation()
        try await flush()
        try Task.checkCancellation()
        // The action runs in this actor turn; release admission for its nested authorized calls.
        transitionOwner = nil
        operation()
    }
    /// One mounted editor's flush surface. Several can be mounted at once (Caption, one Review
    /// per pane/window); each keeps its own handlers so no registration replaces another's.
    private struct Registration {
        let owner: UUID
        let currentImageURL: () -> URL?
        let compositionState: () -> CodeReplacementCompositionState
        let capturePersistence: () throws -> CaptionDraftPersistence?
        let persistenceFailure: @MainActor @Sendable (String) -> Void
        let handler: () throws -> Void
    }

    /// Registration order; the most recent registration is the "current" editor that
    /// Caption-specific calls (`enqueueFlush`, `editorCompositionState`) address.
    @ObservationIgnored private var registrations: [Registration] = []
    private var registeredOwners: [UUID] = []
    private let persistenceQueue: CaptionDraftPersistenceQueue
    private let variableLifecycle: VariableDraftLifecycleCoordinator

    private var current: Registration? { registrations.last }
    var hasRegisteredHandler: Bool { !registeredOwners.isEmpty }
    var hasPendingPersistence: Bool { persistenceQueue.hasPendingWork || variableLifecycle.hasPendingWork }
    var currentQueueFailure: CaptionQueueFailure? { persistenceQueue.currentFailure }

    init(persistenceQueue: CaptionDraftPersistenceQueue = CaptionDraftPersistenceQueue(),
         variableLifecycle: VariableDraftLifecycleCoordinator = .shared) {
        self.persistenceQueue = persistenceQueue
        self.variableLifecycle = variableLifecycle
        persistenceQueue.observeFailure { [weak self] in self?.failure = $0 }
    }

    func isReviewing(_ imageURL: URL) -> Bool {
        guard pendingReviewPhoto != nil || activeConflictReview != nil else { return false }
        let photo = imageURL.standardizedFileURL.resolvingSymlinksInPath()
        return pendingReviewPhoto == photo || activeConflictReview?.photoURL == photo
    }

    func beginConflictReview(_ failure: CaptionQueueFailure) async throws -> CaptionConflictSnapshot {
        pendingReviewPhoto = failure.photoURL
        defer { pendingReviewPhoto = nil }
        let snapshot = try await persistenceQueue.beginReview(failure)
        activeConflictReview = snapshot
        return snapshot
    }

    func endConflictReview(_ snapshot: CaptionConflictSnapshot) async {
        await persistenceQueue.endReview(snapshot)
        if activeConflictReview?.id == snapshot.id { activeConflictReview = nil }
    }

    func exportConflict(_ snapshot: CaptionConflictSnapshot, to url: URL) async throws -> CaptionConflictExportReceipt {
        try await persistenceQueue.exportConflict(snapshot, to: url)
    }

    func discardExportedConflict(_ snapshot: CaptionConflictSnapshot,
                                 receipt: CaptionConflictExportReceipt? = nil) async throws -> CaptionConflictDiscardResult {
        let result = try await persistenceQueue.discardExported(snapshot, receipt: receipt)
        if activeConflictReview?.id == snapshot.id { activeConflictReview = nil }
        failure = result.remainingFailure
        return result
    }

    func retryQueuedPersistence() async throws {
        try await persistenceQueue.drainAsync()
        failure = persistenceQueue.currentFailure
    }

    /// Admit an already captured Review/editor request into the shared durable FIFO. Admission
    /// occurs before optimistic editor state advances; the exact photo is frozen during recovery.
    @discardableResult
    func enqueueCapturedDraft(_ persistence: CaptionDraftPersistence,
        onFailure: @escaping @MainActor @Sendable (String) -> Void = { _ in },
        onSuccess: @escaping @MainActor @Sendable (UUID, MetadataSidecar) -> Void = { _, _ in }
    ) throws -> UUID {
        guard !isReviewing(persistence.imageURL) else { throw CaptionConflictRecoveryError.reviewInProgress }
        return persistenceQueue.enqueue(persistence, onFailure: onFailure, onSuccess: onSuccess)
    }

    func register(
        owner: UUID,
        currentImageURL: @escaping () -> URL? = { nil },
        compositionState: @escaping () -> CodeReplacementCompositionState = { .committed },
        capturePersistence: @escaping () throws -> CaptionDraftPersistence? = { nil },
        persistenceFailure: @escaping @MainActor @Sendable (String) -> Void = { _ in },
        handler: @escaping () throws -> Void
    ) {
        registrations.removeAll { $0.owner == owner }
        registrations.append(Registration(owner: owner, currentImageURL: currentImageURL,
            compositionState: compositionState, capturePersistence: capturePersistence,
            persistenceFailure: persistenceFailure, handler: handler))
        registeredOwners = registrations.map(\.owner)
    }

    /// Removes only this owner's handlers; other mounted editors stay registered.
    func unregister(owner: UUID) {
        registrations.removeAll { $0.owner == owner }
        registeredOwners = registrations.map(\.owner)
    }

    /// Async durable barrier for transitions that can suspend while JSON/XMP is verified.
    func flushAsync() async throws {
        try requireVariableDraftsPersisted()
        try enqueueFlush()
        try await persistenceQueue.drainAsync()
    }

    /// Owner-addressed `flushAsync`: Caption flushes its own editor, never another pane's Review.
    func flushAsync(owner: UUID) async throws {
        try requireVariableDraftsPersisted()
        try enqueueFlush(owner: owner)
        try await persistenceQueue.drainAsync()
    }

    /// Like `flushAsync`, but captures every registered editor (quit and workspace transitions).
    func flushAllAsync() async throws {
        try requireVariableDraftsPersisted()
        try enqueueFlushAll()
        try await persistenceQueue.drainAsync()
    }

    /// Cross every mounted buffered editor barrier, or drain retained drafts after they unmount.
    func flushForTransitionAsync() async throws {
        if hasRegisteredHandler { try await flushAllAsync() }
        else { try await flushQueuedPersistenceAsync() }
    }

    /// Drain already captured work when no editor handler is mounted (for example, after leaving Review).
    func flushQueuedPersistenceAsync() async throws {
        try requireVariableDraftsPersisted()
        try await persistenceQueue.drainAsync()
    }

    /// Navigation flush: commits AppKit's buffered text and snapshots persistence without waiting
    /// for sidecar disk I/O. A capture failure still prevents navigation. Returns whether a draft
    /// was captured (false when the editor had nothing new to save).
    @discardableResult
    func enqueueFlush() throws -> Bool {
        guard let current else { throw CaptionWorkspaceFlushError.handlerUnavailable }
        return try enqueueFlush(current)
    }

    /// Captures one specific editor. Caption uses this for its own blur, navigation and actions
    /// so it can never capture (or be blocked by) a Review pane registered after it.
    @discardableResult
    func enqueueFlush(owner: UUID) throws -> Bool {
        guard let registration = registrations.last(where: { $0.owner == owner }) else {
            throw CaptionWorkspaceFlushError.handlerUnavailable
        }
        return try enqueueFlush(registration)
    }

    /// Captures every registered editor in registration order. One editor's refusal (an active
    /// input-method composition, a review in progress) does not stop the others from being
    /// captured; the failures are reported together afterwards. Returns whether any draft was
    /// captured.
    @discardableResult
    func enqueueFlushAll() throws -> Bool {
        guard !registrations.isEmpty else { throw CaptionWorkspaceFlushError.handlerUnavailable }
        var captured = false
        var failures: [any Error] = []
        for registration in registrations {
            do { if try enqueueFlush(registration) { captured = true } }
            catch { failures.append(error) }
        }
        try Self.throwCombined(failures)
        return captured
    }

    /// Captures the given owners' editors that are still registered, continuing past failures.
    /// Returns the owners that were captured (termination retries skip them).
    fileprivate func enqueueFlush(owners: [UUID]) -> (captured: [UUID], failures: [any Error]) {
        var captured: [UUID] = []
        var failures: [any Error] = []
        for registration in registrations where owners.contains(registration.owner) {
            do {
                _ = try enqueueFlush(registration)
                captured.append(registration.owner)
            } catch { failures.append(error) }
        }
        return (captured, failures)
    }

    /// A single failure keeps its exact error; several are combined into one message.
    fileprivate static func throwCombined(_ failures: [any Error]) throws {
        guard let first = failures.first else { return }
        guard failures.count > 1 else { throw first }
        throw CaptionWorkspaceFlushError.persistenceFailed(
            failures.map(\.localizedDescription).joined(separator: "\n"))
    }

    fileprivate var registeredOwnerIDs: [UUID] { registrations.map(\.owner) }

    private func enqueueFlush(_ registration: Registration) throws -> Bool {
        if let photo = registration.currentImageURL(), isReviewing(photo) {
            throw CaptionConflictRecoveryError.reviewInProgress
        }
        try registration.handler()
        if let persistence = try registration.capturePersistence() {
            persistenceQueue.enqueue(persistence, onFailure: registration.persistenceFailure)
            return true
        }
        return false
    }

    func editorCompositionState() throws -> CodeReplacementCompositionState {
        guard let current else { throw CaptionWorkspaceFlushError.handlerUnavailable }
        return current.compositionState()
    }

    func editorCompositionState(owner: UUID) throws -> CodeReplacementCompositionState {
        guard let registration = registrations.last(where: { $0.owner == owner }) else {
            throw CaptionWorkspaceFlushError.handlerUnavailable
        }
        return registration.compositionState()
    }

    fileprivate func requireVariableDraftsPersisted() throws {
        try variableLifecycle.requirePersisted()
    }

    /// Termination drains first and checks variable drafts separately afterwards, so a retained
    /// variable draft cannot keep already captured caption drafts from being written.
    fileprivate func drainQueuedPersistenceForTermination() async throws {
        try await persistenceQueue.drainAsync()
    }
}

/// One application-termination attempt captures the live editor at most once. If persistence
/// fails, retry drains the retained FIFO item without appending a duplicate draft behind it.
@MainActor
final class CaptionWorkspaceTerminationFlushOperation {
    private let coordinator: CaptionWorkspaceFlushCoordinator
    /// Owners whose live editor was already captured by this termination attempt; a retry
    /// drains their retained FIFO items without appending duplicates.
    private var capturedOwners: Set<UUID> = []

    init(coordinator: CaptionWorkspaceFlushCoordinator = .shared) {
        self.coordinator = coordinator
    }

    func flush() async throws {
        // Every mounted editor (Caption and each Review pane) is captured, not only the latest,
        // and the FIFO is drained, before anything can fail the stage: a retained variable draft
        // or one editor's refusal must not stop the others' edits from becoming durable (Quit
        // Without Saving on this stage would otherwise drop them). Failures are reported together.
        var failures: [any Error] = []
        let pending = coordinator.registeredOwnerIDs.filter { !capturedOwners.contains($0) }
        let result = coordinator.enqueueFlush(owners: pending)
        capturedOwners.formUnion(result.captured)
        failures.append(contentsOf: result.failures)
        do { try await coordinator.drainQueuedPersistenceForTermination() }
        catch { failures.append(error) }
        do { try coordinator.requireVariableDraftsPersisted() }
        catch { failures.append(error) }
        try CaptionWorkspaceFlushCoordinator.throwCombined(failures)
    }
}

nonisolated enum CaptionWorkspaceFlushError: LocalizedError, Equatable, Sendable {
    case handlerUnavailable
    case sidecarUnavailable
    case persistenceFailed(String)
    case replayConflict(String)

    var errorDescription: String? {
        switch self {
        case .handlerUnavailable:
            return String(localized: "The caption editor is not ready to commit changes.")
        case .sidecarUnavailable:
            return String(localized: "The current folder is unavailable, so caption changes could not be saved.")
        case let .persistenceFailed(message), let .replayConflict(message):
            return message
        }
    }
}

/// Maps the shared validation report to the compact status used by Caption Workspace.
nonisolated enum CaptionReadinessResolver {
    static func readiness(for report: MetadataValidationReport) -> CaptionReadiness {
        if report.blockerCount > 0 { return .blocked }
        if report.warningCount > 0 { return .warnings }
        return .ready
    }
}


/// Capture only complete editorial snapshots; technical fields retain their existing carriers.
nonisolated enum MetadataReviewDraftCapture {
    @MetadataSidecarFilesystemActor
    static func loadBaseline(for imageURL: URL, in folderURL: URL) async throws -> MetadataSidecar? {
        try Task.checkCancellation()
        return try await MetadataIOCoordinator.shared.withLock(MetadataIOKey.key(for: imageURL)) { @MetadataSidecarFilesystemActor in
            try MetadataSidecarService().loadOwnedSidecarForMutation(for: imageURL, in: folderURL)
        }
    }

    static func capture(previous: IPTCMetadata, edited: IPTCMetadata, baselineSidecar: MetadataSidecar?,
                        imageURL: URL, folderURL: URL, timestamp: Date = Date(),
                        creationEvidence: MetadataSidecarReplayCreationEvidence? = nil) throws -> CaptionDraftPersistence? {
        if let baselineSidecar {
            guard baselineSidecar.sourceFile == imageURL.lastPathComponent,
                  try editorialBytes(baselineSidecar.metadata) == editorialBytes(previous) else {
                throw CaptionWorkspaceFlushError.persistenceFailed(
                    String(localized: "The Metadata Review baseline changed. The visible edit was retained; reload the saved metadata before capturing it again."))
            }
        }
        guard try editorialBytes(previous) != editorialBytes(edited) else { return nil }
        if baselineSidecar == nil, creationEvidence == nil {
            throw CaptionWorkspaceFlushError.persistenceFailed(String(localized: "The first Metadata Review draft requires a verified photo and XMP baseline."))
        }
        let changes = MetadataHistoryEntry.changes(from: previous, to: edited, timestamp: timestamp)
        guard !changes.isEmpty else {
            throw CaptionWorkspaceFlushError.persistenceFailed(String(localized: "This Metadata Review change cannot be represented as an editorial draft."))
        }
        let baselineHistory = baselineSidecar?.history ?? []
        var history = baselineHistory + changes
        history.trimToHistoryLimit()
        let sidecar = MetadataSidecar(sourceFile: imageURL.lastPathComponent, lastModified: timestamp,
            pendingChanges: true, metadata: edited,
            imageMetadataSnapshot: baselineSidecar == nil ? previous : baselineSidecar?.imageMetadataSnapshot,
            history: history, orientationDraft: baselineSidecar?.orientationDraft)
        return CaptionDraftPersistence(request: .init(sidecar: sidecar,
            baselineMetadata: previous, baselineHistory: baselineHistory,
            baselineRecordExisted: baselineSidecar != nil, changes: changes,
            imageURL: imageURL, folderURL: folderURL, creationEvidence: creationEvidence))
    }

    private static func editorialBytes(_ metadata: IPTCMetadata) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(metadata)
    }
}

/// The Caption workspace's photo-only view of the browser's visible items, built once per
/// browser change so rendering (which happens on every keystroke) never refilters the folder.
struct CaptionPhotoList {
    let images: [ImageFile]
    let urls: [URL]
    private let indexByStandardizedURL: [URL: Int]

    init(browserImages: [ImageFile]) {
        let images = browserImages.filter(\.isImageFile)
        self.images = images
        urls = images.map(\.url)
        var index: [URL: Int] = [:]
        index.reserveCapacity(images.count)
        for (offset, image) in images.enumerated() where index[image.url.standardizedFileURL] == nil {
            index[image.url.standardizedFileURL] = offset
        }
        indexByStandardizedURL = index
    }

    func image(forStandardizedURL url: URL) -> ImageFile? {
        indexByStandardizedURL[url].map { images[$0] }
    }

    func contains(_ url: URL) -> Bool {
        indexByStandardizedURL[url.standardizedFileURL] != nil
    }
}
