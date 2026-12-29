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
        case .home: "New Home Team"
        case .away: "New Away Team"
        case .event: "New Event Startlist"
        }
    }

    var saveButtonTitle: String {
        switch self {
        case .home: "Save & Use as Home"
        case .away: "Save & Use as Away"
        case .event: "Save & Use Startlist"
        }
    }

    var namePlaceholder: String {
        switch self {
        case .home: "e.g. Home FC"
        case .away: "e.g. Away United"
        case .event: "e.g. Oslo Half Marathon"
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
            createdAt: now,
            updatedAt: now
        )
    }
}

/// Per-folder sports setup: choose a two-team match (pick home & away, confirm the
/// colour → team mapping) or an individual event (pick one startlist; bibs resolve directly).
/// Teams can be created inline and assigned in one step without navigating into another sheet.
struct MatchSetupView: View {
    @Bindable var viewModel: FaceRecognitionViewModel
    let folderURL: URL?

    @State private var store = RosterStore.shared
    @State private var mode: MatchMode = .team
    @State private var homeID: UUID?
    @State private var awayID: UUID?
    @State private var eventID: UUID?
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
            return true
        case .event:
            return eventID.map { validIDs.contains($0) } ?? false
        }
    }

    private var saveDisabledHint: String? {
        guard !canSave else { return nil }
        if activeCreationSlot != nil {
            return "Save the new \(mode == .team ? "team" : "startlist") above first, or cancel."
        }
        if teams.isEmpty {
            return mode == .team
                ? "Create at least one team above to resolve player names."
                : "Create a startlist above to resolve athlete names."
        }
        if mode == .team, let homeID, let awayID, homeID == awayID {
            return "Home and Away must be different teams."
        }
        return mode == .team
            ? "Select or create at least one team."
            : "Select or create a startlist."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section {
                    Picker("Type", selection: $mode) {
                        Text("Team match").tag(MatchMode.team)
                        Text("Individual event").tag(MatchMode.event)
                    }
                    .pickerStyle(.segmented)
                    .disabled(isSavingInlineTeam || isSavingMatch)
                } footer: {
                    Text(mode == .team
                         ? "Two teams that may share a number, told apart by kit colour."
                         : "One startlist — each bib number maps directly to an athlete, no team colour.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if mode == .team {
                    Section {
                        if !teams.isEmpty {
                            teamSlotRow(title: "Home", selection: $homeID, slot: .home)
                            teamSlotRow(title: "Away", selection: $awayID, slot: .away)
                        } else if activeCreationSlot == nil {
                            emptyLibraryCallout(slot: .home)
                        }

                        if let slot = activeCreationSlot, slot == .home || slot == .away {
                            inlineTeamCreator(for: slot)
                        }

                        HStack {
                            Button(teams.isEmpty ? "Open Teams Library…" : "Manage All Teams…") {
                                openTeamsLibrary()
                            }
                            .buttonStyle(.link)
                            .font(.caption)
                            .disabled(isSavingInlineTeam || isSavingMatch)
                            Spacer()
                        }
                    } header: {
                        Text("Match teams")
                    } footer: {
                        Text(teams.isEmpty
                             ? "Create a team here with jersey numbers and player names — it is saved to your Teams library and added to this match automatically."
                             : "Pick existing teams or click New… to create one right here. Set both teams to tell same-number players apart by kit colour; one team is enough if you only need to tag that squad.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if let cluster = viewModel.pendingColorClusterConfirmation {
                        confirmationSection(cluster)
                    }

                    if !viewModel.ambiguousNumberDetections.isEmpty {
                        ambiguousSection
                    }
                } else {
                    Section {
                        if !teams.isEmpty {
                            teamSlotRow(title: "Athletes", selection: $eventID, slot: .event)
                        } else if activeCreationSlot == nil {
                            emptyLibraryCallout(slot: .event)
                        }

                        if activeCreationSlot == .event {
                            inlineTeamCreator(for: .event)
                        }

                        HStack {
                            Button(teams.isEmpty ? "Open Teams Library…" : "Manage All Startlists…") {
                                openTeamsLibrary()
                            }
                            .buttonStyle(.link)
                            .font(.caption)
                            .disabled(isSavingInlineTeam || isSavingMatch)
                            Spacer()
                        }
                    } header: {
                        Text("Startlist")
                    } footer: {
                        Text("Pick an existing startlist or click New… to paste bib numbers and athlete names directly.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if let matchSaveErrorMessage {
                    Section {
                        Text(matchSaveErrorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
            .formStyle(.grouped)

            Divider()
            HStack(spacing: 12) {
                Button("Close") { dismiss() }
                    .disabled(isSavingInlineTeam || isSavingMatch)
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
        .frame(minWidth: 520, idealWidth: 520, maxWidth: 520, minHeight: 500, idealHeight: 580, maxHeight: 700)
        .onChange(of: draft.rosterText) { _, _ in
            draftParsedRosterCount = draft.parsedRoster.count
        }
        .onChange(of: mode) { _, newMode in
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
            mode = roster?.effectiveMode ?? .team
            let validIDs = Set(store.allTeams().map(\.id))
            homeID = roster?.homeTeamID.flatMap { validIDs.contains($0) ? $0 : nil }
            awayID = roster?.awayTeamID.flatMap { validIDs.contains($0) ? $0 : nil }
            eventID = roster?.effectiveMode == .event
                ? roster?.homeTeamID.flatMap { validIDs.contains($0) ? $0 : nil }
                : nil

            // First-time guidance: when the Teams library is empty, open the inline
            // creator immediately so the user doesn't face empty dropdowns.
            if store.allTeams().isEmpty && activeCreationSlot == nil {
                startInlineCreation(for: mode == .team ? .home : .event)
            }
        }
        .onDisappear {
            textImportTask?.cancel()
            textImportRequestID = nil
            inlineSaveRequestID = nil
        }
        .sheet(isPresented: $showTeamsLibrary, onDismiss: handleTeamsLibraryDismissed) {
            TeamsLibraryView()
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
                    saved = await viewModel.setMatchTeams(
                        homeTeamID: homeID,
                        awayTeamID: awayID,
                        folderURL: folderURL
                    )
                case .event:
                    saved = await viewModel.setEventStartlist(teamID: eventID, folderURL: folderURL)
                }
                guard !Task.isCancelled else { return }
                viewModel.runSportsResolution()
                if !saved {
                    matchSaveErrorMessage = viewModel.errorMessage
                        ?? "The match setup for this folder couldn't be saved."
                    return
                }
                // Close automatically when persistence and resolution complete without needing
                // colour-mapping confirmation or manual ambiguous-number disambiguation.
                if viewModel.pendingColorClusterConfirmation == nil
                    && viewModel.ambiguousNumberDetections.isEmpty {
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

    private func teamSlotRow(title: String, selection: Binding<UUID?>, slot: MatchSetupTeamSlot) -> some View {
        HStack(spacing: 8) {
            Picker(title, selection: selection) {
                Text("—").tag(UUID?.none)
                ForEach(teams) { team in
                    Text(teamPickerLabel(team)).tag(UUID?.some(team.id))
                }
            }
            Button(activeCreationSlot == slot ? "Creating…" : "New…") {
                startInlineCreation(for: slot)
            }
            .controlSize(.small)
            .disabled(activeCreationSlot == slot || isSavingInlineTeam || isSavingMatch)
            .help("Create a new \(slot == .event ? "startlist" : "team") and assign it to \(title)")
        }
    }

    private func teamPickerLabel(_ team: Team) -> String {
        let displayName = team.name.isEmpty ? "Untitled Team" : team.name
        let count = team.roster.count
        return count > 0 ? "\(displayName) (\(count))" : displayName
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

            TextField("Name", text: $draft.name, prompt: Text(slot.namePlaceholder))
                .textFieldStyle(.roundedBorder)
                .disabled(isSavingInlineTeam)

            if slot != .event {
                HStack(spacing: 12) {
                    Picker("Sport", selection: $draft.sport) {
                        ForEach(TeamSport.allCases, id: \.self) { sport in
                            Label(sport.displayName, systemImage: sport.symbolName).tag(sport)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .disabled(isSavingInlineTeam)

                    ColorPicker("Kit colour", selection: $draftColor, supportsOpacity: false)
                        .fixedSize()
                        .disabled(isSavingInlineTeam)
                }

                HStack(spacing: 8) {
                    TextField("Tagging key (optional)", text: $draft.taggingKey, prompt: Text("e.g. vg (2–4 letters for @vg7)"))
                        .textFieldStyle(.roundedBorder)
                        .disabled(isSavingInlineTeam)
                    if let key = Team.sanitizedTaggingKey(draft.taggingKey) {
                        Text("@\(key)7")
                            .font(.system(.caption2, design: .monospaced).weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.12), in: Capsule())
                    }
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(slot == .event ? "Bib numbers & athletes" : "Jersey numbers & players")
                        .font(.caption.weight(.medium))
                    Spacer()
                    Text("\(parsedCount) \(slot == .event ? "athlete" : "player")\(parsedCount == 1 ? "" : "s")")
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
                        .frame(minHeight: 96, maxHeight: 140)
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
        .padding(10)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
    }

    private func startInlineCreation(for slot: MatchSetupTeamSlot) {
        textImportTask?.cancel()
        textImportRequestID = nil
        inlineErrorMessage = nil
        draft = InlineMatchTeamDraft(
            name: "",
            sport: slot == .event ? .athletics : .football,
            primaryColor: slot.defaultKitColor,
            rosterText: ""
        )
        draftParsedRosterCount = 0
        draftColor = Color(slot.defaultKitColor)
        activeCreationSlot = slot
    }

    private func retargetInlineCreation(to slot: MatchSetupTeamSlot) {
        inlineErrorMessage = nil
        draft.sport = slot == .event ? .athletics : .football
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
                    inlineErrorMessage = "Couldn't save \(slot == .event ? "startlist" : "team"): storage changed while saving. Please try again."
                    return
                }
                switch slot {
                case .home:
                    homeID = team.id
                    if awayID == team.id { awayID = nil }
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
                inlineErrorMessage = "Couldn't save \(slot == .event ? "startlist" : "team"). \(UserFacingErrorCause.sentence(for: error))"
            }
        }
    }

    private func importRosterTextFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.plainText, .text]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.title = "Import Roster Text"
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
                        inlineErrorMessage = "No valid rows found in \(url.lastPathComponent). Expected one entry per line (number then name)."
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
                    homeID = newTeam.id
                } else if awayID == nil && homeID != newTeam.id {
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

    private func confirmationSection(_ cluster: TeamColorClusterer.ClusterResult) -> some View {
        Section("Confirm team colours") {
            Text("The scan grouped the players into two kit colours. Is this mapping correct?")
                .font(.callout)
                .foregroundStyle(.secondary)
            HStack(spacing: 16) {
                swatch("Home", color: cluster.homeCentroid, count: cluster.homeCount)
                swatch("Away", color: cluster.awayCentroid, count: cluster.awayCount)
            }
            if cluster.confidence < 0.5 {
                Label("The two kit colours look similar — double-check the mapping.",
                      systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            HStack {
                Button("Looks right") {
                    guard !isSavingMatch else { return }
                    isSavingMatch = true
                    matchSaveErrorMessage = nil
                    Task {
                        defer { isSavingMatch = false }
                        let saved = await viewModel.confirmClusterMapping(flip: false)
                        if !saved {
                            matchSaveErrorMessage = viewModel.errorMessage
                                ?? "The match setup for this folder couldn't be saved."
                            return
                        }
                        if viewModel.ambiguousNumberDetections.isEmpty { dismiss() }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isSavingMatch)
                Button("Flip teams") {
                    guard !isSavingMatch else { return }
                    isSavingMatch = true
                    matchSaveErrorMessage = nil
                    Task {
                        defer { isSavingMatch = false }
                        let saved = await viewModel.confirmClusterMapping(flip: true)
                        if !saved {
                            matchSaveErrorMessage = viewModel.errorMessage
                                ?? "The match setup for this folder couldn't be saved."
                            return
                        }
                        if viewModel.ambiguousNumberDetections.isEmpty { dismiss() }
                    }
                }
                .disabled(isSavingMatch)
            }
        }
    }

    private func swatch(_ label: String, color: ColorRGB, count: Int) -> some View {
        VStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 6)
                .fill(Color(color))
                .frame(width: 64, height: 40)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.secondary.opacity(0.4)))
            Text(label).font(.caption.bold())
            Text("\(count) players").font(.caption2).foregroundStyle(.secondary)
        }
    }

    private var ambiguousSection: some View {
        Section("Resolve ambiguous numbers") {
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
    }

    private func homeName(_ number: Int) -> String {
        viewModel.matchRoster?.homeTeamSnapshot?.player(forNumber: number)?.playerName ?? "Home"
    }

    private func awayName(_ number: Int) -> String {
        viewModel.matchRoster?.awayTeamSnapshot?.player(forNumber: number)?.playerName ?? "Away"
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

                Text("Use a plain text (.txt) file with one \(isEventStartlist ? "athlete" : "player") per line — number first, then name:")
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
