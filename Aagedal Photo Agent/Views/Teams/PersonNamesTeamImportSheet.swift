import SwiftUI

/// What opened the team import: the roster's button (everyone new ticked) or one player's badge
/// (only that player ticked).
struct PersonNamesTeamImportRequest: Identifiable {
    let id = UUID()
    let preselectedMemberID: UUID?
}

/// Preview of adding a team's players and staff to Person Names. Nothing is written until Add,
/// and then as one save against the list the preview was built from.
struct PersonNamesTeamImportSheet: View {
    let teamName: String
    let sport: TeamSport
    let members: [PersonNamesTeamImport.Member]
    let preselectedMemberID: UUID?
    let onClose: () -> Void
    /// An event's guests rather than a team: no sport in the suggested category.
    var isEventGuestList = false

    @AppStorage(UserDefaultsKeys.structuredPersonShownCategoryLanguage, store: AppDefaults.store)
    private var languageStorage = PersonNamesCategoryLanguageSetting.automaticStorageValue

    @State private var roots: [StructuredKeyword] = []
    @State private var baselineText: String?
    @State private var destinationText = ""
    @State private var destinationEdited = false
    @State private var rows: [PersonNamesTeamImport.Row] = []
    @State private var decisions: [UUID: PersonNamesTeamImport.Decision] = [:]
    @State private var isPrepared = false
    @State private var isSaving = false
    @State private var showingCategoryPicker = false
    @State private var notice: String?
    @State private var errorMessage: String?

    private var service: StructuredKeywordService { .personShown }
    private var destination: [String] { PersonNamesTeamImport.parsePath(destinationText) }
    private var trimmedTeamName: String { teamName.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add “\(trimmedTeamName)” to Person Names")
                .font(.headline)

            destinationSection

            selectionBar

            rowList

            if let notice {
                Label(notice, systemImage: "arrow.clockwise")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            footer
        }
        .padding(16)
        .frame(width: 580, height: 540)
        .task { await prepare(reloading: false) }
        .onChange(of: destinationText) { _, _ in refreshRows() }
        .onChange(of: languageStorage) { _, _ in
            if !destinationEdited { proposeDestination() }
        }
    }

    // MARK: - Destination

    private var editableDestination: Binding<String> {
        Binding(
            get: { destinationText },
            set: { newValue in
                destinationText = newValue
                destinationEdited = true
            }
        )
    }

    private var destinationSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("Category")
                    .frame(width: 64, alignment: .leading)
                TextField(
                    isEventGuestList ? String(localized: "Events › Awards › Event") : String(localized: "Sport › Football › Team"),
                    text: editableDestination
                )
                    .textFieldStyle(.roundedBorder)
                    .help("Where the names go. Separate levels with › or >.")
                Button("Choose…") { showingCategoryPicker = true }
                    .popover(isPresented: $showingCategoryPicker, arrowEdge: .bottom) {
                        PersonNamesCategoryPicker(
                            categories: PersonNamesTeamImport.categoryPaths(in: roots).map(\.path),
                            teamName: trimmedTeamName
                        ) { picked in
                            showingCategoryPicker = false
                            destinationText = PersonNamesTeamImport.formatPath(placingTeam(in: picked))
                            destinationEdited = true
                        }
                    }
                if destinationEdited {
                    Button {
                        destinationEdited = false
                        proposeDestination()
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                    }
                    .help("Back to the suggested category")
                }
            }
            HStack(spacing: 8) {
                Color.clear.frame(width: 64, height: 1)
                Text(destinationHint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                if createsCategories {
                    PersonNamesCategoryLanguagePicker(roots: roots, label: String(localized: "New categories in"))
                        .controlSize(.small)
                }
            }
        }
    }

    private var createsCategories: Bool {
        !destination.isEmpty && PersonNamesTeamImport.existingDepth(of: destination, in: roots) < destination.count
    }

    private var destinationHint: String {
        let path = destination
        guard !path.isEmpty else { return String(localized: "Type a category, or choose one.") }
        let depth = PersonNamesTeamImport.existingDepth(of: path, in: roots)
        if depth == path.count { return String(localized: "Existing category.") }
        let newPath = PersonNamesTeamImport.formatPath(Array(path[depth...]))
        return String(localized: "Will create \(newPath).", comment: "The argument is the category path that will be created")
    }

    /// A picked category holds the team: the team gets its own category inside it, unless the
    /// picked one is already the team's.
    private func placingTeam(in category: [String]) -> [String] {
        guard !trimmedTeamName.isEmpty else { return category }
        if let last = category.last,
           PersonNamesLinkResolver.key(last) == PersonNamesLinkResolver.key(trimmedTeamName) {
            return category
        }
        return category + [trimmedTeamName]
    }

    // MARK: - Rows

    private var newRows: [PersonNamesTeamImport.Row] {
        rows.filter { $0.state == .new }
    }

    /// One checkbox for every new name: shows a dash when only some are ticked, and ticks or
    /// clears them all when clicked.
    @ViewBuilder
    private var selectionBar: some View {
        let newRows = newRows
        if newRows.count > 1 {
            HStack(spacing: 8) {
                Toggle(sources: newRows.map(addBinding(for:)), isOn: \.self) {
                    Text("All new names")
                }
                .toggleStyle(.checkbox)
                .help("Tick or clear every new name")
                Spacer()
                let ticked = newRows.filter { (decisions[$0.id] ?? $0.defaultDecision) == .add }.count
                Text("\(ticked) of \(newRows.count) new names ticked")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.leading, 9)
        }
    }

    private var rowList: some View {
        List {
            ForEach(rows) { row in
                rowView(row)
            }
        }
        .listStyle(.bordered(alternatesRowBackgrounds: true))
        .overlay {
            if isPrepared && rows.isEmpty {
                Text(isEventGuestList ? "No guests selected." : "This team has no named players or staff yet.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func rowView(_ row: PersonNamesTeamImport.Row) -> some View {
        HStack(spacing: 8) {
            Group {
                if case .new = row.state {
                    Toggle("Add \(row.member.name)", isOn: addBinding(for: row))
                        .labelsHidden()
                        .toggleStyle(.checkbox)
                } else {
                    Color.clear
                }
            }
            .frame(width: 18)

            Text(row.member.isStaff ? "" : row.member.detail)
                .font(.body.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 38, alignment: .trailing)

            VStack(alignment: .leading, spacing: 1) {
                Text(row.member.name)
                if let caption = caption(for: row) {
                    Text(caption)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 8)

            switch row.state {
            case .new:
                Text("New")
                    .foregroundStyle(.secondary)
            case .alreadyHere:
                Text("Already here")
                    .foregroundStyle(.secondary)
            case .elsewhere:
                Picker("What to do with \(row.member.name)", selection: decisionBinding(for: row)) {
                    ForEach(row.availableDecisions, id: \.self) { decision in
                        Text(label(for: decision)).tag(decision)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
        }
        .padding(.vertical, 2)
    }

    private func caption(for row: PersonNamesTeamImport.Row) -> String? {
        var parts: [String] = []
        if row.member.isStaff, let title = row.member.title {
            parts.append(row.state == .new ? String(localized: "\(title), added as its @title") : title)
        }
        if case .elsewhere(let entries) = row.state {
            let places = entries.map { $0.path.isEmpty ? String(localized: "the top level") : $0.pathLabel }
            let placeList = places.joined(separator: "; ")
            parts.append(String(localized: "Listed under \(placeList)", comment: "The argument is a list of category paths"))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func label(for decision: PersonNamesTeamImport.Decision) -> String {
        switch decision {
        case .skip: String(localized: "Skip")
        case .moveHere: String(localized: "Move here")
        case .add: String(localized: "Add here too")
        }
    }

    private func addBinding(for row: PersonNamesTeamImport.Row) -> Binding<Bool> {
        Binding(
            get: { (decisions[row.id] ?? row.defaultDecision) == .add },
            set: { decisions[row.id] = $0 ? .add : .skip }
        )
    }

    private func decisionBinding(for row: PersonNamesTeamImport.Row) -> Binding<PersonNamesTeamImport.Decision> {
        Binding(
            get: { decisions[row.id] ?? row.defaultDecision },
            set: { decisions[row.id] = $0 }
        )
    }

    // MARK: - Footer

    private var counts: (added: Int, moved: Int) {
        rows.reduce(into: (0, 0)) { counts, row in
            switch decisions[row.id] ?? row.defaultDecision {
            case .add where row.availableDecisions.contains(.add): counts.0 += 1
            case .moveHere where row.availableDecisions.contains(.moveHere): counts.1 += 1
            default: break
            }
        }
    }

    private var summary: String {
        let (added, moved) = counts
        switch (added, moved) {
        case (0, 0): return String(localized: "Nothing to add.")
        case (_, 0): return added == 1 ? String(localized: "Adds 1 name.") : String(localized: "Adds \(added) names.")
        case (0, _): return moved == 1 ? String(localized: "Moves 1 name.") : String(localized: "Moves \(moved) names.")
        default: return String(localized: "Adds \(added) and moves \(moved).")
        }
    }

    private var footer: some View {
        HStack {
            Text(summary)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button("Cancel", role: .cancel) { onClose() }
                .keyboardShortcut(.cancelAction)
            Button(isSaving ? "Adding…" : "Add") {
                Task { await save() }
            }
            .keyboardShortcut(.defaultAction)
            .disabled(!isPrepared || isSaving || destination.isEmpty || counts == (0, 0))
        }
    }

    // MARK: - Loading and saving

    private func prepare(reloading: Bool) async {
        if reloading { await service.reload() }
        roots = service.roots
        baselineText = service.loadedText
        if destinationEdited {
            refreshRows()
        } else {
            proposeDestination()
        }
        isPrepared = true
    }

    private func proposeDestination() {
        let language = PersonNamesCategoryLanguageSetting(storageValue: languageStorage).resolved(for: roots)
        let path = PersonNamesTeamImport.proposedDestination(
            teamName: trimmedTeamName,
            sport: sport,
            roots: roots,
            language: language,
            rememberedSportPath: Self.rememberedSportPaths()[sport.rawValue]
        )
        destinationText = PersonNamesTeamImport.formatPath(path)
        refreshRows()
    }

    private func refreshRows() {
        rows = PersonNamesTeamImport.rows(members: members, roots: roots, destination: destination)
        for row in rows {
            if let current = decisions[row.id], row.availableDecisions.contains(current) { continue }
            if let preselectedMemberID, row.id != preselectedMemberID, row.state == .new {
                decisions[row.id] = .skip
            } else {
                decisions[row.id] = row.defaultDecision
            }
        }
    }

    private func save() async {
        let target = destination
        guard !target.isEmpty else { return }
        // Without a readable list to compare against, a save would replace the whole file with
        // just this team.
        guard baselineText != nil, !service.hasReadFailure else {
            errorMessage = String(localized: "Person Names couldn't be read, so nothing was added. Check the list in Settings and try again.")
            return
        }
        let result = PersonNamesTeamImport.apply(rows: rows, decisions: decisions, to: roots, destination: target)
        guard result.changesSomething else {
            onClose()
            return
        }
        isSaving = true
        errorMessage = nil
        defer { isSaving = false }
        do {
            guard try await service.saveTree(result.roots, expectedText: baselineText) else {
                errorMessage = String(localized: "Person Names wasn't saved. Try again.")
                return
            }
            rememberSportCategory(for: target)
            onClose()
        } catch is KeywordListBaselineConflictError {
            await prepare(reloading: true)
            notice = String(localized: "Person Names changed while this was open. The preview now shows the current list. Check it and press Add again.")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Remembered sport categories

    nonisolated static func rememberedSportPaths(in defaults: UserDefaults = AppDefaults.store) -> [String: [String]] {
        defaults.dictionary(forKey: UserDefaultsKeys.structuredPersonShownSportCategoryPaths) as? [String: [String]] ?? [:]
    }

    /// The category holding the team becomes this sport's place for the next team.
    private func rememberSportCategory(for target: [String]) {
        guard sport != .other, target.count >= 2, let last = target.last,
              PersonNamesLinkResolver.key(last) == PersonNamesLinkResolver.key(trimmedTeamName) else { return }
        var paths = Self.rememberedSportPaths()
        paths[sport.rawValue] = Array(target.dropLast())
        AppDefaults.store.set(paths, forKey: UserDefaultsKeys.structuredPersonShownSportCategoryPaths)
    }
}

/// The "Language for new categories" setting. Automatic shows which language it picked for the
/// current list.
struct PersonNamesCategoryLanguagePicker: View {
    let roots: [StructuredKeyword]
    let label: String

    @AppStorage(UserDefaultsKeys.structuredPersonShownCategoryLanguage, store: AppDefaults.store)
    private var languageStorage = PersonNamesCategoryLanguageSetting.automaticStorageValue

    var body: some View {
        Picker(label, selection: $languageStorage) {
            Text("Automatic (\(PersonNamesCategoryLanguageSetting.automatic.resolved(for: roots).displayName))")
                .tag(PersonNamesCategoryLanguageSetting.automaticStorageValue)
            Divider()
            ForEach(PersonNamesCategoryLanguage.allCases) { language in
                Text(language.displayName).tag(language.rawValue)
            }
        }
        .fixedSize()
        .help("Language for categories the app creates in Person Names, such as a sport when a team is added. Automatic follows the names already in your list.")
    }
}

/// Picks the category a team goes inside.
private struct PersonNamesCategoryPicker: View {
    let categories: [[String]]
    let teamName: String
    let onPick: ([String]) -> Void

    @State private var search = ""

    private static let displayLimit = 300

    private var filtered: [[String]] {
        let needle = InlineMentionService.normalized(search.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !needle.isEmpty else { return Array(categories.prefix(Self.displayLimit)) }
        return Array(categories.lazy.filter { path in
            InlineMentionService.normalized(PersonNamesTeamImport.formatPath(path)).contains(needle)
        }.prefix(Self.displayLimit))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(teamName.isEmpty ? "Put the names inside" : "Put “\(teamName)” inside")
                .font(.headline)
            TextField("Search categories", text: $search)
                .textFieldStyle(.roundedBorder)
            List {
                if search.isEmpty {
                    pickRow(String(localized: "Top level"), path: [])
                }
                ForEach(filtered, id: \.self) { path in
                    pickRow(PersonNamesTeamImport.formatPath(path), path: path)
                }
            }
            .listStyle(.inset)
        }
        .padding(12)
        .frame(width: 380, height: 380)
    }

    private func pickRow(_ title: String, path: [String]) -> some View {
        Button {
            onPick(path)
        } label: {
            Text(title)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
