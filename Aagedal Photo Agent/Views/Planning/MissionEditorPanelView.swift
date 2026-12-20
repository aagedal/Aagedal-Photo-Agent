import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Inline editor displayed directly underneath the 7-day Planning timeline for the currently selected mission.
struct MissionEditorPanelView: View {
    @Binding var mission: PlannedMission
    let templates: [MetadataTemplate]
    let activeFolderURL: URL?
    let onOpenFolder: (URL) -> Void
    let onApplyToCurrentFolder: (PlannedMission) -> Void
    let onDelete: () -> Void

    @State private var rosterStore = RosterStore.shared
    @State private var newKeyword = ""
    @State private var newPersonInput = ""
    @State private var showMoreIPTCFields = false
    @State private var showImportPeopleSheet = false
    @State private var importPeopleDraft = ""
    @State private var latitudeText = ""
    @State private var longitudeText = ""
    @State private var isSyncingCoordinates = false
    @State private var showDeleteConfirm = false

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
        .onAppear { syncCoordinateFields() }
        .onChange(of: mission.id) { _, _ in syncCoordinateFields() }
        .sheet(isPresented: $showImportPeopleSheet) {
            importPeopleSheet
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

                // Keywords
                VStack(alignment: .leading, spacing: 4) {
                    Text("Keywords")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if !mission.metadata.keywords.isEmpty {
                        MissionFlowChipLayout(spacing: 5) {
                            ForEach(mission.metadata.keywords, id: \.self) { kw in
                                HStack(spacing: 4) {
                                    Text(kw)
                                        .font(.caption)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Button {
                                        mission.metadata.keywords.removeAll { $0 == kw }
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 8, weight: .bold))
                                    }
                                    .buttonStyle(.plain)
                                    .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
                                .help(kw)
                            }
                        }
                    }

                    TextField("Add keyword (comma or Return)…", text: $newKeyword)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { commitNewKeywords() }
                }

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

                // Optional GPS
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Attach pinned GPS coordinates on ingest", isOn: $mission.includeGPS)
                        .controlSize(.small)

                    if mission.includeGPS {
                        HStack(spacing: 8) {
                            TextField("Latitude (e.g. 59.9139)", text: $latitudeText)
                                .textFieldStyle(.roundedBorder)
                                .onChange(of: latitudeText) { _, newValue in
                                    guard !isSyncingCoordinates else { return }
                                    mission.metadata.latitude = Self.parseCoordinate(newValue, range: -90...90)
                                }
                            TextField("Longitude (e.g. 10.7522)", text: $longitudeText)
                                .textFieldStyle(.roundedBorder)
                                .onChange(of: longitudeText) { _, newValue in
                                    guard !isSyncingCoordinates else { return }
                                    mission.metadata.longitude = Self.parseCoordinate(newValue, range: -180...180)
                                }
                        }
                        .font(.caption)
                    }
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
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("Prioritized People (boosted in Person Shown & Caption autocomplete)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Import List…") {
                            importPeopleDraft = ""
                            showImportPeopleSheet = true
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }

                    if !mission.prioritizedPeople.isEmpty {
                        MissionFlowChipLayout(spacing: 5) {
                            ForEach(mission.prioritizedPeople) { person in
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
                        }
                    }

                    HStack(spacing: 6) {
                        TextField("Add person (e.g. Henrik Bjørdal — Vålerenga)…", text: $newPersonInput)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { addTypedPerson() }

                        let knownNames = KnownPeopleNameSuggestions.shared.currentNames
                        if !knownNames.isEmpty {
                            Menu {
                                ForEach(knownNames.prefix(40), id: \.self) { name in
                                    Button(name) {
                                        mission.prioritizedPeople = MissionPeopleListImporter.parse(
                                            name,
                                            mergingInto: mission.prioritizedPeople
                                        )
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

    private func commitNewKeywords() {
        let pieces = newKeyword
            .components(separatedBy: CharacterSet(charactersIn: ",;"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        for piece in pieces where !mission.metadata.keywords.contains(piece) {
            mission.metadata.keywords.append(piece)
        }
        newKeyword = ""
    }

    private func addTypedPerson() {
        let trimmed = newPersonInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        mission.prioritizedPeople = MissionPeopleListImporter.parse(
            trimmed,
            mergingInto: mission.prioritizedPeople
        )
        newPersonInput = ""
    }

    private func syncCoordinateFields() {
        isSyncingCoordinates = true
        defer { isSyncingCoordinates = false }
        latitudeText = mission.metadata.latitude.map { String(format: "%.5f", $0) } ?? ""
        longitudeText = mission.metadata.longitude.map { String(format: "%.5f", $0) } ?? ""
    }

    private static func parseCoordinate(_ raw: String, range: ClosedRange<Double>) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let value = Double(trimmed),
              value.isFinite,
              range.contains(value) else {
            return nil
        }
        return value
    }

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
