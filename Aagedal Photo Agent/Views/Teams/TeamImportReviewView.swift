import SwiftUI

/// Coordinates multiple Teams windows so a stale review cannot reject an import being accepted.
@MainActor
final class TeamImportReviewCoordinator {
    static let shared = TeamImportReviewCoordinator()
    private var active: Set<UUID> = []

    func decide(_ team: Team, accepted: Bool, destination: URL?, cloudEnabled: Bool,
                queue: MCPTeamReviewQueue, store: RosterStore = .shared,
                authorizationStore: MCPAuthorizationStore = MCPAuthorizationStore()) async throws {
        let proposal = MCPTeamReviewProposal(
            id: team.id,
            kind: .create,
            team: team,
            baseRevision: nil,
            submittedAt: team.createdAt
        )
        try await decide(
            proposal,
            accepted: accepted,
            destination: destination,
            cloudEnabled: cloudEnabled,
            queue: queue,
            store: store,
            authorizationStore: authorizationStore
        )
    }

    func decide(_ proposal: MCPTeamReviewProposal, accepted: Bool, destination: URL?, cloudEnabled: Bool,
                queue: MCPTeamReviewQueue, store: RosterStore = .shared,
                authorizationStore: MCPAuthorizationStore = MCPAuthorizationStore()) async throws {
        guard active.insert(proposal.id).inserted else { throw MCPProcessReservationError.busy }
        defer { active.remove(proposal.id) }
        let decision = try await Task.detached {
            switch proposal.kind {
            case .create: try queue.decision(for: proposal.team.id)
            case .update: try queue.updateDecision(for: proposal.id)
            }
        }.value
        if let decision {
            guard decision == (accepted ? "accepted" : "rejected") else { throw MCPTeamLibrary.Failure.teamAlreadyExists }
            return
        }
        if accepted {
            guard let destination else { throw MCPTeamLibrary.Failure.storageUnavailable }
            switch proposal.kind {
            case .create:
                try await store.importReviewedTeam(proposal.team, destination: destination, cloudEnabled: cloudEnabled,
                                                   authorizationStore: authorizationStore)
            case .update:
                try await store.applyReviewedTeamUpdate(proposal.team, changesStaff: proposal.changesStaff == true,
                                                        changesCategory: proposal.changesCategory == true,
                                                        changesEmblem: proposal.changesEmblem == true,
                                                        destination: destination, cloudEnabled: cloudEnabled,
                                                        authorizationStore: authorizationStore)
            }
        }
        try await Task.detached { try queue.finishProposal(proposal, accepted: accepted) }.value
    }
}

/// Reviews the exact captured roster (both new team creations and proposed updates to existing teams).
/// Only this UI initiates writes to the active library for reviewed MCP proposals.
struct TeamImportReviewView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var store = RosterStore.shared
    @State private var requests: [MCPTeamReviewProposal] = []
    @State private var selectedID: UUID?
    @State private var destination: URL?
    @State private var cloudEnabled = false
    @State private var busy = false
    @State private var errorMessage: String?

    private var selected: MCPTeamReviewProposal? { requests.first { $0.id == selectedID } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Review Team Imports").font(.title2)
            Text("Check the names, jersey numbers, staff and kit colours before adding or updating a team.")
                .foregroundStyle(.secondary)
            HStack {
                List(requests, selection: $selectedID) { proposal in
                    HStack(spacing: 8) {
                        Image(systemName: proposal.team.effectiveSport.symbolName)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 16)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(proposal.team.name)
                                    .lineLimit(1)
                                if proposal.kind == .update {
                                    Text("Update")
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Color.accentColor.opacity(0.16), in: Capsule())
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                            Text("\(proposal.team.roster.count) players · \(proposal.team.effectiveSport.displayName)")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .tag(proposal.id)
                }.frame(width: 240)
                if let proposal = selected {
                    let team = proposal.team
                    let existing = proposal.kind == .update ? store.team(byID: team.id) : nil
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Image(systemName: team.effectiveSport.symbolName)
                                .foregroundStyle(.secondary)
                            Text(team.name).font(.headline)
                            TeamCategoryBadge(category: team.category)
                            if proposal.kind == .update {
                                Text("Update to existing team")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        HStack {
                            if let emblem = team.emblem {
                                TeamEmblemView(emblem: emblem, height: 18).help("Emblem: \(emblem.layout.displayName)")
                            }
                            kit("Primary", team.primaryColor)
                            if let color = team.secondaryColor { kit("Alternate", color) }
                            if let color = team.goalkeeperColor { kit("Goalkeeper", color) }
                        }
                        if let existing {
                            updateSummary(existing: existing, proposed: team,
                                          changesStaff: proposal.changesStaff == true)
                        }
                        let showsStaff = proposal.kind == .create || proposal.changesStaff == true
                        List {
                            if showsStaff { staffSection(existing: existing, proposed: team) }
                            Section("Players") {
                                ForEach(team.roster) { player in
                                let oldName = existing?.player(forNumber: player.number)?.playerName
                                HStack {
                                    Text(String(player.number)).monospacedDigit().frame(width: 55, alignment: .trailing)
                                    Text(player.playerName)
                                    Spacer()
                                    if let existing {
                                        if oldName == nil {
                                            Text("Added")
                                                .font(.caption2.weight(.medium))
                                                .foregroundStyle(.green)
                                        } else if oldName != player.playerName {
                                            Text("Was: \(oldName!)")
                                                .font(.caption2)
                                                .foregroundStyle(.orange)
                                        }
                                        if existing.player(forNumber: player.number)?.knownPersonID != nil {
                                            Image(systemName: "person.crop.circle.badge.checkmark")
                                                .font(.caption)
                                                .foregroundStyle(.green)
                                                .help("Existing face link will be preserved")
                                        }
                                    }
                                }
                                }
                            }
                        }
                    }
                } else {
                    ContentUnavailableView("No Pending Import", systemImage: "person.3",
                        description: Text("Teams and updates submitted by your AI client will appear here for review."))
                }
            }
            Text(cloudEnabled ? String(localized: "Destination: iCloud Teams library. Accepted changes will sync to your devices.")
                              : String(localized: "Destination: local Teams library."))
                .font(.callout)
            if let errorMessage { Text(errorMessage).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Button("Refresh") { Task { await reload() } }
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Reject", role: .destructive) { decide(accepted: false) }.disabled(selected == nil)
                Button(selected?.kind == .update ? String(localized: "Apply Update") : String(localized: "Add Team")) { decide(accepted: true) }
                    .buttonStyle(.borderedProminent)
                    .disabled(selected == nil || destination == nil || ICloudSyncCoordinator.shared.isTeamsRouting)
            }
        }
        .padding(20)
        .frame(width: 800, height: 560)
        .disabled(busy)
        .interactiveDismissDisabled(busy)
        .task { await reload() }
    }

    @ViewBuilder
    private func updateSummary(existing: Team, proposed: Team, changesStaff: Bool) -> some View {
        let oldNumbers = Set(existing.roster.map(\.number))
        let newNumbers = Set(proposed.roster.map(\.number))
        let added = newNumbers.subtracting(oldNumbers).count
        let removed = oldNumbers.subtracting(newNumbers).count
        let renamed = proposed.roster.filter { p in
            if let old = existing.player(forNumber: p.number) { return old.playerName != p.playerName }
            return false
        }.count
        let summaryParts = [
            existing.name != proposed.name ? String(localized: "Name: \(existing.name) → \(proposed.name)") : nil,
            existing.effectiveSport != proposed.effectiveSport ? String(localized: "Sport: \(existing.effectiveSport.displayName) → \(proposed.effectiveSport.displayName)") : nil,
            existing.category != proposed.category ? String(localized: "Category: \(existing.category?.displayName ?? String(localized: "Unspecified", comment: "Team category: not set")) → \(proposed.category?.displayName ?? String(localized: "Unspecified", comment: "Team category: not set"))") : nil,
            added > 0 ? String(localized: "+\(added) added") : nil,
            renamed > 0 ? String(localized: "\(renamed) updated") : nil,
            removed > 0 ? String(localized: "−\(removed) removed") : nil,
            changesStaff ? String(localized: "Coaches & staff: \(existing.effectiveStaff.count) → \(proposed.effectiveStaff.count)") : nil,
        ].compactMap { $0 }
        if !summaryParts.isEmpty {
            Text(summaryParts.joined(separator: " · "))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    /// Staff in the proposal, plus anyone it would remove from the saved team.
    @ViewBuilder
    private func staffSection(existing: Team?, proposed: Team) -> some View {
        let current = existing?.effectiveStaff ?? []
        let staff = proposed.effectiveStaff
        let removed = current.filter { member in !staff.contains { $0.id == member.id } }
        if !staff.isEmpty || !removed.isEmpty {
            Section("Coaches & Staff") {
                ForEach(staff) { member in
                    let old = current.first { $0.id == member.id }
                    HStack {
                        Text(member.trimmedName)
                        Text(member.displayRole).foregroundStyle(.secondary)
                        Spacer()
                        if existing != nil, old == nil {
                            Text("Added").font(.caption2.weight(.medium)).foregroundStyle(.green)
                        } else if let old, old.displayRole != member.displayRole {
                            Text("Was: \(old.displayRole)").font(.caption2).foregroundStyle(.orange)
                        } else if let old, old.trimmedName != member.trimmedName {
                            Text("Was: \(old.trimmedName)").font(.caption2).foregroundStyle(.orange)
                        }
                    }
                }
                ForEach(removed) { member in
                    HStack {
                        Text(member.trimmedName).strikethrough()
                        Text(member.displayRole)
                        Spacer()
                        Text("Removed").font(.caption2.weight(.medium)).foregroundStyle(.red)
                    }
                    .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func kit(_ label: LocalizedStringKey, _ color: TeamKitColor) -> some View {
        HStack {
            Circle().fill(Color(red: color.r, green: color.g, blue: color.b)).frame(width: 16, height: 16)
            Text(label).font(.caption)
        }
    }

    private func reload() async {
        busy = true
        defer { busy = false }
        errorMessage = nil
        destination = nil
        let cloud = AppDefaults.store.bool(forKey: UserDefaultsKeys.teamsICloudEnabled)
        cloudEnabled = cloud
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                let queue = try MCPTeamReviewQueue(directory: MCPTeamReviewQueue.defaultDirectory())
                let requests = try queue.pendingProposals()
                let destination = cloud ? AppPaths.iCloudTeamsURL : RosterStore.localTeamsDirectory
                return (requests, destination)
            }.value
            requests = result.0
            if !requests.contains(where: { $0.id == selectedID }) { selectedID = requests.first?.id }
            guard cloud == AppDefaults.store.bool(forKey: UserDefaultsKeys.teamsICloudEnabled),
                  !ICloudSyncCoordinator.shared.isTeamsRouting else {
                errorMessage = String(localized: "Teams storage is changing. Refresh after the change finishes.")
                return
            }
            destination = result.1
            if let destination {
                await RosterStore.shared.refreshFromDisk(resolvedStorageURL: destination)
            }
            if destination == nil { errorMessage = String(localized: "iCloud is unavailable. Your request is still pending; try again when iCloud Drive is ready.") }
        } catch { errorMessage = error.localizedDescription }
    }

    private func decide(accepted: Bool) {
        guard let proposal = selected else { return }
        let reviewedDestination = destination
        let reviewedCloud = cloudEnabled
        busy = true
        errorMessage = nil
        Task {
            do {
                let queue = try MCPTeamReviewQueue(directory: MCPTeamReviewQueue.defaultDirectory())
                try await TeamImportReviewCoordinator.shared.decide(proposal, accepted: accepted,
                    destination: reviewedDestination, cloudEnabled: reviewedCloud, queue: queue)
                requests.removeAll { $0.id == proposal.id }
                selectedID = requests.first?.id
            } catch { errorMessage = error.localizedDescription }
            busy = false
        }
    }
}
