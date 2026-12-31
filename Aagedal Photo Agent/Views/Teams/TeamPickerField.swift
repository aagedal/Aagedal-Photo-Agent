import SwiftUI

/// Chooses one library team from a searchable list. Each row leads with the team's kit colours
/// and sport, so teams with similar names can be told apart at a glance.
struct TeamPickerField: View {
    let title: String
    let teams: [Team]
    @Binding var selection: UUID?
    var placeholder = String(localized: "Choose…")
    @State private var isPresented = false

    private var selectedTeam: Team? { teams.first { $0.id == selection } }

    var body: some View {
        Button { isPresented = true } label: {
            HStack(spacing: 8) {
                if let selectedTeam {
                    TeamPickerLabel(team: selectedTeam)
                } else {
                    Text(placeholder).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.bordered)
        .accessibilityLabel(title)
        .accessibilityValue(selectedTeam?.name ?? String(localized: "None", comment: "No team selected"))
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            TeamPickerList(teams: teams, selection: selection) { id in
                isPresented = false
                if id != selection { selection = id }
            }
        }
    }
}

private struct TeamPickerLabel: View {
    let team: Team

    var body: some View {
        HStack(spacing: 8) {
            if let emblem = team.emblem { TeamEmblemView(emblem: emblem, height: 16) }
            TeamKitSwatch(team: team)
            Image(systemName: team.effectiveSport.symbolName)
                .foregroundStyle(.secondary)
                .frame(width: 18)
                .help(team.effectiveSport.displayName)
                .accessibilityLabel(team.effectiveSport.displayName)
            Text(team.name.isEmpty ? String(localized: "Untitled Team") : team.name)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}

/// A team's kit colour, with the alternate kit beside it when there is one.
private struct TeamKitSwatch: View {
    let team: Team

    var body: some View {
        HStack(spacing: 0) {
            Color(team.primaryColor)
            if let alternate = team.secondaryColor {
                Color(alternate).frame(width: 8)
            }
        }
        .frame(width: 24, height: 16)
        .clipShape(RoundedRectangle(cornerRadius: 3))
        .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(.secondary.opacity(0.5), lineWidth: 1))
        .accessibilityHidden(true)
    }
}

private struct TeamPickerList: View {
    let teams: [Team]
    let selection: UUID?
    let onPick: (UUID?) -> Void

    @State private var query = ""
    @State private var highlightedID: UUID?
    @FocusState private var searchFocused: Bool

    private var matches: [Team] { MatchTeamFilter.search(teams, query: query) }

    var body: some View {
        let matches = matches
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search by name or sport", text: $query)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .onSubmit {
                        if let id = highlightedID, matches.contains(where: { $0.id == id }) { onPick(id) }
                    }
                    .onKeyPress(.upArrow) { moveHighlight(-1) }
                    .onKeyPress(.downArrow) { moveHighlight(1) }
            }
            .padding(10)
            Divider()
            if matches.isEmpty {
                Text(query.isEmpty ? "No teams to choose from" : "No teams match “\(query)”")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 80)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 1) {
                            ForEach(matches) { row($0) }
                        }
                        .padding(6)
                    }
                    .frame(height: min(340, CGFloat(matches.count) * 31 + 12))
                    .onChange(of: highlightedID) { _, id in
                        if let id { proxy.scrollTo(id) }
                    }
                }
            }
            if selection != nil {
                Divider()
                Button("Clear Selection") { onPick(nil) }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
        }
        .frame(width: 340)
        .onAppear {
            highlightedID = selection ?? matches.first?.id
            searchFocused = true
        }
        .onChange(of: query) { _, _ in highlightedID = self.matches.first?.id }
    }

    private func row(_ team: Team) -> some View {
        let isHighlighted = team.id == highlightedID
        return Button { onPick(team.id) } label: {
            HStack(spacing: 6) {
                TeamPickerLabel(team: team)
                Spacer(minLength: 8)
                if !team.roster.isEmpty {
                    Text("\(team.roster.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .help("Players on the team sheet")
                }
                Image(systemName: "checkmark")
                    .font(.caption.weight(.semibold))
                    .opacity(team.id == selection ? 1 : 0)
            }
            .padding(.horizontal, 8)
            .frame(height: 30)
            .background(isHighlighted ? Color.accentColor.opacity(0.2) : .clear, in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .id(team.id)
        .accessibilityAddTraits(team.id == selection ? .isSelected : [])
    }

    private func moveHighlight(_ step: Int) -> KeyPress.Result {
        let ids = matches.map(\.id)
        guard !ids.isEmpty else { return .handled }
        let current = highlightedID.flatMap(ids.firstIndex(of:))
        highlightedID = ids[max(0, min(ids.count - 1, current.map { $0 + step } ?? 0))]
        return .handled
    }
}
