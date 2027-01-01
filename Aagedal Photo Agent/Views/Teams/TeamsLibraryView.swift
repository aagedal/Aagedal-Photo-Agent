import SwiftUI
import UniformTypeIdentifiers

/// Editor for the reusable, optionally iCloud-synced Teams library.
/// Each team has a name, kit colour(s), and a number→player roster.
///
/// Presented as a sheet from the folder view; the same `TeamsLibraryContent`
/// is embedded directly in Settings (People and Groups ▸ Teams). The content
/// uses an explicit two-pane layout (rather than a NavigationSplitView) so it
/// renders identically in both hosts — a nested split view inside the Settings
/// window's own split view rendered cramped and hoisted its toolbar buttons.
struct TeamsLibraryView: View {
    /// The library sheet holds both libraries: "Teams | Events".
    enum LibrarySection: String, Hashable {
        case teams, events
    }

    @Environment(\.dismiss) private var dismiss
    @State private var section: LibrarySection

    init(initialSection: LibrarySection = .teams) {
        _section = State(initialValue: initialSection)
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Library", selection: $section) {
                Text("Teams").tag(LibrarySection.teams)
                Text("Events").tag(LibrarySection.events)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .padding(.vertical, 8)
            Divider()
            switch section {
            case .teams: TeamsLibraryContent()
            case .events: EventsLibraryContent()
            }
            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        // Cap the height so a long roster scrolls inside the Form instead of
        // growing the sheet past the bottom of the screen. Sized to the visible
        // screen (minus the menu bar / margins) with a safe fallback.
        // Most of the screen, so the team list and a long roster both have room; a fixed size was
        // cramped on a laptop and small on a large display.
        .frame(width: Self.sheetSize.width, height: Self.sheetSize.height)
    }

    private static var sheetSize: CGSize {
        guard let visible = (NSApp.keyWindow?.screen ?? NSScreen.main)?.visibleFrame.size else {
            return CGSize(width: 1000, height: 720)
        }
        return CGSize(width: min(1400, max(820, visible.width * 0.85)),
                      height: min(1100, max(480, visible.height * 0.88)))
    }
}

/// The team list + editor split, reusable both as a sheet (TeamsLibraryView)
/// and embedded in Settings (People and Groups ▸ Teams).
struct TeamsLibraryContent: View {
    @State private var store = RosterStore.shared
    @State private var selection: UUID?
    @State private var showDeleteAlert = false
    @State private var showImportReview = false
    /// Team imports and updates from AI clients still waiting for review. Another process adds
    /// them, so the count is polled while the library is open.
    @State private var pendingImportCount = 0
    @State private var showLibraryExportSheet = false
    @State private var pendingLibraryImport: [Team]?
    @State private var libraryTransferErrorMessage: String?
    @State private var searchText = ""
    @State private var sportFilter: TeamSport?
    @AppStorage("teamsListGroupBySport") private var groupBySport = false
    @State private var deletionErrorMessage: String?
    /// Autosave has no Save button, so a failed write must say so or the edit is lost on relaunch.
    @State private var saveErrorMessage: String?
    /// Loaded once asynchronously off the main actor so switching between teams never blocks.
    @State private var knownPeople: [KnownPersonOption] = []

    /// Teams matching the current search text and sport filter, sorted by name.
    private var filteredTeams: [Team] {
        let query = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        return store.allTeams().filter { team in
            (sportFilter == nil || team.effectiveSport == sportFilter)
                && (query.isEmpty || team.name.lowercased().contains(query))
        }
    }

    /// Sports that actually have teams, for a tidy filter menu.
    private var presentSports: [TeamSport] {
        let used = Set(store.allTeams().map(\.effectiveSport))
        return TeamSport.allCases.filter { used.contains($0) }
    }

    /// Filtered teams grouped by sport in canonical `TeamSport` order.
    private var groupedFilteredTeams: [(sport: TeamSport, teams: [Team])] {
        let bySport = Dictionary(grouping: filteredTeams, by: \.effectiveSport)
        return TeamSport.allCases.compactMap { sport in
            guard let teams = bySport[sport], !teams.isEmpty else { return nil }
            return (sport, teams)
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            teamList
                .frame(width: 256)
            Divider()
            editor
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task {
            await store.loadIfNeeded()
            knownPeople = await KnownPeopleService.shared.personOptionsForLinking()
        }
        .onReceive(NotificationCenter.default.publisher(for: .knownPeopleDatabaseDidChange)) { _ in
            Task { @MainActor in
                knownPeople = await KnownPeopleService.shared.personOptionsForLinking()
            }
        }
        .sheet(isPresented: $showImportReview, onDismiss: { Task { await refreshPendingImportCount() } }) {
            TeamImportReviewView()
        }
        .task {
            while !Task.isCancelled {
                await refreshPendingImportCount()
                try? await Task.sleep(for: .seconds(5))
            }
        }
        .sheet(isPresented: $showLibraryExportSheet) {
            TeamLibraryExportSheet(
                allTeams: store.allTeams(),
                initialSelection: Set(filteredTeams.map(\.id))
            ) { error in
                libraryTransferErrorMessage = error.localizedDescription
            }
        }
        .sheet(isPresented: Binding(
            get: { pendingLibraryImport != nil },
            set: { if !$0 { pendingLibraryImport = nil } }
        )) {
            if let incoming = pendingLibraryImport {
                TeamLibraryImportSheet(
                    incomingTeams: incoming,
                    existingTeams: store.allTeams()
                ) { teamsToImport in
                    Task { @MainActor in
                        do {
                            let savedTeams = try await store.upsertBatch(teamsToImport)
                            if let first = savedTeams.first {
                                searchText = ""
                                sportFilter = nil
                                selection = first.id
                            }
                        } catch {
                            libraryTransferErrorMessage = error.localizedDescription
                        }
                    }
                }
            }
        }
        .alert(
            "Teams Import / Export",
            isPresented: Binding(
                get: { libraryTransferErrorMessage != nil },
                set: { if !$0 { libraryTransferErrorMessage = nil } }
            )
        ) {
            Button("OK") { libraryTransferErrorMessage = nil }
        } message: {
            Text(libraryTransferErrorMessage ?? "")
        }
    }

    private func refreshPendingImportCount() async {
        let count = await Task.detached(priority: .utility) {
            (try? MCPTeamReviewQueue(directory: MCPTeamReviewQueue.defaultDirectory()).pendingProposals().count) ?? 0
        }.value
        if count != pendingImportCount { pendingImportCount = count }
    }

    /// Only while something waits: imports and updates from AI clients to review.
    @ViewBuilder
    private var pendingImportsBanner: some View {
        if pendingImportCount > 0 {
            Button { showImportReview = true } label: {
                HStack(spacing: 8) {
                    Image(systemName: "tray.and.arrow.down.fill")
                        .foregroundStyle(Color.accentColor)
                    Text(pendingImportCount == 1 ? "1 team import to review" : "\(pendingImportCount) team imports to review")
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text("Review")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 8)
            .padding(.top, 8)
            .help("Check teams and updates sent by an AI client before they are saved")
        }
    }

    private var teamList: some View {
        VStack(spacing: 0) {
            pendingImportsBanner

            // Search + sport filter + group-by-sport toggle
            VStack(spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("Search teams", text: $searchText)
                        .textFieldStyle(.plain)
                    if !searchText.isEmpty {
                        Button { searchText = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Clear search")
                            .foregroundStyle(.secondary)
                    }
                }
                HStack(spacing: 6) {
                    Menu {
                        Button { sportFilter = nil } label: {
                            Label("All sports", systemImage: sportFilter == nil ? "checkmark" : "line.3.horizontal.decrease.circle")
                        }
                        if !presentSports.isEmpty {
                            Divider()
                            ForEach(presentSports, id: \.self) { sport in
                                Button { sportFilter = sport } label: {
                                    Label(sport.displayName, systemImage: sportFilter == sport ? "checkmark" : sport.symbolName)
                                }
                            }
                        }
                    } label: {
                        Label(
                            sportFilter?.displayName ?? String(localized: "All sports"),
                            systemImage: sportFilter?.symbolName ?? "line.3.horizontal.decrease.circle"
                        )
                        .font(.caption)
                        .lineLimit(1)
                    }
                    .menuStyle(.borderlessButton)

                    Spacer(minLength: 4)

                    Button {
                        groupBySport.toggle()
                    } label: {
                        Image(systemName: "rectangle.3.group")
                            .font(.caption)
                            .foregroundStyle(groupBySport ? Color.accentColor : Color.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 3)
                            .background(
                                groupBySport ? Color.accentColor.opacity(0.14) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 4)
                            )
                    }
                    .buttonStyle(.plain)
                    .help(groupBySport ? "Grouped by sport — click for a flat list" : "Group teams by sport")
                    .accessibilityLabel("Group teams by sport")
                    .accessibilityValue(groupBySport ? "On" : "Off")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)

            Divider()

            List(selection: $selection) {
                if groupBySport {
                    ForEach(groupedFilteredTeams, id: \.sport) { group in
                        Section {
                            ForEach(group.teams) { team in
                                teamListRow(team, showsSportNameInSubtitle: false)
                                    .tag(team.id)
                            }
                        } header: {
                            Label("\(group.sport.displayName) (\(group.teams.count))", systemImage: group.sport.symbolName)
                                .font(.caption.weight(.semibold))
                        }
                    }
                } else {
                    ForEach(filteredTeams) { team in
                        teamListRow(team, showsSportNameInSubtitle: true)
                            .tag(team.id)
                    }
                }
            }

            Divider()

            // Source-list +/- controls on the left, multi-team import/export on the right.
            HStack(spacing: 4) {
                Button(action: addTeam) {
                    Image(systemName: "plus")
                }
                .help("Add a team")
                .accessibilityLabel("Add a team")

                Button { showDeleteAlert = true } label: {
                    Image(systemName: "trash")
                }
                .help("Delete the selected team")
                .accessibilityLabel("Delete the selected team")
                .disabled(selection == nil)

                Spacer()

                Button { showImportReview = true } label: {
                    Image(systemName: pendingImportCount > 0 ? "tray.and.arrow.down.fill" : "tray.and.arrow.down")
                        .foregroundStyle(pendingImportCount > 0 ? Color.accentColor : Color.primary)
                        .overlay(alignment: .topTrailing) {
                            if pendingImportCount > 0 {
                                Text("\(pendingImportCount)")
                                    .font(.system(size: 9, weight: .bold).monospacedDigit())
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 3)
                                    .frame(minWidth: 13, minHeight: 13)
                                    .background(Color.red, in: Capsule())
                                    .offset(x: 8, y: -6)
                            }
                        }
                }
                .help(pendingImportCount > 0 ? "Review \(pendingImportCount) team import(s) from AI clients" : "Review team imports from AI clients")
                .accessibilityLabel("Review imports")
                .accessibilityValue(pendingImportCount > 0 ? "\(pendingImportCount) waiting" : "None waiting")

                Button(action: beginLibraryImport) {
                    Image(systemName: "square.and.arrow.down")
                }
                .help("Import teams from JSON file(s)…")
                .accessibilityLabel("Import teams")

                Button { showLibraryExportSheet = true } label: {
                    Image(systemName: "square.and.arrow.up")
                }
                .help("Export teams to share with a colleague…")
                .accessibilityLabel("Export teams")
                .disabled(store.allTeams().isEmpty)
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
        .alert("Delete this team?", isPresented: $showDeleteAlert) {
            Button("Delete", role: .destructive) {
                if let id = selection {
                    Task { @MainActor in
                        do {
                            try await store.delete(id: id)
                            selection = nil
                        } catch {
                            deletionErrorMessage = error.localizedDescription
                        }
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the team and its roster from the library on all your devices.")
        }
        .alert(
            "Deletion Not Completed",
            isPresented: Binding(
                get: { deletionErrorMessage != nil },
                set: { if !$0 { deletionErrorMessage = nil } }
            )
        ) {
            Button("OK") { deletionErrorMessage = nil }
        } message: {
            Text(deletionErrorMessage ?? "")
        }
        .alert(
            "Team Not Saved",
            isPresented: Binding(
                get: { saveErrorMessage != nil },
                set: { if !$0 { saveErrorMessage = nil } }
            )
        ) {
            Button("OK") { saveErrorMessage = nil }
        } message: {
            Text(saveErrorMessage ?? "")
        }
    }

    private func teamListRow(_ team: Team, showsSportNameInSubtitle: Bool) -> some View {
        HStack(spacing: 8) {
            TeamBadge(team: team, height: 14)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(team.name.isEmpty ? String(localized: "Untitled Team") : team.name)
                        .lineLimit(1)
                    TeamCategoryBadge(category: team.category)
                    if let key = team.effectiveTaggingKey {
                        Text("@\(key)")
                            .font(.system(.caption2, design: .monospaced).weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.accentColor.opacity(0.12), in: Capsule())
                    }
                }
                let countText = team.roster.count == 1
                    ? String(localized: "1 player")
                    : String(localized: "\(team.roster.count) players")
                Text(showsSportNameInSubtitle ? "\(team.effectiveSport.displayName) · \(countText)" : countText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Image(systemName: team.effectiveSport.symbolName)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .frame(width: 18, alignment: .center)
                .help(team.effectiveSport.displayName)
                .accessibilityHidden(true)
        }
    }

    private func reportSaveFailure(_ error: Error) {
        // A superseded debounced save is replaced by the next one, not lost.
        guard !(error is CancellationError) else { return }
        saveErrorMessage = String(localized: "Your latest team changes couldn't be saved. \(UserFacingErrorCause.sentence(for: error)) Edit the team again to retry.")
    }

    @ViewBuilder
    private var editor: some View {
        if let id = selection, let team = store.team(byID: id) {
            // Reusing a single editor instance (keying state transitions via `onChange(of: team.id)`)
            // avoids tearing down and rebuilding the entire Form on every team switch.
            TeamEditorView(
                team: team,
                store: store,
                knownPeople: knownPeople,
                onSaveFailure: reportSaveFailure
            )
        } else {
            ContentUnavailableView("No Team Selected", systemImage: "tshirt",
                                   description: Text("Select a team, or add one with +."))
        }
    }

    private func addTeam() {
        // Clear filters so the freshly-added team is visible in the list.
        searchText = ""
        sportFilter = nil
        let team = Team(name: "", primaryColor: TeamKitColor(r: 0.2, g: 0.4, b: 0.9))
        Task { @MainActor in
            do {
                try await store.upsert(team)
                selection = team.id
            } catch {
                reportSaveFailure(error)
            }
        }
    }

    private func beginLibraryImport() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.title = String(localized: "Import Teams")
        panel.prompt = String(localized: "Import", comment: "File picker button")
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }

        let urls = panel.urls
        Task {
            do {
                let decoded = try await Task.detached(priority: .userInitiated) {
                    var combined: [Team] = []
                    for url in urls {
                        let data = try Data(contentsOf: url)
                        combined.append(contentsOf: try TeamLibraryBundle.decodeTeams(from: data))
                    }
                    let deduplicated = TeamLibraryBundle.deduplicated(combined)
                    guard !deduplicated.isEmpty else {
                        throw TeamLibraryBundle.BundleError.emptyBundle
                    }
                    return deduplicated
                }.value
                await MainActor.run {
                    pendingLibraryImport = decoded
                }
            } catch {
                await MainActor.run {
                    libraryTransferErrorMessage = error.localizedDescription
                }
            }
        }
    }
}

/// Editor for one team — name, kit colours, and roster. Changes save
/// automatically (debounced) only when the user actually edits the team.
private struct TeamEditorView: View {
    let team: Team
    let store: RosterStore
    let knownPeople: [KnownPersonOption]
    let onSaveFailure: (Error) -> Void

    private static let rowHeight: CGFloat = 44
    private static let numberColumnWidth: CGFloat = 56
    private static let removeColumnWidth: CGFloat = 24

    private struct EditorSnapshot: Equatable {
        let id: UUID
        let name: String
        let sport: TeamSport
        let category: TeamCategory?
        let taggingKey: String?
        let primary: TeamKitColor
        let secondary: TeamKitColor?
        let goalkeeper: TeamKitColor?
        let emblem: TeamEmblem?
        let roster: [RosterPlayer]
        let staff: [TeamStaffMember]
    }

    /// The colours an emblem starts from: its own, then the kit's, then white and black.
    private static func emblemColorDefaults(for team: Team) -> [Color] {
        let fallback = [team.primaryColor, TeamKitColor(r: 1, g: 1, b: 1),
                        team.secondaryColor ?? TeamKitColor(r: 0, g: 0.13, b: 0.36)]
        let own = team.emblem?.colors ?? []
        return (0..<TeamEmblem.maxColors).map { Color($0 < own.count ? own[$0] : fallback[$0]) }
    }

    @State private var loadedTeamID: UUID
    @State private var createdAt: Date
    @State private var name: String
    @State private var sport: TeamSport
    @State private var category: TeamCategory?
    @State private var taggingKey: String
    @State private var primary: Color
    @State private var hasSecondary: Bool
    @State private var secondary: Color
    @State private var hasGoalkeeper: Bool
    @State private var goalkeeper: Color
    @State private var emblemLayout: TeamEmblem.Layout?
    /// Always `TeamEmblem.maxColors` long; a layout uses the first `colorCount`.
    @State private var emblemColors: [Color]
    @State private var roster: [RosterPlayer]
    @State private var staff: [TeamStaffMember]
    @State private var baselineSnapshot: EditorSnapshot
    @State private var isDirty = false
    @State private var activeFacePickerPlayerID: UUID?
    @State private var pasteText: String = ""
    @State private var showPaste = false
    @State private var saveTask: Task<Void, Never>?
    @State private var exportTask: Task<Void, Never>?
    @State private var exportRequestID: UUID?
    @State private var textImportTask: Task<Void, Never>?
    @State private var textImportRequestID: UUID?
    @State private var textImportErrorMessage: String?
    @State private var personNamesLinks = PersonNamesLinks.shared
    @State private var personNamesImport: PersonNamesTeamImportRequest?

    init(
        team: Team,
        store: RosterStore,
        knownPeople: [KnownPersonOption],
        onSaveFailure: @escaping (Error) -> Void
    ) {
        self.team = team
        self.store = store
        self.knownPeople = knownPeople
        self.onSaveFailure = onSaveFailure
        let initialPrimary = Color(team.primaryColor)
        let initialHasSecondary = team.secondaryColor != nil
        let initialSecondary = Color(team.secondaryColor ?? TeamKitColor(r: 0.95, g: 0.95, b: 0.95))
        let initialHasGoalkeeper = team.goalkeeperColor != nil
        let initialGoalkeeper = Color(team.goalkeeperColor ?? TeamKitColor(r: 0.9, g: 0.8, b: 0.1))
        let initialRoster = team.roster.sorted { $0.number < $1.number }
        let initialSport = team.effectiveSport
        let initialTaggingKey = team.effectiveTaggingKey ?? ""

        _loadedTeamID = State(initialValue: team.id)
        _createdAt = State(initialValue: team.createdAt)
        _name = State(initialValue: team.name)
        _sport = State(initialValue: initialSport)
        _category = State(initialValue: team.category)
        _taggingKey = State(initialValue: initialTaggingKey)
        _primary = State(initialValue: initialPrimary)
        _hasSecondary = State(initialValue: initialHasSecondary)
        _secondary = State(initialValue: initialSecondary)
        _hasGoalkeeper = State(initialValue: initialHasGoalkeeper)
        _goalkeeper = State(initialValue: initialGoalkeeper)
        _emblemLayout = State(initialValue: team.emblem?.layout)
        let initialEmblemColors = Self.emblemColorDefaults(for: team)
        _emblemColors = State(initialValue: initialEmblemColors)
        _roster = State(initialValue: initialRoster)
        _staff = State(initialValue: team.effectiveStaff)
        _baselineSnapshot = State(initialValue: EditorSnapshot(
            id: team.id,
            name: team.name,
            sport: initialSport,
            category: team.category,
            taggingKey: Team.sanitizedTaggingKey(initialTaggingKey),
            primary: initialPrimary.teamKitColor,
            secondary: initialHasSecondary ? initialSecondary.teamKitColor : nil,
            goalkeeper: initialHasGoalkeeper ? initialGoalkeeper.teamKitColor : nil,
            emblem: Self.emblem(team.emblem?.layout, initialEmblemColors),
            roster: initialRoster,
            staff: team.effectiveStaff
        ))
    }

    private var knownPeopleByID: [UUID: KnownPersonOption] {
        Dictionary(uniqueKeysWithValues: knownPeople.map { ($0.id, $0) })
    }

    var body: some View {
        let peopleByID = knownPeopleByID
        Form {
            Section("Team") {
                TextField("Name", text: $name)
                Picker("Sport", selection: $sport) {
                    ForEach(TeamSport.allCases, id: \.self) { sport in
                        Label(sport.displayName, systemImage: sport.symbolName).tag(sport)
                    }
                }
                Picker("Category", selection: $category) {
                    Text("Unspecified", comment: "Team category: not set").tag(TeamCategory?.none)
                    ForEach(TeamCategory.allCases, id: \.self) { category in
                        Label(category.displayName, systemImage: category.symbolName).tag(TeamCategory?.some(category))
                    }
                }
                .help("Women, men or mixed. Captions can write it with {teamCategory}, so keep it out of the team name.")
                if let category, let split = TeamCategory.splitTrailingCategory(from: name), split.category == category {
                    HStack(spacing: 6) {
                        Image(systemName: "lightbulb")
                            .foregroundStyle(.secondary)
                        Text("The name still says the category.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("Rename to “\(split.name)”") { name = split.name }
                            .controlSize(.small)
                    }
                }
                HStack(spacing: 8) {
                    TextField("Tagging key", text: $taggingKey, prompt: Text("e.g. vg (2–4 letters)"))
                    if let effectiveKey = Team.sanitizedTaggingKey(taggingKey) {
                        Text("@\(effectiveKey)7")
                            .font(.system(.caption, design: .monospaced).weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.12), in: Capsule())
                    } else if !taggingKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text("2–4 letters")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
                .help("Optional 2–4 letter prefix for @ mentions in captions (e.g. @vg7). Home and away teams always also work as @h7 and @a7.")
                ColorPicker("Home kit colour", selection: $primary, supportsOpacity: false)
                Toggle("Has an alternate (away) kit", isOn: $hasSecondary)
                if hasSecondary {
                    ColorPicker("Away kit colour", selection: $secondary, supportsOpacity: false)
                }
                Toggle("Goalkeeper wears a different colour", isOn: $hasGoalkeeper)
                if hasGoalkeeper {
                    ColorPicker("Goalkeeper colour", selection: $goalkeeper, supportsOpacity: false)
                }
            }

            emblemSection

            Section {
                HStack(spacing: 10) {
                    Text("No.")
                        .frame(width: Self.numberColumnWidth, alignment: .center)
                    Text("Player")
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text("Face")
                        .frame(width: Self.rowHeight, alignment: .center)
                    Color.clear
                        .frame(width: Self.removeColumnWidth, height: 1)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .listRowSeparator(.hidden)

                // One Form row per player, not one row holding them all: the form's table then
                // builds and measures only the rows on screen. A single tall row (a VStack or
                // LazyVStack, which isn't lazy inside a Form) was re-laid out whole while
                // scrolling, which lagged with 20+ players.
                // Identity-keyed: a team switch or row removal mid-edit must not commit
                // a pending field value through a stale index (crash in 3.0.0 build 756).
                ForEach($roster.identifiedElements(), id: \.wrappedValue.id) { $player in
                    rosterRow(player: $player, peopleByID: peopleByID)
                        .listRowSeparator(.hidden)
                }

                HStack {
                    Button {
                        roster.append(RosterPlayer(number: nextNumber(), playerName: ""))
                    } label: { Label("Add player", systemImage: "plus") }
                    Spacer()
                    Menu {
                        Button("From file…") { importTextFile() }
                        Button("Paste…") { showPaste = true }
                    } label: { Label("Import", systemImage: "square.and.arrow.down") }
                    .fixedSize()
                    RosterTextFormatInfoButton()
                    Menu {
                        Button("PDF…") { exportPDF() }
                        Button("Roster text (.txt)…") { exportText() }
                    } label: { Label("Export", systemImage: "square.and.arrow.up") }
                    .fixedSize()
                    .disabled(roster.allSatisfy { $0.playerName.trimmingCharacters(in: .whitespaces).isEmpty })
                }
            } header: {
                // The Person Names action sits in the header, next to its count: the roster's own
                // button row has no room left in the sheet's width.
                HStack(spacing: 8) {
                    let missing = rosterNamesMissingFromPersonNames
                    if missing > 0 {
                        Text("Roster (\(roster.count)) · \(missing) not in Person Names")
                    } else {
                        Text("Roster (\(roster.count))")
                    }
                    Spacer(minLength: 8)
                    if personNamesLinks.canAddNames {
                        Button("Add to Person Names…") {
                            personNamesImport = PersonNamesTeamImportRequest(preselectedMemberID: nil)
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                        .disabled(!canAddToPersonNames)
                        .help(canAddToPersonNames
                              ? "Add this team's players and staff to Person Names, under the team's category"
                              : "Name the team and its players first")
                    }
                }
            }

            Section {
                ForEach($staff.identifiedElements(), id: \.wrappedValue.id) { $member in
                    staffRow(member: $member)
                }
                Button {
                    staff.append(TeamStaffMember(
                        name: "",
                        role: staff.isEmpty ? TeamStaffMember.headCoachRole : TeamStaffMember.defaultRole
                    ))
                } label: { Label("Add coach or staff", systemImage: "plus") }
            } header: {
                Text("Coaches & Staff (\(staff.count))")
            }
        }
        .formStyle(.grouped)
        .onChange(of: team.id) { _, _ in
            switchToTeam(team)
        }
        .onChange(of: team.updatedAt) { _, _ in
            guard team.id == loadedTeamID, !isDirty else { return }
            applyExternalRefresh(team)
        }
        .onChange(of: name) { markDirtyAndScheduleSave() }
        .onChange(of: sport) { markDirtyAndScheduleSave() }
        .onChange(of: category) { markDirtyAndScheduleSave() }
        .onChange(of: taggingKey) { markDirtyAndScheduleSave() }
        .onChange(of: primary) { markDirtyAndScheduleSave() }
        .onChange(of: hasSecondary) { markDirtyAndScheduleSave() }
        .onChange(of: secondary) { markDirtyAndScheduleSave() }
        .onChange(of: hasGoalkeeper) { markDirtyAndScheduleSave() }
        .onChange(of: goalkeeper) { markDirtyAndScheduleSave() }
        .onChange(of: emblemLayout) { markDirtyAndScheduleSave() }
        .onChange(of: emblemColors) { markDirtyAndScheduleSave() }
        .onChange(of: roster) { markDirtyAndScheduleSave() }
        .onChange(of: staff) { markDirtyAndScheduleSave() }
        .onDisappear {
            saveTask?.cancel()
            exportTask?.cancel()
            exportRequestID = nil
            textImportTask?.cancel()
            textImportRequestID = nil
            flushSaveIfDirty()
        }
        .sheet(isPresented: $showPaste) {
            pasteSheet
        }
        .sheet(item: $personNamesImport) { request in
            PersonNamesTeamImportSheet(
                teamName: name,
                sport: sport,
                members: PersonNamesTeamImport.members(roster: roster, staff: staff),
                preselectedMemberID: request.preselectedMemberID,
                onClose: { personNamesImport = nil }
            )
        }
        .alert(
            "Import Not Completed",
            isPresented: Binding(
                get: { textImportErrorMessage != nil },
                set: { if !$0 { textImportErrorMessage = nil } }
            )
        ) {
            Button("OK") { textImportErrorMessage = nil }
        } message: {
            Text(textImportErrorMessage ?? "")
        }
    }

    private func rosterRow(
        player: Binding<RosterPlayer>,
        peopleByID: [UUID: KnownPersonOption]
    ) -> some View {
        let playerID = player.wrappedValue.id
        let linkedID = player.wrappedValue.knownPersonID
        let linkedName = linkedID.flatMap { peopleByID[$0]?.name }

        return HStack(spacing: 10) {
            TextField("No.", value: player.number, format: .number, prompt: Text("No."))
                .labelsHidden()
                .textFieldStyle(.plain)
                .font(.title3.weight(.semibold).monospacedDigit())
                .multilineTextAlignment(.center)
                .padding(.horizontal, 6)
                .frame(width: Self.numberColumnWidth, height: Self.rowHeight)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.14), lineWidth: 1))

            TextField("Player name", text: player.playerName, prompt: Text("Player name"))
                .labelsHidden()
                .textFieldStyle(.plain)
                .font(.body)
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, minHeight: Self.rowHeight, maxHeight: Self.rowHeight, alignment: .leading)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.14), lineWidth: 1))

            personNamesBadge(for: player.wrappedValue.playerName, memberID: playerID)

            if let key = Team.sanitizedTaggingKey(taggingKey) {
                Text("@\(key)\(player.wrappedValue.number)")
                    .font(.system(.caption, design: .monospaced).weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.10), in: Capsule())
                    .help("Type @\(key)\(player.wrappedValue.number) in a caption to insert this player")
            }

            PlayerFaceTileButton(
                personID: linkedID,
                linkedName: linkedName,
                size: Self.rowHeight
            ) {
                activeFacePickerPlayerID = playerID
            }
            .popover(
                isPresented: Binding(
                    get: { activeFacePickerPlayerID == playerID },
                    set: { isPresented in
                        if !isPresented && activeFacePickerPlayerID == playerID {
                            activeFacePickerPlayerID = nil
                        }
                    }
                ),
                arrowEdge: .trailing
            ) {
                KnownPersonPickerPopover(
                    playerName: player.wrappedValue.playerName,
                    linkedPersonID: linkedID,
                    knownPeople: knownPeople,
                    onSelect: { person in
                        player.wrappedValue.knownPersonID = person.id
                        if player.wrappedValue.playerName.trimmingCharacters(in: .whitespaces).isEmpty {
                            player.wrappedValue.playerName = person.name
                        }
                        activeFacePickerPlayerID = nil
                    },
                    onUnlink: {
                        player.wrappedValue.knownPersonID = nil
                        activeFacePickerPlayerID = nil
                    }
                )
            }

            Button {
                if activeFacePickerPlayerID == playerID {
                    activeFacePickerPlayerID = nil
                }
                roster.removeAll { $0.id == playerID }
            } label: {
                Image(systemName: "minus.circle.fill")
                    .foregroundStyle(.red)
            }
            .buttonStyle(.plain)
            .frame(width: Self.removeColumnWidth, height: Self.rowHeight)
            .accessibilityLabel("Remove player \(player.wrappedValue.number)")
            .help("Remove player \(player.wrappedValue.number)")
        }
    }

    private func staffRow(member: Binding<TeamStaffMember>) -> some View {
        let memberID = member.wrappedValue.id
        return HStack(spacing: 10) {
            TextField("Name", text: member.name, prompt: Text("Name"))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: .infinity)
            personNamesBadge(for: member.wrappedValue.name, memberID: memberID)
            TextField("Role", text: member.role, prompt: Text(TeamStaffMember.defaultRole))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .frame(width: 160)
            Button {
                staff.removeAll { $0.id == memberID }
            } label: {
                Image(systemName: "minus.circle.fill")
                    .foregroundStyle(.red)
            }
            .buttonStyle(.plain)
            .frame(width: Self.removeColumnWidth)
            .accessibilityLabel("Remove \(member.wrappedValue.trimmedName.isEmpty ? "staff member" : member.wrappedValue.trimmedName)")
            .help("Remove from staff")
        }
    }

    // MARK: - Person Names status

    private var rosterNamesMissingFromPersonNames: Int {
        roster.filter { personNamesLinks.status(forTeamMember: $0.playerName, teamName: name) == .notFound }.count
    }

    private var canAddToPersonNames: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !PersonNamesTeamImport.members(roster: roster, staff: staff).isEmpty
    }

    /// A small marker after a name that needs attention in Person Names. Linked names get none,
    /// so a fully listed roster stays clean. The column is kept only while Person Names is in use.
    /// Missing and ambiguous names open the team import with just that person ticked.
    @ViewBuilder
    private func personNamesBadge(for memberName: String, memberID: UUID) -> some View {
        if personNamesLinks.isActive {
            Group {
                switch personNamesLinks.status(forTeamMember: memberName, teamName: name) {
                case .notFound:
                    personNamesBadgeButton(memberID: memberID) {
                        Image(systemName: "person.crop.circle.badge.questionmark")
                            .foregroundStyle(.secondary)
                    }
                    .help("“\(memberName.trimmingCharacters(in: .whitespaces))” is not in Person Names. Click to add.")
                case .ambiguous:
                    personNamesBadgeButton(memberID: memberID) {
                        Image(systemName: "person.2")
                            .foregroundStyle(.orange)
                    }
                    .help(name.isEmpty
                          ? "More than one “\(memberName.trimmingCharacters(in: .whitespaces))” in Person Names, and none under this team. Click to add one under the team."
                          : "More than one “\(memberName.trimmingCharacters(in: .whitespaces))” in Person Names, and none under “\(name)”. Click to add one under the team.")
                case .linkedViaSynonym(let entry):
                    Image(systemName: "arrow.triangle.swap")
                        .foregroundStyle(.blue)
                        .help("Listed as “\(entry.name)” in Person Names")
                case .linked, .moved, nil:
                    Color.clear
                }
            }
            .frame(width: 18)
        }
    }

    private func personNamesBadgeButton(memberID: UUID, @ViewBuilder label: () -> some View) -> some View {
        Button {
            personNamesImport = PersonNamesTeamImportRequest(preselectedMemberID: memberID)
        } label: {
            label()
        }
        .buttonStyle(.plain)
        .disabled(!canAddToPersonNames)
    }

    private var pasteSheet: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Paste one player per line, e.g. \"9 Berg\" or \"9, Berg\".")
                .font(.callout)
                .foregroundStyle(.secondary)
            TextEditor(text: $pasteText)
                .font(.system(.body, design: .monospaced))
                .frame(minWidth: 320, minHeight: 200)
                .border(.secondary.opacity(0.3))
            HStack {
                Spacer()
                Button("Cancel") { showPaste = false }
                Button("Import") {
                    importRoster(from: pasteText)
                    pasteText = ""
                    showPaste = false
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(width: 380)
    }

    private func currentSnapshot() -> EditorSnapshot {
        EditorSnapshot(
            id: loadedTeamID,
            name: name,
            sport: sport,
            category: category,
            taggingKey: Team.sanitizedTaggingKey(taggingKey),
            primary: primary.teamKitColor,
            secondary: hasSecondary ? secondary.teamKitColor : nil,
            goalkeeper: hasGoalkeeper ? goalkeeper.teamKitColor : nil,
            emblem: currentEmblem,
            roster: roster,
            staff: staff
        )
    }

    private static func emblem(_ layout: TeamEmblem.Layout?, _ colors: [Color]) -> TeamEmblem? {
        layout.map { TeamEmblem(layout: $0, colors: colors.prefix($0.colorCount).map(\.teamKitColor)) }
    }

    private var currentEmblem: TeamEmblem? { Self.emblem(emblemLayout, emblemColors) }

    /// A flag-like emblem from a layout and up to three colours, shown where the team is listed.
    private var emblemSection: some View {
        Section {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 46), spacing: 8)], alignment: .leading, spacing: 8) {
                emblemTile(nil)
                ForEach(TeamEmblem.Layout.allCases, id: \.self) { emblemTile($0) }
            }
            .padding(.vertical, 2)
            if let layout = emblemLayout {
                ForEach(Array(layout.colorRoles.enumerated()), id: \.offset) { index, role in
                    ColorPicker(role, selection: $emblemColors[index], supportsOpacity: false)
                }
            }
        } header: {
            HStack(spacing: 8) {
                Text("Emblem")
                if let emblem = currentEmblem {
                    TeamEmblemView(emblem: emblem, height: 14)
                    Text(emblem.layout.displayName).foregroundStyle(.secondary)
                }
            }
        } footer: {
            Text("Shown wherever the team is listed. Shirt matching still uses the kit colours.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func emblemTile(_ layout: TeamEmblem.Layout?) -> some View {
        let isSelected = emblemLayout == layout
        return Button {
            emblemLayout = layout
        } label: {
            Group {
                if let layout, let emblem = Self.emblem(layout, emblemColors) {
                    TeamEmblemView(emblem: emblem, height: 24)
                } else {
                    Circle()
                        .fill(primary)
                        .overlay(Circle().strokeBorder(.secondary.opacity(0.4)))
                        .frame(width: 16, height: 16)
                        .frame(width: 36, height: 24)
                }
            }
            .padding(3)
            .overlay(RoundedRectangle(cornerRadius: 5)
                .strokeBorder(isSelected ? Color.accentColor : .clear, lineWidth: 2))
        }
        .buttonStyle(.plain)
        .help(layout?.displayName ?? String(localized: "No emblem: the kit colour as a dot"))
        .accessibilityLabel(layout?.displayName ?? String(localized: "No emblem"))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func switchToTeam(_ nextTeam: Team) {
        saveTask?.cancel()
        commitActiveTextEdit()
        flushSaveIfDirty()
        loadFields(from: nextTeam)
    }

    /// A number field (`value:format:`) only writes its value when editing ends, and AppKit ends
    /// it *after* the list click that switched teams. Ending it here commits the pending value
    /// into the team being left, while its rows are still loaded, so the flush below saves it.
    /// Only a field editor is resigned: the team list itself keeps focus for arrow-key browsing.
    private func commitActiveTextEdit() {
        guard let window = NSApp.keyWindow,
              let fieldEditor = window.firstResponder as? NSTextView,
              fieldEditor.isFieldEditor
        else { return }
        window.makeFirstResponder(nil)
        // The commit's onChange(of:) hasn't run yet, so recompute dirtiness for the flush.
        isDirty = currentSnapshot() != baselineSnapshot
    }

    private func applyExternalRefresh(_ updatedTeam: Team) {
        let current = currentTeam()
        let incomingRoster = updatedTeam.roster.sorted { $0.number < $1.number }
        func sameColor(_ a: TeamKitColor?, _ b: TeamKitColor?) -> Bool {
            guard let a, let b else { return a == nil && b == nil }
            return a.isSameColor(as: b)
        }

        let persistedMatches = current.id == updatedTeam.id
            && current.name == updatedTeam.name
            && current.effectiveSport == updatedTeam.effectiveSport
            && current.category == updatedTeam.category
            && current.effectiveTaggingKey == updatedTeam.effectiveTaggingKey
            && sameColor(current.primaryColor, updatedTeam.primaryColor)
            && sameColor(current.secondaryColor, updatedTeam.secondaryColor)
            && sameColor(current.goalkeeperColor, updatedTeam.goalkeeperColor)
            && current.emblem?.layout == updatedTeam.emblem?.layout
            && (current.emblem?.colors.count ?? 0) == (updatedTeam.emblem?.colors.count ?? 0)
            && zip(current.emblem?.colors ?? [], updatedTeam.emblem?.colors ?? []).allSatisfy { sameColor($0, $1) }
            && current.roster == incomingRoster
            && current.effectiveStaff == updatedTeam.effectiveStaff
        guard !persistedMatches else { return }
        // Rows without a name are never saved, so a reload would remove one just added.
        let unnamedPlayers = roster.filter { $0.playerName.trimmingCharacters(in: .whitespaces).isEmpty }
        let unnamedStaff = staff.filter { $0.trimmedName.isEmpty }
        loadFields(from: updatedTeam)
        roster += unnamedPlayers
        staff += unnamedStaff
    }

    private func loadFields(from nextTeam: Team) {
        let nextPrimary = Color(nextTeam.primaryColor)
        let nextHasSecondary = nextTeam.secondaryColor != nil
        let nextSecondary = Color(nextTeam.secondaryColor ?? TeamKitColor(r: 0.95, g: 0.95, b: 0.95))
        let nextHasGoalkeeper = nextTeam.goalkeeperColor != nil
        let nextGoalkeeper = Color(nextTeam.goalkeeperColor ?? TeamKitColor(r: 0.9, g: 0.8, b: 0.1))
        let nextRoster = nextTeam.roster.sorted { $0.number < $1.number }
        let nextSport = nextTeam.effectiveSport
        let nextTaggingKey = nextTeam.effectiveTaggingKey ?? ""

        activeFacePickerPlayerID = nil
        loadedTeamID = nextTeam.id
        createdAt = nextTeam.createdAt
        name = nextTeam.name
        sport = nextSport
        category = nextTeam.category
        taggingKey = nextTaggingKey
        primary = nextPrimary
        hasSecondary = nextHasSecondary
        secondary = nextSecondary
        hasGoalkeeper = nextHasGoalkeeper
        goalkeeper = nextGoalkeeper
        emblemLayout = nextTeam.emblem?.layout
        emblemColors = Self.emblemColorDefaults(for: nextTeam)
        roster = nextRoster
        staff = nextTeam.effectiveStaff
        baselineSnapshot = EditorSnapshot(
            id: nextTeam.id,
            name: nextTeam.name,
            sport: nextSport,
            category: nextTeam.category,
            taggingKey: Team.sanitizedTaggingKey(nextTaggingKey),
            primary: nextPrimary.teamKitColor,
            secondary: nextHasSecondary ? nextSecondary.teamKitColor : nil,
            goalkeeper: nextHasGoalkeeper ? nextGoalkeeper.teamKitColor : nil,
            emblem: Self.emblem(nextTeam.emblem?.layout, emblemColors),
            roster: nextRoster,
            staff: nextTeam.effectiveStaff
        )
        isDirty = false
    }

    private func nextNumber() -> Int {
        (roster.map(\.number).max() ?? 0) + 1
    }

    /// Parse "<number> <name>" lines (separators: space, comma, tab). Merges with
    /// existing roster, overwriting names on number collisions.
    private func importRoster(from text: String) {
        roster = RosterTextImporter.merge(text, into: roster)
    }

    /// Debounce writes so each keystroke or colour-wheel drag doesn't trigger a
    /// coordinated (possibly iCloud) disk write.
    private func markDirtyAndScheduleSave() {
        let snapshot = currentSnapshot()
        guard snapshot != baselineSnapshot else {
            isDirty = false
            saveTask?.cancel()
            return
        }
        isDirty = true
        saveTask?.cancel()
        saveTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            await save()
        }
    }

    private func save() async {
        // If the team was deleted while its editor was on screen, onDisappear
        // would otherwise resurrect it via upsert. Skip when it's already gone.
        guard isDirty, store.team(byID: loadedTeamID) != nil else { return }
        let editedSnapshot = currentSnapshot()
        let teamToSave = currentTeam()
        do {
            try await store.upsert(teamToSave)
            if loadedTeamID == teamToSave.id {
                baselineSnapshot = editedSnapshot
                isDirty = currentSnapshot() != baselineSnapshot
            }
        } catch {
            if loadedTeamID == teamToSave.id {
                isDirty = currentSnapshot() != baselineSnapshot
            }
            onSaveFailure(error)
        }
    }

    private func flushSaveIfDirty() {
        guard isDirty, store.team(byID: loadedTeamID) != nil else { return }
        let editedSnapshot = currentSnapshot()
        let teamToSave = currentTeam()
        baselineSnapshot = editedSnapshot
        isDirty = false
        let onSaveFailure = onSaveFailure
        Task { @MainActor in
            do {
                try await store.upsert(teamToSave)
            } catch {
                onSaveFailure(error)
            }
        }
    }

    /// Build a `Team` from the current editor state, dropping unnamed rows and
    /// sorting by number. Shared by autosave and PDF export.
    private func currentTeam() -> Team {
        let cleaned = roster
            .filter { !$0.playerName.trimmingCharacters(in: .whitespaces).isEmpty }
            .sorted { $0.number < $1.number }
        return Team(
            id: loadedTeamID,
            name: name.trimmingCharacters(in: .whitespaces),
            primaryColor: primary.teamKitColor,
            secondaryColor: hasSecondary ? secondary.teamKitColor : nil,
            goalkeeperColor: hasGoalkeeper ? goalkeeper.teamKitColor : nil,
            sport: sport,
            category: category,
            taggingKey: Team.sanitizedTaggingKey(taggingKey),
            roster: cleaned,
            staff: staff.filter { !$0.trimmedName.isEmpty },
            emblem: currentEmblem,
            createdAt: createdAt,
            updatedAt: Date()
        )
    }

    /// Export the roster as a laid-out PDF (number, name, face, team name) via a
    /// save panel. Face images come from the linked Known People thumbnails.
    private func exportPDF() {
        let team = currentTeam()
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.canCreateDirectories = true
        let base = team.name.isEmpty ? String(localized: "Roster", comment: "Default file name for an exported team roster") : team.name
        panel.nameFieldStringValue = "\(base).pdf"
        panel.title = String(localized: "Export Roster PDF")
        guard panel.runModal() == .OK, let url = panel.url else { return }

        Task {
            var thumbnails: [UUID: NSImage] = [:]
            for personID in Set(team.roster.compactMap(\.knownPersonID)) {
                guard !Task.isCancelled else { return }
                if let image = await KnownPeopleService.shared.loadThumbnail(for: personID) {
                    thumbnails[personID] = image
                }
            }
            guard !Task.isCancelled else { return }
            let pdf = RosterPDFExporter.makePDF(for: team, exportedOn: Date()) { id in
                thumbnails[id]
            }
            startExport(data: pdf, to: url)
        }
    }

    /// Export the roster as a plain-text list, one "<number> <name>" per line —
    /// the same format the paste/import parser accepts, so it round-trips.
    private func exportText() {
        let team = currentTeam()
        let lines = team.roster.map { "\($0.number) \($0.playerName)" }
        let text = lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")

        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true
        let base = team.name.isEmpty ? String(localized: "Roster", comment: "Default file name for an exported team roster") : team.name
        panel.nameFieldStringValue = "\(base).txt"
        panel.title = String(localized: "Export Roster Text")
        guard panel.runModal() == .OK, let url = panel.url else { return }

        startExport(data: Data(text.utf8), to: url, writingOptions: .atomic)
    }

    private func startExport(
        data: Data,
        to destinationURL: URL,
        writingOptions: Data.WritingOptions = []
    ) {
        exportTask?.cancel()
        let requestID = UUID()
        exportRequestID = requestID
        let artifact = TeamRosterExportArtifact(
            data: data,
            destinationURL: destinationURL,
            writingOptions: writingOptions
        )
        exportTask = Task { @MainActor in
            let evidence = await TeamRosterExportService.shared.export(
                [artifact],
                requestID: requestID
            )
            guard exportRequestID == requestID else { return }
            exportRequestID = nil
            exportTask = nil
            guard case .failed(let failure) = evidence.results.first else { return }
            NSAlert(error: failure.nsError).runModal()
        }
    }

    /// Import a "<number> <name>" roster from a text file, merging into the
    /// current roster via the same parser as paste.
    private func importTextFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.plainText, .text]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.title = String(localized: "Import Roster Text")
        guard panel.runModal() == .OK, let url = panel.url else { return }

        textImportTask?.cancel()
        let requestID = UUID()
        textImportRequestID = requestID
        textImportErrorMessage = nil
        textImportTask = Task { @MainActor in
            do {
                let result = try await TextFileImportService.shared.loadText(
                    from: url,
                    requestID: requestID
                )
                guard textImportRequestID == requestID else { return }
                switch result {
                case .loaded(let snapshot):
                    importRoster(from: snapshot.text)
                case .cancelledBeforeRead, .cancelledAfterRead:
                    break
                }
            } catch {
                guard textImportRequestID == requestID else { return }
                textImportErrorMessage = error.localizedDescription
            }

            guard textImportRequestID == requestID else { return }
            textImportRequestID = nil
            textImportTask = nil
        }
    }
}

/// Clickable face tile matching the roster row height. Shows the linked Known Person's
/// face thumbnail, or an inviting placeholder when unlinked so adding a face is one click.
private struct PlayerFaceTileButton: View {
    let personID: UUID?
    let linkedName: String?
    let size: CGFloat
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            ZStack(alignment: .bottomTrailing) {
                if let personID {
                    LinkedFaceThumbnail(personID: personID, size: size)
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .strokeBorder(
                                    isHovering ? Color.accentColor : Color.primary.opacity(0.16),
                                    lineWidth: isHovering ? 1.5 : 1
                                )
                        )

                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.white, .green)
                        .offset(x: 2, y: 2)
                } else {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.primary.opacity(isHovering ? 0.10 : 0.04))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .strokeBorder(
                                    isHovering ? Color.accentColor.opacity(0.75) : Color.secondary.opacity(0.35),
                                    style: StrokeStyle(lineWidth: 1, dash: [4, 3])
                                )
                        )
                        .overlay {
                            Image(systemName: "person.crop.circle.badge.plus")
                                .font(.system(size: 18))
                                .foregroundStyle(isHovering ? Color.accentColor : Color.secondary)
                        }
                        .frame(width: size, height: size)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(personID != nil
              ? String(localized: "Linked to \(linkedName ?? String(localized: "a known person")) — click to change or unlink.")
              : String(localized: "Click to link a known face to this player."))
        .accessibilityLabel("Known person face")
        .accessibilityValue(linkedName ?? String(localized: "Not linked"))
    }
}

/// On-demand searchable popover for linking a roster player to a Known Person.
/// Built only when the user clicks a player's face tile, keeping roster rendering fast.
struct KnownPersonPickerPopover: View {
    let playerName: String
    let linkedPersonID: UUID?
    let knownPeople: [KnownPersonOption]
    let onSelect: (KnownPersonOption) -> Void
    let onUnlink: () -> Void

    @State private var searchText = ""
    @FocusState private var isSearchFocused: Bool

    private var suggestedMatches: [KnownPersonOption] {
        guard searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let trimmed = playerName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard trimmed.count >= 2 else { return [] }
        let tokens = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        return knownPeople.filter { person in
            let candidate = person.name.lowercased()
            if candidate == trimmed || candidate.contains(trimmed) || trimmed.contains(candidate) {
                return true
            }
            return tokens.count > 1 && tokens.allSatisfy { candidate.contains($0) }
        }
        .prefix(3)
        .map { $0 }
    }

    private var filteredPeople: [KnownPersonOption] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else {
            let suggestedIDs = Set(suggestedMatches.map(\.id))
            return knownPeople.filter { !suggestedIDs.contains($0.id) }
        }
        return knownPeople.filter { $0.name.lowercased().contains(query) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("Search known people…", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.callout)
                    .focused($isSearchFocused)
                if !searchText.isEmpty {
                    Button { searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)

            Divider()

            if knownPeople.isEmpty {
                ContentUnavailableView(
                    "No Known People",
                    systemImage: "person.crop.circle",
                    description: Text("Add people from Known People or Face Management first.")
                )
                .frame(height: 160)
            } else if suggestedMatches.isEmpty && filteredPeople.isEmpty {
                ContentUnavailableView(
                    "No Matches",
                    systemImage: "magnifyingglass",
                    description: Text("No known people match \"\(searchText)\".")
                )
                .frame(height: 140)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if !suggestedMatches.isEmpty {
                            Text("Suggested Match")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 10)
                                .padding(.top, 6)
                                .padding(.bottom, 2)
                            ForEach(suggestedMatches) { person in
                                personRow(person)
                            }
                            if !filteredPeople.isEmpty {
                                Divider().padding(.vertical, 4)
                            }
                        }

                        ForEach(filteredPeople) { person in
                            personRow(person)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .frame(maxHeight: 240)
            }

            if linkedPersonID != nil {
                Divider()
                Button(role: .destructive, action: onUnlink) {
                    Label("Unlink Face", systemImage: "person.crop.circle.badge.xmark")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.borderless)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            }
        }
        .frame(width: 260)
        .onAppear { isSearchFocused = true }
    }

    private func personRow(_ person: KnownPersonOption) -> some View {
        Button {
            onSelect(person)
        } label: {
            HStack(spacing: 8) {
                LinkedFaceThumbnail(personID: person.id, size: 28, cornerRadius: 5)
                Text(person.name)
                    .font(.callout)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if linkedPersonID == person.id {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Multi-team export picker for sharing selected teams as a portable JSON bundle.
private struct TeamLibraryExportSheet: View {
    @Environment(\.dismiss) private var dismiss

    let allTeams: [Team]
    let onError: (Error) -> Void

    @State private var selectedIDs: Set<UUID>
    @State private var sportFilter: TeamSport?
    @State private var isExporting = false

    init(allTeams: [Team], initialSelection: Set<UUID>, onError: @escaping (Error) -> Void) {
        self.allTeams = allTeams
        self.onError = onError
        let validInitial = initialSelection.intersection(Set(allTeams.map(\.id)))
        _selectedIDs = State(initialValue: validInitial.isEmpty ? Set(allTeams.map(\.id)) : validInitial)
    }

    private var visibleTeams: [Team] {
        allTeams.filter { sportFilter == nil || $0.effectiveSport == sportFilter }
    }

    private var presentSports: [TeamSport] {
        let used = Set(allTeams.map(\.effectiveSport))
        return TeamSport.allCases.filter { used.contains($0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Export Teams")
                .font(.title2.weight(.semibold))
            Text("Choose the teams to export into a portable JSON file for sharing with a colleague. Personal face links are excluded.")
                .font(.callout)
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                Button("Select All") {
                    selectedIDs.formUnion(visibleTeams.map(\.id))
                }
                .controlSize(.small)
                Button("Select None") {
                    selectedIDs.subtract(visibleTeams.map(\.id))
                }
                .controlSize(.small)

                Spacer()

                if presentSports.count > 1 {
                    Menu {
                        Button { sportFilter = nil } label: {
                            Label("All sports", systemImage: sportFilter == nil ? "checkmark" : "line.3.horizontal.decrease.circle")
                        }
                        Divider()
                        ForEach(presentSports, id: \.self) { sport in
                            Button { sportFilter = sport } label: {
                                Label(sport.displayName, systemImage: sportFilter == sport ? "checkmark" : sport.symbolName)
                            }
                        }
                    } label: {
                        Label(
                            sportFilter?.displayName ?? String(localized: "All sports"),
                            systemImage: sportFilter?.symbolName ?? "line.3.horizontal.decrease.circle"
                        )
                        .font(.caption)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
            }

            List(visibleTeams) { team in
                Toggle(isOn: Binding(
                    get: { selectedIDs.contains(team.id) },
                    set: { isOn in
                        if isOn { selectedIDs.insert(team.id) } else { selectedIDs.remove(team.id) }
                    }
                )) {
                    HStack(spacing: 8) {
                        TeamBadge(team: team, height: 12)
                        Text(team.name.isEmpty ? String(localized: "Untitled Team") : team.name)
                            .lineLimit(1)
                        Spacer()
                        Label(team.effectiveSport.displayName, systemImage: team.effectiveSport.symbolName)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("· \(team.roster.count) players")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(minHeight: 240, maxHeight: 340)

            HStack {
                Text("\(selectedIDs.count) of \(allTeams.count) selected")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(selectedIDs.count == 1 ? "Export 1 Team…" : "Export \(selectedIDs.count) Teams…") {
                    exportSelected()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(selectedIDs.isEmpty || isExporting)
            }
        }
        .padding(20)
        .frame(width: 480)
    }

    private func exportSelected() {
        let chosen = allTeams.filter { selectedIDs.contains($0.id) }
        guard !chosen.isEmpty else { return }

        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        panel.title = String(localized: "Export Teams")
        panel.nameFieldStringValue = chosen.count == 1
            ? "\(chosen[0].name.isEmpty ? String(localized: "Team", comment: "Default file name for an exported team") : chosen[0].name).json"
            : "Aagedal Teams.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }

        isExporting = true
        Task {
            do {
                let data = try TeamLibraryBundle.exportData(for: chosen)
                let artifact = TeamRosterExportArtifact(
                    data: data,
                    destinationURL: url,
                    writingOptions: .atomic
                )
                let evidence = await TeamRosterExportService.shared.export([artifact], requestID: UUID())
                await MainActor.run {
                    isExporting = false
                    if case .failed(let failure) = evidence.results.first {
                        onError(failure.nsError)
                    } else {
                        dismiss()
                    }
                }
            } catch {
                await MainActor.run {
                    isExporting = false
                    onError(error)
                }
            }
        }
    }
}

/// Multi-team import preview with selection checkboxes and conflict handling.
private struct TeamLibraryImportSheet: View {
    @Environment(\.dismiss) private var dismiss

    let incomingTeams: [Team]
    let existingTeams: [Team]
    let onImport: ([Team]) -> Void

    @State private var selectedIDs: Set<UUID>
    @State private var conflictStrategy: TeamLibraryBundle.ImportConflictStrategy = .updateExistingPreservingFaces

    init(
        incomingTeams: [Team],
        existingTeams: [Team],
        onImport: @escaping ([Team]) -> Void
    ) {
        self.incomingTeams = incomingTeams
        self.existingTeams = existingTeams
        self.onImport = onImport
        _selectedIDs = State(initialValue: Set(incomingTeams.map(\.id)))
    }

    private var matchingCount: Int {
        incomingTeams.filter {
            selectedIDs.contains($0.id)
                && TeamLibraryBundle.matchingExistingTeam(for: $0, in: existingTeams) != nil
        }.count
    }

    private var preparedTeams: [Team] {
        let chosen = incomingTeams.filter { selectedIDs.contains($0.id) }
        return TeamLibraryBundle.prepareImport(chosen, existing: existingTeams, strategy: conflictStrategy)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Import Teams")
                .font(.title2.weight(.semibold))
            Text("Select the teams to add to your Teams library.")
                .font(.callout)
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                Button("Select All") { selectedIDs = Set(incomingTeams.map(\.id)) }
                    .controlSize(.small)
                Button("Select None") { selectedIDs.removeAll() }
                    .controlSize(.small)
                Spacer()
            }

            List(incomingTeams) { team in
                let hasConflict = TeamLibraryBundle.matchingExistingTeam(for: team, in: existingTeams) != nil
                Toggle(isOn: Binding(
                    get: { selectedIDs.contains(team.id) },
                    set: { isOn in
                        if isOn { selectedIDs.insert(team.id) } else { selectedIDs.remove(team.id) }
                    }
                )) {
                    HStack(spacing: 8) {
                        TeamBadge(team: team, height: 12)
                        Text(team.name.isEmpty ? String(localized: "Untitled Team") : team.name)
                            .lineLimit(1)
                        if hasConflict {
                            Text("Exists")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.orange.opacity(0.18), in: Capsule())
                                .foregroundStyle(.orange)
                        }
                        Spacer()
                        Label(team.effectiveSport.displayName, systemImage: team.effectiveSport.symbolName)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("· \(team.roster.count) players")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(minHeight: 220, maxHeight: 320)

            if matchingCount > 0 {
                Picker("Existing teams (\(matchingCount))", selection: $conflictStrategy) {
                    ForEach(TeamLibraryBundle.ImportConflictStrategy.allCases) { strategy in
                        Text(strategy.title).tag(strategy)
                    }
                }
            }

            HStack {
                let count = preparedTeams.count
                Text(count == 0 ? String(localized: "No teams will be imported")
                     : count == 1 ? String(localized: "1 team ready to import")
                     : String(localized: "\(count) teams ready to import"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(count == 1 ? "Import 1 Team" : "Import \(count) Teams") {
                    onImport(preparedTeams)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(preparedTeams.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 500)
    }
}

/// A rounded thumbnail of a Known Person's representative face, seeded synchronously from
/// the in-memory cache when available and loaded asynchronously on cache miss.
private struct LinkedFaceThumbnail: View {
    let personID: UUID
    var size: CGFloat = 44
    var cornerRadius: CGFloat = 8

    @State private var image: NSImage?

    init(personID: UUID, size: CGFloat = 44, cornerRadius: CGFloat = 8) {
        self.personID = personID
        self.size = size
        self.cornerRadius = cornerRadius
        _image = State(initialValue: KnownPeopleService.shared.cachedThumbnail(for: personID))
    }

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "person.crop.circle.fill")
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(.secondary)
                    .padding(max(4, size * 0.16))
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
        .background(RoundedRectangle(cornerRadius: cornerRadius).fill(.quaternary))
        .task(id: personID) {
            if let cached = KnownPeopleService.shared.cachedThumbnail(for: personID) {
                image = cached
            } else {
                image = await KnownPeopleService.shared.loadThumbnail(for: personID)
            }
        }
    }
}

extension Color {
    init(_ kit: TeamKitColor) {
        self.init(.sRGB, red: kit.r, green: kit.g, blue: kit.b)
    }

    init(_ rgb: ColorRGB) {
        self.init(.sRGB, red: rgb.r, green: rgb.g, blue: rgb.b)
    }

    /// Convert to a kit colour by resolving in the sRGB space.
    var teamKitColor: TeamKitColor {
        let ns = NSColor(self).usingColorSpace(.sRGB) ?? NSColor(self)
        return TeamKitColor(r: Double(ns.redComponent), g: Double(ns.greenComponent), b: Double(ns.blueComponent))
    }
}
