import SwiftUI

/// Coordinates multiple windows so a stale review cannot reject a change being applied.
@MainActor
final class EventImportReviewCoordinator {
    static let shared = EventImportReviewCoordinator()
    private var active: Set<UUID> = []

    func decide(_ proposal: MCPEventReviewProposal, accepted: Bool, cloudEnabled: Bool,
                queue: MCPEventReviewQueue, store: EventStore = .shared,
                authorizationStore: MCPAuthorizationStore = MCPAuthorizationStore()) async throws {
        guard active.insert(proposal.id).inserted else { throw MCPProcessReservationError.busy }
        defer { active.remove(proposal.id) }
        let decision = try await Task.detached { try queue.decision(for: proposal.id) }.value
        if let decision {
            guard decision == (accepted ? "accepted" : "rejected") else { throw MCPEventLibrary.Failure.eventAlreadyExists }
            return
        }
        if accepted {
            try await store.applyReviewedProposal(proposal, cloudEnabled: cloudEnabled, authorizationStore: authorizationStore)
        }
        try await Task.detached { try queue.finish(proposal, accepted: accepted) }.value
    }
}

/// Reviews event changes an AI client submitted while Events iCloud sync is on. Only this view
/// writes them to the library.
struct EventImportReviewView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var store = EventStore.shared
    @State private var requests: [MCPEventReviewProposal] = []
    @State private var selectedID: UUID?
    @State private var cloudEnabled = false
    @State private var busy = false
    @State private var errorMessage: String?

    private var selected: MCPEventReviewProposal? { requests.first { $0.id == selectedID } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Review Event Changes").font(.title2)
            Text("Check the event and the guest names before they are added to your library. Guests an AI client adds stay marked for review in the event.")
                .foregroundStyle(.secondary)
            HStack(alignment: .top) {
                List(requests, selection: $selectedID) { proposal in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(proposal.eventName).lineLimit(1)
                        Text(Self.summary(for: proposal))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .tag(proposal.id)
                }
                .frame(width: 250)
                if let proposal = selected {
                    detail(for: proposal)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                } else {
                    ContentUnavailableView(
                        String(localized: "No Pending Changes"),
                        systemImage: "ticket",
                        description: Text("Events and guest lists submitted by your AI client appear here for review.")
                    )
                }
            }
            Text(cloudEnabled
                 ? String(localized: "Destination: iCloud Events library. Applied changes sync to your devices.")
                 : String(localized: "Destination: local Events library."))
                .font(.callout)
            if let errorMessage {
                Text(errorMessage).foregroundStyle(.red).textSelection(.enabled)
            }
            HStack {
                Button(String(localized: "Refresh")) { Task { await reload() } }
                Spacer()
                Button(String(localized: "Close")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(String(localized: "Reject"), role: .destructive) { decide(accepted: false) }
                    .disabled(selected == nil)
                Button(String(localized: "Apply")) { decide(accepted: true) }
                    .buttonStyle(.borderedProminent)
                    .disabled(selected == nil || ICloudSyncCoordinator.shared.isEventsRouting)
            }
        }
        .padding(20)
        .frame(width: 800, height: 560)
        .disabled(busy)
        .interactiveDismissDisabled(busy)
        .task { await reload() }
    }

    static func summary(for proposal: MCPEventReviewProposal) -> String {
        switch proposal.kind {
        case .create:
            let count = proposal.event?.guests.count ?? 0
            return count == 0
                ? String(localized: "New event", comment: "Event change review: an AI client proposes a new event")
                : String(localized: "New event with \(EventLibraryFormatting.guestCount(count))", comment: "Event change review: new event and its guest count")
        case .update:
            return String(localized: "Change event details", comment: "Event change review: name, type, dates or venue")
        case .addGuests:
            return String(localized: "Add \(EventLibraryFormatting.guestCount(proposal.guests?.count ?? 0))", comment: "Event change review: guests to add, e.g. 'Add 12 guests'")
        case .removeGuests:
            return String(localized: "Remove guests", comment: "Event change review: guests to remove")
        }
    }

    @ViewBuilder
    private func detail(for proposal: MCPEventReviewProposal) -> some View {
        let current = store.event(byID: proposal.eventID)
        VStack(alignment: .leading, spacing: 8) {
            Text(proposal.eventName).font(.headline)
            switch proposal.kind {
            case .create:
                if let event = proposal.event {
                    Text(EventLibraryFormatting.subtitle(for: event)).font(.caption).foregroundStyle(.secondary)
                    guestList(event.guests.map { ($0.id.uuidString, $0.name, detailLine($0.role, $0.affiliation), nil as String?) })
                }
            case .update:
                if let patch = proposal.patch, let current, let target = try? patch.applied(to: current) {
                    headerChanges(from: current, to: target)
                } else {
                    Text("The event is no longer in the library.").foregroundStyle(.secondary)
                }
            case .addGuests:
                if let current, let guests = proposal.guests {
                    let plan = EventGuestBulkAdd.plan(guests.map(\.candidate), existing: current.guests)
                    Text(planSummary(plan)).font(.caption).foregroundStyle(.secondary)
                    guestList(plan.rows.map { row in
                        (String(row.id), row.candidate.name, detailLine(row.candidate.role, row.candidate.affiliation),
                         status(for: row.outcome, existing: current.guests, rows: plan.rows))
                    })
                } else {
                    Text("The event is no longer in the library.").foregroundStyle(.secondary)
                }
            case .removeGuests:
                if let current, let removal = proposal.removal {
                    let removing = current.guests.filter(removal.matches)
                    if removing.isEmpty {
                        Text("These guests are already gone.").foregroundStyle(.secondary)
                    } else {
                        guestList(removing.map { ($0.id.uuidString, $0.name, detailLine($0.role, $0.affiliation), nil as String?) })
                    }
                } else {
                    Text("The event is no longer in the library.").foregroundStyle(.secondary)
                }
            }
        }
    }

    private func detailLine(_ role: String?, _ affiliation: String?) -> String? {
        let parts = [role, affiliation].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func guestList(_ rows: [(id: String, name: String, detail: String?, status: String?)]) -> some View {
        List(rows, id: \.id) { row in
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.name)
                    if let detail = row.detail {
                        Text(detail).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if let status = row.status {
                    Text(status).font(.caption2.weight(.medium)).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func planSummary(_ plan: EventGuestBulkAdd.Plan) -> String {
        String(localized: "\(plan.addCount) new · \(plan.mergeCount) fill in existing guests · \(plan.possibleDuplicateCount) possible duplicates · \(plan.skipCount) already there",
               comment: "Event change review: what approving a guest batch would do")
    }

    private func status(for outcome: EventGuestBulkAdd.Outcome, existing: [EventGuest], rows: [EventGuestBulkAdd.Row]) -> String {
        func name(_ target: EventGuestBulkAdd.Target) -> String {
            switch target {
            case .existing(let id): existing.first { $0.id == id }?.name ?? ""
            case .row(let index): rows.first { $0.id == index }?.candidate.name ?? ""
            }
        }
        switch outcome {
        case .add:
            return String(localized: "New", comment: "Event change review: guest will be added")
        case .merge(let target, _):
            return String(localized: "Fills in \(name(target))", comment: "Event change review: row adds missing details to an existing guest")
        case .possibleDuplicate(let target):
            return String(localized: "Similar to \(name(target)), added separately", comment: "Event change review: possible duplicate, added as its own guest and flagged")
        case .skip:
            return String(localized: "Already there", comment: "Event change review: row matches an existing guest")
        }
    }

    @ViewBuilder
    private func headerChanges(from current: PhotoEvent, to target: PhotoEvent) -> some View {
        let changes: [(String, String, String)] = [
            (String(localized: "Name"), current.name, target.name),
            (String(localized: "Type"), current.kind.displayName, target.kind.displayName),
            (String(localized: "Dates"), EventLibraryFormatting.dateRange(for: current) ?? "–", EventLibraryFormatting.dateRange(for: target) ?? "–"),
            (String(localized: "Venue"), current.venue ?? "–", target.venue ?? "–"),
            (String(localized: "City"), current.city ?? "–", target.city ?? "–"),
        ].filter { $0.1 != $0.2 }
        if changes.isEmpty {
            Text("Nothing changes: the event already looks like this.").foregroundStyle(.secondary)
        } else {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                ForEach(changes, id: \.0) { change in
                    GridRow {
                        Text(change.0).foregroundStyle(.secondary)
                        Text(change.1).strikethrough()
                        Image(systemName: "arrow.right").foregroundStyle(.secondary)
                        Text(change.2)
                    }
                }
            }
        }
    }

    private func reload() async {
        busy = true
        defer { busy = false }
        errorMessage = nil
        cloudEnabled = AppDefaults.store.bool(forKey: UserDefaultsKeys.eventsICloudEnabled)
        do {
            requests = try await Task.detached(priority: .userInitiated) {
                try MCPEventReviewQueue(directory: MCPEventReviewQueue.defaultDirectory()).pendingProposals()
            }.value
            if !requests.contains(where: { $0.id == selectedID }) { selectedID = requests.first?.id }
            if ICloudSyncCoordinator.shared.isEventsRouting {
                errorMessage = String(localized: "Events storage is changing. Refresh after the change finishes.")
                return
            }
            await store.refreshFromDisk()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func decide(accepted: Bool) {
        guard let proposal = selected else { return }
        let reviewedCloud = cloudEnabled
        busy = true
        errorMessage = nil
        Task {
            do {
                let queue = try MCPEventReviewQueue(directory: MCPEventReviewQueue.defaultDirectory())
                try await EventImportReviewCoordinator.shared.decide(proposal, accepted: accepted,
                                                                     cloudEnabled: reviewedCloud, queue: queue)
                requests.removeAll { $0.id == proposal.id }
                selectedID = requests.first?.id
            } catch {
                errorMessage = error.localizedDescription
            }
            busy = false
        }
    }
}
