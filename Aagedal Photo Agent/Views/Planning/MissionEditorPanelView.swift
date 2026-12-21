import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Inline editor displayed directly underneath the 7-day Planning timeline for the currently selected mission.
struct MissionEditorPanelView: View {
    @Binding var mission: PlannedMission
    let templates: [MetadataTemplate]
    let settingsViewModel: SettingsViewModel
    let activeFolderURL: URL?
    let onOpenFolder: (URL) -> Void
    let onApplyToCurrentFolder: (PlannedMission) -> Void
    let onDelete: () -> Void

    static let collapsedPrioritizedPeopleLimit = 20

    @State private var rosterStore = RosterStore.shared
    @State private var newPersonInput = ""
    @State private var showAllPrioritizedPeople = false
    @State private var showMoreIPTCFields = false
    @State private var showImportPeopleSheet = false
    @State private var importPeopleDraft = ""
    @State private var showDeleteConfirm = false
    @State private var showingStructuredKeywords = false
    @State private var showingKeywordsQuickListEditor = false
    @State private var showingStructuredPersonShown = false
    @State private var showingPersonShownQuickListEditor = false
    @State private var personQuickListPopoverShown = false
    @State private var personSuggestions: [ApprovedListSuggestion] = []
    @State private var personHighlightedIndex: Int?
    @State private var personInputFocused = false
    @State private var keywordNoticeMessage: String?
    @State private var quickListAppendTask: Task<Void, Never>?
    @State private var isReverseGeocoding = false
    @State private var geocodingError: String?
    @State private var geocodingTask: Task<Void, Never>?
    @State private var geocodingRequestID = 0
    @State private var keywordSuggestionMemo = MissionSuggestionCandidateMemo()
    @State private var personSuggestionMemo = MissionSuggestionCandidateMemo()
    @FocusState private var focusedField: String?

    private let geocodingService = GeocodingService()

    private var teams: [Team] { rosterStore.allTeams() }

    var body: some View {
        VStack(spacing: 0) {
            editorHeader
            Divider()

            ScrollView(.vertical) {
                HStack(alignment: .top, spacing: 14) {
                    iptcMetadataCard
                        .frame(maxWidth: .infinity, alignment: .topLeading)

                    VStack(spacing: 12) {
                        peopleAndMatchCard
                        privateNotesAndContactCard
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
                .padding(14)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: mission.id) { _, _ in
            geocodingTask?.cancel()
            geocodingTask = nil
            isReverseGeocoding = false
            geocodingError = nil
            keywordNoticeMessage = nil
            newPersonInput = ""
            personSuggestions = []
            personHighlightedIndex = nil
            showAllPrioritizedPeople = false
        }
        .onChange(of: mission.prioritizedPeople.count) { _, count in
            if count <= Self.collapsedPrioritizedPeopleLimit {
                showAllPrioritizedPeople = false
            }
        }
        .onDisappear {
            geocodingTask?.cancel()
            quickListAppendTask?.cancel()
        }
        .sheet(isPresented: $showImportPeopleSheet) {
            importPeopleSheet
        }
        .sheet(isPresented: $showingStructuredKeywords) {
            StructuredKeywordsPicker(
                onAddKeywords: { expanded in
                    addStructuredKeywords(expanded)
                },
                onClose: {
                    showingStructuredKeywords = false
                }
            )
        }
        .sheet(isPresented: $showingKeywordsQuickListEditor) {
            KeywordListEditor(
                title: "Keywords Quick List",
                storeKey: .quick(.keywords)
            )
        }
        .sheet(isPresented: $showingStructuredPersonShown) {
            StructuredKeywordsPicker(
                onAddKeywords: { expanded in
                    addStructuredPeople(expanded)
                },
                onActivate: { activation in
                    addStructuredPeople(activation.values, activation: activation)
                },
                allowsCategorySelection: true,
                onAddCategory: { category in
                    addStructuredPersonCategory(category)
                },
                onClose: {
                    showingStructuredPersonShown = false
                },
                service: .personShown,
                supportsRelatedKeywords: true,
                searchPrompt: "Search people, categories, or alternate spellings…",
                emptyTitle: "No structured Person Shown file loaded",
                emptySubtitle: "Build or import a name tree in Settings → Structured Person Shown."
            )
        }
        .sheet(isPresented: $showingPersonShownQuickListEditor) {
            KeywordListEditor(
                title: "Person Shown Quick List",
                storeKey: .quick(.personShown)
            )
        }
        .confirmationDialog(
            "Delete \"\(mission.displayTitle)\"?",
            isPresented: $showDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("Delete Mission", role: .destructive) { onDelete() }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Already-ingested folders and their metadata are not affected.")
        }
    }

    // MARK: - Header

    private var editorHeader: some View {
        HStack(spacing: 10) {
            // Color picker menu
            Menu {
                ForEach(MissionColorPreset.allCases) { preset in
                    Button {
                        mission.colorHex = preset.rawValue
                    } label: {
                        Label(preset.displayName, systemImage: mission.colorHex == preset.rawValue ? "checkmark.circle.fill" : "circle.fill")
                    }
                }
            } label: {
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color(missionHex: mission.colorHex))
                    .frame(width: 14, height: 14)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Change mission color")

            TextField("Mission title", text: $mission.title)
                .textFieldStyle(.plain)
                .font(.title3.weight(.semibold))
                .frame(minWidth: 160, maxWidth: 280)

            DatePicker(
                "Start",
                selection: Binding(
                    get: { mission.startDate },
                    set: { newStart in
                        let duration = max(15 * 60, mission.endDate.timeIntervalSince(mission.startDate))
                        mission.startDate = newStart
                        mission.endDate = newStart.addingTimeInterval(duration)
                    }
                ),
                displayedComponents: [.date, .hourAndMinute]
            )
            .labelsHidden()
            .controlSize(.small)

            Text("–")
                .foregroundStyle(.secondary)

            DatePicker(
                "End",
                selection: Binding(
                    get: { mission.endDate },
                    set: { newEnd in
                        let cal = Calendar.current
                        let timeComponents = cal.dateComponents([.hour, .minute, .second], from: newEnd)
                        var targetComponents = cal.dateComponents([.year, .month, .day], from: mission.startDate)
                        targetComponents.hour = timeComponents.hour
                        targetComponents.minute = timeComponents.minute
                        targetComponents.second = timeComponents.second
                        if var anchored = cal.date(from: targetComponents) {
                            if anchored <= mission.startDate {
                                anchored = cal.date(byAdding: .day, value: 1, to: anchored) ?? anchored
                            }
                            mission.endDate = max(mission.startDate.addingTimeInterval(15 * 60), anchored)
                        } else {
                            mission.endDate = max(mission.startDate.addingTimeInterval(15 * 60), newEnd)
                        }
                    }
                ),
                displayedComponents: [.hourAndMinute]
            )
            .labelsHidden()
            .controlSize(.small)

            if mission.isIngested {
                if let firstPath = mission.linkedFolderPaths.last {
                    let folderURL = URL(fileURLWithPath: firstPath)
                    Button {
                        onOpenFolder(folderURL)
                    } label: {
                        Label("Open Folder", systemImage: "checkmark.circle.fill")
                            .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .tint(.green)
                    .controlSize(.small)
                    .help("Open linked folder: \(folderURL.lastPathComponent)")
                }
            }

            Spacer(minLength: 6)

            if activeFolderURL != nil {
                Button {
                    onApplyToCurrentFolder(mission)
                } label: {
                    Label("Link to Open Folder", systemImage: "link")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Attach this mission's priority people, match roster, and notes to the currently open folder")
            }

            if !templates.isEmpty {
                Menu {
                    ForEach(templates) { template in
                        Button(template.name) {
                            applyMetadataTemplate(template)
                        }
                    }
                } label: {
                    Label("Template", systemImage: "doc.on.doc")
                }
                .controlSize(.small)
                .help("Load fields from a saved Metadata Template")
            }

            Button(role: .destructive) {
                showDeleteConfirm = true
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Delete mission")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    // MARK: - Left Column: Pre-Programmed IPTC Metadata

    private var iptcMetadataCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("Pre-Programmed IPTC Metadata", systemImage: "tag")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text("Suggested on Ingest")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.primary.opacity(0.06), in: Capsule())
                }

                // Headline
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text("Headline")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        variableInsertMenu { token in
                            let current = mission.metadata.title ?? ""
                            mission.updateHeadline(current.isEmpty ? token : "\(current) \(token)")
                        }
                    }
                    TextField(
                        "Defaults to mission title if blank",
                        text: Binding(
                            get: { mission.metadata.title ?? "" },
                            set: { mission.updateHeadline($0) }
                        )
                    )
                    .textFieldStyle(.roundedBorder)
                }

                // Description
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text("Description")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        variableInsertMenu { token in
                            let current = mission.metadata.description ?? ""
                            mission.metadata.description = current.isEmpty ? token : "\(current) \(token)"
                        }
                    }
                    TextEditor(text: optionalBinding(\.description))
                        .font(.body)
                        .frame(minHeight: 62, maxHeight: 110)
                        .padding(4)
                        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.12)))
                }

                // Keywords (matching Organize's MetadataPanel suggestions, quick list, and structured tree)
                missionKeywordsEditor

                // Location fields
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("City")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("e.g. Oslo", text: optionalBinding(\.city))
                            .textFieldStyle(.roundedBorder)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Venue / Sublocation")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("e.g. Intility Arena", text: optionalBinding(\.sublocation))
                            .textFieldStyle(.roundedBorder)
                    }
                }

                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Country")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("e.g. Norway", text: optionalBinding(\.country))
                            .textFieldStyle(.roundedBorder)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Event")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("e.g. Eliteserien", text: optionalBinding(\.event))
                            .textFieldStyle(.roundedBorder)
                    }
                }

                // GPS Map & Coordinates (matching Organize's MetadataPanel)
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Attach pinned GPS coordinates on ingest", isOn: $mission.includeGPS)
                        .controlSize(.small)

                    GPSSectionView(
                        latitude: Binding(
                            get: { mission.metadata.latitude },
                            set: { mission.metadata.latitude = $0 }
                        ),
                        longitude: Binding(
                            get: { mission.metadata.longitude },
                            set: { mission.metadata.longitude = $0 }
                        ),
                        onChanged: {
                            let hasCoords = mission.metadata.latitude != nil && mission.metadata.longitude != nil
                            mission.includeGPS = hasCoords
                            geocodingError = nil
                        },
                        focusKey: "planning.gps",
                        focusedField: $focusedField,
                        isReverseGeocoding: isReverseGeocoding,
                        geocodingError: geocodingError,
                        onReverseGeocode: {
                            reverseGeocodeMissionLocation()
                        },
                        collapseStorageKey: "planningGpsLocationCollapsed"
                    )
                    .id(mission.id)
                }

                // Additional IPTC fields disclosure
                DisclosureGroup("More IPTC Fields (Job ID, Credit, Copyright, Instructions)", isExpanded: $showMoreIPTCFields) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Job ID").font(.caption).foregroundStyle(.secondary)
                                TextField("Assignment / Job ID", text: optionalBinding(\.jobId))
                                    .textFieldStyle(.roundedBorder)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text("State / Province").font(.caption).foregroundStyle(.secondary)
                                TextField("State / Province", text: optionalBinding(\.provinceState))
                                    .textFieldStyle(.roundedBorder)
                            }
                        }
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Creator").font(.caption).foregroundStyle(.secondary)
                                TextField("Photographer", text: optionalBinding(\.creator))
                                    .textFieldStyle(.roundedBorder)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Credit").font(.caption).foregroundStyle(.secondary)
                                TextField("Agency / Credit", text: optionalBinding(\.credit))
                                    .textFieldStyle(.roundedBorder)
                            }
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Copyright").font(.caption).foregroundStyle(.secondary)
                            TextField("Copyright notice", text: optionalBinding(\.copyright))
                                .textFieldStyle(.roundedBorder)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Instructions / Source").font(.caption).foregroundStyle(.secondary)
                            HStack(spacing: 8) {
                                TextField("Special instructions", text: optionalBinding(\.instructions))
                                    .textFieldStyle(.roundedBorder)
                                TextField("Source", text: optionalBinding(\.source))
                                    .textFieldStyle(.roundedBorder)
                            }
                        }
                    }
                    .padding(.top, 6)
                }
                .font(.caption)
            }
            .padding(4)
        }
    }

    // MARK: - Right Column Top: Prioritized People & Match Setup

    private var peopleAndMatchCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("People Auto-Suggest & Match", systemImage: "person.2")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text("Person Shown Priority")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                }

                // Prioritized People List
                missionPrioritizedPeopleEditor

                Divider()

                // Optional Match / Event Setup
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Optional Match / Event Roster")
                            .font(.caption.weight(.semibold))
                        Spacer()
                        Picker("Match Mode", selection: matchModeSelection) {
                            Text("None").tag(Optional<MatchMode>.none)
                            Text("Two-Team Match").tag(Optional<MatchMode>.some(.team))
                            Text("Event Startlist").tag(Optional<MatchMode>.some(.event))
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .frame(width: 150)
                    }

                    if let config = mission.matchConfiguration {
                        if teams.isEmpty {
                            Text("No teams or startlists saved yet. Create teams in Tools ▸ Teams & Rosters.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        } else if config.mode == .team {
                            HStack(spacing: 8) {
                                teamPicker(label: "Home", selection: homeTeamBinding)
                                Text("vs")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                teamPicker(label: "Away", selection: awayTeamBinding)
                            }
                            Text("When accepted on ingest, writes `.face_data/match_roster.json` so jersey OCR is ready immediately.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        } else {
                            teamPicker(label: "Startlist", selection: homeTeamBinding)
                            Text("Bib numbers resolve directly to athlete names after ingest.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text("Attach a Team Match or Event Startlist to pre-configure jersey/bib recognition.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(4)
        }
    }

    // MARK: - Right Column Bottom: Private Shoot Notes & Contact

    private var privateNotesAndContactCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("Shoot Notes & Contact", systemImage: "note.text")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text("Private · Not in IPTC")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.14), in: Capsule())
                }

                TextEditor(text: $mission.shootNotes)
                    .font(.body)
                    .frame(minHeight: 54, maxHeight: 110)
                    .padding(4)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.12)))

                Divider()

                Text("Contact Person")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                HStack(spacing: 8) {
                    TextField("Name", text: $mission.contact.name)
                        .textFieldStyle(.roundedBorder)
                    TextField("Role / Desk", text: $mission.contact.role)
                        .textFieldStyle(.roundedBorder)
                }

                HStack(spacing: 8) {
                    TextField("Phone / SMS", text: $mission.contact.phone)
                        .textFieldStyle(.roundedBorder)
                    if !mission.contact.phone.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button {
                            openSMS(mission.contact.phone)
                        } label: {
                            Label("Message", systemImage: "message")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                HStack(spacing: 8) {
                    TextField("Email address", text: $mission.contact.email)
                        .textFieldStyle(.roundedBorder)
                    if !mission.contact.email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button {
                            openMail(mission.contact.email, subject: mission.title)
                        } label: {
                            Label("Mail", systemImage: "envelope")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
            .padding(4)
        }
    }

    // MARK: - Import People List Sheet

    private var importPeopleSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Import Prioritized People List")
                .font(.headline)

            Text("Paste one person per line (`Name` or `Name — Role` / `Name, Role`), or load from a `.txt` / `.csv` file. These names are prioritized in \"Person Shown\" auto-suggest for this mission's folder.")
                .font(.caption)
                .foregroundStyle(.secondary)

            TextEditor(text: $importPeopleDraft)
                .font(.body.monospaced())
                .frame(minHeight: 160)
                .padding(4)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.15)))

            let previewCount = MissionPeopleListImporter.parse(importPeopleDraft).count

            HStack {
                Button("Choose Text / CSV File…") {
                    loadPeopleFromFile()
                }
                Spacer()
                Text("\(previewCount) \(previewCount == 1 ? "person" : "people") detected")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Cancel") { showImportPeopleSheet = false }
                    .keyboardShortcut(.cancelAction)
                Button("Add People") {
                    mission.prioritizedPeople = MissionPeopleListImporter.parse(
                        importPeopleDraft,
                        mergingInto: mission.prioritizedPeople
                    )
                    showImportPeopleSheet = false
                }
                .buttonStyle(.borderedProminent)
                .disabled(previewCount == 0)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 480)
    }

    // MARK: - Bindings & Actions

    private func optionalBinding(_ keyPath: WritableKeyPath<IPTCMetadata, String?>) -> Binding<String> {
        Binding(
            get: { mission.metadata[keyPath: keyPath] ?? "" },
            set: { newValue in
                let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                mission.metadata[keyPath: keyPath] = trimmed.isEmpty ? nil : newValue
            }
        )
    }

    private var matchModeSelection: Binding<MatchMode?> {
        Binding(
            get: { mission.matchConfiguration?.mode },
            set: { newMode in
                if let newMode {
                    if var existing = mission.matchConfiguration {
                        existing.mode = newMode
                        if newMode == .event {
                            existing.awayTeamID = nil
                            existing.awayTeamSnapshot = nil
                        }
                        mission.matchConfiguration = existing
                    } else {
                        mission.matchConfiguration = MissionMatchConfiguration(mode: newMode)
                    }
                } else {
                    mission.matchConfiguration = nil
                }
            }
        )
    }

    private var homeTeamBinding: Binding<UUID?> {
        Binding(
            get: { mission.matchConfiguration?.homeTeamID },
            set: { newID in
                guard var config = mission.matchConfiguration else { return }
                config.homeTeamID = newID
                config.homeTeamSnapshot = newID.flatMap { id in teams.first { $0.id == id } }
                mission.matchConfiguration = config
            }
        )
    }

    private var awayTeamBinding: Binding<UUID?> {
        Binding(
            get: { mission.matchConfiguration?.awayTeamID },
            set: { newID in
                guard var config = mission.matchConfiguration else { return }
                config.awayTeamID = newID
                config.awayTeamSnapshot = newID.flatMap { id in teams.first { $0.id == id } }
                mission.matchConfiguration = config
            }
        )
    }

    private func teamPicker(label: String, selection: Binding<UUID?>) -> some View {
        Picker(label, selection: selection) {
            Text("Choose \(label)…").tag(Optional<UUID>.none)
            ForEach(teams) { team in
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color(team.primaryColor))
                        .frame(width: 8, height: 8)
                    Text(team.name)
                }
                .tag(Optional<UUID>.some(team.id))
            }
        }
        .labelsHidden()
        .controlSize(.small)
    }

    private func variableInsertMenu(onInsert: @escaping (String) -> Void) -> some View {
        Menu {
            ForEach(["{date}", "{city}", "{country}", "{filename}", "{seq}", "{persons}"], id: \.self) { token in
                Button(token) { onInsert(token) }
            }
        } label: {
            Text("+ Variable")
                .font(.caption2.monospaced())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    @ViewBuilder
    private var missionKeywordsEditor: some View {
        let approved = settingsViewModel.approvedLists
        let approvedActive = approved.isActive(for: .keywords)
        let approvedMode = approved.mode(for: .keywords)
        let quickList = settingsViewModel.loadKeywordsList()

        let suggestionProvider: ((String) -> [ApprovedListSuggestion])? = {
            if approvedActive {
                return { prefix in approved.suggestions(prefix: prefix, in: .keywords) }
            }
            let candidates = keywordSuggestionMemo.merged([
                quickList,
                StructuredKeywordService.shared.allDisambiguatedSearchableNames(),
            ])
            guard !candidates.isEmpty else { return nil }
            return { prefix in ApprovedListService.suggestions(prefix: prefix, in: candidates) }
        }()

        let suggestionExpander: ((String) -> StructuredKeywordActivation?)? = approvedActive
            ? nil
            : { name in StructuredKeywordService.shared.activation(forName: name) }

        let validator: ((String) -> KeywordValidation)? = approvedActive
            ? { value in approved.validate(value, in: .keywords) }
            : nil

        let flagged: Set<String> = {
            guard approvedActive, approvedMode != .suggest else { return [] }
            return Set(mission.metadata.keywords.filter { !approved.contains($0, in: .keywords) })
        }()

        VStack(alignment: .leading, spacing: 4) {
            KeywordsEditorWithDiff(
                label: "Keywords",
                keywords: $mission.metadata.keywords,
                placeholder: "Add keyword (comma or Return)…",
                onChange: { keywordNoticeMessage = nil },
                showPresetSelectionIndicator: true,
                allowsPresetToggleRemoval: true,
                onAddCurrentToQuickList: {
                    addCurrentKeywordsToQuickList(mission.metadata.keywords)
                },
                presetList: quickList,
                focusKey: "planning.keywords",
                focusedField: $focusedField,
                suggestionProvider: suggestionProvider,
                validator: validator,
                suggestionExpander: suggestionExpander,
                flaggedKeywords: flagged,
                hideQuickListMenu: false,
                autoHighlightFirstSuggestion: approvedActive && approvedMode != .suggest,
                onValidationReject: { rejected in
                    let count = rejected.count
                    let word = count == 1 ? "keyword" : "keywords"
                    let sample = rejected.prefix(3).joined(separator: ", ")
                    keywordNoticeMessage = "\(count) \(word) not added (not in approved list): \(sample)"
                },
                onShowStructuredKeywords: {
                    showingStructuredKeywords = true
                },
                onEditQuickList: {
                    showingKeywordsQuickListEditor = true
                }
            )
            .id(mission.id)

            if let keywordNoticeMessage {
                Text(keywordNoticeMessage)
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
    }

    private func addStructuredKeywords(_ expanded: [String]) {
        let validated = ApprovedListService.shared.validateBulk(
            expanded,
            in: .keywords,
            source: .structuredTree
        )
        if !validated.rejected.isEmpty {
            let count = validated.rejected.count
            let word = count == 1 ? "keyword" : "keywords"
            let sample = validated.rejected.prefix(3).joined(separator: ", ")
            keywordNoticeMessage = "\(count) \(word) not added (not in approved list): \(sample)"
        } else {
            keywordNoticeMessage = nil
        }
        for kw in validated.accepted where !mission.metadata.keywords.contains(kw) {
            mission.metadata.keywords.append(kw)
        }
    }

    @ViewBuilder
    private var missionPrioritizedPeopleEditor: some View {
        let quickList = settingsViewModel.loadPersonShownList()
        let structuredCategories = StructuredKeywordService.personShown.allSearchableCategoryLabels()
        let structuredNames = StructuredKeywordService.personShown.allSearchableNames()
        let knownNames = KnownPeopleNameSuggestions.shared.currentNames
        let candidates = personSuggestionMemo.merged([
            structuredCategories,
            quickList,
            structuredNames,
            knownNames,
        ])
        let popoverActive = personInputFocused && !personSuggestions.isEmpty

        VStack(alignment: .leading, spacing: 5) {
            let totalPeople = mission.prioritizedPeople.count
            let hiddenPeopleCount = max(0, totalPeople - Self.collapsedPrioritizedPeopleLimit)
            let visiblePeople = showAllPrioritizedPeople
                ? mission.prioritizedPeople
                : Array(mission.prioritizedPeople.prefix(Self.collapsedPrioritizedPeopleLimit))

            HStack(spacing: 6) {
                Text(
                    totalPeople > 0
                        ? "Prioritized People (\(totalPeople))"
                        : "Prioritized People (boosted in Person Shown & Caption autocomplete)"
                )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("Boosted in Person Shown & Caption autocomplete")
                Spacer(minLength: 4)

                Button {
                    personQuickListPopoverShown.toggle()
                } label: {
                    Image(systemName: "list.bullet")
                        .font(.caption)
                        .foregroundStyle(quickList.isEmpty ? .secondary : .primary)
                }
                .buttonStyle(.borderless)
                .help("Choose from Person Shown Quick List")
                .accessibilityLabel("Choose prioritized people from Quick List")
                .instantPopover(isPresented: $personQuickListPopoverShown, arrowEdge: .bottom) {
                    QuickListPicker(
                        presetList: quickList,
                        currentValues: Set(mission.prioritizedPeople.map(\.name)),
                        allowsMultiple: true,
                        allowsToggleRemoval: true,
                        appliedBadge: "in mission",
                        onPick: { name in
                            addPersonNameWithOptionalStructuredExpansion(name)
                        },
                        onRemove: { name in
                            mission.prioritizedPeople.removeAll {
                                $0.name.caseInsensitiveCompare(name) == .orderedSame
                            }
                        },
                        onAddCurrentToQuickList: {
                            addCurrentEntriesToQuickList(
                                type: .personShown,
                                values: mission.prioritizedPeople.map(\.name)
                            )
                        },
                        onEditQuickList: {
                            personQuickListPopoverShown = false
                            showingPersonShownQuickListEditor = true
                        },
                        onClose: { personQuickListPopoverShown = false }
                    )
                }

                Button {
                    showingStructuredPersonShown = true
                } label: {
                    Image(systemName: "list.bullet.indent")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .help("Open Structured Person Shown picker")
                .accessibilityLabel("Choose prioritized people from Structured Person Shown")

                Button("Import List…") {
                    importPeopleDraft = ""
                    showImportPeopleSheet = true
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }

            if !mission.prioritizedPeople.isEmpty {
                MissionFlowChipLayout(spacing: 5) {
                    ForEach(visiblePeople) { person in
                        HStack(spacing: 4) {
                            Text(person.name)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                                .truncationMode(.tail)
                            if let role = person.role {
                                Text(role)
                                    .font(.caption2)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .foregroundStyle(.secondary)
                            }
                            Button {
                                mission.prioritizedPeople.removeAll { $0.id == person.id }
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 8, weight: .bold))
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
                        .overlay(
                            RoundedRectangle(cornerRadius: 5)
                                .stroke(Color.accentColor.opacity(0.32), lineWidth: 1)
                        )
                    }

                    if hiddenPeopleCount > 0 {
                        Button {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                showAllPrioritizedPeople.toggle()
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(showAllPrioritizedPeople ? "Show less" : "Show \(hiddenPeopleCount) more")
                                    .font(.caption.weight(.medium))
                                Image(systemName: showAllPrioritizedPeople ? "chevron.up" : "chevron.down")
                                    .font(.system(size: 8, weight: .semibold))
                            }
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
                            .overlay(
                                RoundedRectangle(cornerRadius: 5)
                                    .stroke(Color.primary.opacity(0.14), lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                        .help(
                            showAllPrioritizedPeople
                                ? "Show only the first \(Self.collapsedPrioritizedPeopleLimit) prioritized people"
                                : "Show all \(totalPeople) prioritized people"
                        )
                        .accessibilityLabel(
                            showAllPrioritizedPeople
                                ? "Show fewer prioritized people"
                                : "Show \(hiddenPeopleCount) more prioritized people"
                        )
                    }
                }
            }

            HStack(spacing: 6) {
                Group {
                    if !candidates.isEmpty {
                        TypeaheadTextField(
                            text: $newPersonInput,
                            placeholder: "Add person or category (e.g. Party, or Name — Role)…",
                            isFocused: $personInputFocused,
                            focusKey: "planning.personShown",
                            onSubmit: { submitPersonInput(useHighlightedSuggestion: true) },
                            onArrowDown: { movePersonSuggestionHighlight(by: 1) },
                            onArrowUp: { movePersonSuggestionHighlight(by: -1) },
                            onEscape: {
                                if personSuggestions.isEmpty {
                                    newPersonInput = ""
                                } else {
                                    personSuggestions = []
                                    personHighlightedIndex = nil
                                }
                            }
                        )
                        .frame(height: 22)
                        .instantPopover(
                            isPresented: Binding(
                                get: { popoverActive },
                                set: { if !$0 { personSuggestions = []; personHighlightedIndex = nil } }
                            ),
                            arrowEdge: .bottom
                        ) {
                            TypeaheadSuggestionsList(
                                suggestions: personSuggestions,
                                highlightedIndex: $personHighlightedIndex,
                                onSelect: { suggestion in
                                    commitPersonSuggestion(suggestion)
                                }
                            )
                        }
                        .onChange(of: newPersonInput) { _, newValue in
                            updatePersonSuggestions(for: newValue, candidates: candidates)
                        }
                    } else {
                        TextField("Add person or category (e.g. Party, or Name — Role)…", text: $newPersonInput)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { submitPersonInput(useHighlightedSuggestion: false) }
                    }
                }

                if !knownNames.isEmpty {
                    Menu {
                        ForEach(knownNames.prefix(40), id: \.self) { name in
                            Button(name) {
                                addPersonNameWithOptionalStructuredExpansion(name)
                            }
                        }
                    } label: {
                        Image(systemName: "person.crop.circle.badge.plus")
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("Add from Known People database")
                }
            }
        }
    }

    private func updatePersonSuggestions(for query: String, candidates: [String]) {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !candidates.isEmpty else {
            personSuggestions = []
            personHighlightedIndex = nil
            return
        }
        personSuggestions = ApprovedListService.suggestions(prefix: trimmed, in: candidates)
        if personSuggestions.isEmpty {
            personHighlightedIndex = nil
        } else if let idx = personHighlightedIndex, idx >= personSuggestions.count {
            personHighlightedIndex = nil
        }
    }

    private func movePersonSuggestionHighlight(by delta: Int) {
        guard !personSuggestions.isEmpty else { return }
        let count = personSuggestions.count
        switch personHighlightedIndex {
        case nil:
            personHighlightedIndex = delta > 0 ? 0 : count - 1
        case let current?:
            let next = current + delta
            if next < 0 {
                personHighlightedIndex = nil
            } else if next >= count {
                personHighlightedIndex = 0
            } else {
                personHighlightedIndex = next
            }
        }
    }

    private func commitPersonSuggestion(_ suggestion: ApprovedListSuggestion) {
        addPersonNameWithOptionalStructuredExpansion(suggestion.canonical)
        newPersonInput = ""
        personSuggestions = []
        personHighlightedIndex = nil
    }

    private func submitPersonInput(useHighlightedSuggestion: Bool) {
        if useHighlightedSuggestion,
           let idx = personHighlightedIndex,
           personSuggestions.indices.contains(idx) {
            commitPersonSuggestion(personSuggestions[idx])
            return
        }
        let trimmed = newPersonInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        addPersonNameWithOptionalStructuredExpansion(trimmed)
        newPersonInput = ""
        personSuggestions = []
        personHighlightedIndex = nil
    }

    private func addPersonNameWithOptionalStructuredExpansion(_ input: String) {
        if let category = StructuredKeywordService.personShown.categoryActivation(forLabel: input) {
            addStructuredPersonCategory(category)
        } else if let activation = StructuredKeywordService.personShown.activation(forName: input) {
            addStructuredPeople(activation.values, activation: activation)
        } else if let category = StructuredKeywordService.personShown.categoryActivation(forNameOrLabel: input) {
            addStructuredPersonCategory(category)
        } else {
            mission.prioritizedPeople = MissionPeopleListImporter.parse(
                input,
                mergingInto: mission.prioritizedPeople
            )
        }
    }

    private func addStructuredPersonCategory(_ category: StructuredKeywordCategoryActivation) {
        let lines = category.entries.map { entry -> String in
            if let role = entry.parentCategoryName, !role.isEmpty {
                return "\(entry.name) — \(role)"
            }
            return entry.name
        }
        guard !lines.isEmpty else { return }
        mission.prioritizedPeople = MissionPeopleListImporter.parse(
            lines.joined(separator: "\n"),
            mergingInto: mission.prioritizedPeople
        )
        if !category.relatedKeywords.isEmpty {
            addStructuredKeywords(category.relatedKeywords)
        }
    }

    private func addStructuredPeople(
        _ expanded: [String],
        activation: StructuredKeywordActivation? = nil
    ) {
        let joined = expanded.joined(separator: "\n")
        mission.prioritizedPeople = MissionPeopleListImporter.parse(
            joined,
            mergingInto: mission.prioritizedPeople
        )
        guard let activation else { return }
        var sideKeywords = activation.relatedKeywords
        if AppDefaults.store.bool(forKey: UserDefaultsKeys.structuredPersonShownCategoriesAsKeywords) {
            sideKeywords = activation.categoryKeywords + sideKeywords
        }
        guard !sideKeywords.isEmpty else { return }
        addStructuredKeywords(sideKeywords)
    }

    private func addCurrentKeywordsToQuickList(_ values: [String]) {
        addCurrentEntriesToQuickList(type: .keywords, values: values)
    }

    private func addCurrentEntriesToQuickList(type: QuickListType, values: [String]) {
        var seen = Set<String>()
        let sanitized = values.compactMap { raw -> String? in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { return nil }
            return trimmed
        }
        guard !sanitized.isEmpty else { return }

        quickListAppendTask?.cancel()
        let requestID = UUID()
        quickListAppendTask = Task {
            do {
                let destinationURL = try await KeywordListsStore.shared.resolveURL(for: .quick(type))
                guard !Task.isCancelled else { return }
                let result = try await KeywordListEditorPersistenceService.shared.appendEntries(
                    sanitized,
                    to: destinationURL,
                    createDestinationIfMissing: KeywordListsStore.shared.isSettledRoute(destinationURL),
                    requestID: requestID
                )
                if case let .committed(commit) = result {
                    KeywordListsStore.shared.recordExternalWrite(
                        to: .quick(type),
                        destinationURL: commit.destinationURL,
                        entries: commit.entries,
                        sourceID: commit.requestID
                    )
                }
            } catch is CancellationError {
                return
            } catch {
                keywordNoticeMessage = "Couldn't add to \(type.displayName) Quick List: \(error.localizedDescription)"
            }
        }
    }

    private func reverseGeocodeMissionLocation() {
        guard let lat = mission.metadata.latitude,
              let lon = mission.metadata.longitude else {
            geocodingError = "No GPS coordinates available"
            return
        }
        geocodingRequestID &+= 1
        let requestID = geocodingRequestID
        let targetMissionID = mission.id
        isReverseGeocoding = true
        geocodingError = nil
        geocodingTask?.cancel()
        geocodingTask = Task { @MainActor in
            defer {
                if geocodingRequestID == requestID {
                    isReverseGeocoding = false
                }
            }
            do {
                let result = try await geocodingService.reverseGeocode(latitude: lat, longitude: lon)
                guard !Task.isCancelled,
                      geocodingRequestID == requestID,
                      mission.id == targetMissionID else { return }
                if let city = result.city { mission.metadata.city = city }
                if let country = result.country { mission.metadata.country = country }
            } catch is CancellationError {
                return
            } catch {
                guard geocodingRequestID == requestID else { return }
                geocodingError = error.localizedDescription
            }
        }
    }

    // (addTypedPerson replaced by submitPersonInput / addPersonNameWithOptionalStructuredExpansion above)

    private func applyMetadataTemplate(_ template: MetadataTemplate) {
        for field in template.fields {
            let value = field.templateValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { continue }
            switch field.fieldKey {
            case "title": mission.updateHeadline(value)
            case "description": mission.metadata.description = value
            case "extendedDescription": mission.metadata.extendedDescription = value
            case "keywords":
                let incoming = value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                for kw in incoming where !mission.metadata.keywords.contains(kw) {
                    mission.metadata.keywords.append(kw)
                }
            case "personShown":
                mission.prioritizedPeople = MissionPeopleListImporter.parse(
                    value.replacingOccurrences(of: ",", with: "\n"),
                    mergingInto: mission.prioritizedPeople
                )
            case "city": mission.metadata.city = value
            case "sublocation": mission.metadata.sublocation = value
            case "provinceState": mission.metadata.provinceState = value
            case "country": mission.metadata.country = value
            case "countryCode": mission.metadata.countryCode = value
            case "event": mission.metadata.event = value
            case "jobId": mission.metadata.jobId = value
            case "creator": mission.metadata.creator = value
            case "credit": mission.metadata.credit = value
            case "copyright": mission.metadata.copyright = value
            case "instructions": mission.metadata.instructions = value
            case "source": mission.metadata.source = value
            default: break
            }
        }
    }

    private func loadPeopleFromFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.plainText, .commaSeparatedText, .tabSeparatedText]
        if panel.runModal() == .OK, let url = panel.url,
           let content = try? String(contentsOf: url, encoding: .utf8) {
            importPeopleDraft = importPeopleDraft.isEmpty ? content : "\(importPeopleDraft)\n\(content)"
        }
    }

    private func openMail(_ email: String, subject: String) {
        let cleanEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let encodedSubject = subject.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        if let url = URL(string: "mailto:\(cleanEmail)?subject=\(encodedSubject)") {
            NSWorkspace.shared.open(url)
        }
    }

    private func openSMS(_ phone: String) {
        let clean = phone.filter { $0.isNumber || $0 == "+" }
        if let url = URL(string: "sms:\(clean)") {
            NSWorkspace.shared.open(url)
        }
    }
}

// MARK: - Wrapping Flow Layout for Chips

struct MissionFlowChipLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(proposal: proposal, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let layoutProposal = ProposedViewSize(width: bounds.width, height: proposal.height)
        let result = arrange(proposal: layoutProposal, subviews: subviews)
        for (index, item) in result.items.enumerated() {
            let childProposal: ProposedViewSize = item.isConstrained
                ? ProposedViewSize(width: item.size.width, height: item.size.height)
                : .unspecified
            subviews[index].place(
                at: CGPoint(x: bounds.minX + item.position.x, y: bounds.minY + item.position.y),
                proposal: childProposal
            )
        }
    }

    private struct ArrangedItem {
        let position: CGPoint
        let size: CGSize
        let isConstrained: Bool
    }

    private func arrange(proposal: ProposedViewSize, subviews: Subviews) -> (items: [ArrangedItem], size: CGSize) {
        let maxWidth = proposal.width ?? .infinity
        var items: [ArrangedItem] = []
        items.reserveCapacity(subviews.count)
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        var maxRowWidth: CGFloat = 0

        for subview in subviews {
            let naturalSize = subview.sizeThatFits(.unspecified)
            let size: CGSize
            let isConstrained: Bool
            if maxWidth.isFinite && naturalSize.width > maxWidth {
                let constrained = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
                size = CGSize(width: min(constrained.width, maxWidth), height: constrained.height)
                isConstrained = true
            } else {
                size = naturalSize
                isConstrained = false
            }

            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += lineHeight + spacing
                lineHeight = 0
            }

            items.append(ArrangedItem(position: CGPoint(x: x, y: y), size: size, isConstrained: isConstrained))
            lineHeight = max(lineHeight, size.height)
            let rowEnd = x + size.width
            maxRowWidth = max(maxRowWidth, rowEnd)
            x = rowEnd + spacing
        }

        let totalWidth = maxWidth.isFinite ? min(maxRowWidth, maxWidth) : maxRowWidth
        let totalHeight = subviews.isEmpty ? 0 : y + lineHeight
        return (items, CGSize(width: totalWidth, height: totalHeight))
    }
}

private final class MissionSuggestionCandidateMemo {
    private var sources: [[String]]?
    private var result: [String] = []

    func merged(_ sources: [[String]]) -> [String] {
        if sources != self.sources {
            var seen = Set<String>()
            var merged: [String] = []
            for source in sources {
                for entry in source {
                    let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    if seen.insert(trimmed.lowercased()).inserted {
                        merged.append(trimmed)
                    }
                }
            }
            result = merged
            self.sources = sources
        }
        return result
    }
}
