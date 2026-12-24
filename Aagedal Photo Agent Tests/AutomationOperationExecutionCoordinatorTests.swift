import Darwin
import Foundation
import Testing
@testable import Aagedal_Photo_Agent

@Suite("Retained automation execution lifecycle")
struct AutomationOperationExecutionCoordinatorTests {
    private actor Gate {
        private var opened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async {
            if opened { return }
            await withCheckedContinuation { waiters.append($0) }
        }
        func open() {
            opened = true
            let pending = waiters
            waiters.removeAll()
            for waiter in pending { waiter.resume() }
        }
    }
    private enum InjectedFailure: Error { case write }
    nonisolated private final class Configuration: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Data?
        func read() -> Data? { lock.withLock { value } }
        func write(_ data: Data?) { lock.withLock { value = data } }
    }
    private func faceRequest(root: URL) throws -> (MCPFaceScanReviewRequestStore, MCPFaceScanReviewRequestStore.Record) {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("disposable image".utf8).write(to: root.appendingPathComponent("image.jpg"))
        let configuration = Configuration()
        let authority = MCPAuthorizationStore(readConfigurationData: { configuration.read() },
            writeConfigurationData: { configuration.write($0) })
        try authority.addRoot(root)
        try authority.setEnabled(true)
        let requests = MCPFaceScanReviewRequestStore(storageDirectory: root.appendingPathComponent("requests"))
        let epoch = try requests.capacitySnapshot().epoch
        let record = try requests.request(requestID: UUID(), requestEpoch: epoch,
            arguments: ["path": .string(root.path)], admission: MCPFaceScanAdmissionService(authorizationStore: authority))
        return (requests, record)
    }
    private func directory() throws -> URL {
        let canonical = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(canonical) }
        return URL(fileURLWithPath: String(cString: canonical), isDirectory: true)
            .appendingPathComponent("operation-execution-\(UUID().uuidString)", isDirectory: true)
    }

    @Test("Admission is bounded while submitted work outlives its caller")
    func retainedAdmission() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = AutomationOperationRegistry(storageDirectory: root)
        let runner = AutomationOperationExecutionCoordinator(registry: registry, maximumConcurrentOperations: 1)
        let entered = Gate(), release = Gate()
        let submitter = Task {
            try await runner.submit(kind: .iptcDraft) { _ in
                await entered.open()
                await release.wait()
                return .verified
            }
        }
        let record = try await submitter.value
        submitter.cancel()
        await entered.wait()
        #expect(try registry.inspect(record.id).state == .running)
        do {
            _ = try await runner.submit(kind: .iptcDraft) { _ in .verified }
            Issue.record("A full coordinator accepted more work")
        } catch {
            #expect(error as? AutomationOperationExecutionCoordinator.Failure == .capacity)
        }
        #expect(try registry.records().count == 1)
        await release.open()
        let completed = try await runner.waitForCompletion(record.id)
        #expect(completed.outcome == .verified)
        #expect(completed.kind == .iptcDraft)
        let next = try await runner.submit(kind: .iptcDraft) { _ in .stale }
        #expect(try await runner.waitForCompletion(next.id).outcome == .stale)
    }

    @Test("Independent helper cancellation is observed at a safe boundary", arguments: [false, true])
    func helperCancellation(afterEffects: Bool) async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = AutomationOperationRegistry(storageDirectory: root)
        let helper = AutomationOperationRegistry(storageDirectory: root)
        let runner = AutomationOperationExecutionCoordinator(registry: registry)
        let entered = Gate(), release = Gate()
        let record = try await runner.submit(kind: .iptcDraft) { context in
            if afterEffects { try await context.markEffectsMayHaveOccurred() }
            await entered.open()
            await release.wait()
            try await context.checkCancellation()
            Issue.record("Cancelled work passed its safe boundary")
            return .verified
        }
        await entered.wait()
        _ = try helper.requestCancellation(record.id)
        #expect(try helper.inspect(record.id).state == .running)
        await release.open()
        let terminal = try await runner.waitForCompletion(record.id)
        #expect(terminal.state == .cancelled)
        #expect(terminal.outcome == (afterEffects ? .recoveryRequired : .cancelled))
    }

    @Test("Unexpected errors distinguish definite failure from possible effects", arguments: [false, true])
    func unexpectedFailure(afterEffects: Bool) async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = AutomationOperationRegistry(storageDirectory: root)
        let runner = AutomationOperationExecutionCoordinator(registry: registry)
        let record = try await runner.submit(kind: .iptcDraft) { context in
            if afterEffects { try await context.markEffectsMayHaveOccurred() }
            throw InjectedFailure.write
        }
        let terminal = try await runner.waitForCompletion(record.id)
        #expect(terminal.state == .completed)
        #expect(terminal.outcome == (afterEffects ? .recoveryRequired : .failed))
    }

    @Test("Verified completion wins a cancellation race after publication")
    func verifiedCancellationRace() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = AutomationOperationRegistry(storageDirectory: root)
        let runner = AutomationOperationExecutionCoordinator(registry: registry)
        let entered = Gate(), release = Gate()
        let record = try await runner.submit(kind: .iptcDraft) { context in
            try await context.markEffectsMayHaveOccurred()
            await entered.open()
            await release.wait()
            return .verified
        }
        await entered.wait()
        _ = try registry.requestCancellation(record.id)
        await release.open()
        let terminal = try await runner.waitForCompletion(record.id)
        #expect(terminal.state == .completed)
        #expect(terminal.outcome == .verified)
        #expect(terminal.cancellationRequestedAt != nil)
    }

    @Test("Explicit executor evidence remains distinct", arguments:
        [AutomationOperationRegistry.Outcome.failed, .stale, .partialUncertain, .recoveryRequired])
    func explicitOutcomes(outcome: AutomationOperationRegistry.Outcome) async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = AutomationOperationRegistry(storageDirectory: root)
        let runner = AutomationOperationExecutionCoordinator(registry: registry)
        let record = try await runner.submit(kind: .iptcDraft) { _ in outcome }
        #expect(try await runner.waitForCompletion(record.id).outcome == outcome)
    }

    @Test("An unsolicited cancelled outcome closes the record conservatively", arguments: [false, true])
    func unsolicitedCancellation(afterEffects: Bool) async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = AutomationOperationRegistry(storageDirectory: root)
        let runner = AutomationOperationExecutionCoordinator(registry: registry, maximumConcurrentOperations: 1)
        let record = try await runner.submit(kind: .metadataTemplate) { context in
            if afterEffects { try await context.markEffectsMayHaveOccurred() }
            return .cancelled
        }
        let terminal = try await runner.waitForCompletion(record.id)
        #expect(terminal.state == .completed)
        #expect(terminal.outcome == (afterEffects ? .recoveryRequired : .failed))
        #expect(terminal.cancellationRequestedAt == nil)
        #expect(try await runner.waitForCompletion(record.id) == terminal)
        let next = try await runner.submit(kind: .metadataTemplate) { _ in .verified }
        #expect(try await runner.waitForCompletion(next.id).outcome == .verified)
        #expect(try await runner.shutdown().isEmpty)
    }

    @Test("Inconsistent batch completion closes with recovery instead of stranding ownership",
          arguments: [AutomationOperationRegistry.Outcome.verified, .failed, .stale, .cancelled])
    func inconsistentBatchCompletion(outcome: AutomationOperationRegistry.Outcome) async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = AutomationOperationRegistry(storageDirectory: root)
        let runner = AutomationOperationExecutionCoordinator(registry: registry, maximumConcurrentOperations: 1)
        let owner = await runner.ownerID
        let record = try await runner.submit(kind: .voiceTranscription, didEnqueue: { record in
            _ = try registry.configureBatch(record.id, ownerID: owner, itemCount: 2)
        }) { context in
            let operationID = await context.operationID
            _ = try registry.startBatchItem(operationID, ownerID: owner, index: 0)
            if outcome == .cancelled { _ = try registry.requestCancellation(operationID) }
            return outcome
        }
        let terminal = try await runner.waitForCompletion(record.id)
        #expect(terminal.isTerminal)
        #expect(terminal.outcome == .recoveryRequired)
        #expect(terminal.state == (outcome == .cancelled ? .cancelled : .completed))
        #expect(terminal.batchProgress?.items.first?.state == .running)
        #expect(!terminal.canRemove)
        #expect(try await runner.waitForCompletion(record.id) == terminal)
        let next = try await runner.submit(kind: .metadataTemplate) { _ in .verified }
        #expect(try await runner.waitForCompletion(next.id).outcome == .verified)
        #expect(try await runner.shutdown().isEmpty)
    }

    @Test("A batch throw with an unfinished item retains uncertainty", arguments: [false, true])
    func unfinishedBatchThrow(cancelled: Bool) async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = AutomationOperationRegistry(storageDirectory: root)
        let runner = AutomationOperationExecutionCoordinator(registry: registry)
        let owner = await runner.ownerID
        let record = try await runner.submit(kind: .voiceTranscription, didEnqueue: { record in
            _ = try registry.configureBatch(record.id, ownerID: owner, itemCount: 1)
        }) { context in
            let operationID = await context.operationID
            _ = try registry.startBatchItem(operationID, ownerID: owner, index: 0)
            if cancelled {
                _ = try registry.requestCancellation(operationID)
                throw CancellationError()
            }
            throw InjectedFailure.write
        }
        let terminal = try await runner.waitForCompletion(record.id)
        #expect(terminal.isTerminal)
        #expect(terminal.outcome == .recoveryRequired)
        #expect(terminal.state == (cancelled ? .cancelled : .completed))
        #expect(terminal.batchProgress?.items.first?.state == .running)
        #expect(!terminal.canRemove)
    }

    @Test("Graceful shutdown waits for writes and recovers only stopped unresolved ownership")
    func shutdown() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = AutomationOperationRegistry(storageDirectory: root)
        let owner = UUID()
        let runner = AutomationOperationExecutionCoordinator(registry: registry, ownerID: owner)
        let other = try registry.enqueue(kind: .iptcDraft, ownerID: UUID())
        let unresolved = try registry.enqueue(kind: .iptcDraft, ownerID: owner)
        let entered = Gate(), release = Gate()
        let record = try await runner.submit(kind: .iptcDraft) { context in
            try await context.markEffectsMayHaveOccurred()
            await entered.open()
            await release.wait()
            return .partialUncertain
        }
        await entered.wait()
        let stopping = Task { try await runner.shutdown() }
        // Waiting on the retained task also exercises concurrent completion waiters.
        let waiting = Task { try await runner.waitForCompletion(record.id) }
        await release.open()
        let changed = try await stopping.value
        #expect(changed.map(\.id) == [unresolved.id])
        #expect(changed.first?.outcome == .recoveryRequired)
        #expect(try await waiting.value.outcome == .partialUncertain)
        #expect(try registry.inspect(other.id).state == .queued)
        do {
            _ = try await runner.submit(kind: .iptcDraft) { _ in .verified }
            Issue.record("Stopped coordinator accepted work")
        } catch {
            #expect(error as? AutomationOperationExecutionCoordinator.Failure == .stopped)
        }
        #expect(try await runner.shutdown().isEmpty)
    }
    @Test("Relaunch recovery requires a released managed-owner lock and preserves cancellation")
    func abandonedOwnerRecovery() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = AutomationOperationRegistry(storageDirectory: root)
        let helper = AutomationOperationRegistry(storageDirectory: root)
        let owner = UUID()
        var lease: AutomationOperationPersistence.OwnerLease? = try registry.acquireOwnerLease(ownerID: owner)
        let managed = try registry.enqueue(kind: .iptcDraft, ownerID: owner, ownerLease: lease)
        _ = try registry.start(managed.id, ownerID: owner)
        let requested = try registry.requestCancellation(managed.id)
        let legacy = try registry.enqueue(kind: .iptcDraft, ownerID: owner)
        #expect(try helper.reconcileAbandonedOwners().isEmpty)
        withExtendedLifetime(lease) {}
        lease = nil
        let recovered = try helper.reconcileAbandonedOwners()
        #expect(recovered.map(\.id) == [managed.id])
        #expect(recovered.first?.outcome == .recoveryRequired)
        #expect(recovered.first?.cancellationRequestedAt == requested.cancellationRequestedAt)
        #expect(try helper.inspect(legacy.id).state == .queued)
        #expect(try helper.reconcileAbandonedOwners().isEmpty)
        #expect(throws: AutomationOperationRegistry.Failure.storageUnavailable) {
            _ = try registry.acquireOwnerLease(ownerID: owner)
        }
    }

    @Test("A live coordinator cannot be recovered by another registry")
    func liveOwnerRecoveryRefused() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = AutomationOperationRegistry(storageDirectory: root)
        let runner = AutomationOperationExecutionCoordinator(registry: registry)
        let entered = Gate(), release = Gate()
        let record = try await runner.submit(kind: .iptcDraft) { _ in
            await entered.open()
            await release.wait()
            return .verified
        }
        await entered.wait()
        #expect(try registry.inspect(record.id).ownerLeaseManaged == true)
        #expect(try registry.reconcileAbandonedOwners().isEmpty)
        await release.open()
        #expect(try await runner.waitForCompletion(record.id).outcome == .verified)
    }

    @Test("Owner leases cannot enroll another owner or another archive")
    func mismatchedLeaseRefused() throws {
        let root = try directory(), otherRoot = try directory()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: otherRoot)
        }
        let registry = AutomationOperationRegistry(storageDirectory: root)
        let other = AutomationOperationRegistry(storageDirectory: otherRoot)
        let owner = UUID()
        let lease = try registry.acquireOwnerLease(ownerID: owner)
        #expect(throws: AutomationOperationRegistry.Failure.wrongOwner) {
            _ = try registry.enqueue(kind: .iptcDraft, ownerID: UUID(), ownerLease: lease)
        }
        #expect(throws: AutomationOperationRegistry.Failure.wrongOwner) {
            _ = try other.enqueue(kind: .iptcDraft, ownerID: owner, ownerLease: lease)
        }
    }

    @Test("Missing owner evidence is unresolved and symlink evidence is refused")
    func invalidOwnerEvidence() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = AutomationOperationRegistry(storageDirectory: root)
        let owner = UUID()
        var lease: AutomationOperationPersistence.OwnerLease? = try registry.acquireOwnerLease(ownerID: owner)
        let record = try registry.enqueue(kind: .iptcDraft, ownerID: owner, ownerLease: lease)
        withExtendedLifetime(lease) {}
        lease = nil
        let lock = root.appendingPathComponent("owner-\(owner.uuidString).lock")
        try FileManager.default.removeItem(at: lock)
        #expect(try registry.reconcileAbandonedOwners().isEmpty)
        #expect(try registry.inspect(record.id).state == .queued)
        try FileManager.default.createSymbolicLink(at: lock, withDestinationURL: root.appendingPathComponent("operations.lock"))
        #expect(throws: AutomationOperationRegistry.Failure.storageUnavailable) {
            _ = try registry.reconcileAbandonedOwners()
        }
        #expect(try registry.inspect(record.id).state == .queued)
    }

    @Test("Clock rollback refuses an abandoned-owner batch without changing any record")
    func abandonedOwnerClockRollback() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = AutomationOperationRegistry(storageDirectory: root)
        let owner = UUID(), now = Date()
        var lease: AutomationOperationPersistence.OwnerLease? = try registry.acquireOwnerLease(ownerID: owner)
        let first = try registry.enqueue(kind: .iptcDraft, ownerID: owner, now: now, ownerLease: lease)
        let later = try registry.enqueue(kind: .iptcDraft, ownerID: owner, now: now.addingTimeInterval(10), ownerLease: lease)
        withExtendedLifetime(lease) {}
        lease = nil
        #expect(throws: AutomationOperationRegistry.Failure.invalidArguments) {
            _ = try registry.reconcileAbandonedOwners(now: now)
        }
        #expect(try registry.records() == [first, later])
    }

    @Test("Managed hooks durably admit and link a face request before its worker")
    func managedFaceRequest() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (requests, original) = try faceRequest(root: root)
        let id = try #require(UUID(uuidString: original.requestID))
        let epoch = try #require(UUID(uuidString: original.requestEpoch))
        let operationID = UUID(), admissionID = UUID(), owner = UUID()
        let registry = AutomationOperationRegistry(storageDirectory: root.appendingPathComponent("operations"))
        let runner = AutomationOperationExecutionCoordinator(registry: registry, ownerID: owner)
        let accepted = try await runner.submit(kind: .faceScan, operationID: operationID,
            managedAdmission: { lease in
                #expect(lease.ownerID == owner)
                #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("operations/operations.json").path))
                _ = try requests.admit(id, requestEpoch: epoch, expected: original, admissionID: admissionID,
                    operationID: operationID, ownerLease: lease, registry: registry)
            }, managedDidEnqueue: { record, lease in
                #expect(record.id == operationID)
                #expect(record.state == .queued)
                #expect(record.ownerLeaseManaged == true)
                #expect(try requests.inspect(id, requestEpoch: epoch).state == .admitted)
                _ = try requests.link(id, requestEpoch: epoch, operationID: record.id,
                    ownerLease: lease, registry: registry)
            }) { _ in
                let restarted = MCPFaceScanReviewRequestStore(storageDirectory: root.appendingPathComponent("requests"))
                #expect(try restarted.inspect(id, requestEpoch: epoch).state == .linked)
                try restarted.checkCancellation(id, requestEpoch: epoch, admissionID: admissionID,
                    operationID: operationID, ownerID: owner)
                return .verified
            }
        #expect(try await runner.waitForCompletion(accepted.id).outcome == .verified)
    }

    @Test("Enqueue failure preserves durable face admission without linking or work")
    func managedFaceEnqueueFailure() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (requests, original) = try faceRequest(root: root)
        let id = try #require(UUID(uuidString: original.requestID))
        let epoch = try #require(UUID(uuidString: original.requestEpoch))
        let operationID = UUID()
        let registry = AutomationOperationRegistry(storageDirectory: root.appendingPathComponent("operations"), maximumRecords: 0)
        let runner = AutomationOperationExecutionCoordinator(registry: registry)
        await #expect(throws: AutomationOperationRegistry.Failure.capacity) {
            try await runner.submit(kind: .faceScan, operationID: operationID, managedAdmission: { lease in
                _ = try requests.admit(id, requestEpoch: epoch, expected: original,
                    operationID: operationID, ownerLease: lease, registry: registry)
            }, managedDidEnqueue: { _, _ in Issue.record("Failed enqueue reached linkage") },
                completion: { Issue.record("Failed submission transferred cleanup ownership") }) { _ in
                Issue.record("Failed enqueue executed work")
                return .verified
            }
        }
        #expect(try requests.inspect(id, requestEpoch: epoch).state == .admitted)
        #expect(try registry.records().isEmpty)
    }

    @Test("A managed admission refusal never enqueues or transfers cleanup ownership")
    func managedAdmissionFailure() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = AutomationOperationRegistry(storageDirectory: root)
        let runner = AutomationOperationExecutionCoordinator(registry: registry)
        await #expect(throws: InjectedFailure.write) {
            try await runner.submit(kind: .faceScan, managedAdmission: { _ in throw InjectedFailure.write },
                managedDidEnqueue: { _, _ in Issue.record("Refused admission reached linkage") },
                completion: { Issue.record("Refused admission transferred cleanup ownership") }) { _ in
                Issue.record("Refused admission executed work")
                return .verified
            }
        }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("operations.json").path))
    }

    @Test("Face cancellation during managed linkage schedules no work")
    func managedFaceLinkFailure() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (requests, original) = try faceRequest(root: root)
        let id = try #require(UUID(uuidString: original.requestID))
        let epoch = try #require(UUID(uuidString: original.requestEpoch))
        let operationID = UUID()
        let registry = AutomationOperationRegistry(storageDirectory: root.appendingPathComponent("operations"))
        let runner = AutomationOperationExecutionCoordinator(registry: registry)
        await #expect(throws: MCPFaceScanReviewRequestStore.Failure.invalidTransition) {
            try await runner.submit(kind: .faceScan, operationID: operationID, managedAdmission: { lease in
                _ = try requests.admit(id, requestEpoch: epoch, expected: original,
                    operationID: operationID, ownerLease: lease, registry: registry)
            }, managedDidEnqueue: { record, lease in
                _ = try requests.cancel(id, requestEpoch: epoch)
                _ = try requests.link(id, requestEpoch: epoch, operationID: record.id, ownerLease: lease, registry: registry)
            }, completion: { Issue.record("Failed linkage transferred cleanup ownership") }) { _ in
                Issue.record("Unlinked face work executed")
                return .verified
            }
        }
        #expect(try requests.inspect(id, requestEpoch: epoch).state == .admitted)
        #expect(try registry.inspect(operationID).outcome == .failed)
    }

    @Test("Retained completion runs even when durable cancellation prevents worker entry")
    func completionWithoutWork() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = AutomationOperationRegistry(storageDirectory: root)
        let runner = AutomationOperationExecutionCoordinator(registry: registry)
        let completed = Configuration()
        let record = try await runner.submit(kind: .faceScan, managedDidEnqueue: { record, _ in
            _ = try registry.requestCancellation(record.id)
        }, completion: { completed.write(Data([1])) }) { _ in
            Issue.record("Cancelled operation entered worker")
            return .verified
        }
        #expect(try await runner.waitForCompletion(record.id).outcome == .cancelled)
        #expect(completed.read() == Data([1]))
    }

    @Test("Admission and link durability precede execution; lost links never schedule work")
    func nativeRequestBoundaries() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = AutomationOperationRegistry(storageDirectory: root.appendingPathComponent("operations"))
        let requests = MCPNativeReviewRequestStore(storageDirectory: root.appendingPathComponent("requests"))
        let runner = AutomationOperationExecutionCoordinator(registry: registry)
        let id = UUID()
        _ = try requests.request(requestID: id, planID: UUID().uuidString.lowercased(), purpose: .pendingDraft)
        await #expect(throws: InjectedFailure.write) {
            try await runner.submit(kind: .iptcDraft, admission: { _ = try requests.admit(id) }, didEnqueue: { _ in
                #expect(try requests.inspect(id).state == .admitted)
                throw InjectedFailure.write
            }) { _ in
                Issue.record("An unlinked operation executed")
                return .verified
            }
        }
        #expect(try requests.inspect(id).state == .admitted)
        #expect(try registry.records().first?.outcome == .failed)
        await #expect(throws: MCPNativeReviewRequestStore.Failure.invalidTransition) {
            try await runner.submit(kind: .iptcDraft, admission: { _ = try requests.admit(id) }) { _ in
                Issue.record("An interrupted admission was replayed")
                return .verified
            }
        }
        #expect(try registry.records().count == 1)
    }

    @Test("Cancellation between admission and linking schedules no work")
    func requestCancellationBeforeLink() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = AutomationOperationRegistry(storageDirectory: root.appendingPathComponent("operations"))
        let requests = MCPNativeReviewRequestStore(storageDirectory: root.appendingPathComponent("requests"))
        let runner = AutomationOperationExecutionCoordinator(registry: registry)
        let id = UUID()
        _ = try requests.request(requestID: id, planID: UUID().uuidString.lowercased(), purpose: .pendingDraft)
        await #expect(throws: MCPNativeReviewRequestStore.Failure.invalidTransition) {
            try await runner.submit(kind: .iptcDraft, admission: { _ = try requests.admit(id) }, didEnqueue: { record in
                _ = try requests.cancel(id)
                _ = try requests.link(id, operationID: record.id)
            }) { _ in
                Issue.record("Cancelled admission executed")
                return .verified
            }
        }
        #expect(try requests.inspect(id).state == .unknownDisposition)
        #expect(try registry.records().first?.outcome == .failed)
    }

    @Test("Linked request cancellation is inspected at safe effect boundaries", arguments: [false, true])
    func requestSafeBoundaryCancellation(afterEffects: Bool) async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = AutomationOperationRegistry(storageDirectory: root.appendingPathComponent("operations"))
        let requests = MCPNativeReviewRequestStore(storageDirectory: root.appendingPathComponent("requests"))
        let runner = AutomationOperationExecutionCoordinator(registry: registry)
        let id = UUID(), entered = Gate(), release = Gate()
        _ = try requests.request(requestID: id, planID: UUID().uuidString.lowercased(), purpose: .pendingDraft)
        let accepted = try await runner.submit(kind: .iptcDraft, admission: { _ = try requests.admit(id) },
            didEnqueue: { record in _ = try requests.link(id, operationID: record.id) }, cancellationCheck: { operationID in
                let request = try requests.inspect(id)
                #expect(request.operationID == operationID)
                if request.cancellationRequestedAt != nil {
                    _ = try registry.requestCancellation(operationID)
                    throw CancellationError()
                }
            }) { context in
                if afterEffects { try await context.markEffectsMayHaveOccurred() }
                await entered.open()
                await release.wait()
                try await context.checkCancellation()
                Issue.record("Cancelled request passed effect boundary")
                return .verified
            }
        await entered.wait()
        _ = try requests.cancel(id) // Deliberately do not forward registry cancellation here.
        await release.open()
        let result = try await runner.waitForCompletion(accepted.id)
        #expect(result.outcome == (afterEffects ? .recoveryRequired : .cancelled))
        #expect(result.cancellationRequestedAt != nil)
    }

    @Test("Failed admission and failed managedAdmission on a fresh store keep read-only records() working")
    func failedAdmissionNeverWedgesReadOnlyInspection() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. Lease-independent admission failure must not even create the operations directory.
        let dir1 = root.appendingPathComponent("ops-admission-fail", isDirectory: true)
        let registry1 = AutomationOperationRegistry(storageDirectory: dir1)
        let runner1 = AutomationOperationExecutionCoordinator(registry: registry1)
        await #expect(throws: InjectedFailure.write) {
            try await runner1.submit(kind: .iptcDraft, admission: { throw InjectedFailure.write }) { _ in .verified }
        }
        #expect(!FileManager.default.fileExists(atPath: dir1.path))
        #expect(try registry1.records().isEmpty)

        // 2. Managed admission failure after lease acquisition initializes operations.lock so
        //    subsequent read-only inspection returns empty instead of .storageUnavailable.
        let dir2 = root.appendingPathComponent("ops-managed-admission-fail", isDirectory: true)
        let registry2 = AutomationOperationRegistry(storageDirectory: dir2)
        let runner2 = AutomationOperationExecutionCoordinator(registry: registry2)
        await #expect(throws: InjectedFailure.write) {
            try await runner2.submit(kind: .iptcDraft, managedAdmission: { _ in throw InjectedFailure.write }) { _ in .verified }
        }
        #expect(try registry2.records().isEmpty)
    }

}
