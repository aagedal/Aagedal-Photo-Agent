import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Inline editor displayed directly underneath the 7-day Planning timeline for the currently selected mission.
struct MissionEditorPanelView: View {
    @Binding var mission: PlannedMission
    var store: MissionPlanStore = .shared
    let templates: [MetadataTemplate]
    let settingsViewModel: SettingsViewModel
    let activeFolderURL: URL?
    let onOpenFolder: (URL) -> Void
    let onApplyToCurrentFolder: (PlannedMission) -> Void
    let onDelete: () -> Void

    static let collapsedPrioritizedPeopleLimit = 20

    @Environment(\.undoManager) private var undoManager
    @State private var rosterStore = RosterStore.shared
    @State private var newPersonInput = ""
    @State private var collapsedCategoryKeys: Set<String> = []
    @State private var expandedCategoryKeys: Set<String> = []
    @State private var showMoreIPTCFields = false
    @State private var showImportPeopleSheet = false
    @State private var importPeopleDraft = ""
    @State private var importPeopleCategory = ""
    @State private var lastPeopleUndoSnapshot: (label: String, people: [MissionPerson])?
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
    @State private var linkedFolderErrorMessage: String?
    @State private var resolvedLinkedFolders: [String: (url: URL, moved: Bool, exists: Bool)] = [:]
    @State private var linkedFolderRefreshToken = 0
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
                        linkedFoldersCard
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
            geocodingRequestID &+= 1
            geocodingTask?.cancel()
            geocodingTask = nil
            isReverseGeocoding = false
            geocodingError = nil
            keywordNoticeMessage = nil
            linkedFolderErrorMessage = nil
            newPersonInput = ""
            personSuggestions = []
            personHighlightedIndex = nil
            collapsedCategoryKeys = []
            expandedCategoryKeys = []
            lastPeopleUndoSnapshot = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSUndoManagerDidUndoChange)) { notification in
            if let undoManager, notification.object as AnyObject? === undoManager {
                lastPeopleUndoSnapshot = nil
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .folderMissionContextDidChange)) { _ in
            linkedFolderRefreshToken &+= 1
        }
        .task(id: linkedFolderResolutionKey) {
            let paths = mission.linkedFolderPaths
            let bookmarks = mission.linkedFolderBookmarks ?? [:]
            guard !paths.isEmpty else {
                resolvedLinkedFolders = [:]
                return
            }
            let resolved = await Task.detached(priority: .utility) { () -> [String: (url: URL, moved: Bool, exists: Bool)] in
                var map: [String: (url: URL, moved: Bool, exists: Bool)] = [:]
                for rawPath in paths {
                    map[rawPath] = MissionPlanStore.resolveLinkedFolder(
                        path: rawPath,
                        bookmarkData: bookmarks[rawPath]
                    )
                }
                return map
            }.value
            guard !Task.isCancelled else { return }
            resolvedLinkedFolders = resolved
        }
        .onDisappear {
            geocodingRequestID &+= 1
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
                supportsRelatedKeywords: false,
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

            TextField(
                "Mission title",
                text: Binding(
                    get: { mission.title },
                    set: { mission.updateTitle($0) }
                )
            )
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
                    let cached = resolvedLinkedFolders[firstPath]
                    let displayName = cached?.url.lastPathComponent ?? URL(fileURLWithPath: firstPath).lastPathComponent
                    Button {
                        let resolved = MissionPlanStore.resolveLinkedFolder(
                            path: firstPath,
                            bookmarkData: mission.linkedFolderBookmarks?[firstPath]
                        )
                        onOpenFolder(resolved.url)
                    } label: {
                        Label("Open Folder", systemImage: "checkmark.circle.fill")
                            .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .tint(.green)
                    .controlSize(.small)
                    .help("Open linked folder: \(displayName)")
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

                    let targetMissionID = mission.id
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
                            guard mission.id == targetMissionID else { return }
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

    // MARK: - Right Column Top: Linked Project Folders

    private var linkedFoldersCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Label("Linked Project Folders", systemImage: "folder.badge.person.crop")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    if !mission.linkedFolderPaths.isEmpty {
                        Text("Auto-Synced")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.green)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.green.opacity(0.14), in: Capsule())
                            .help("Edits to prioritized people, match roster, and notes automatically update each linked folder’s hidden .photo_metadata/mission_context.json")
                    }
                    Button {
                        browseAndLinkFolder()
                    } label: {
                        Label("Link Folder…", systemImage: "plus")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help("Choose any project folder on disk to link to this mission")
                }

                if mission.linkedFolderPaths.isEmpty {
                    HStack(spacing: 8) {
                        Text("Not linked to a folder yet. Select this mission during Ingest or link a folder here.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        if let activeFolderURL {
                            Button("Link Open Folder") {
                                onApplyToCurrentFolder(mission)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .help("Link to \(activeFolderURL.lastPathComponent)")
                        }
                    }
                } else {
                    VStack(spacing: 6) {
                        ForEach(mission.linkedFolderPaths, id: \.self) { rawPath in
                            linkedFolderRow(rawPath: rawPath)
                        }
                    }
                }
                if let error = linkedFolderErrorMessage {
                    Text(error)
                        .font(.caption2)
                        .foregroundStyle(.red)
                }
            }
            .padding(4)
        }
    }

    private var linkedFolderResolutionKey: String {
        let bookmarkSizes = mission.linkedFolderPaths.map { path in
            "\(path):\(mission.linkedFolderBookmarks?[path]?.count ?? 0)"
        }.joined(separator: "|")
        return "\(mission.id.uuidString)#\(linkedFolderRefreshToken)#\(bookmarkSizes)"
    }

    @ViewBuilder
    private func linkedFolderRow(rawPath: String) -> some View {
        let resolved = resolvedLinkedFolders[rawPath] ?? (
            url: URL(fileURLWithPath: rawPath, isDirectory: true).standardizedFileURL,
            moved: false,
            exists: true
        )
        HStack(spacing: 8) {
            Image(systemName: resolved.exists ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(resolved.exists ? Color.green : Color.orange)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(resolved.url.lastPathComponent)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    if resolved.moved {
                        Text("(Moved)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Text(resolved.exists ? resolved.url.path : "Folder moved or missing: \(rawPath)")
                    .font(.caption2)
                    .foregroundStyle(resolved.exists ? Color.secondary : Color.orange)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 4)

            if resolved.exists {
                Button("Open") {
                    onOpenFolder(resolved.url)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .help("Open \(resolved.url.lastPathComponent) in a tab")
            } else {
                Button("Relocate…") {
                    relocateLinkedFolder(oldPath: rawPath)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .help("Locate where this folder was moved or renamed")
            }

            Button {
                store.unlinkFolder(rawPath, from: mission.id, removeFolderSidecar: true)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Unlink folder from this mission")
            .accessibilityLabel("Unlink \(resolved.url.lastPathComponent)")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            (resolved.exists ? Color.green : Color.orange).opacity(0.07),
            in: RoundedRectangle(cornerRadius: 6)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke((resolved.exists ? Color.green : Color.orange).opacity(0.24), lineWidth: 1)
        )
    }

    private func browseAndLinkFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Link Folder"
        if panel.runModal() == .OK, let folderURL = panel.url?.standardizedFileURL {
            linkedFolderErrorMessage = nil
            let currentMission = mission
            Task {
                do {
                    let context = currentMission.makeFolderContext()
                    try await FolderMissionContextService.shared.save(context, to: folderURL)
                    if let roster = currentMission.matchConfiguration?.makeMatchRoster(for: folderURL) {
                        _ = try? await MatchRosterService.shared.save(roster, requestID: UUID())
                    }
                    let targetStore = store
                    await MainActor.run {
                        targetStore.recordIngestedFolder(folderURL, for: currentMission.id)
                        NotificationCenter.default.post(name: .folderMissionContextDidChange, object: folderURL)
                        linkedFolderRefreshToken &+= 1
                    }
                } catch {
                    await MainActor.run {
                        linkedFolderErrorMessage = "Could not link folder: \(error.localizedDescription)"
                    }
                }
            }
        }
    }

    private func relocateLinkedFolder(oldPath: String) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Relocate"
        if panel.runModal() == .OK, let newURL = panel.url?.standardizedFileURL {
            linkedFolderErrorMessage = nil
            let missionID = mission.id
            Task {
                do {
                    try await store.relocateLinkedFolder(
                        oldPath: oldPath,
                        to: newURL,
                        for: missionID
                    )
                    await MainActor.run {
                        linkedFolderRefreshToken &+= 1
                    }
                } catch {
                    await MainActor.run {
                        linkedFolderErrorMessage = "Could not relocate folder: \(error.localizedDescription)"
                    }
                }
            }
        }
    }

    // MARK: - Right Column Middle: Prioritized People & Match Setup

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

    // MARK: - Right Column Bottom: Private Shoot Notes & Contacts

    private var privateNotesAndContactCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("Shoot Notes & Contacts", systemImage: "note.text")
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

                HStack {
                    Text(mission.contacts.count > 1 ? "Contacts (\(mission.contacts.count))" : "Contact Person")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        if mission.contacts.isEmpty {
                            mission.contacts = [MissionContact(), MissionContact()]
                        } else {
                            mission.contacts.append(MissionContact())
                        }
                    } label: {
                        Label("Add Contact", systemImage: "plus.circle")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .help("Add another contact person for this shoot")
                }

                if mission.contacts.count <= 1 {
                    contactFieldsEditor(contact: singleContactBinding)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(mission.contacts.enumerated()), id: \.element.id) { index, entry in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 6) {
                                    Text(entry.isEmpty ? "Contact \(index + 1)" : entry.displaySummary)
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    Spacer(minLength: 4)
                                    Button {
                                        mission.contacts.removeAll { $0.id == entry.id }
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 9, weight: .bold))
                                    }
                                    .buttonStyle(.plain)
                                    .foregroundStyle(.secondary)
                                    .help("Remove contact")
                                    .accessibilityLabel("Remove contact \(index + 1)")
                                }

                                contactFieldsEditor(contact: contactBinding(for: entry.id))
                            }
                            .padding(8)
                            .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 6))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                            )
                        }
                    }
                }
            }
            .padding(4)
        }
    }

    private var singleContactBinding: Binding<MissionContact> {
        Binding(
            get: { mission.contacts.first ?? MissionContact() },
            set: { updated in
                if mission.contacts.isEmpty {
                    if !updated.isEmpty {
                        mission.contacts = [updated]
                    }
                } else {
                    mission.contacts[0] = updated
                }
            }
        )
    }

    private func contactBinding(for id: UUID) -> Binding<MissionContact> {
        Binding(
            get: {
                mission.contacts.first(where: { $0.id == id }) ?? MissionContact(id: id)
            },
            set: { updated in
                if let index = mission.contacts.firstIndex(where: { $0.id == id }) {
                    mission.contacts[index] = updated
                }
            }
        )
    }

    @ViewBuilder
    private func contactFieldsEditor(contact: Binding<MissionContact>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                TextField("Name", text: contact.name)
                    .textFieldStyle(.roundedBorder)
                TextField("Role / Desk", text: contact.role)
                    .textFieldStyle(.roundedBorder)
            }

            HStack(spacing: 8) {
                TextField("Phone / SMS", text: contact.phone)
                    .textFieldStyle(.roundedBorder)
                let phone = contact.wrappedValue.phone.trimmingCharacters(in: .whitespacesAndNewlines)
                if !phone.isEmpty {
                    Button {
                        openSMS(phone)
                    } label: {
                        Label("Message", systemImage: "message")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            HStack(spacing: 8) {
                TextField("Email address", text: contact.email)
                    .textFieldStyle(.roundedBorder)
                let email = contact.wrappedValue.email.trimmingCharacters(in: .whitespacesAndNewlines)
                if !email.isEmpty {
                    Button {
                        openMail(email, subject: mission.title)
                    } label: {
                        Label("Mail", systemImage: "envelope")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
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

            TextField("Optional category / group name (e.g. Press Panel)", text: $importPeopleCategory)
                .textFieldStyle(.roundedBorder)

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
                    let trimmedCategory = importPeopleCategory.trimmingCharacters(in: .whitespacesAndNewlines)
                    mutatePrioritizedPeople(actionName: "Import Prioritized People") {
                        mission.prioritizedPeople = MissionPeopleListImporter.parse(
                            importPeopleDraft,
                            mergingInto: mission.prioritizedPeople,
                            category: trimmedCategory.isEmpty ? nil : trimmedCategory
                        )
                    }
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

        VStack(alignment: .leading, spacing: 6) {
            let totalPeople = mission.prioritizedPeople.count

            HStack(spacing: 6) {
                Text(
                    totalPeople > 0
                        ? "Prioritized People (\(totalPeople))"
                        : "Prioritized People (boosted in Person Shown & Face Groups)"
                )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("Boosted in Person Shown, Caption autocomplete, and Face Group views")
                Spacer(minLength: 4)

                if let undoSnap = lastPeopleUndoSnapshot {
                    Button {
                        applyInlinePeopleUndo(undoSnap)
                    } label: {
                        Label("Undo", systemImage: "arrow.uturn.backward")
                            .font(.caption2.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help("Undo \(undoSnap.label)")
                }

                if totalPeople > 0 {
                    Button(role: .destructive) {
                        mutatePrioritizedPeople(actionName: "Clear Prioritized People") {
                            mission.prioritizedPeople.removeAll()
                        }
                    } label: {
                        Text("Clear All")
                            .font(.caption2)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help("Remove all prioritized people (undoable with ⌘Z)")
                }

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
                            mutatePrioritizedPeople(actionName: "Remove \(name)") {
                                mission.prioritizedPeople.removeAll {
                                    $0.name.caseInsensitiveCompare(name) == .orderedSame
                                }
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
                    importPeopleCategory = ""
                    showImportPeopleSheet = true
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }

            if !mission.prioritizedPeople.isEmpty {
                MissionCategorizedPeopleListView(
                    people: mission.prioritizedPeople,
                    collapsedCategoryKeys: $collapsedCategoryKeys,
                    expandedCategoryKeys: $expandedCategoryKeys,
                    onRemovePerson: { person in
                        mutatePrioritizedPeople(actionName: "Remove \(person.name)") {
                            mission.prioritizedPeople.removeAll { $0.id == person.id }
                        }
                    },
                    onRemoveCategory: { bucket in
                        mutatePrioritizedPeople(actionName: "Remove \(bucket.title)") {
                            let ids = Set(bucket.people.map(\.id))
                            mission.prioritizedPeople.removeAll { ids.contains($0.id) }
                        }
                    }
                )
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

    private func mutatePrioritizedPeople(actionName: String, body: () -> Void) {
        let previousPeople = mission.prioritizedPeople
        let missionID = mission.id
        body()
        guard mission.prioritizedPeople != previousPeople else {
            return
        }
        lastPeopleUndoSnapshot = (actionName, previousPeople)
        registerPeopleUndo(
            missionID: missionID,
            actionName: actionName,
            previousPeople: previousPeople
        )
    }

    private func registerPeopleUndo(
        missionID: UUID,
        actionName: String,
        previousPeople: [MissionPerson]
    ) {
        let storeRef = store
        let targetUndoManager = undoManager
        targetUndoManager?.registerUndo(withTarget: storeRef) { [weak targetUndoManager] target in
            guard var current = target.mission(withID: missionID) else { return }
            let redoPeople = current.prioritizedPeople
            current.prioritizedPeople = previousPeople
            target.upsert(current)
            target.registerRedoForPeople(
                missionID: missionID,
                actionName: actionName,
                people: redoPeople,
                undoManager: targetUndoManager
            )
        }
        targetUndoManager?.setActionName(actionName)
    }

    private func applyInlinePeopleUndo(_ snapshot: (label: String, people: [MissionPerson])) {
        lastPeopleUndoSnapshot = nil
        guard mission.prioritizedPeople != snapshot.people else { return }
        let previousPeople = mission.prioritizedPeople
        let missionID = mission.id
        mission.prioritizedPeople = snapshot.people
        registerPeopleUndo(
            missionID: missionID,
            actionName: "Undo \(snapshot.label)",
            previousPeople: previousPeople
        )
    }

    private func addPersonNameWithOptionalStructuredExpansion(_ input: String) {
        if let category = StructuredKeywordService.personShown.categoryActivation(forLabel: input) {
            addStructuredPersonCategory(category)
        } else if let activation = StructuredKeywordService.personShown.activation(forName: input) {
            addStructuredPeople(activation.values, activation: activation)
        } else if let category = StructuredKeywordService.personShown.categoryActivation(forNameOrLabel: input) {
            addStructuredPersonCategory(category)
        } else {
            mutatePrioritizedPeople(actionName: "Add \(input)") {
                mission.prioritizedPeople = MissionPeopleListImporter.parse(
                    input,
                    mergingInto: mission.prioritizedPeople
                )
            }
        }
    }

    private func addStructuredPersonCategory(_ category: StructuredKeywordCategoryActivation) {
        guard !category.entries.isEmpty else { return }
        mutatePrioritizedPeople(actionName: "Add Category \(category.categoryName)") {
            var merged = mission.prioritizedPeople
            for entry in category.entries {
                let categoryLabel = (entry.parentCategoryName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                    ? entry.parentCategoryName!
                    : category.categoryName
                merged = MissionPeopleListImporter.mergeStructuredNames(
                    [entry.name],
                    into: merged,
                    category: categoryLabel
                )
            }
            // Do not add category or related keywords to mission metadata here: prioritized
            // people are not yet confirmed in any image. Structured keywords are applied later
            // when a person is actually added to specific images.
            mission.prioritizedPeople = merged
        }
    }

    private func addStructuredPeople(
        _ expanded: [String],
        activation: StructuredKeywordActivation? = nil
    ) {
        let categoryLabel = activation?.categoryKeywords.last
        mutatePrioritizedPeople(actionName: "Add People") {
            // Only store the people (with their category label for grouping) in prioritizedPeople;
            // category/related keywords are applied later when a person is tagged on specific photos.
            mission.prioritizedPeople = MissionPeopleListImporter.mergeStructuredNames(
                expanded,
                into: mission.prioritizedPeople,
                category: categoryLabel
            )
        }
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
                guard !Task.isCancelled,
                      geocodingRequestID == requestID,
                      mission.id == targetMissionID else { return }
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
            if importPeopleCategory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                importPeopleCategory = url.deletingPathExtension().lastPathComponent
            }
        }
    }

    private func openMail(_ email: String, subject: String) {
        let cleanEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanEmail.isEmpty else { return }
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = cleanEmail
        if !subject.isEmpty {
            components.queryItems = [URLQueryItem(name: "subject", value: subject)]
        }
        if let url = components.url {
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

// MARK: - Category-Grouped Prioritized People

nonisolated struct MissionPeopleCategoryBucket: Identifiable, Equatable, Sendable {
    let key: String
    let title: String
    let isUncategorized: Bool
    let people: [MissionPerson]
    var id: String { key }
}

nonisolated enum MissionPeopleGrouping {
    /// Groups prioritized people by `category` (falling back to `role` only when a single
    /// bucket has explicit categories or leaving uncategorized entries in an `"Individual"` group).
    static func buckets(from people: [MissionPerson]) -> [MissionPeopleCategoryBucket] {
        guard !people.isEmpty else { return [] }
        var order: [String] = []
        var grouped: [String: (title: String, people: [MissionPerson])] = [:]
        var uncategorized: [MissionPerson] = []

        for person in people {
            if let cat = person.category?.trimmingCharacters(in: .whitespacesAndNewlines), !cat.isEmpty {
                let key = cat.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
                if grouped[key] == nil {
                    order.append(key)
                    grouped[key] = (cat, [person])
                } else {
                    grouped[key]?.people.append(person)
                }
            } else {
                uncategorized.append(person)
            }
        }

        var result: [MissionPeopleCategoryBucket] = order.compactMap { key in
            guard let entry = grouped[key] else { return nil }
            return MissionPeopleCategoryBucket(
                key: "cat:\(key)",
                title: entry.title,
                isUncategorized: false,
                people: entry.people
            )
        }
        if !uncategorized.isEmpty {
            result.append(MissionPeopleCategoryBucket(
                key: "uncategorized",
                title: "Individual",
                isUncategorized: true,
                people: uncategorized
            ))
        }
        return result
    }
}

/// Shared category-grouped view of prioritized people with a one-click `×` button on each
/// category header and collapse/expand for large categories.
struct MissionCategorizedPeopleListView: View {
    let people: [MissionPerson]
    @Binding var collapsedCategoryKeys: Set<String>
    @Binding var expandedCategoryKeys: Set<String>
    let onRemovePerson: (MissionPerson) -> Void
    let onRemoveCategory: (MissionPeopleCategoryBucket) -> Void

    static let perCategoryCollapsedChipLimit = 20

    var body: some View {
        let buckets = MissionPeopleGrouping.buckets(from: people)
        let showCategoryHeaders = buckets.contains { !$0.isUncategorized }

        VStack(alignment: .leading, spacing: 6) {
            ForEach(buckets) { bucket in
                let isCollapsed = collapsedCategoryKeys.contains(bucket.key)
                let showAllInBucket = expandedCategoryKeys.contains(bucket.key)
                let visible = showAllInBucket
                    ? bucket.people
                    : Array(bucket.people.prefix(Self.perCategoryCollapsedChipLimit))
                let hiddenCount = max(0, bucket.people.count - visible.count)

                VStack(alignment: .leading, spacing: 4) {
                    if showCategoryHeaders {
                        HStack(spacing: 6) {
                            Button {
                                if isCollapsed {
                                    collapsedCategoryKeys.remove(bucket.key)
                                } else {
                                    collapsedCategoryKeys.insert(bucket.key)
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                                        .font(.system(size: 8, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                    Text(bucket.title)
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(bucket.isUncategorized ? .secondary : .primary)
                                    Text("(\(bucket.people.count))")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .buttonStyle(.plain)

                            Spacer(minLength: 4)

                            Button {
                                onRemoveCategory(bucket)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("Remove all \(bucket.people.count) people in \(bucket.title)")
                            .accessibilityLabel("Remove category \(bucket.title)")
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 5))
                    }

                    if !showCategoryHeaders || !isCollapsed {
                        MissionFlowChipLayout(spacing: 5) {
                            ForEach(visible) { person in
                                HStack(spacing: 4) {
                                    Text(person.name)
                                        .font(.caption.weight(.medium))
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    if let role = person.role, role != person.category {
                                        Text(role)
                                            .font(.caption2)
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                            .foregroundStyle(.secondary)
                                    }
                                    Button {
                                        onRemovePerson(person)
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 8, weight: .bold))
                                    }
                                    .buttonStyle(.plain)
                                    .foregroundStyle(.secondary)
                                    .accessibilityLabel("Remove \(person.name)")
                                }
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 5)
                                        .stroke(Color.accentColor.opacity(0.32), lineWidth: 1)
                                )
                            }

                            if hiddenCount > 0 || (showAllInBucket && bucket.people.count > Self.perCategoryCollapsedChipLimit) {
                                Button {
                                    withAnimation(.easeInOut(duration: 0.16)) {
                                        if showAllInBucket {
                                            expandedCategoryKeys.remove(bucket.key)
                                        } else {
                                            expandedCategoryKeys.insert(bucket.key)
                                        }
                                    }
                                } label: {
                                    HStack(spacing: 4) {
                                        Text(showAllInBucket ? "Show less" : "Show \(hiddenCount) more")
                                            .font(.caption.weight(.medium))
                                        Image(systemName: showAllInBucket ? "chevron.up" : "chevron.down")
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
                            }
                        }
                    }
                }
            }
        }
    }
}

// MARK: - In-Tab Quick Editor Popover for Folder Prioritized People

/// Lets a journalist add or remove prioritized people (or entire categories) directly from an
/// open photo tab without leaving the folder. Saves to `<folder>/.photo_metadata/mission_context.json`
/// and automatically syncs back to the linked `PlannedMission` when one exists.
struct FolderMissionPeopleQuickEditorPopover: View {
    let folderURL: URL
    let folderTitleFallback: String
    let context: FolderMissionContext?
    let rosterPeople: [MissionPerson]
    let settingsViewModel: SettingsViewModel
    let onUpdated: (FolderMissionContext) -> Void

    @State private var people: [MissionPerson] = []
    @State private var inputText = ""
    @State private var isFocused = false
    @State private var suggestions: [ApprovedListSuggestion] = []
    @State private var highlightedIndex: Int?
    @State private var collapsedCategoryKeys: Set<String> = []
    @State private var expandedCategoryKeys: Set<String> = []
    @State private var lastUndoPeople: [MissionPerson]?
    @State private var suggestionMemo = MissionSuggestionCandidateMemo()
    @State private var liveContext: FolderMissionContext?
    @State private var saveTask: Task<Void, Never>?
    @State private var pendingSavePeople: [MissionPerson]?
    @State private var saveErrorMessage: String?

    private var effectiveContext: FolderMissionContext? {
        liveContext ?? context
    }

    private var linkedToPlannedMission: Bool {
        guard let id = effectiveContext?.missionID else { return false }
        return MissionPlanStore.shared.mission(withID: id) != nil
    }

    var body: some View {
        let quickList = settingsViewModel.loadPersonShownList()
        let candidates = suggestionMemo.merged([
            StructuredKeywordService.personShown.allSearchableCategoryLabels(),
            quickList,
            StructuredKeywordService.personShown.allSearchableNames(),
            KnownPeopleNameSuggestions.shared.currentNames,
        ])
        let popoverActive = isFocused && !suggestions.isEmpty

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(effectiveContext?.missionTitle ?? folderTitleFallback)
                        .font(.headline)
                        .lineLimit(1)
                    Text(linkedToPlannedMission
                         ? "Changes save to this folder and sync to Planning."
                         : "Saved privately in .photo_metadata/mission_context.json.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                if let undoList = lastUndoPeople {
                    Button {
                        commitPeopleChange(newPeople: undoList, recordUndo: false)
                        lastUndoPeople = nil
                    } label: {
                        Label("Undo", systemImage: "arrow.uturn.backward")
                            .font(.caption2)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                if !people.isEmpty {
                    Button("Clear All", role: .destructive) {
                        commitPeopleChange(newPeople: [])
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }

            HStack(spacing: 6) {
                TypeaheadTextField(
                    text: $inputText,
                    placeholder: "Add person or category (e.g. Party, or Name — Role)…",
                    isFocused: $isFocused,
                    focusKey: "folderQuickMissionPeople",
                    onSubmit: { submitInput() },
                    onArrowDown: { moveHighlight(by: 1) },
                    onArrowUp: { moveHighlight(by: -1) },
                    onEscape: {
                        if suggestions.isEmpty { inputText = "" }
                        else { suggestions = []; highlightedIndex = nil }
                    }
                )
                .frame(height: 22)
                .instantPopover(
                    isPresented: Binding(
                        get: { popoverActive },
                        set: { if !$0 { suggestions = []; highlightedIndex = nil } }
                    ),
                    arrowEdge: .bottom
                ) {
                    TypeaheadSuggestionsList(
                        suggestions: suggestions,
                        highlightedIndex: $highlightedIndex,
                        onSelect: { commitSuggestion($0) }
                    )
                }
                .onChange(of: inputText) { _, newValue in
                    let trimmed = newValue.trimmingCharacters(in: .whitespaces)
                    guard !trimmed.isEmpty, !candidates.isEmpty else {
                        suggestions = []
                        highlightedIndex = nil
                        return
                    }
                    suggestions = ApprovedListService.suggestions(prefix: trimmed, in: candidates)
                    if let idx = highlightedIndex, idx >= suggestions.count {
                        highlightedIndex = nil
                    }
                }

                Button("Add") {
                    submitInput()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if !people.isEmpty {
                ScrollView(.vertical) {
                    MissionCategorizedPeopleListView(
                        people: people,
                        collapsedCategoryKeys: $collapsedCategoryKeys,
                        expandedCategoryKeys: $expandedCategoryKeys,
                        onRemovePerson: { person in
                            var updated = people
                            updated.removeAll { $0.id == person.id }
                            commitPeopleChange(newPeople: updated)
                        },
                        onRemoveCategory: { bucket in
                            let ids = Set(bucket.people.map(\.id))
                            var updated = people
                            updated.removeAll { ids.contains($0.id) }
                            commitPeopleChange(newPeople: updated)
                        }
                    )
                }
                .frame(maxHeight: 240)
            } else {
                Text("Add people or structured categories to prioritize them in Person Shown and Face Group views for this folder.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            }

            if let saveErrorMessage {
                Text(saveErrorMessage)
                    .font(.caption2)
                    .foregroundStyle(.red)
            }

            if !rosterPeople.isEmpty {
                Divider()
                HStack(spacing: 6) {
                    Image(systemName: "sportscourt")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text("\(rosterPeople.count) players from this folder’s Match Roster are also prioritized automatically.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(14)
        .frame(width: 400)
        .onAppear {
            liveContext = context
            people = context?.prioritizedPeople ?? []
        }
    }

    private func moveHighlight(by delta: Int) {
        guard !suggestions.isEmpty else { return }
        let count = suggestions.count
        switch highlightedIndex {
        case nil:
            highlightedIndex = delta > 0 ? 0 : count - 1
        case let current?:
            let next = current + delta
            if next < 0 { highlightedIndex = nil }
            else if next >= count { highlightedIndex = 0 }
            else { highlightedIndex = next }
        }
    }

    private func commitSuggestion(_ suggestion: ApprovedListSuggestion) {
        addInput(suggestion.canonical)
        inputText = ""
        suggestions = []
        highlightedIndex = nil
    }

    private func submitInput() {
        if let idx = highlightedIndex, suggestions.indices.contains(idx) {
            commitSuggestion(suggestions[idx])
            return
        }
        let trimmed = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        addInput(trimmed)
        inputText = ""
        suggestions = []
        highlightedIndex = nil
    }

    private func addInput(_ raw: String) {
        var updated = people
        if let category = StructuredKeywordService.personShown.categoryActivation(forLabel: raw)
            ?? StructuredKeywordService.personShown.categoryActivation(forNameOrLabel: raw) {
            for entry in category.entries {
                let cat = (entry.parentCategoryName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                    ? entry.parentCategoryName!
                    : category.categoryName
                updated = MissionPeopleListImporter.mergeStructuredNames([entry.name], into: updated, category: cat)
            }
        } else if let activation = StructuredKeywordService.personShown.activation(forName: raw) {
            let cat = activation.categoryKeywords.last
            updated = MissionPeopleListImporter.mergeStructuredNames(
                activation.values,
                into: updated,
                category: cat
            )
        } else {
            updated = MissionPeopleListImporter.parse(raw, mergingInto: updated)
        }
        commitPeopleChange(newPeople: updated)
    }

    private func commitPeopleChange(newPeople: [MissionPerson], recordUndo: Bool = true) {
        guard newPeople != people else { return }
        if recordUndo {
            lastUndoPeople = people
        }
        saveErrorMessage = nil
        people = newPeople
        pendingSavePeople = newPeople

        guard saveTask == nil else { return }
        saveTask = Task { @MainActor in
            defer { saveTask = nil }
            while let snapshot = pendingSavePeople {
                pendingSavePeople = nil
                if let updated = await MissionPlanStore.shared.updateFolderPrioritizedPeople(
                    for: folderURL,
                    existingContext: liveContext ?? context,
                    folderTitleFallback: folderTitleFallback,
                    mutate: { $0 = snapshot }
                ) {
                    liveContext = updated
                    onUpdated(updated)
                } else {
                    saveErrorMessage = "Could not save prioritized people to this folder."
                    people = (liveContext ?? context)?.prioritizedPeople ?? []
                    pendingSavePeople = nil
                    break
                }
            }
        }
    }
}
