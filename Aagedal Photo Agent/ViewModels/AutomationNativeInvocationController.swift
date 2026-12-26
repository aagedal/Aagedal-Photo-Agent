import AppKit
import Foundation
import Observation

/// Owns authenticated presentation and exact one-use native grant consumption.
/// No serializable helper value can approve a provider. Existing rooted native
/// admission rechecks the complete request after consumption.
@MainActor @Observable
final class AutomationNativeInvocationController {
    static let shared = AutomationNativeInvocationController()

    struct Review: Equatable, Sendable {
        let id = UUID()
        let requestID: UUID
        let requestEpoch: UUID
    }

    struct FaceReview: Equatable, Sendable {
        let id = UUID()
        let presentation: AutomationNativeFaceScanReviewInvocationService.Presentation
    }

    private(set) var pendingReview: Review?
    private(set) var pendingFaceReview: FaceReview?
    private(set) var pendingAutoDraftReview: Review?
    private(set) var pendingIngestReview: Review?
    private(set) var pendingExportReview: Review?
    private(set) var isAvailable = false
    private(set) var isChecking = false
    private var listener: AutomationNativeInvocationChannel.Listener?
    private var generation = UUID()
    private var startup: Task<Void, Never>?
    @ObservationIgnored private weak var executionModel: AutomationTranscriptionReviewModel?

    func registerExecutionModel(_ model: AutomationTranscriptionReviewModel) { executionModel = model }
    func unregisterExecutionModel(_ model: AutomationTranscriptionReviewModel) {
        if executionModel === model { executionModel = nil }
    }

    /// A bounded utility-to-main-actor handoff. Timeout retires queued work before
    /// returning; a delayed UI task cannot consume consent after the caller leaves.
    nonisolated final class ExecutionHandoff: @unchecked Sendable {
        private let condition = NSCondition()
        private var retired = false
        private var result: Bool?
        func resolve(_ consume: () -> Bool) {
            condition.lock(); defer { condition.unlock() }
            guard !retired else { return }
            result = consume(); retired = true; condition.signal()
        }
        func wait(timeout: TimeInterval = 1) -> Bool {
            condition.lock(); defer { condition.unlock() }
            let deadline = Date().addingTimeInterval(timeout)
            while !retired {
                if !condition.wait(until: deadline) { retired = true }
            }
            return result ?? false
        }
    }

    /// A timed-out socket may leave inventory validation draining off-main. Keep
    /// that work bounded until its UI task exits, rather than recycling its slot.
    nonisolated final class FacePresentationGate: @unchecked Sendable {
        private let lock = NSLock()
        private var occupied = false
        func acquire() -> Bool {
            lock.withLock {
                guard !occupied else { return false }
                occupied = true; return true
            }
        }
        func release() { lock.withLock { occupied = false } }
    }

    func start() {
        let fixture = UITestNativeInvocationConfiguration.current
        guard listener == nil, !isChecking,
              !UITestLaunchConfiguration.current.isEnabled || fixture != nil else { return }
        isChecking = true
        let expected = UUID(); generation = expected
        startup = Task { [weak self] in
            let candidate = await Task.detached(priority: .utility) {
                var stage = "fixtureInitialization"
                do {
                    if fixture != nil { try await UITestTranscriptionReviewFixture.initializeForNativeInvocation() }
                    stage = "authorization"
                    let facade = fixture?.facade ?? MCPAutomationFacade()
                    guard try facade.authorizationStore.load().isEnabled else { return nil as AutomationNativeInvocationChannel.Listener? }
                    let service = AutomationNativeTranscriptionReviewInvocationService(
                        requests: try fixture?.requests ?? .init(storageDirectory: MCPVoiceTranscriptionReviewRequestStore.defaultStorageDirectory()),
                        plans: fixture?.plans ?? .init(storageDirectory: MCPVoiceTranscriptionPlanStore.defaultStorageDirectory()),
                        facade: facade,
                        registry: try fixture?.registry ?? .init(storageDirectory: AutomationOperationRegistry.defaultStorageDirectory()))
                    let faceService = AutomationNativeFaceScanReviewInvocationService(
                        requests: .init(storageDirectory: try fixture?.rootURL.appendingPathComponent("face-review-requests", isDirectory: true)
                            ?? MCPFaceScanReviewRequestStore.defaultStorageDirectory()),
                        admission: .init(authorizationStore: facade.authorizationStore))
                    let faceGate = FacePresentationGate()
                    let candidate = try AutomationNativeInvocationChannel.Listener(
                        directory: fixture?.socketDirectory ?? AutomationNativeInvocationChannel.defaultDirectory) { request in
                        if request.kind == .autoDraftReview {
                            guard try facade.authorizationStore.load().isEnabled else {
                                throw MCPAuthorizationError.disabled
                            }
                            let store = MCPAutoDraftReviewRequestStore(
                                storageDirectory: try fixture?.rootURL.appendingPathComponent("auto-draft-review-requests", isDirectory: true)
                                    ?? MCPAutoDraftReviewRequestStore.defaultStorageDirectory())
                            let record = try store.inspect(request.requestID, requestEpoch: request.requestEpoch)
                            if let opStr = record.operationID, let opID = UUID(uuidString: opStr) {
                                return try .init(status: .linkedOperation, operationID: opID)
                            }
                            try store.checkFresh(record)
                            for path in record.intent.canonicalPaths {
                                let target = try facade.authorizationStore.authorizeExistingPath(path)
                                guard !target.isDirectory else { throw MCPAutoDraftReviewRequestStore.Failure.invalidArguments }
                            }
                            Task { @MainActor in
                                let controller = AutomationNativeInvocationController.shared
                                guard controller.generation == expected else { return }
                                controller.pendingAutoDraftReview = Review(requestID: request.requestID, requestEpoch: request.requestEpoch)
                            }
                            return try .init(status: .reviewRequired)
                        }
                        if request.kind == .ingestReview {
                            guard try facade.authorizationStore.load().isEnabled else {
                                throw MCPAuthorizationError.disabled
                            }
                            let store = MCPIngestReviewRequestStore(
                                storageDirectory: try fixture?.rootURL.appendingPathComponent("ingest-review-requests", isDirectory: true)
                                    ?? MCPIngestReviewRequestStore.defaultStorageDirectory())
                            let record = try store.inspect(request.requestID, requestEpoch: request.requestEpoch)
                            if let opStr = record.operationID, let opID = UUID(uuidString: opStr) {
                                return try .init(status: .linkedOperation, operationID: opID)
                            }
                            try store.checkFresh(record)
                            let sourceTarget = try facade.authorizationStore.authorizeExistingPath(record.intent.options.sourcePath)
                            let destTarget = try facade.authorizationStore.authorizeExistingPath(record.intent.options.destinationBasePath)
                            guard sourceTarget.isDirectory, destTarget.isDirectory else {
                                throw MCPIngestReviewRequestStore.Failure.invalidArguments
                            }
                            for backupPath in record.intent.options.backupDestinationPaths {
                                let backupTarget = try facade.authorizationStore.authorizeExistingPath(backupPath)
                                guard backupTarget.isDirectory else {
                                    throw MCPIngestReviewRequestStore.Failure.invalidArguments
                                }
                            }
                            Task { @MainActor in
                                let controller = AutomationNativeInvocationController.shared
                                guard controller.generation == expected else { return }
                                controller.pendingIngestReview = Review(requestID: request.requestID, requestEpoch: request.requestEpoch)
                            }
                            return try .init(status: .reviewRequired)
                        }
                        if request.kind == .exportReview {
                            guard try facade.authorizationStore.load().isEnabled else {
                                throw MCPAuthorizationError.disabled
                            }
                            let store = MCPExportReviewRequestStore(
                                storageDirectory: try fixture?.rootURL.appendingPathComponent("export-review-requests", isDirectory: true)
                                    ?? MCPExportReviewRequestStore.defaultStorageDirectory())
                            let record = try store.inspect(request.requestID, requestEpoch: request.requestEpoch)
                            if let opStr = record.operationID, let opID = UUID(uuidString: opStr) {
                                return try .init(status: .linkedOperation, operationID: opID)
                            }
                            try store.checkFresh(record)
                            for path in record.intent.canonicalPaths {
                                let target = try facade.authorizationStore.authorizeExistingPath(path)
                                guard !target.isDirectory else { throw MCPExportReviewRequestStore.Failure.invalidArguments }
                            }
                            if let destPath = record.intent.settings.destinationPath {
                                let destTarget = try facade.authorizationStore.authorizeExistingPath(destPath)
                                guard destTarget.isDirectory else { throw MCPExportReviewRequestStore.Failure.invalidArguments }
                            }
                            Task { @MainActor in
                                let controller = AutomationNativeInvocationController.shared
                                guard controller.generation == expected else { return }
                                controller.pendingExportReview = Review(requestID: request.requestID, requestEpoch: request.requestEpoch)
                            }
                            return try .init(status: .reviewRequired)
                        }
                        if request.kind == .faceReview {
                            guard faceGate.acquire() else { return try .init(status: .unavailable) }
                            let retained: AutomationNativeFaceScanReviewInvocationService.Presentation
                            do { retained = try faceService.invoke(requestID: request.requestID, requestEpoch: request.requestEpoch) }
                            catch { faceGate.release(); throw error }
                            let handoff = ExecutionHandoff()
                            Task { @MainActor in
                                defer { faceGate.release() }
                                // Inventory I/O stays off the main actor even after
                                // entering the UI handoff. A retired waiter cannot
                                // publish a delayed review after timeout or stop.
                                let checked = await Task.detached(priority: .utility) {
                                    try? faceService.revalidate(retained)
                                }.value
                                handoff.resolve {
                                    let controller = AutomationNativeInvocationController.shared
                                    guard controller.generation == expected, let checked else { return false }
                                    do { try faceService.requireFreshForPublication(checked) }
                                    catch { return false }
                                    controller.pendingFaceReview = FaceReview(presentation: checked)
                                    return true
                                }
                            }
                            return try .init(status: handoff.wait() ? .reviewRequired : .unavailable)
                        }
                        switch try service.invoke(requestID: request.requestID, requestEpoch: request.requestEpoch) {
                        case .review(let retained):
                            if request.kind == .start {
                                let handoff = ExecutionHandoff()
                                Task { @MainActor in
                                    handoff.resolve {
                                        let controller = AutomationNativeInvocationController.shared
                                        guard controller.generation == expected else { return false }
                                        return controller.executionModel?.consumeHelperExecutionGrant(retained) ?? false
                                    }
                                }
                                guard handoff.wait() else { return try .init(status: .unavailable) }
                                // Scheduling after exact native consent consumption
                                // is not durable admission or provider completion.
                                return try .init(status: .executionRequested)
                            }
                            Task { @MainActor in
                                let controller = AutomationNativeInvocationController.shared
                                guard controller.generation == expected else { return }
                                controller.present(requestID: request.requestID, requestEpoch: request.requestEpoch)
                            }
                            return try .init(status: .reviewRequired)
                        case .linked(let operationID):
                            return try .init(status: .linkedOperation, operationID: operationID)
                        }
                    }
                    stage = "listenerStartup"
                    try candidate.start()
                    return candidate
                } catch {
                    if let fixture {
                        try? JSONSerialization.data(withJSONObject: ["stage": stage, "error": String(reflecting: error)]).write(
                            to: fixture.rootURL.appendingPathComponent("transcription-helper-listener-failure.json"), options: .atomic)
                    }
                    return nil
                }
            }.value
            guard let self, self.generation == expected, !Task.isCancelled else {
                candidate?.stop()
                return
            }
            self.listener = candidate
            self.isAvailable = candidate != nil
            self.isChecking = false
            self.startup = nil
            if let fixture {
                let available = self.isAvailable
                await Task.detached(priority: .utility) {
                    try? JSONSerialization.data(withJSONObject: ["available": available]).write(
                        to: fixture.rootURL.appendingPathComponent("transcription-helper-listener-ready.json"), options: .atomic)
                }.value
            }
        }
    }

    func stop() {
        generation = UUID()
        startup?.cancel(); startup = nil
        listener?.stop(); listener = nil
        pendingReview = nil; pendingFaceReview = nil
        pendingAutoDraftReview = nil; pendingIngestReview = nil; pendingExportReview = nil
        isAvailable = false; isChecking = false
        executionModel?.invalidateExecutionReview()
        executionModel = nil
    }

    func present(requestID: UUID, requestEpoch: UUID) {
        pendingReview = Review(requestID: requestID, requestEpoch: requestEpoch)
    }

    func consume(_ review: Review) {
        if pendingReview == review { pendingReview = nil }
    }

    func consumeFaceReview(_ review: FaceReview) {
        if pendingFaceReview == review { pendingFaceReview = nil }
    }

    func consumeAutoDraftReview(_ review: Review) {
        if pendingAutoDraftReview == review { pendingAutoDraftReview = nil }
    }

    func consumeIngestReview(_ review: Review) {
        if pendingIngestReview == review { pendingIngestReview = nil }
    }

    func consumeExportReview(_ review: Review) {
        if pendingExportReview == review { pendingExportReview = nil }
    }
}
