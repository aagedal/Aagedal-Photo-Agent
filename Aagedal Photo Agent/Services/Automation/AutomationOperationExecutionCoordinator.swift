import Foundation

/// Retains admitted work independently of the submitting request. Durable records contain
/// coordination evidence only; the work closure remains responsible for authorization,
/// reservations, mutation verification and any rollback.
actor AutomationOperationExecutionCoordinator {
    enum Failure: Error, Equatable { case capacity, stopped, unresolved, unknownOperation }
    typealias Work = @Sendable (Context) async throws -> AutomationOperationRegistry.Outcome

    /// Effects are marked before the first possible write, not after it succeeds. An
    /// unexpected throw after that boundary must never become a definite failure.
    actor Context {
        let operationID: UUID
        private let registry: AutomationOperationRegistry
        private var effectsPossible = false
        private let cancellationCheck: @Sendable (UUID) throws -> Void

        init(operationID: UUID, registry: AutomationOperationRegistry,
             cancellationCheck: @escaping @Sendable (UUID) throws -> Void = { _ in }) {
            self.operationID = operationID
            self.registry = registry
            self.cancellationCheck = cancellationCheck
        }

        func checkCancellation() throws {
            try cancellationCheck(operationID)
            if try registry.inspect(operationID).cancellationRequestedAt != nil {
                throw CancellationError()
            }
            try Task.checkCancellation()
        }

        func markEffectsMayHaveOccurred() throws {
            try checkCancellation()
            effectsPossible = true
        }

        fileprivate func fallbackOutcome() -> AutomationOperationRegistry.Outcome {
            effectsPossible ? .recoveryRequired : .failed
        }
    }

    let ownerID: UUID
    private let registry: AutomationOperationRegistry
    private let maximumConcurrentOperations: Int
    private var tasks: [UUID: Task<AutomationOperationRegistry.Record, Error>] = [:]
    private var accepting = true
    private var ownerLease: AutomationOperationPersistence.OwnerLease?

    init(registry: AutomationOperationRegistry, ownerID: UUID = UUID(), maximumConcurrentOperations: Int = 4) {
        self.registry = registry
        self.ownerID = ownerID
        self.maximumConcurrentOperations = min(max(0, maximumConcurrentOperations), 32)
    }

    /// Admission and durable enqueue finish before execution can begin. A returned
    /// record is an acceptance receipt, never a promise that mutation succeeded.
    /// Managed hooks share the exact live lease used for enqueue. Completion belongs
    /// to the retained task and also runs when cancellation refuses work at entry;
    /// the caller remains responsible for cleanup when submission itself throws.
    func submit(kind: AutomationOperationRegistry.Kind,
                operationID: UUID = UUID(),
                admission: @Sendable () throws -> Void = {},
                didEnqueue: @Sendable (AutomationOperationRegistry.Record) throws -> Void = { _ in },
                managedAdmission: @Sendable (AutomationOperationPersistence.OwnerLease) throws -> Void = { _ in },
                managedDidEnqueue: @Sendable (AutomationOperationRegistry.Record, AutomationOperationPersistence.OwnerLease) throws -> Void = { _, _ in },
                cancellationCheck: @escaping @Sendable (UUID) throws -> Void = { _ in },
                completion: @escaping @Sendable () -> Void = {},
                work: @escaping Work) throws -> AutomationOperationRegistry.Record {
        guard accepting else { throw Failure.stopped }
        guard tasks.count < maximumConcurrentOperations else { throw Failure.capacity }
        // Run lease-independent admission before creating the operations directory or owner lease
        // so rejected work never touches disk unnecessarily.
        try admission()
        let activeLease: AutomationOperationPersistence.OwnerLease
        if let existingLease = ownerLease {
            activeLease = existingLease
        } else {
            let createdLease = try registry.acquireOwnerLease(ownerID: ownerID)
            try registry.ensureStorageInitialized()
            ownerLease = createdLease
            activeLease = createdLease
        }
        // Persist managed intent admission before enqueue, then persist its operation link before
        // scheduling work. A failure at either boundary never schedules the closure.
        try managedAdmission(activeLease)
        let record = try registry.enqueue(kind: kind, ownerID: ownerID, operationID: operationID, ownerLease: activeLease)
        do {
            try didEnqueue(record)
            try managedDidEnqueue(record, activeLease)
        }
        catch {
            _ = try? registry.finish(record.id, ownerID: ownerID, outcome: .failed)
            throw error
        }
        tasks[record.id] = Task {
            defer { completion() }
            return try await execute(record.id, cancellationCheck: cancellationCheck, work: work)
        }
        return record
    }

    func waitForCompletion(_ id: UUID) async throws -> AutomationOperationRegistry.Record {
        if let task = tasks[id] { return try await task.value }
        let record = try registry.inspect(id)
        guard record.ownerID == ownerID else { throw Failure.unknownOperation }
        guard record.isTerminal else { throw Failure.unresolved }
        return record
    }

    /// Stops admission, requests cancellation and waits for all retained closures to
    /// actually return. Only then is stopped-owner reconciliation truthful. It does
    /// not detach active writes or claim that requesting cancellation stopped them.
    func shutdown() async throws -> [AutomationOperationRegistry.Record] {
        accepting = false
        let retained = tasks
        var requestError: Error?
        for id in retained.keys {
            do { _ = try registry.requestCancellation(id) }
            catch { if requestError == nil { requestError = error } }
        }
        for task in retained.values { _ = await task.result }
        let reconciled = try registry.reconcileStoppedOwner(ownerID: ownerID)
        ownerLease = nil
        if let requestError { throw requestError }
        return reconciled
    }

    private func execute(_ id: UUID, cancellationCheck: @escaping @Sendable (UUID) throws -> Void, work: Work) async throws -> AutomationOperationRegistry.Record {
        defer { tasks.removeValue(forKey: id) }
        let context = Context(operationID: id, registry: registry, cancellationCheck: cancellationCheck)
        let outcome: AutomationOperationRegistry.Outcome
        do {
            try await context.checkCancellation()
            // A helper request between the check and start is rejected by the registry.
            do { _ = try registry.start(id, ownerID: ownerID) }
            catch {
                try await context.checkCancellation()
                throw error
            }
            outcome = try await work(context)
        } catch is CancellationError {
            let fallback = await context.fallbackOutcome()
            let record = try registry.inspect(id)
            if record.cancellationRequestedAt != nil {
                return try finishExecution(id, outcome: fallback == .failed ? .cancelled : .recoveryRequired,
                    acknowledgingCancellation: true)
            }
            // Task cancellation without a durable request is not evidence of an
            // acknowledged helper request or of a successfully reversed write.
            return try finishExecution(id, outcome: fallback)
        } catch {
            return try finishExecution(id, outcome: await context.fallbackOutcome())
        }
        if outcome == .cancelled {
            // The work closure may return this only after establishing that no
            // uncertain effects remain. The registry requires a durable request.
            let record = try registry.inspect(id)
            guard record.cancellationRequestedAt != nil else {
                // A mistaken executor return must not strand a running record after
                // its retained task exits. Without a durable request, preserve the
                // same conservative outcome used for an unexpected thrown error.
                return try finishExecution(id, outcome: await context.fallbackOutcome())
            }
            return try finishExecution(id, outcome: .cancelled, acknowledgingCancellation: true)
        }
        return try finishExecution(id, outcome: outcome)
    }

    /// An executor's terminal claim can conflict with durable batch evidence, including
    /// a thrown error while an item remains running. Close that inconsistency without
    /// claiming a definite failure or clean cancellation after the retained work exits.
    private func finishExecution(_ id: UUID, outcome: AutomationOperationRegistry.Outcome,
                                 acknowledgingCancellation: Bool = false) throws -> AutomationOperationRegistry.Record {
        do {
            if acknowledgingCancellation {
                return try registry.acknowledgeCancellation(id, ownerID: ownerID, outcome: outcome)
            }
            return try registry.finish(id, ownerID: ownerID, outcome: outcome)
        } catch AutomationOperationRegistry.Failure.invalidTransition {
            if acknowledgingCancellation {
                return try registry.acknowledgeCancellation(id, ownerID: ownerID, outcome: .recoveryRequired)
            }
            return try registry.finish(id, ownerID: ownerID, outcome: .recoveryRequired)
        }
    }
}
