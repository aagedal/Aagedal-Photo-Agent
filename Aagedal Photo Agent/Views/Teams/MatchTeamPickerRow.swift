import SwiftUI

/// Which button of the match row a quick pick is for.
nonisolated enum MatchTeamQuickPickSlot: Equatable, Sendable {
    case team1
    case team2
}

/// Pure rules behind the match row's Team 1 / Team 2 quick pick. Every change goes through the
/// same `setMatchTeams` / `setEventStartlist` calls the Match Setup sheet uses, so both produce
/// the same `MatchRoster`.
nonisolated enum MatchTeamQuickPick {
    /// What a pick asks the view model to save.
    enum Change: Equatable, Sendable {
        case teams(home: UUID?, away: UUID?, swapsShirtColors: Bool)
        case eventStartlist(UUID?)
    }

    /// Team 2 shows when Team 1 plays a team sport (or a Team 2 is already set). Individual
    /// events (athletics, cycling) have one start list and no opponent.
    static func showsSecondTeam(_ roster: MatchRoster?) -> Bool {
        guard let roster, roster.effectiveMode == .team else { return false }
        if roster.awayTeamSnapshot != nil { return true }
        guard let first = roster.homeTeamSnapshot else { return false }
        return first.effectiveSport.isTeamSport
    }

    /// The team shown on a slot's button.
    static func team(in slot: MatchTeamQuickPickSlot, of roster: MatchRoster?) -> Team? {
        guard let roster else { return nil }
        switch slot {
        case .team1: return roster.homeTeamSnapshot
        case .team2: return roster.effectiveMode == .team ? roster.awayTeamSnapshot : nil
        }
    }

    /// The change for picking `team` (nil clears the slot).
    static func change(picking team: Team?, for slot: MatchTeamQuickPickSlot, in roster: MatchRoster?) -> Change {
        let isTeamMatch = (roster?.effectiveMode ?? .team) == .team
        let currentHome = isTeamMatch ? roster?.homeTeamSnapshot : nil
        let currentAway = isTeamMatch ? roster?.awayTeamSnapshot : nil

        func keepingSwap(home: UUID?, away: UUID?) -> Change {
            // The shirt-colour swap belongs to one pairing; any other pairing starts unswapped.
            let samePairing = isTeamMatch && roster?.homeTeamID == home && roster?.awayTeamID == away
            return .teams(home: home, away: away,
                          swapsShirtColors: samePairing ? (roster?.swapsShirtColors ?? false) : false)
        }

        switch slot {
        case .team1:
            guard let team else {
                return isTeamMatch ? keepingSwap(home: nil, away: currentAway?.id) : .eventStartlist(nil)
            }
            guard team.effectiveSport.isTeamSport else { return .eventStartlist(team.id) }
            let away = currentAway.flatMap { opponent -> UUID? in
                opponent.id != team.id && MatchTeamFilter.areCompatible(team, opponent) ? opponent.id : nil
            }
            return keepingSwap(home: team.id, away: away)
        case .team2:
            let away = team?.id == currentHome?.id ? nil : team?.id
            return keepingSwap(home: currentHome?.id, away: away)
        }
    }

    /// Library teams offered for a slot, filtered by the search text. Team 1 offers every team
    /// plus individual-sport start lists; Team 2 only team-sport opponents of Team 1.
    static func candidates(
        for slot: MatchTeamQuickPickSlot,
        library: [Team],
        roster: MatchRoster?,
        query: String
    ) -> (teams: [Team], startLists: [Team]) {
        let teamSports = library.filter(\.effectiveSport.isTeamSport)
        switch slot {
        case .team1:
            let startLists = library.filter { !$0.effectiveSport.isTeamSport }
            return (MatchTeamFilter.search(teamSports, query: query),
                    MatchTeamFilter.search(startLists, query: query))
        case .team2:
            let home = team(in: .team1, of: roster)
            let options = MatchTeamFilter.options(
                from: teamSports, opponent: home, currentID: team(in: .team2, of: roster)?.id
            ).filter { $0.id != home?.id }
            return (MatchTeamFilter.search(options, query: query), [])
        }
    }

    /// A new library team from the search text. A trailing "(Kvinner)", "(Women)", "Men" etc.
    /// becomes the category; otherwise the opponent's category and sport are borrowed.
    static func newTeam(named text: String, for slot: MatchTeamQuickPickSlot, roster: MatchRoster?) -> Team? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let opponent = team(in: slot == .team1 ? .team2 : .team1, of: roster)
        let split = TeamCategory.splitTrailingCategory(from: trimmed)
        // Match Setup's home blue and away red.
        let defaultColor: TeamKitColor = slot == .team1
            ? TeamKitColor(r: 0.2, g: 0.4, b: 0.9)
            : TeamKitColor(r: 0.85, g: 0.2, b: 0.2)
        let sport = opponent?.effectiveSport.isTeamSport == true ? opponent?.sport : nil
        return Team(
            name: split?.name ?? trimmed,
            primaryColor: defaultColor,
            sport: sport,
            category: split?.category ?? opponent?.category
        )
    }

    /// Whether the search text already names a listed team, so no "Create" row is needed.
    static func hasExactMatch(_ text: String, in teams: [Team]) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return teams.contains {
            $0.name.trimmingCharacters(in: .whitespacesAndNewlines)
                .compare(trimmed, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        }
    }
}

// MARK: - Match row

/// Folders whose empty match row the photographer hid this session. The row shows by itself
/// only when the photos have shirt numbers; a folder with a match always shows it.
@MainActor @Observable
final class MatchRowVisibility {
    static let shared = MatchRowVisibility()
    private(set) var hiddenFolderPaths: Set<String> = []

    func isHidden(_ folderURL: URL?) -> Bool {
        folderURL.map { hiddenFolderPaths.contains($0.standardizedFileURL.path) } ?? false
    }

    func hide(_ folderURL: URL?) {
        guard let folderURL else { return }
        hiddenFolderPaths.insert(folderURL.standardizedFileURL.path)
    }

    /// Whether the face view shows the match row for the folder.
    static func showsRow(hasMatch: Bool, isSportsLens: Bool, hasJerseyNumbers: Bool, isHidden: Bool) -> Bool {
        hasMatch || ((isSportsLens || hasJerseyNumbers) && !isHidden)
    }
}

/// The match row of the expanded face view: Team 1 (and Team 2 for team sports) as buttons that
/// open a searchable quick pick, with the full Match Setup sheet one click away.
struct MatchTeamPickerRow: View {
    /// `row` is the bar above the face groups; `stacked` is the narrow version in the jersey
    /// review queue's empty state, without the Details button.
    enum Layout { case row, stacked }

    @Bindable var viewModel: FaceRecognitionViewModel
    let folderURL: URL?
    var layout: Layout = .row
    /// Hides the empty row for this folder (shown because the photos have shirt numbers).
    var onHide: (() -> Void)? = nil
    /// Opens the full Match Setup sheet, optionally in a given mode.
    var onOpenSetup: (MatchMode?) -> Void

    @State private var openSlot: MatchTeamQuickPickSlot?
    @State private var confirmsRemoval = false
    @State private var isRemoving = false

    private var roster: MatchRoster? { viewModel.matchRoster }

    var body: some View {
        switch layout {
        case .row: rowBody
        case .stacked: stackedBody
        }
    }

    private var stackedBody: some View {
        VStack(spacing: 6) {
            slotButton(.team1)
            if MatchTeamQuickPick.showsSecondTeam(roster) {
                Text("vs", comment: "Between the two teams of a match")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                slotButton(.team2)
            }
        }
        .disabled(folderURL == nil)
    }

    private var rowBody: some View {
        HStack(spacing: 10) {
            Image(systemName: "sportscourt")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            slotButton(.team1)
            if MatchTeamQuickPick.showsSecondTeam(roster) {
                Text("vs", comment: "Between the two teams of a match")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
                slotButton(.team2)
            } else if roster?.effectiveMode == .event, roster?.eventStartlist != nil {
                Text("Start list", comment: "Shown after an individual event's start list in the match row")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button("Details…") { onOpenSetup(nil) }
                .controlSize(.small)
                .help("Match Setup: team sheets, shirt colours and the 1–9 naming slots")
            if viewModel.hasMatchSetUp {
                Button {
                    if viewModel.folderPlayers.isEmpty { removeMatch() } else { confirmsRemoval = true }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .disabled(isRemoving)
                .help("Remove Match: this folder isn't a match. Names already given to faces stay.")
                .accessibilityLabel(Text("Remove Match"))
            } else if let onHide {
                Button(action: onHide) {
                    Image(systemName: "xmark")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("Hide the match row for this folder. Match Setup… in the menu brings it back.")
                .accessibilityLabel(Text("Hide Match Row"))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .disabled(folderURL == nil)
        .confirmationDialog("Remove the match from this folder?", isPresented: $confirmsRemoval) {
            Button("Remove Match", role: .destructive) { removeMatch() }
        } message: {
            Text("The \(viewModel.folderPlayers.count) numbers you named in this folder are removed too. Names already given to faces stay.")
        }
    }

    private func removeMatch() {
        guard let folderURL, !isRemoving else { return }
        isRemoving = true
        Task {
            await viewModel.removeMatch(folderURL: folderURL)
            isRemoving = false
        }
    }

    @ViewBuilder
    private func slotButton(_ slot: MatchTeamQuickPickSlot) -> some View {
        let team = MatchTeamQuickPick.team(in: slot, of: roster)
        let title = slot == .team1
            ? String(localized: "Team 1", comment: "First team of a match")
            : String(localized: "Team 2", comment: "Second team of a match")
        Button {
            openSlot = slot
        } label: {
            HStack(spacing: 7) {
                if let team {
                    TeamBadge(team: team, height: 14)
                    Text(team.name)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    TeamCategoryBadge(category: team.category)
                } else {
                    Image(systemName: "plus.circle")
                        .foregroundStyle(.secondary)
                    Text(title)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .frame(minWidth: 120, maxWidth: 360, alignment: .leading)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color.primary.opacity(team == nil ? 0.18 : 0.08),
                                  style: StrokeStyle(lineWidth: 1, dash: team == nil ? [3, 2] : []))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .layoutPriority(1)
        .help(team.map { String(localized: "\(title): \($0.name). Click to choose another team.") }
              ?? String(localized: "Choose \(title) from your Teams library, or create it"))
        .accessibilityLabel(team.map { "\(title): \($0.name)" } ?? title)
        .popover(isPresented: Binding(
            get: { openSlot == slot },
            set: { if !$0, openSlot == slot { openSlot = nil } }
        ), arrowEdge: .bottom) {
            MatchTeamPickerPopover(
                viewModel: viewModel,
                folderURL: folderURL,
                slot: slot,
                onOpenSetup: { mode in
                    openSlot = nil
                    onOpenSetup(mode)
                },
                onDone: { openSlot = nil }
            )
        }
    }
}

// MARK: - Quick pick popover

/// Search the Teams library and pick a team for one slot, create a team from the typed name, or
/// jump to a start list for an individual event.
struct MatchTeamPickerPopover: View {
    @Bindable var viewModel: FaceRecognitionViewModel
    let folderURL: URL?
    let slot: MatchTeamQuickPickSlot
    var onOpenSetup: (MatchMode?) -> Void
    var onDone: () -> Void

    @State private var store = RosterStore.shared
    @State private var query = ""
    @State private var highlighted = 0
    @State private var isSaving = false
    @State private var errorMessage: String?
    @FocusState private var searchFocused: Bool

    private enum Row: Identifiable, Equatable {
        case team(Team)
        case create(String)
        case startList
        case clear

        var id: String {
            switch self {
            case .team(let team): "team-\(team.id)"
            case .create(let name): "create-\(name)"
            case .startList: "start-list"
            case .clear: "clear"
            }
        }

        static func == (lhs: Row, rhs: Row) -> Bool { lhs.id == rhs.id }
    }

    private var candidates: (teams: [Team], startLists: [Team]) {
        MatchTeamQuickPick.candidates(for: slot, library: store.allTeams(), roster: viewModel.matchRoster, query: query)
    }

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Every selectable row in display order, for arrow-key navigation.
    private var rows: [Row] {
        let found = candidates
        var rows = found.teams.map(Row.team) + found.startLists.map(Row.team)
        if !trimmedQuery.isEmpty, !MatchTeamQuickPick.hasExactMatch(trimmedQuery, in: found.teams + found.startLists) {
            rows.append(.create(trimmedQuery))
        }
        if slot == .team1 { rows.append(.startList) }
        if MatchTeamQuickPick.team(in: slot, of: viewModel.matchRoster) != nil { rows.append(.clear) }
        return rows
    }

    var body: some View {
        let rows = rows
        let found = candidates
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(slot == .team1 ? "Search teams and start lists" : "Search opponents", text: $query)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .onSubmit { activate(rows[safe: highlighted]) }
                    .onKeyPress(.downArrow) { moveHighlight(1, count: rows.count); return .handled }
                    .onKeyPress(.upArrow) { moveHighlight(-1, count: rows.count); return .handled }
                    .onKeyPress(.escape) { onDone(); return .handled }
            }
            .padding(10)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 1) {
                        if !found.teams.isEmpty {
                            sectionHeader(slot == .team1 ? "Teams" : "Opponents")
                            ForEach(found.teams) { team in rowView(.team(team), in: rows) }
                        }
                        if !found.startLists.isEmpty {
                            sectionHeader("Start lists")
                            ForEach(found.startLists) { team in rowView(.team(team), in: rows) }
                        }
                        if found.teams.isEmpty && found.startLists.isEmpty {
                            Text(store.allTeams().isEmpty
                                 ? "Your Teams library is empty."
                                 : "No team matches “\(trimmedQuery)”.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                        }
                        let actions = rows.filter { if case .team = $0 { false } else { true } }
                        if !actions.isEmpty {
                            Divider().padding(.vertical, 4)
                            ForEach(actions) { row in rowView(row, in: rows) }
                        }
                    }
                    .padding(.vertical, 4)
                }
                .onChange(of: highlighted) { _, newValue in
                    if let row = rows[safe: newValue] { proxy.scrollTo(row.id) }
                }
            }
            .frame(maxHeight: 340)
            if let errorMessage {
                Divider()
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(10)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(width: 380)
        .disabled(isSaving)
        .onAppear { searchFocused = true }
        .onChange(of: query) { _, _ in highlighted = 0 }
        .task { await store.loadIfNeeded() }
    }

    private func sectionHeader(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.top, 6)
            .padding(.bottom, 2)
    }

    @ViewBuilder
    private func rowView(_ row: Row, in rows: [Row]) -> some View {
        let index = rows.firstIndex(of: row)
        let isHighlighted = index == highlighted
        let current = MatchTeamQuickPick.team(in: slot, of: viewModel.matchRoster)
        Button {
            activate(row)
        } label: {
            HStack(spacing: 8) {
                switch row {
                case .team(let team):
                    TeamBadge(team: team, height: 14)
                    Text(team.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    TeamCategoryBadge(category: team.category)
                    Spacer(minLength: 6)
                    Image(systemName: team.effectiveSport.symbolName)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .help(team.effectiveSport.displayName)
                    if team.id == current?.id {
                        Image(systemName: "checkmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                    }
                case .create(let name):
                    Image(systemName: "plus.circle.fill").foregroundStyle(Color.accentColor)
                    Text("Create team “\(name)”")
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let category = MatchTeamQuickPick.newTeam(named: name, for: slot, roster: viewModel.matchRoster)?.category {
                        TeamCategoryBadge(category: category)
                    }
                    Spacer(minLength: 0)
                case .startList:
                    Image(systemName: "figure.run").foregroundStyle(.secondary)
                    Text("Start list for athletes…")
                    Spacer(minLength: 0)
                case .clear:
                    Image(systemName: "xmark.circle").foregroundStyle(.secondary)
                    Text(slot == .team1 ? "Remove Team 1" : "Remove Team 2")
                    Spacer(minLength: 0)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isHighlighted ? Color.accentColor.opacity(0.16) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 4)
        .id(row.id)
        .onHover { hovering in
            if hovering, let index { highlighted = index }
        }
    }

    private func moveHighlight(_ delta: Int, count: Int) {
        guard count > 0 else { return }
        highlighted = min(max(highlighted + delta, 0), count - 1)
    }

    private func activate(_ row: Row?) {
        guard let row, !isSaving else { return }
        switch row {
        case .team(let team):
            apply(MatchTeamQuickPick.change(picking: team, for: slot, in: viewModel.matchRoster))
        case .create(let name):
            createAndPick(name)
        case .startList:
            onOpenSetup(.event)
        case .clear:
            apply(MatchTeamQuickPick.change(picking: nil, for: slot, in: viewModel.matchRoster))
        }
    }

    private func createAndPick(_ name: String) {
        guard let team = MatchTeamQuickPick.newTeam(named: name, for: slot, roster: viewModel.matchRoster) else { return }
        isSaving = true
        errorMessage = nil
        Task {
            do {
                try await store.upsert(team)
            } catch {
                isSaving = false
                errorMessage = String(localized: "Couldn't save the team. \(UserFacingErrorCause.sentence(for: error))")
                return
            }
            isSaving = false
            guard let saved = store.team(byID: team.id) else {
                errorMessage = String(localized: "The new team was saved, but couldn't be found in the Teams library.")
                return
            }
            apply(MatchTeamQuickPick.change(picking: saved, for: slot, in: viewModel.matchRoster))
        }
    }

    /// Saves through the same calls as the Match Setup sheet, then resolves names like it does.
    private func apply(_ change: MatchTeamQuickPick.Change) {
        guard let folderURL else { return }
        isSaving = true
        errorMessage = nil
        Task {
            let saved: Bool
            switch change {
            case .teams(let home, let away, let swaps):
                saved = await viewModel.setMatchTeams(
                    homeTeamID: home, awayTeamID: away, swapsShirtColors: swaps, folderURL: folderURL
                )
            case .eventStartlist(let id):
                saved = await viewModel.setEventStartlist(teamID: id, folderURL: folderURL)
            }
            isSaving = false
            guard !Task.isCancelled else { return }
            viewModel.runSportsResolution()
            if saved {
                onDone()
            } else {
                errorMessage = viewModel.errorMessage
                    ?? String(localized: "The match setup for this folder couldn't be saved.")
            }
        }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
