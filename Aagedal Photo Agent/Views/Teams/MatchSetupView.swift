import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Slot in Match Setup that an inline-created team will be assigned to automatically on save.
enum MatchSetupTeamSlot: Equatable, Sendable {
    case home
    case away
    case event

    var editorTitle: String {
        switch self {
        case .home: String(localized: "New Home Team")
        case .away: String(localized: "New Away Team")
        case .event: String(localized: "New Event Startlist")
        }
    }

    var saveButtonTitle: String {
        switch self {
        case .home: String(localized: "Save & Use as Home")
        case .away: String(localized: "Save & Use as Away")
        case .event: String(localized: "Save & Use Startlist")
        }
    }

    var namePlaceholder: String {
        switch self {
        case .home: String(localized: "e.g. Home FC")
        case .away: String(localized: "e.g. Away United")
        case .event: String(localized: "e.g. Oslo Half Marathon")
        }
    }

    var defaultKitColor: TeamKitColor {
        switch self {
        case .home: TeamKitColor(r: 0.2, g: 0.4, b: 0.9)
        case .away: TeamKitColor(r: 0.85, g: 0.2, b: 0.2)
        case .event: TeamKitColor(r: 0.2, g: 0.6, b: 0.5)
        }
    }
}

/// Pure, testable draft model for creating a reusable Team/Startlist inline inside Match Setup.
nonisolated struct InlineMatchTeamDraft: Equatable, Sendable {
    var name: String = ""
    var sport: TeamSport = .football
    var taggingKey: String = ""
    var primaryColor: TeamKitColor = TeamKitColor(r: 0.2, g: 0.4, b: 0.9)
    var rosterText: String = ""
    /// Comma-separated coach names; the first becomes head coach.
    var staffText: String = ""

    var parsedStaff: [TeamStaffMember] {
        staffText.split(whereSeparator: { $0 == "," || $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .enumerated()
            .map { index, name in
                TeamStaffMember(
                    name: name,
                    role: index == 0 ? TeamStaffMember.headCoachRole : TeamStaffMember.defaultRole
                )
            }
    }

    var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var parsedRoster: [RosterPlayer] {
        RosterTextImporter.merge(rosterText, into: [])
    }

    var canSave: Bool {
        !trimmedName.isEmpty
    }

    @discardableResult
    mutating func mergeImportedText(_ text: String) -> Bool {
        let incoming = RosterTextImporter.merge(text, into: [])
        guard !incoming.isEmpty else { return false }
        let merged = RosterTextImporter.merge(text, into: parsedRoster)
        rosterText = merged.map { "\($0.number) \($0.playerName)" }.joined(separator: "\n")
        return true
    }

    func makeTeam(id: UUID = UUID(), now: Date = Date()) -> Team {
        Team(
            id: id,
            name: trimmedName,
            primaryColor: primaryColor,
            sport: sport,
            taggingKey: Team.sanitizedTaggingKey(taggingKey),
            roster: parsedRoster,
            staff: parsedStaff,
            createdAt: now,
            updatedAt: now
        )
    }
}

/// Which library teams can be offered for one side of a match, given the other side.
nonisolated enum MatchTeamFilter {
    /// Teams face each other only within one sport. `.other` also covers teams whose sport was
    /// never set, so it stays compatible with everything.
    static func areCompatible(_ lhs: Team, _ rhs: Team) -> Bool {
        lhs.effectiveSport == rhs.effectiveSport
            || lhs.effectiveSport == .other
            || rhs.effectiveSport == .other
    }

    /// Options for a slot: never the opponent itself, and only compatible sports. The current
    /// selection is always kept so an older mismatched setup still shows what is selected.
    static func options(from teams: [Team], sport: TeamSport? = nil, opponent: Team?, currentID: UUID?) -> [Team] {
        teams.filter { team in
            if team.id == currentID { return true }
            if let sport, team.effectiveSport != sport { return false }
            guard let opponent else { return true }
            return team.id != opponent.id && areCompatible(team, opponent)
        }
    }

    /// Teams whose name or sport contains every word typed, ignoring case and accents. Names that
    /// start with the text come first.
    static func search(_ teams: [Team], query: String) -> [Team] {
        func folded(_ text: String) -> String {
            text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        }
        let query = folded(query.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !query.isEmpty else { return teams }
        let words = query.split(whereSeparator: \.isWhitespace)
        let matches = teams.filter { team in
            let text = folded("\(team.name) \(team.effectiveSport.displayName)")
            return words.allSatisfy { text.contains($0) }
        }
        return matches.filter { folded($0.name).hasPrefix(query) } + matches.filter { !folded($0.name).hasPrefix(query) }
    }

    /// The sports worth offering as a filter: only those with a team in the library.
    static func sports(in teams: [Team]) -> [TeamSport] {
        let present = Set(teams.map(\.effectiveSport))
        return TeamSport.allCases.filter(present.contains)
    }
}

/// Per-folder sports setup: choose a two-team match (pick home & away, check their
/// kit colours) or an individual event (pick one startlist; bibs resolve directly).
/// Teams can be created inline and assigned in one step without navigating into another sheet.
struct MatchSetupView: View {
    @Bindable var viewModel: FaceRecognitionViewModel
    let folderURL: URL?
    /// Opens on this mode instead of the saved one, e.g. `.event` from the match row's
    /// "Start list for athletes…" entry.
    var initialMode: MatchMode? = nil

    @State private var store = RosterStore.shared
    @State private var mode: MatchMode = .team
    /// Limits the team choices to one sport; nil shows every team.
    @State private var sportFilter: TeamSport?
    @State private var homeID: UUID?
    @State private var awayID: UUID?
    @State private var eventID: UUID?
    /// Kit colours changed here and not yet saved, by team. An edit counts only while the
    /// library still holds the colour it started from.
    @State private var kitEdits: [UUID: KitEdit] = [:]
    /// Shirt colours found in this folder's photos, mapped to the selected teams.
    @State private var shirtColors: TeamColorClusterer.ClusterResult?
    /// The teams and kit colours for which the photographer swapped the shirt colours.
    @State private var swappedMatchup: Matchup?
    @State private var showTeamsLibrary = false
    @State private var teamIDsBeforeLibrary: Set<UUID> = []

    // Inline team creation state
    @State private var activeCreationSlot: MatchSetupTeamSlot?
    @State private var draft = InlineMatchTeamDraft()
    @State private var draftParsedRosterCount = 0
    @State private var draftColor = Color(TeamKitColor(r: 0.2, g: 0.4, b: 0.9))
    @State private var isSavingInlineTeam = false
    @State private var inlineSaveRequestID: UUID?
    @State private var inlineErrorMessage: String?
    @State private var textImportTask: Task<Void, Never>?
    @State private var textImportRequestID: UUID?
    @State private var isSavingMatch = false
    @State private var matchSaveErrorMessage: String?

    @Environment(\.dismiss) private var dismiss

    private var teams: [Team] { store.allTeams() }

    private func selectedTeam(_ id: UUID?) -> Team? { id.flatMap { store.team(byID: $0) } }

    private struct KitEdit {
        let original: TeamKitColor
        var color: Color
    }

    /// The selected teams with their kit colours; a change means the shirts must be matched again.
    private struct Matchup: Equatable {
        let homeID: UUID
        let awayID: UUID
        let homeKits: [ColorRGB]
        let awayKits: [ColorRGB]
    }

    private var matchup: Matchup? {
        guard mode == .team, let home = teamWithKitEdit(homeID), let away = teamWithKitEdit(awayID) else { return nil }
        return Matchup(homeID: home.id, awayID: away.id, homeKits: home.kitColors, awayKits: away.kitColors)
    }

    private var swapsShirtColors: Bool { matchup != nil && swappedMatchup == matchup }

    private func kitEdit(for team: Team) -> KitEdit? {
        kitEdits[team.id].flatMap { $0.original == team.primaryColor ? $0 : nil }
    }

    /// The selected team as it will be saved, including a kit colour changed in this window.
    private func teamWithKitEdit(_ id: UUID?) -> Team? {
        guard var team = selectedTeam(id) else { return nil }
        if let edit = kitEdit(for: team) { team.primaryColor = edit.color.teamKitColor }
        return team
    }

    /// Saves kit colours changed here to the Teams library, so the match uses them.
    private func saveKitEdits() async throws {
        for id in [homeID, awayID].compactMap({ $0 }) {
            guard let stored = selectedTeam(id), kitEdit(for: stored) != nil,
                  let edited = teamWithKitEdit(id) else { continue }
            if !edited.primaryColor.isSameColor(as: stored.primaryColor) { try await store.upsert(edited) }
            kitEdits[id] = nil
        }
    }

    private func updateShirtColors() {
        guard let home = teamWithKitEdit(homeID), let away = teamWithKitEdit(awayID), mode == .team else {
            shirtColors = nil
            return
        }
        shirtColors = viewModel.shirtColorCluster(home: home, away: away)
    }

    private var hasSportMismatch: Bool {
        guard let home = selectedTeam(homeID), let away = selectedTeam(awayID) else { return false }
        return !MatchTeamFilter.areCompatible(home, away)
    }

    /// The team that limits a slot's choices. Away always follows Home. Home follows Away only
    /// while Home is empty, so Home can still be changed to another sport (which clears Away).
    private func limitingOpponent(for slot: MatchSetupTeamSlot) -> Team? {
        switch slot {
        case .home: homeID == nil ? selectedTeam(awayID) : nil
        case .away: selectedTeam(homeID)
        case .event: nil
        }
    }

    private func setHome(_ id: UUID?) {
        homeID = id
        if hasSportMismatch || (id != nil && id == awayID) { awayID = nil }
    }

    private func defaultDraftSport(for slot: MatchSetupTeamSlot) -> TeamSport {
        switch slot {
        case .home: selectedTeam(awayID)?.effectiveSport ?? sportFilter ?? .football
        case .away: selectedTeam(homeID)?.effectiveSport ?? sportFilter ?? .football
        case .event: sportFilter ?? .athletics
        }
    }

    /// Choosing a sport starts from that sport: teams from another one are deselected.
    private func setSportFilter(_ sport: TeamSport?) {
        sportFilter = sport
        guard let sport else { return }
        func keep(_ id: UUID?) -> UUID? { selectedTeam(id)?.effectiveSport == sport ? id : nil }
        if mode == .team {
            homeID = keep(homeID)
            awayID = keep(awayID)
        } else {
            eventID = keep(eventID)
        }
    }

    @ViewBuilder
    private var sportFilterPicker: some View {
        let sports = MatchTeamFilter.sports(in: teams)
        if sports.count > 1 {
            Picker("Sport", selection: Binding(get: { sportFilter }, set: { setSportFilter($0) })) {
                Text("All sports").tag(TeamSport?.none)
                Divider()
                ForEach(sports, id: \.self) { sport in
                    Label(sport.displayName, systemImage: sport.symbolName).tag(TeamSport?.some(sport))
                }
            }
            .labelsHidden()
            .fixedSize()
            .controlSize(.small)
            .disabled(activeCreationSlot != nil || isSavingInlineTeam || isSavingMatch)
            .help("Show only teams from one sport")
            .accessibilityLabel("Filter by sport")
        }
    }

    private var validTeamIDs: Set<UUID> { Set(teams.map(\.id)) }

    private var canSave: Bool {
        guard folderURL != nil, activeCreationSlot == nil, !isSavingMatch else { return false }
        let validIDs = validTeamIDs
        switch mode {
        case .team:
            let validHome = homeID.flatMap { validIDs.contains($0) ? $0 : nil }
            let validAway = awayID.flatMap { validIDs.contains($0) ? $0 : nil }
            // At least one team; if both are set they must differ. A photographer often only
            // carries their own squad's sheet — one team is enough to start resolving.
            guard validHome != nil || validAway != nil else { return false }
            if let validHome, let validAway, validHome == validAway { return false }
            if hasSportMismatch { return false }
            return true
        case .event:
            return eventID.map { validIDs.contains($0) } ?? false
        }
    }

    private var saveDisabledHint: String? {
        guard !canSave else { return nil }
        if activeCreationSlot != nil {
            return mode == .team
                ? String(localized: "Save the new team above first, or cancel.")
                : String(localized: "Save the new startlist above first, or cancel.")
        }
        if teams.isEmpty {
            return mode == .team
                ? String(localized: "Create at least one team above to resolve player names.")
                : String(localized: "Create a startlist above to resolve athlete names.")
        }
        if mode == .team, let homeID, let awayID, homeID == awayID {
            return String(localized: "Home and Away must be different teams.")
        }
        if mode == .team, hasSportMismatch {
            return String(localized: "Home and Away must play the same sport.")
        }
        return mode == .team
            ? String(localized: "Select or create at least one team.")
            : String(localized: "Select or create a startlist.")
    }

    /// As large as is useful for two full squads, but never larger than the screen.
    private var sheetSize: CGSize {
        let visible = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1280, height: 800)
        return CGSize(
            width: min(920, max(680, visible.width - 80)),
            height: min(860, max(520, visible.height - 100))
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // Match mode header card
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 12) {
                            Text("Type")
                                .font(.headline)
                            Spacer()
                            Picker("Type", selection: $mode) {
                                Text("Team match").tag(MatchMode.team)
                                Text("Individual event").tag(MatchMode.event)
                            }
                            .labelsHidden()
                            .pickerStyle(.segmented)
                            .frame(maxWidth: 280)
                            .disabled(isSavingInlineTeam || isSavingMatch)
                        }
                        Text(mode == .team
                             ? "Two teams that may share a number, told apart by kit colour."
                             : "One startlist — each bib number maps directly to an athlete, no team colour.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(14)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                    )

                    if mode == .team {
                        // First, so it is seen without scrolling past two squads.
                        if !viewModel.ambiguousNumberDetections.isEmpty {
                            ambiguousSection
                        }

                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text("Match teams")
                                    .font(.headline)
                                sportFilterPicker
                                if shirtColors != nil {
                                    Button {
                                        swappedMatchup = swapsShirtColors ? nil : matchup
                                    } label: {
                                        Label("Swap Shirt Colours", systemImage: "arrow.left.arrow.right")
                                    }
                                    .controlSize(.small)
                                    .disabled(activeCreationSlot != nil || isSavingMatch)
                                    .help("Use this if the shirts found in your photos are shown under the wrong team")
                                }
                                Spacer()
                                Button {
                                    openTeamsLibrary()
                                } label: {
                                    Label(teams.isEmpty ? "Open Teams Library…" : "Manage All Teams…",
                                          systemImage: "person.3.sequence")
                                }
                                .controlSize(.small)
                                .help("Edit rosters, kit colours and emblems, and review team imports")
                                .disabled(isSavingInlineTeam || isSavingMatch)
                            }

                            HStack(alignment: .top, spacing: 12) {
                                teamSlotCard(
                                    title: String(localized: "Home", comment: "Home team in a match"),
                                    selection: Binding(get: { homeID }, set: { setHome($0) }),
                                    slot: .home
                                )
                                teamSlotCard(title: String(localized: "Away", comment: "Away team in a match"), selection: $awayID, slot: .away)
                            }

                            Text(teams.isEmpty
                                 ? "Create a team above with jersey numbers and player names — it is saved to your Teams library and added to this match automatically."
                                 : "Pick existing teams or click New… to create one right here. Set both teams to tell same-number players apart by kit colour; one team is enough if you only need to tag that squad.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                    } else {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text("Startlist")
                                    .font(.headline)
                                sportFilterPicker
                                Spacer()
                                Button(teams.isEmpty ? "Open Teams Library…" : "Manage All Startlists…") {
                                    openTeamsLibrary()
                                }
                                .buttonStyle(.link)
                                .font(.caption)
                                .disabled(isSavingInlineTeam || isSavingMatch)
                            }

                            teamSlotCard(title: String(localized: "Athletes"), selection: $eventID, slot: .event)

                            Text("Pick an existing startlist or click New… to paste bib numbers and athlete names directly.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if let matchSaveErrorMessage {
                        Text(matchSaveErrorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
                .padding(16)
            }

            Divider()
            HStack(spacing: 12) {
                Button("Close") { dismiss() }
                    .disabled(isSavingInlineTeam || isSavingMatch)
                if viewModel.hasMatchSetUp, let folderURL {
                    Button("Remove Match") {
                        isSavingMatch = true
                        Task {
                            defer { isSavingMatch = false }
                            if await viewModel.removeMatch(folderURL: folderURL) {
                                dismiss()
                            } else {
                                matchSaveErrorMessage = viewModel.errorMessage
                            }
                        }
                    }
                    .disabled(isSavingInlineTeam || isSavingMatch)
                    .help("This folder isn't a match: remove its teams or start list. Names already given to faces stay.")
                }
                if let hint = saveDisabledHint {
                    Text(hint)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer()
                saveAndResolveButton
            }
            .padding()
        }
        // A fixed size: with a flexible frame the sheet opened at its minimum width, which left no
        // room for the two teams beside each other.
        .frame(width: mode == .team ? sheetSize.width : 580, height: sheetSize.height)
        .onChange(of: draft.rosterText) { _, _ in
            draftParsedRosterCount = draft.parsedRoster.count
        }
        .onChange(of: mode) { _, newMode in
            sportFilter = nil // a sport chosen for teams rarely has startlists, and vice versa
            // Keep any open inline creator aligned with the selected mode while preserving typed text.
            let targetSlot: MatchSetupTeamSlot = newMode == .team ? .home : .event
            if activeCreationSlot != nil {
                retargetInlineCreation(to: targetSlot)
            } else if teams.isEmpty {
                startInlineCreation(for: targetSlot)
            }
        }
        .task(id: folderURL) {
            await store.loadIfNeeded()
            guard let folderURL else { return }
            let roster = await viewModel.loadMatchRoster(for: folderURL)
            guard !Task.isCancelled else { return }
            mode = initialMode ?? roster?.effectiveMode ?? .team
            let validIDs = Set(store.allTeams().map(\.id))
            homeID = roster?.homeTeamID.flatMap { validIDs.contains($0) ? $0 : nil }
            awayID = roster?.awayTeamID.flatMap { validIDs.contains($0) ? $0 : nil }
            // Keep a saved swap only while both kit colours are still the ones it was made for.
            if let roster, roster.swapsShirtColors, let current = matchup,
               roster.homeTeamSnapshot?.kitColors == current.homeKits,
               roster.awayTeamSnapshot?.kitColors == current.awayKits {
                swappedMatchup = current
            }
            eventID = roster?.effectiveMode == .event
                ? roster?.homeTeamID.flatMap { validIDs.contains($0) ? $0 : nil }
                : nil

            // First-time guidance: when the Teams library is empty, open the inline
            // creator immediately so the user doesn't face empty dropdowns.
            if store.allTeams().isEmpty && activeCreationSlot == nil {
                startInlineCreation(for: mode == .team ? .home : .event)
            } else if initialMode == .event, eventID == nil, activeCreationSlot == nil,
                      !store.allTeams().contains(where: { !$0.effectiveSport.isTeamSport }) {
                // Asked for a start list and there is none yet: open the creator for one.
                startInlineCreation(for: .event)
            }
        }
        .task(id: matchup) {
            // Dragging in the colour panel changes this many times a second.
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled else { return }
            updateShirtColors()
        }
        .onDisappear {
            textImportTask?.cancel()
            textImportRequestID = nil
            inlineSaveRequestID = nil
        }
        .sheet(isPresented: $showTeamsLibrary, onDismiss: handleTeamsLibraryDismissed) {
            TeamsLibraryView()
        }
        .onChange(of: MatchTeamFilter.sports(in: teams)) { _, sports in
            // The last team of the filtered sport was deleted or moved to another sport.
            if let current = sportFilter, !sports.contains(current) { sportFilter = nil }
        }
    }

    @ViewBuilder
    private var saveAndResolveButton: some View {
        let button = Button("Save & Resolve") {
            guard let folderURL, !isSavingMatch else { return }
            isSavingMatch = true
            matchSaveErrorMessage = nil
            Task {
                defer { isSavingMatch = false }
                let saved: Bool
                switch mode {
                case .team:
                    let swaps = swapsShirtColors
                    do {
                        try await saveKitEdits()
                    } catch {
                        matchSaveErrorMessage = String(localized: "Couldn't save the kit colour. \(UserFacingErrorCause.sentence(for: error))")
                        return
                    }
                    if swaps { swappedMatchup = matchup }
                    saved = await viewModel.setMatchTeams(
                        homeTeamID: homeID,
                        awayTeamID: awayID,
                        swapsShirtColors: swaps,
                        folderURL: folderURL
                    )
                case .event:
                    saved = await viewModel.setEventStartlist(teamID: eventID, folderURL: folderURL)
                }
                guard !Task.isCancelled else { return }
                viewModel.runSportsResolution()
                if !saved {
                    matchSaveErrorMessage = viewModel.errorMessage
                        ?? String(localized: "The match setup for this folder couldn't be saved.")
                    return
                }
                // Close automatically when persistence and resolution complete without needing
                // manual ambiguous-number disambiguation.
                if viewModel.ambiguousNumberDetections.isEmpty {
                    dismiss()
                }
            }
        }
        .disabled(!canSave)

        // Only bind Return to Save & Resolve when the inline roster editor isn't active.
        if activeCreationSlot == nil {
            button.keyboardShortcut(.defaultAction)
        } else {
            button
        }
    }

    @ViewBuilder
    private func emptyLibraryCallout(slot: MatchSetupTeamSlot) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(mode == .team
                 ? "No teams saved yet. Create a team with jersey numbers and player names to use in this match."
                 : "No startlists saved yet. Create one with bib numbers and athlete names to use in this event.")
                .font(.callout)
                .foregroundStyle(.secondary)
            HStack {
                Button(mode == .team ? "Create First Team" : "Create Startlist") {
                    startInlineCreation(for: slot)
                }
                .buttonStyle(.borderedProminent)
                Button("Open Teams Library…") { openTeamsLibrary() }
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func teamSlotCard(title: String, selection: Binding<UUID?>, slot: MatchSetupTeamSlot) -> some View {
        let selectedTeam = selection.wrappedValue.flatMap { store.team(byID: $0) }
        let isCreatingHere = activeCreationSlot == slot
        let opponent = limitingOpponent(for: slot)
        let options = MatchTeamFilter.options(from: teams, sport: sportFilter, opponent: opponent, currentID: selection.wrappedValue)
        let fallbackPrefix: String = switch slot {
        case .home: "h"
        case .away: "a"
        case .event: "b"
        }

        VStack(alignment: .leading, spacing: 10) {
            if slot != .event, !isCreatingHere, let team = teamWithKitEdit(selection.wrappedValue) {
                kitColorHeader(team, slot: slot)
            }

            // Card header: side title + player count + tag prefix
            HStack(spacing: 8) {
                if slot == .event, let selectedTeam {
                    TeamBadge(team: selectedTeam, height: 11)
                } else {
                    Image(systemName: slot == .event ? "list.number" : "tshirt")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 4)
                if let selectedTeam, !isCreatingHere {
                    let count = selectedTeam.roster.count
                    Text(slot == .event
                         ? (count == 1 ? String(localized: "1 athlete") : String(localized: "\(count) athletes"))
                         : (count == 1 ? String(localized: "1 player") : String(localized: "\(count) players")))
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.primary.opacity(0.06), in: Capsule())

                    let prefix = selectedTeam.effectiveTaggingKey ?? fallbackPrefix
                    Text("@\(prefix)#")
                        .font(.system(.caption2, design: .monospaced).weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                        .help("Type @\(prefix)<number> in captions to mention a player from \(selectedTeam.name)")
                }
            }

            // Team selector + New button
            if !teams.isEmpty {
                HStack(spacing: 8) {
                    TeamPickerField(title: title, teams: options, selection: selection)
                    .disabled(isSavingInlineTeam || isSavingMatch)

                    Button(isCreatingHere ? "Creating…" : "New…") {
                        startInlineCreation(for: slot)
                    }
                    .controlSize(.small)
                    .disabled(isCreatingHere || isSavingInlineTeam || isSavingMatch)
                    .help(slot == .event
                          ? String(localized: "Create a new startlist and assign it to \(title)")
                          : String(localized: "Create a new team and assign it to \(title)"))
                }
                if let opponent, opponent.effectiveSport != .other, selectedTeam == nil, !isCreatingHere {
                    Text("Showing \(opponent.effectiveSport.displayName.inlineNounForm) teams, to match \(opponent.name)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if !isCreatingHere {
                emptyLibraryCallout(slot: slot)
            }

            if isCreatingHere {
                Divider()
                inlineTeamCreator(for: slot)
            } else if let selectedTeam {
                Divider()
                selectedTeamRosterPreview(selectedTeam, fallbackPrefix: fallbackPrefix, isEvent: slot == .event)
            } else if !teams.isEmpty {
                Text(slot == .event
                     ? String(localized: "No startlist selected.")
                     : slot == .home
                        ? String(localized: "No home team selected yet.")
                        : String(localized: "No away team selected yet."))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, minHeight: 56, alignment: .center)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(
                    isCreatingHere ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.08),
                    lineWidth: 1
                )
        )
    }

    /// The kit colour across the top of a team's card, with a note on whether it fits the photos.
    @ViewBuilder
    private func kitColorHeader(_ team: Team, slot: MatchSetupTeamSlot) -> some View {
        let opponent = teamWithKitEdit(slot == .home ? awayID : homeID)
        let check = KitColorCheck.evaluate(
            side: slot == .home ? .home : .away, team: team, opponent: opponent,
            cluster: shirtColors, swapped: swapsShirtColors
        )
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 3) {
                kitBand(Color(team.primaryColor), label: String(localized: "Kit colour"))
                if let alternate = team.secondaryColor {
                    kitBand(Color(alternate), label: String(localized: "Alternate kit")).frame(width: 52)
                }
                if let goalkeeper = team.goalkeeperColor {
                    kitBand(Color(goalkeeper), label: String(localized: "Goalkeeper kit")).frame(width: 52)
                }
            }
            .frame(height: 28)

            HStack(alignment: .top, spacing: 6) {
                VStack(alignment: .leading, spacing: 6) {
                    kitCheckNote(check)
                    if case .doesNotMatch(let seen) = check {
                        Button("Use Colour from Photos") { setKitColor(Color(seen), for: team.id) }
                            .controlSize(.small)
                            .disabled(isSavingInlineTeam || isSavingMatch)
                            .help("Set \(team.name)'s kit colour to the shirt colour found in your photos")
                    }
                }
                Spacer(minLength: 4)
                ColorPicker("Kit colour", selection: Binding(
                    get: { Color(team.primaryColor) },
                    set: { setKitColor($0, for: team.id) }
                ), supportsOpacity: false)
                .labelsHidden()
                .disabled(isSavingInlineTeam || isSavingMatch)
                .help("Change \(team.name)'s kit colour. It is saved to the Teams library when you press Save & Resolve.")
            }
            .frame(minHeight: 34, alignment: .top)
        }
    }

    private func setKitColor(_ color: Color, for teamID: UUID) {
        guard let stored = selectedTeam(teamID) else { return }
        kitEdits[teamID] = KitEdit(original: stored.primaryColor, color: color)
    }

    private func kitBand(_ color: Color, label: String) -> some View {
        RoundedRectangle(cornerRadius: 6)
            .fill(color)
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.secondary.opacity(0.4), lineWidth: 1))
            .help(label)
            .accessibilityElement()
            .accessibilityLabel(label)
    }

    @ViewBuilder
    private func kitCheckNote(_ check: KitColorCheck) -> some View {
        switch check {
        case .notUsed:
            kitNote("Kit colour is used once both teams are set.", symbol: "info.circle", tint: .secondary)
        case .notCompared:
            kitNote("Must match the shirts worn in this match for jersey matching to work.",
                    symbol: "exclamationmark.circle", tint: .accentColor)
        case .kitsLookAlike:
            kitNote("Both teams have nearly the same kit colour, so shared numbers can't be told apart.",
                    symbol: "exclamationmark.triangle.fill", tint: .orange)
        case .matches(let seen):
            kitNote("Shirt colour found in your photos. It fits the kit colour above.", symbol: "checkmark.circle.fill", tint: .green, seen: seen)
        case .doesNotMatch(let seen):
            kitNote("Shirt colour found in your photos. It doesn't fit the kit colour above.",
                    symbol: "exclamationmark.triangle.fill", tint: .orange, seen: seen)
        case .photosLookAlike(let seen):
            kitNote("Shirt colour found in your photos. Both teams' shirts look alike, so check this is the right team.",
                    symbol: "exclamationmark.triangle.fill", tint: .orange, seen: seen)
        }
    }

    private func kitNote(_ text: LocalizedStringKey, symbol: String, tint: Color, seen: ColorRGB? = nil) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
            if let seen {
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color(seen))
                    .frame(width: 22, height: 14)
                    .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(.secondary.opacity(0.4), lineWidth: 1))
                    .help("Shirt colour found in your photos")
                    .accessibilityLabel("Shirt colour found in your photos")
            }
            Text(text)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.caption)
    }

    @ViewBuilder
    private func selectedTeamRosterPreview(
        _ team: Team,
        fallbackPrefix: String,
        isEvent: Bool
    ) -> some View {
        let sortedRoster = team.roster.sorted { ($0.number, $0.playerName) < ($1.number, $1.playerName) }
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Label(team.effectiveSport.displayName, systemImage: team.effectiveSport.symbolName)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if sortedRoster.isEmpty {
                Text(isEvent
                     ? String(localized: "No athletes in roster yet. Add them in Manage All Teams…")
                     : String(localized: "No players in roster yet. Add them in Manage All Teams…"))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .padding(.vertical, 8)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(sortedRoster) { player in
                            let tag = team.mentionTag(forNumber: player.number, fallbackPrefix: fallbackPrefix)
                            HStack(spacing: 6) {
                                Text("#\(player.number)")
                                    .font(.body.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 44, alignment: .trailing)
                                Text(player.playerName)
                                    .font(.body)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Spacer(minLength: 4)
                                if let tag {
                                    Text("@\(tag)")
                                        .font(.system(.caption, design: .monospaced))
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .padding(.vertical, 1)
                        }
                    }
                }
                .frame(height: max(160, sheetSize.height - 490))
            }

            if !team.effectiveStaff.isEmpty {
                Divider()
                ForEach(team.effectiveStaff) { member in
                    HStack(spacing: 6) {
                        Text(member.trimmedName)
                            .font(.body)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text(member.displayRole)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func inlineTeamCreator(for slot: MatchSetupTeamSlot) -> some View {
        let parsedCount = draftParsedRosterCount

        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(slot.editorTitle, systemImage: slot == .event ? "list.number" : "tshirt")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if !teams.isEmpty {
                    Button("Cancel") {
                        cancelInlineCreation()
                    }
                    .controlSize(.small)
                    .disabled(isSavingInlineTeam)
                }
            }

            if teams.isEmpty {
                Text(slot == .event
                     ? "Step 1: Add your startlist below. It will be saved and selected for this event automatically."
                     : "Step 1: Add a team below. It will be saved to your library and added to this match automatically.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Name")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                TextField("Name", text: $draft.name, prompt: Text(slot.namePlaceholder))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .disabled(isSavingInlineTeam)
            }

            if slot != .event {
                HStack(alignment: .bottom, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Sport")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        Picker("Sport", selection: $draft.sport) {
                            ForEach(TeamSport.allCases, id: \.self) { sport in
                                Label(sport.displayName, systemImage: sport.symbolName).tag(sport)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .disabled(isSavingInlineTeam)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Kit colour")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        ColorPicker("Kit colour", selection: $draftColor, supportsOpacity: false)
                            .labelsHidden()
                            .frame(height: 24)
                            .disabled(isSavingInlineTeam)
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text("Tagging key (optional)")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if let key = Team.sanitizedTaggingKey(draft.taggingKey) {
                            Text("@\(key)7")
                                .font(.system(.caption2, design: .monospaced).weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.accentColor.opacity(0.12), in: Capsule())
                        } else if !draft.taggingKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Text("2–4 letters")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }
                    }
                    TextField("Tagging key", text: $draft.taggingKey, prompt: Text("e.g. vg (2–4 letters for @vg7)"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .disabled(isSavingInlineTeam)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(slot == .event ? "Bib numbers & athletes" : "Jersey numbers & players")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(slot == .event
                         ? (parsedCount == 1 ? String(localized: "1 athlete") : String(localized: "\(parsedCount) athletes"))
                         : (parsedCount == 1 ? String(localized: "1 player") : String(localized: "\(parsedCount) players")))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(parsedCount > 0 ? .secondary : .tertiary)
                    Button("Import .txt…") {
                        importRosterTextFile()
                    }
                    .controlSize(.small)
                    .disabled(isSavingInlineTeam)
                    RosterTextFormatInfoButton(isEventStartlist: slot == .event)
                }

                ZStack(alignment: .topLeading) {
                    TextEditor(text: $draft.rosterText)
                        .font(.system(.callout, design: .monospaced))
                        .frame(minHeight: 110, maxHeight: 170)
                        .scrollContentBackground(.hidden)
                        .padding(4)
                        .background(.background, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(.separator)
                        )
                        .disabled(isSavingInlineTeam)
                    if draft.rosterText.isEmpty {
                        Text(slot == .event
                             ? "One per line, e.g.\n101 Jakob Ingebrigtsen\n102 Karsten Warholm"
                             : "One per line, e.g.\n9 Erling Haaland\n10 Martin Ødegaard")
                            .font(.system(.callout, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .allowsHitTesting(false)
                    }
                }
            }

            if slot != .event {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Coaches (optional, comma-separated)")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    TextField("Coaches", text: $draft.staffText, prompt: Text("Head coach, assistant coach"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .disabled(isSavingInlineTeam)
                }
            }

            if let inlineErrorMessage {
                Text(inlineErrorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                if !teams.isEmpty {
                    Spacer()
                } else {
                    Text(slot == .event
                         ? "You can also add athletes later in Teams Library."
                         : "You can also add players later in Teams Library.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    Spacer()
                }
                Button {
                    saveInlineTeam(for: slot)
                } label: {
                    if isSavingInlineTeam {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(slot.saveButtonTitle)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!draft.canSave || isSavingInlineTeam)
            }
        }
    }

    private func startInlineCreation(for slot: MatchSetupTeamSlot) {
        textImportTask?.cancel()
        textImportRequestID = nil
        inlineErrorMessage = nil
        draft = InlineMatchTeamDraft(
            name: "",
            sport: defaultDraftSport(for: slot),
            primaryColor: slot.defaultKitColor,
            rosterText: ""
        )
        draftParsedRosterCount = 0
        draftColor = Color(slot.defaultKitColor)
        activeCreationSlot = slot
    }

    private func retargetInlineCreation(to slot: MatchSetupTeamSlot) {
        inlineErrorMessage = nil
        draft.sport = defaultDraftSport(for: slot)
        draft.primaryColor = slot.defaultKitColor
        draftColor = Color(slot.defaultKitColor)
        activeCreationSlot = slot
    }

    private func cancelInlineCreation() {
        textImportTask?.cancel()
        textImportRequestID = nil
        inlineErrorMessage = nil
        activeCreationSlot = nil
    }

    private func saveInlineTeam(for slot: MatchSetupTeamSlot) {
        guard draft.canSave, !isSavingInlineTeam else { return }
        textImportTask?.cancel()
        textImportRequestID = nil
        draft.primaryColor = draftColor.teamKitColor
        let team = draft.makeTeam()
        let requestID = UUID()
        inlineSaveRequestID = requestID
        isSavingInlineTeam = true
        inlineErrorMessage = nil

        Task { @MainActor in
            defer {
                if inlineSaveRequestID == requestID {
                    isSavingInlineTeam = false
                    inlineSaveRequestID = nil
                }
            }
            do {
                try await store.upsert(team)
                guard inlineSaveRequestID == requestID else { return }
                guard store.team(byID: team.id) != nil else {
                    inlineErrorMessage = slot == .event
                        ? String(localized: "Couldn't save startlist: storage changed while saving. Please try again.")
                        : String(localized: "Couldn't save team: storage changed while saving. Please try again.")
                    return
                }
                switch slot {
                case .home:
                    setHome(team.id)
                case .away:
                    awayID = team.id
                    if homeID == team.id { homeID = nil }
                case .event:
                    eventID = team.id
                }
                activeCreationSlot = nil
                draft = InlineMatchTeamDraft()
                draftParsedRosterCount = 0
            } catch {
                guard inlineSaveRequestID == requestID else { return }
                let cause = UserFacingErrorCause.sentence(for: error)
                inlineErrorMessage = slot == .event
                    ? String(localized: "Couldn't save startlist. \(cause)")
                    : String(localized: "Couldn't save team. \(cause)")
            }
        }
    }

    private func importRosterTextFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.plainText, .text]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.title = String(localized: "Import Roster Text")
        guard panel.runModal() == .OK, let url = panel.url else { return }

        textImportTask?.cancel()
        let requestID = UUID()
        textImportRequestID = requestID
        inlineErrorMessage = nil
        textImportTask = Task { @MainActor in
            do {
                let result = try await TextFileImportService.shared.loadText(
                    from: url,
                    requestID: requestID
                )
                guard textImportRequestID == requestID else { return }
                if case .loaded(let snapshot) = result {
                    if draft.mergeImportedText(snapshot.text) {
                        draftParsedRosterCount = draft.parsedRoster.count
                    } else {
                        inlineErrorMessage = String(localized: "No valid rows found in \(url.lastPathComponent). Expected one entry per line (number then name).")
                    }
                }
            } catch {
                guard textImportRequestID == requestID else { return }
                inlineErrorMessage = UserFacingErrorCause.sentence(for: error)
            }
            guard textImportRequestID == requestID else { return }
            textImportRequestID = nil
            textImportTask = nil
        }
    }

    private func openTeamsLibrary() {
        teamIDsBeforeLibrary = Set(teams.map(\.id))
        showTeamsLibrary = true
    }

    private func handleTeamsLibraryDismissed() {
        textImportTask?.cancel()
        textImportRequestID = nil

        // Prune any team IDs deleted while the Teams library sheet was open.
        let validIDs = Set(teams.map(\.id))
        if let currentHome = homeID, !validIDs.contains(currentHome) { homeID = nil }
        if let currentAway = awayID, !validIDs.contains(currentAway) { awayID = nil }
        if let currentEvent = eventID, !validIDs.contains(currentEvent) { eventID = nil }

        // If the user created a single new team inside the library sheet and a match slot is
        // still empty, select it automatically so they don't have to hunt for it in the picker.
        let addedTeams = teams.filter { !teamIDsBeforeLibrary.contains($0.id) }
        if addedTeams.count == 1, let newTeam = addedTeams.first {
            switch mode {
            case .team:
                if homeID == nil {
                    if selectedTeam(awayID).map({ MatchTeamFilter.areCompatible($0, newTeam) }) ?? true {
                        homeID = newTeam.id
                    }
                } else if awayID == nil, homeID != newTeam.id,
                          selectedTeam(homeID).map({ MatchTeamFilter.areCompatible($0, newTeam) }) ?? true {
                    awayID = newTeam.id
                }
            case .event:
                if eventID == nil {
                    eventID = newTeam.id
                }
            }
            activeCreationSlot = nil
        } else if teams.isEmpty && activeCreationSlot == nil {
            startInlineCreation(for: mode == .team ? .home : .event)
        }
    }

    private var ambiguousSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Resolve ambiguous numbers")
                .font(.headline)
            Text("These numbers exist on both teams and the kit colour was unclear. Pick a side.")
                .font(.callout)
                .foregroundStyle(.secondary)
            ForEach(viewModel.ambiguousNumberDetections) { det in
                HStack {
                    Text("#\(det.number)")
                        .font(.title3.monospacedDigit())
                        .frame(width: 44, alignment: .leading)
                    Text(det.imageURL.lastPathComponent)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button(homeName(det.number)) { viewModel.assignSide(.home, toNumberDetection: det.id) }
                    Button(awayName(det.number)) { viewModel.assignSide(.away, toNumberDetection: det.id) }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private func homeName(_ number: Int) -> String {
        viewModel.matchRoster?.homeTeamSnapshot?.player(forNumber: number)?.playerName ?? String(localized: "Home", comment: "Home team in a match")
    }

    private func awayName(_ number: Int) -> String {
        viewModel.matchRoster?.awayTeamSnapshot?.player(forNumber: number)?.playerName ?? String(localized: "Away", comment: "Away team in a match")
    }
}

/// Info button with a popover explaining the accepted plain-text roster (.txt) format.
struct RosterTextFormatInfoButton: View {
    var isEventStartlist: Bool = false
    @State private var showPopover = false

    var body: some View {
        Button {
            showPopover.toggle()
        } label: {
            Image(systemName: "info.circle")
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .help("Supported .txt roster format")
        .accessibilityLabel("Supported roster text file format")
        .popover(isPresented: $showPopover, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                Text(isEventStartlist ? "Startlist .txt Format" : "Roster .txt Format")
                    .font(.headline)

                Text(isEventStartlist
                     ? String(localized: "Use a plain text (.txt) file with one athlete per line — number first, then name:")
                     : String(localized: "Use a plain text (.txt) file with one player per line — number first, then name:"))
                    .font(.callout)
                    .foregroundStyle(.secondary)

                Text(isEventStartlist
                     ? "101 Jakob Ingebrigtsen\n102, Karsten Warholm\n103\tNarve Gilje Nordås"
                     : "9 Erling Haaland\n10, Martin Ødegaard\n7\tJoshua King")
                    .font(.system(.callout, design: .monospaced))
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))

                VStack(alignment: .leading, spacing: 4) {
                    Text("• Separate number and name with a space, comma, or tab.")
                    Text("• Numbers from 0 to 9999 are supported.")
                    Text("• Blank lines and header lines without a number are ignored.")
                    Text("• Importing again merges by number and updates names.")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .padding(14)
            .frame(width: 320)
        }
    }
}
