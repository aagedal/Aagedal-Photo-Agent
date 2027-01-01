import Foundation

/// Distributed notifications carry no event content or paths; reload through the normal store.
/// The MCP helper posts one after each direct (local-library) write.
nonisolated final class EventAutomationObserver: @unchecked Sendable {
    let token: NSObjectProtocol

    init(onChange: @escaping @Sendable () -> Void) {
        token = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(MCPEventLibrary.didChangeNotification), object: nil, queue: .main
        ) { _ in onChange() }
    }

    deinit { DistributedNotificationCenter.default().removeObserver(token) }

    @MainActor
    static func observing(_ store: EventStore) -> EventAutomationObserver {
        EventAutomationObserver { [weak store] in
            Task { @MainActor [weak store] in
                // The helper never writes the iCloud library; its changes there arrive as reviews.
                guard let store, !AppDefaults.store.bool(forKey: UserDefaultsKeys.eventsICloudEnabled) else { return }
                await store.refreshFromDisk()
            }
        }
    }
}

extension EventStore {
    /// Applies a reviewed MCP proposal to the library as it is now. Changes are operations, so an
    /// approved guest batch runs through the shared bulk-add path against the current guest list,
    /// and guests the user added while the proposal waited are kept.
    func applyReviewedProposal(
        _ proposal: MCPEventReviewProposal,
        cloudEnabled: Bool,
        authorizationStore: MCPAuthorizationStore = MCPAuthorizationStore()
    ) async throws {
        let configuration = try authorizationStore.load()
        guard configuration.isEnabled, configuration.allowsEventMutations == true else {
            throw MCPEventLibrary.Failure.eventMutationsDisabled
        }
        guard AppDefaults.store.bool(forKey: UserDefaultsKeys.eventsICloudEnabled) == cloudEnabled,
              !ICloudSyncCoordinator.shared.isEventsRouting else {
            throw MCPEventLibrary.Failure.storageUnavailable
        }
        guard proposal.isWellFormed else { throw MCPEventLibrary.Failure.invalidArguments }
        await refreshFromDisk()
        guard try authorizationStore.load() == configuration else { throw MCPEventLibrary.Failure.eventMutationsDisabled }

        switch proposal.kind {
        case .create:
            guard var incoming = proposal.event else { throw MCPEventLibrary.Failure.invalidArguments }
            if let existing = event(byID: incoming.id) {
                guard MCPEventLibrary.contentFingerprint(existing) == MCPEventLibrary.contentFingerprint(incoming) else {
                    throw MCPEventLibrary.Failure.eventAlreadyExists
                }
                return
            }
            incoming.revision = 0
            guard try await upsert(incoming) != nil else { throw MCPEventLibrary.Failure.storageUnavailable }

        case .update:
            guard let patch = proposal.patch else { throw MCPEventLibrary.Failure.invalidArguments }
            guard let current = event(byID: proposal.eventID) else { throw MCPEventLibrary.Failure.eventNotFound }
            let target = try patch.applied(to: current)
            guard MCPEventLibrary.headerFingerprint(target) != MCPEventLibrary.headerFingerprint(current) else { return }
            guard try await upsert(target, expectedRevision: current.revision) != nil else {
                throw MCPEventLibrary.Failure.storageUnavailable
            }

        case .addGuests:
            guard let guests = proposal.guests, let batchID = proposal.batchID else {
                throw MCPEventLibrary.Failure.invalidArguments
            }
            guard let current = event(byID: proposal.eventID) else { throw MCPEventLibrary.Failure.eventNotFound }
            let preview = EventGuestBulkAdd.plan(guests.map(\.candidate), existing: current.guests)
            guard current.guests.count + preview.addCount + preview.possibleDuplicateCount
                    <= MCPEventLibrary.maximumGuestsPerEvent else {
                throw MCPEventLibrary.Failure.guestLimitExceeded
            }
            try await addGuests(
                guests.map(\.candidate),
                toEventID: current.id,
                expectedRevision: current.revision,
                provenance: .agent(batchID: batchID),
                needsReview: true
            )

        case .removeGuests:
            guard let removal = proposal.removal else { throw MCPEventLibrary.Failure.invalidArguments }
            guard let current = event(byID: proposal.eventID) else { throw MCPEventLibrary.Failure.eventNotFound }
            var updated = current
            updated.guests.removeAll(where: removal.matches)
            guard updated.guests.count != current.guests.count else { return }
            guard try await upsert(updated, expectedRevision: current.revision) != nil else {
                throw MCPEventLibrary.Failure.storageUnavailable
            }
        }
    }

    /// Proposals from AI clients waiting for review (only ever written while Events iCloud sync is on).
    nonisolated static func pendingAgentProposalCount() -> Int {
        (try? MCPEventReviewQueue(directory: MCPEventReviewQueue.defaultDirectory()).pendingProposals().count) ?? 0
    }
}
