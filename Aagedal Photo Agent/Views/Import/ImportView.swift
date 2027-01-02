import SwiftUI

struct ImportView: View {
    @Bindable var viewModel: ImportViewModel
    var templates: [MetadataTemplate]
    var thumbnailService: ThumbnailService
    var settingsViewModel: SettingsViewModel
    /// Maximum height for the sheet (and the split-editor sub-sheet), so they don't
    /// span the full window height. `nil` leaves the height unconstrained.
    var maxSheetHeight: CGFloat?
    var onDismiss: () -> Void

    private enum RightPaneTab: String, CaseIterable, Identifiable {
        case missions = "Planned Missions"
        case metadata = "IPTC Metadata"
        var id: String { rawValue }
        var displayName: String {
            switch self {
            case .missions: String(localized: "Planned Missions")
            case .metadata: String(localized: "IPTC Metadata")
            }
        }
    }

    @State private var showAdvancedOptions = false
    /// Date group currently being edited in the shoot-split sheet.
    @State private var splitTarget: ImportDateGroup?
    @State private var prefetchImportThumbnails = true
    @State private var showSlowThumbnailWarning = false
    @State private var missionStore = MissionPlanStore.shared
    @State private var selectedMissionGroupID: UUID?
    @State private var dropTargetedGroupID: UUID?
    @State private var rightPaneTab: RightPaneTab = .missions
    @State private var missionSearchText = ""
    @State private var showIngestedMissions = false

    var body: some View {
        VStack(spacing: 0) {
            switch viewModel.importPhase {
            case .copying, .applyingMetadata:
                progressContent
            case .complete, .cancelled:
                completionContent
            default:
                formContent
            }
        }
        .frame(minWidth: 1020, idealWidth: 1120, minHeight: 580)
        .frame(maxHeight: maxSheetHeight)
        .task {
            await missionStore.loadIfNeeded()
        }
        .alert("Thumbnail previews are slow", isPresented: $showSlowThumbnailWarning) {
            Button("OK") { }
        } message: {
            Text("Generating previews from this card is taking more than 10 seconds. Import can continue normally; thumbnails will load only when you hover a preview strip.")
        }
        .alert(
            "Confirm overwrite",
            isPresented: Binding(
                get: { viewModel.overwritePreflight != nil },
                set: { if !$0 { viewModel.cancelOverwritePreflight() } }
            ),
            presenting: viewModel.overwritePreflight
        ) { preflight in
            Button("Cancel", role: .cancel) {
                viewModel.cancelOverwritePreflight()
            }
            Button("Replace \(preflight.totalCollisionCount) existing files", role: .destructive) {
                viewModel.confirmOverwritePreflight()
            }
        } message: { preflight in
            let backupRoots = preflight.allBackupRoots
            let backupText = backupRoots.isEmpty
                ? String(localized: "Not configured")
                : backupRoots.map(\.path).joined(separator: "\n")
            let backupLabel = backupRoots.count > 1
                ? String(localized: "Backup copies: \(preflight.backupCollisionCount) existing files")
                : String(localized: "Backup copy: \(preflight.backupCollisionCount) existing files")
            // Joined from parts: one long `+` chain exceeds Xcode 26's type-checker time limit.
            let destinationLabel: String = String(localized: "Destination: \(preflight.primaryCollisionCount) existing files")
            let confirmNote: String = String(localized: "No destination files will be changed unless you confirm.")
            let lines: [String] = [
                destinationLabel, preflight.primaryRoot.path, "",
                backupLabel, backupText, "",
                confirmNote,
            ]
            Text(lines.joined(separator: "\n"))
        }
    }

    // MARK: - Form Content

    private static func photoCountText(_ count: Int) -> String {
        count == 1 ? String(localized: "1 photo") : String(localized: "\(count) photos")
    }

    private static func voiceMemoCountText(_ count: Int) -> String {
        count == 1 ? String(localized: "1 voice memo") : String(localized: "\(count) voice memos")
    }

    private var includedDateGroups: [ImportDateGroup] {
        viewModel.dateGroups.filter(\.isIncluded)
    }

    private var activeTargetGroup: ImportDateGroup? {
        guard viewModel.sortByDate else { return nil }
        if let selectedID = selectedMissionGroupID,
           let matched = includedDateGroups.first(where: { $0.id == selectedID }) {
            return matched
        }
        return includedDateGroups.first
    }

    private var attachedMissionsCount: Int {
        if viewModel.sortByDate {
            return includedDateGroups.filter { $0.appliedMissionID != nil }.count
        }
        return viewModel.appliedFlatMissionID != nil ? 1 : 0
    }

    @ViewBuilder
    private var formContent: some View {
        // Sheet title header spanning both columns
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Import Photos")
                    .font(.title2.bold())
                    .accessibilityIdentifier("import.workspace")
                if !viewModel.allSourceImages.isEmpty {
                    let photoCount = viewModel.selectedSourceFiles.count
                    let memoCount = viewModel.selectedVoiceMemoCount
                    let photos = Self.photoCountText(photoCount)
                    Text(memoCount == 0
                         ? String(localized: "\(photos) ready to ingest")
                         : String(localized: "\(photos) · \(Self.voiceMemoCountText(memoCount)) ready to ingest"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Select a memory card or folder, then optionally attach a planned mission.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            if attachedMissionsCount > 0 {
                Label(
                    attachedMissionsCount == 1
                        ? String(localized: "1 planned mission attached")
                        : String(localized: "\(attachedMissionsCount) planned missions attached"),
                    systemImage: "checkmark.circle.fill"
                )
                .font(.caption.weight(.medium))
                .foregroundStyle(.green)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.green.opacity(0.12), in: Capsule())
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)

        Divider()

        // Two-column split: left = card, folders & ingest setup; right = planned missions & metadata
        HStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    importNameSection
                    sourceSection
                    destinationSection
                    dateSortingSection
                    fileTypeSection
                    autoDraftSection
                    advancedOptionsSection

                    if let error = viewModel.errorMessage {
                        Text(error)
                            .foregroundStyle(.red)
                            .font(.caption)
                    }
                }
                .padding(16)
            }
            .frame(minWidth: 540, maxWidth: .infinity)

            Divider()

            missionAndMetadataColumn
                .frame(width: 410)
        }

        Divider()
        formFooter
    }

    // MARK: - Import Setup

    @ViewBuilder
    private var importNameSection: some View {
        GroupBox("Import Name") {
            VStack(alignment: .leading, spacing: 8) {
                TextField("Import Title", text: $viewModel.configuration.importTitle)
                    .textFieldStyle(.roundedBorder)

                Text(viewModel.sortByDate
                    ? "Optional. Added to each capture-date folder name."
                    : "Required. Used with today’s date to name the new import folder.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if !viewModel.sortByDate {
                    let suggestions = viewModel.suggestedFoldersForCurrentImportDate()
                    if !suggestions.isEmpty {
                        HStack(spacing: 6) {
                            Image(systemName: "clock.arrow.circlepath")
                                .foregroundStyle(.secondary)
                            Text("Existing folders for \(viewModel.currentImportDateFolderName):")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Menu {
                                ForEach(suggestions, id: \.self) { folder in
                                    Button(folder.lastPathComponent) {
                                        viewModel.useSuggestedFolderForCurrentImport(folder)
                                    }
                                }
                            } label: {
                                Text("Choose Folder…")
                                    .font(.caption)
                            }
                            .menuStyle(.borderlessButton)
                            .fixedSize()
                        }
                    } else if viewModel.isScanningPreviousImportFolders {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.mini)
                            Text("Looking for existing folders with this date…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if !viewModel.configuration.importTitle.trimmingCharacters(in: .whitespaces).isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: "folder.badge.plus")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(viewModel.sortByDate
                            ? "The title will be included in each new date folder."
                            : "New folder: \(viewModel.configuration.destinationFolderName)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Right Column: Planned Missions & Metadata

    private var activeAppliedMissionID: UUID? {
        if viewModel.sortByDate {
            if let group = activeTargetGroup {
                return group.appliedMissionID
            }
            return viewModel.preselectedMissionID
        }
        return viewModel.appliedFlatMissionID
    }

    private var activeAppliedMission: PlannedMission? {
        guard let id = activeAppliedMissionID else { return nil }
        return missionStore.missions.first(where: { $0.id == id })
    }

    private var activeSuggestions: [MissionSuggestion] {
        let allMissions = missionStore.missions
        guard !allMissions.isEmpty else { return [] }
        if viewModel.sortByDate {
            guard let group = activeTargetGroup else { return [] }
            return viewModel.missionSuggestions(for: group, missions: allMissions)
        }
        return viewModel.flatMissionSuggestions(missions: allMissions)
    }

    private func applyMissionToActiveTarget(_ mission: PlannedMission) {
        if viewModel.sortByDate {
            guard let group = activeTargetGroup else { return }
            viewModel.applyMission(mission, toGroupID: group.id)
        } else {
            viewModel.applyFlatMission(mission)
        }
    }

    private func clearMissionFromActiveTarget() {
        if viewModel.sortByDate {
            if let group = activeTargetGroup {
                viewModel.clearMission(forGroupID: group.id)
            } else {
                viewModel.clearPreselectedMission()
            }
        } else {
            viewModel.clearFlatMission()
        }
    }

    @ViewBuilder
    private var missionAndMetadataColumn: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                Picker("Right panel mode", selection: $rightPaneTab) {
                    ForEach(RightPaneTab.allCases) { tab in
                        Text(tab.displayName).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                if viewModel.sortByDate && !includedDateGroups.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(includedDateGroups.count == 1
                             ? "Target shoot"
                             : "Assigning mission & metadata for shoot:")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(includedDateGroups) { group in
                                    let isSelected = activeTargetGroup?.id == group.id
                                    let hasMission = group.appliedMissionID != nil
                                    Button {
                                        selectedMissionGroupID = group.id
                                    } label: {
                                        HStack(spacing: 5) {
                                            if hasMission {
                                                Image(systemName: "checkmark.circle.fill")
                                                    .font(.system(size: 10))
                                                    .foregroundStyle(isSelected ? .white : .green)
                                            }
                                            Text(group.shootFolderName ?? viewModel.displayDate(for: group))
                                                .font(.caption.weight(isSelected ? .semibold : .regular))
                                                .lineLimit(1)
                                            Text("(\(group.files.count))")
                                                .font(.caption2)
                                                .foregroundStyle(isSelected ? Color.white.opacity(0.85) : Color.secondary)
                                        }
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 4)
                                        .background(
                                            isSelected ? Color.accentColor : Color.primary.opacity(0.07),
                                            in: Capsule()
                                        )
                                        .foregroundStyle(isSelected ? .white : .primary)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }
            }
            .padding(14)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch rightPaneTab {
                    case .missions:
                        plannedMissionsRightPane
                    case .metadata:
                        manualMetadataRightPane
                    }
                }
                .padding(14)
            }

            Divider()

            VStack(alignment: .leading, spacing: 3) {
                Toggle("Automatically process {variables} on import", isOn: $viewModel.configuration.processVariables)
                    .controlSize(.small)
                    .accessibilityIdentifier("import.processVariables")
                Text("Resolves {date}, {filename}, {seq}, {initials}, GPS place, and other variables per file when applying mission or IPTC metadata.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.42))
    }

    @ViewBuilder
    private var plannedMissionsRightPane: some View {
        let allMissions = missionStore.missions
        if allMissions.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Label("No Planned Missions Yet", systemImage: "calendar.badge.plus")
                    .font(.headline)
                Text("Switch to the Planning workspace to schedule shoots and pre-program headlines, keywords, locations, prioritized people, and match rosters. Matching missions will appear here automatically on ingest.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
        } else {
            if let applied = activeAppliedMission {
                appliedMissionDetailCard(applied)
            }

            let suggested = activeSuggestions.filter { $0.mission.id != activeAppliedMissionID }
            if !suggested.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label("Suggested Matches", systemImage: "sparkles")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("Opt-in · Click Apply")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }

                    ForEach(suggested) { suggestion in
                        missionSelectionCard(
                            mission: suggestion.mission,
                            badgeText: suggestion.reason.badgeText,
                            isHighlightedSuggestion: true
                        )
                    }
                }
            } else if activeAppliedMission == nil {
                HStack(spacing: 8) {
                    Image(systemName: "calendar.badge.clock")
                        .foregroundStyle(.secondary)
                    Text(viewModel.allSourceImages.isEmpty
                         ? "Choose a memory card to match capture dates automatically, or pick any planned mission below."
                         : "No exact date match found. Pick any planned mission below if you're ingesting a shoot from another day.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
            }

            // Browse & search all planned missions
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("All Planned Missions")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Toggle("Show ingested", isOn: $showIngestedMissions)
                        .toggleStyle(.checkbox)
                        .controlSize(.mini)
                        .font(.caption2)
                }

                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("Search planned missions…", text: $missionSearchText)
                        .textFieldStyle(.plain)
                        .font(.caption)
                    if !missionSearchText.isEmpty {
                        Button {
                            missionSearchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.12), lineWidth: 1))

                let suggestedIDs = Set(suggested.map(\.mission.id))
                let query = missionSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let browsable = allMissions
                    .filter { mission in
                        if mission.id == activeAppliedMissionID { return false }
                        if query.isEmpty && suggestedIDs.contains(mission.id) { return false }
                        if !showIngestedMissions && mission.isIngested { return false }
                        guard !query.isEmpty else { return true }
                        return mission.displayTitle.lowercased().contains(query)
                            || (mission.metadata.title?.lowercased().contains(query) ?? false)
                            || (mission.metadata.description?.lowercased().contains(query) ?? false)
                            || (mission.metadata.city?.lowercased().contains(query) ?? false)
                            || mission.metadata.keywords.contains(where: { $0.lowercased().contains(query) })
                            || mission.prioritizedPeople.contains(where: { $0.name.lowercased().contains(query) })
                    }
                    .sorted { $0.startDate > $1.startDate }

                if browsable.isEmpty {
                    Text(query.isEmpty
                         ? "No other upcoming or un-ingested missions."
                         : "No missions match \"\(missionSearchText)\".")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .padding(.vertical, 6)
                } else {
                    ForEach(browsable) { mission in
                        missionSelectionCard(
                            mission: mission,
                            badgeText: mission.isIngested ? String(localized: "Already ingested") : nil,
                            isHighlightedSuggestion: false
                        )
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func appliedMissionDetailCard(_ mission: PlannedMission) -> some View {
        let meta = mission.effectiveMetadataForIngest()
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Circle()
                    .fill(Color(missionHex: mission.colorHex))
                    .frame(width: 9, height: 9)
                    .padding(.top, 4)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                        Text("Applied to Ingest")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.green)
                    }
                    Text(mission.displayTitle)
                        .font(.callout.weight(.semibold))
                    Text(missionTimeRangeLabel(mission))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button("Remove") {
                    clearMissionFromActiveTarget()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }

            Divider()

            VStack(alignment: .leading, spacing: 5) {
                if let headline = meta.title, !headline.isEmpty {
                    missionPreviewRow(label: "Headline", value: headline)
                }
                if let desc = meta.description, !desc.isEmpty {
                    missionPreviewRow(label: "Description", value: desc, lineLimit: 2)
                }
                let locationParts = [meta.sublocation, meta.city, meta.country]
                    .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                if !locationParts.isEmpty || (mission.includeGPS && meta.latitude != nil && meta.longitude != nil) {
                    let locText = locationParts.joined(separator: ", ")
                    let gpsTag = (mission.includeGPS && meta.latitude != nil && meta.longitude != nil)
                        ? (locText.isEmpty ? String(localized: "GPS coordinates included") : "\(locText) · GPS")
                        : locText
                    missionPreviewRow(label: "Location", value: gpsTag)
                }
                if !meta.keywords.isEmpty {
                    missionPreviewRow(
                        label: "Keywords",
                        value: meta.keywords.prefix(8).joined(separator: ", ")
                            + (meta.keywords.count > 8 ? " " + String(localized: "+\(meta.keywords.count - 8) more") : "")
                    )
                }
                if !mission.prioritizedPeople.isEmpty {
                    let previewNames = mission.prioritizedPeople.prefix(4).map(\.name).joined(separator: ", ")
                    let extra = mission.prioritizedPeople.count > 4 ? " " + String(localized: "+\(mission.prioritizedPeople.count - 4) more") : ""
                    missionPreviewRow(
                        label: "Priority People",
                        value: String(localized: "\(previewNames)\(extra) (Person Shown auto-suggest)")
                    )
                }
                if let matchLabel = mission.matchConfiguration?.summaryLabel {
                    missionPreviewRow(label: "Match Roster", value: matchLabel)
                }
            }

            let activeContacts = mission.nonEmptyContacts
            if !mission.shootNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !activeContacts.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 3) {
                    Label("Private Shoot Notes (not written to IPTC)", systemImage: "lock.fill")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    if !activeContacts.isEmpty {
                        let summary = activeContacts.map(\.displaySummary).joined(separator: " · ")
                        Text(activeContacts.count == 1 ? "Contact: \(summary)" : "Contacts: \(summary)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    if !mission.shootNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(mission.shootNotes)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                    }
                }
            }
        }
        .padding(12)
        .background(Color.green.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.green.opacity(0.35), lineWidth: 1))
    }

    @ViewBuilder
    private func missionPreviewRow(label: LocalizedStringKey, value: String, lineLimit: Int = 1) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text(label)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 82, alignment: .leading)
            Text(value)
                .font(.caption2)
                .foregroundStyle(.primary)
                .lineLimit(lineLimit)
        }
    }

    @ViewBuilder
    private func missionSelectionCard(
        mission: PlannedMission,
        badgeText: String?,
        isHighlightedSuggestion: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Circle()
                    .fill(Color(missionHex: mission.colorHex))
                    .frame(width: 8, height: 8)
                    .padding(.top, 5)

                VStack(alignment: .leading, spacing: 2) {
                    Text(mission.displayTitle)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                    Text(missionTimeRangeLabel(mission))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 6)

                Button("Apply") {
                    applyMissionToActiveTarget(mission)
                }
                .buttonStyle(.borderedProminent)
                .tint(isHighlightedSuggestion ? .accentColor : .secondary)
                .controlSize(.small)
                .disabled(viewModel.sortByDate && activeTargetGroup == nil)
            }

            HStack(spacing: 6) {
                if let badgeText {
                    Text(badgeText)
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            (isHighlightedSuggestion ? Color.accentColor : Color.secondary).opacity(0.16),
                            in: Capsule()
                        )
                        .foregroundStyle(isHighlightedSuggestion ? Color.accentColor : Color.secondary)
                }

                Text(mission.ingestCapabilitySummary)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            let trimmedNotes = mission.shootNotes.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedNotes.isEmpty {
                HStack(spacing: 4) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 8))
                    Text(trimmedNotes)
                        .lineLimit(1)
                }
                .font(.caption2)
                .foregroundStyle(.tertiary)
            }
        }
        .padding(10)
        .background(
            isHighlightedSuggestion
                ? Color.accentColor.opacity(0.08)
                : Color(nsColor: .textBackgroundColor).opacity(0.65),
            in: RoundedRectangle(cornerRadius: 8)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(
                    isHighlightedSuggestion ? Color.accentColor.opacity(0.32) : Color.primary.opacity(0.09),
                    lineWidth: 1
                )
        )
        .draggable(mission.id.uuidString) {
            HStack(spacing: 6) {
                Circle()
                    .fill(Color(missionHex: mission.colorHex))
                    .frame(width: 8, height: 8)
                Text(mission.displayTitle)
                    .font(.caption.weight(.semibold))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.regularMaterial, in: Capsule())
        }
        .help(viewModel.sortByDate
              ? "Click Apply or drag onto any capture-date / shoot folder on the left"
              : "Click Apply to attach this planned mission to the import")
    }

    @ViewBuilder
    private var manualMetadataRightPane: some View {
        if let applied = activeAppliedMission {
            HStack(spacing: 8) {
                Image(systemName: "info.circle.fill")
                    .foregroundStyle(Color.accentColor)
                Text("Planned mission \"\(applied.displayTitle)\" is attached. Its pre-programmed fields merge on top of any base metadata below.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(9)
            .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
        }

        metadataSection
    }

    private static let missionDayFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.setLocalizedDateFormatFromTemplate("EEEdMMM")
        return fmt
    }()

    private static let missionTimeFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm"
        return fmt
    }()

    private func missionTimeRangeLabel(_ mission: PlannedMission) -> String {
        "\(Self.missionDayFormatter.string(from: mission.startDate)) · \(Self.missionTimeFormatter.string(from: mission.startDate))–\(Self.missionTimeFormatter.string(from: mission.endDate))"
    }

    @ViewBuilder
    private func compactGroupMissionChip(for group: ImportDateGroup) -> some View {
        let allMissions = missionStore.missions
        if let appliedID = group.appliedMissionID,
           let applied = allMissions.first(where: { $0.id == appliedID }) {
            HStack(spacing: 5) {
                Circle()
                    .fill(Color(missionHex: applied.colorHex))
                    .frame(width: 6, height: 6)
                Text("Mission: \(applied.displayTitle)")
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
                Button {
                    viewModel.clearMission(forGroupID: group.id)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Remove mission from this shoot")
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Color.green.opacity(0.14), in: Capsule())
            .foregroundStyle(.green)
        } else if let best = viewModel.missionSuggestions(for: group, missions: allMissions).first {
            Button {
                selectedMissionGroupID = group.id
                rightPaneTab = .missions
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 9))
                    Text("Suggested: \(best.mission.displayTitle)")
                        .font(.caption2.weight(.medium))
                        .lineLimit(1)
                    Image(systemName: "arrow.right")
                        .font(.system(size: 8))
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color.accentColor.opacity(0.12), in: Capsule())
                .foregroundStyle(Color.accentColor)
            }
            .buttonStyle(.plain)
            .help("Inspect and apply suggested mission in the right column")
        }
    }

    // MARK: - Source Section

    @ViewBuilder
    private var sourceSection: some View {
        GroupBox("Source — Memory Card or Folder") {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    if let sourceURL = viewModel.configuration.sourceURL {
                        Image(systemName: "folder.fill")
                            .foregroundStyle(.secondary)
                        Text(sourceURL.path)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.primary)
                    } else {
                        Text("No memory card or folder selected")
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(viewModel.configuration.sourceURL == nil ? "Choose Card or Folder…" : "Change…") {
                        viewModel.selectSource()
                    }
                    Button {
                        viewModel.addAdditionalSource()
                    } label: {
                        Image(systemName: "plus")
                    }
                    .help("Add another memory card or folder (supports RAW, JPEG, and WAV voice-memo cards)")
                    .accessibilityLabel("Add another memory card or folder")
                    .accessibilityIdentifier("import.source.add")
                }

                if !viewModel.configuration.additionalSourceURLs.isEmpty {
                    Divider()

                    ForEach(Array(viewModel.configuration.additionalSourceURLs.enumerated()), id: \.element) { index, sourceURL in
                        HStack(spacing: 6) {
                            Image(systemName: "folder.fill")
                                .foregroundStyle(.secondary)
                            Text(sourceURL.path)
                                .font(.callout)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .foregroundStyle(.primary)
                            Spacer()
                            if viewModel.discoveringAdditionalSourceRoots.contains(sourceURL.standardizedFileURL) {
                                ProgressView()
                                    .controlSize(.mini)
                            }
                            Button("Change…") {
                                viewModel.changeAdditionalSource(at: index)
                            }
                            .controlSize(.small)
                            Button {
                                viewModel.removeAdditionalSource(at: index)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("Remove this source")
                            .accessibilityLabel("Remove source \(sourceURL.lastPathComponent)")
                        }
                    }
                }

                if viewModel.importPhase == .scanning {
                    sourceScanStatus(
                        title: String(localized: "Scanning source folder…"),
                        progress: viewModel.sourceScanProgress,
                        includesWAVCount: false
                    )
                } else if viewModel.isDiscoveringVoiceMemoSource {
                    sourceScanStatus(
                        title: viewModel.discoveringAdditionalSourceRoots.count > 1
                            ? String(localized: "Scanning additional sources…")
                            : String(localized: "Scanning additional source…"),
                        progress: viewModel.voiceMemoSourceScanProgress,
                        includesWAVCount: true
                    )
                } else if viewModel.isScanningVoiceMemoSource {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("Analyzing image and voice-memo matches…")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                } else if !viewModel.allSourceImages.isEmpty {
                    let sourceCount = (viewModel.configuration.sourceURL != nil ? 1 : 0)
                        + viewModel.configuration.additionalSourceURLs.count
                    let imageCount = viewModel.allSourceImages.count
                    Text(sourceCount > 1
                         ? (imageCount == 1
                            ? String(localized: "1 supported image found across \(sourceCount) sources")
                            : String(localized: "\(imageCount) supported images found across \(sourceCount) sources"))
                         : (imageCount == 1
                            ? String(localized: "1 supported image found")
                            : String(localized: "\(imageCount) supported images found")))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if !viewModel.isDiscoveringVoiceMemoSource && !viewModel.isScanningVoiceMemoSource {
                    if let report = viewModel.voiceMemoAssociationReport {
                        let selectedMatches = viewModel.selectedVoiceMemoAssociations.count
                        let selectedMemos = viewModel.selectedVoiceMemoCount
                        let memosText = Self.voiceMemoCountText(selectedMemos)
                        let matchedPhotosText = selectedMatches == 1
                            ? String(localized: "1 selected photo")
                            : String(localized: "\(selectedMatches) selected photos")
                        let reportParts: [String] = [String(localized: "\(memosText) matched to \(matchedPhotosText)")]
                            + (report.ambiguous.isEmpty ? [] : [String(localized: "\(report.ambiguous.count) ambiguous and skipped")])
                            + (report.orphanMemoURLs.isEmpty ? [] : [String(localized: "\(report.orphanMemoURLs.count) orphaned")])
                        Text(reportParts.joined(separator: " · "))
                            .font(.caption)
                            .foregroundStyle(report.ambiguous.isEmpty ? Color.secondary : Color.orange)
                    } else if !viewModel.configuration.additionalSourceURLs.isEmpty,
                              viewModel.voiceMemoSourceFiles.isEmpty {
                        Text(viewModel.configuration.additionalSourceURLs.count == 1
                             ? "No supported images or WAV files were found on the additional source."
                             : "No supported images or WAV files were found on the additional sources.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }

                if viewModel.importPhase != .scanning && !viewModel.isDiscoveringVoiceMemoSource,
                   let notice = viewModel.ignoredSourceFilesNotice {
                    Label(notice, systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let notice = viewModel.crossSourceDuplicatesNotice {
                    Label(notice, systemImage: "square.on.square")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                // When not sorting into per-date folders, the date rows (and their
                // strips) are hidden, so offer a single preview of the whole import.
                if !viewModel.sortByDate && !viewModel.filteredSourceFiles.isEmpty {
                    ImportThumbnailStripView(
                        files: viewModel.filteredSourceFiles,
                        captureTimes: [:],
                        thumbnailService: thumbnailService,
                        prefetchThumbnails: prefetchImportThumbnails,
                        onPrefetchTimeout: handleSlowThumbnailPrefetch
                    )
                    .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func sourceScanStatus(
        title: String,
        progress: ImportSourceDiscoveryProgress,
        includesWAVCount: Bool
    ) -> some View {
        HStack(alignment: .top, spacing: 10) {
            ProgressView()
                .controlSize(.small)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption.weight(.semibold))
                Text(sourceScanProgressText(progress, includesWAVCount: includesWAVCount))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.accentColor.opacity(0.25), lineWidth: 1)
        }
        .accessibilityElement(children: .combine)
    }

    private func sourceScanProgressText(
        _ progress: ImportSourceDiscoveryProgress,
        includesWAVCount: Bool
    ) -> String {
        let files = progress.discoveredFileCount == 1
            ? String(localized: "1 file found so far")
            : String(localized: "\(progress.discoveredFileCount) files found so far")
        let images = progress.supportedImageCount == 1
            ? String(localized: "1 supported image")
            : String(localized: "\(progress.supportedImageCount) supported images")
        guard includesWAVCount else { return "\(files) · \(images)" }
        let wavs = progress.wavFileCount == 1
            ? String(localized: "1 WAV file")
            : String(localized: "\(progress.wavFileCount) WAV files")
        return "\(files) · \(images) · \(wavs)"
    }

    // MARK: - Destination Section

    @ViewBuilder
    private var destinationSection: some View {
        GroupBox("Destinations") {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "folder.fill")
                        .foregroundStyle(.secondary)
                    Text(viewModel.configuration.destinationBaseURL.path)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.primary)
                    Spacer()
                    Button("Change…") {
                        viewModel.selectDestinationBase()
                    }
                    Button {
                        viewModel.addBackupDestination()
                    } label: {
                        Image(systemName: "plus")
                    }
                    .help("Add a backup destination (second drive, RAID, or NAS)")
                    .accessibilityLabel("Add a backup destination")
                    .accessibilityIdentifier("import.destination.addBackup")
                }

                Text("Primary parent folder. New date and import folders are created inside it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if !viewModel.configuration.backupDestinations.isEmpty {
                    Divider()

                    ForEach(Array(viewModel.configuration.backupDestinations.enumerated()), id: \.element.id) { index, backup in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Image(systemName: "externaldrive.fill")
                                    .foregroundStyle(.secondary)

                                VStack(alignment: .leading, spacing: 1) {
                                    Text(viewModel.configuration.backupDestinations.count == 1
                                         ? "Backup Copy"
                                         : "Backup Copy \(index + 1)")
                                        .font(.caption.weight(.medium))
                                    Text(backup.url.path)
                                        .font(.caption)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .foregroundStyle(.secondary)
                                }

                                Spacer()

                                Button("Change…") {
                                    viewModel.changeBackupDestination(at: index)
                                }
                                .controlSize(.small)

                                Button {
                                    viewModel.removeBackupDestination(at: index)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help("Remove backup destination")
                                .accessibilityLabel("Remove backup destination \(backup.url.lastPathComponent)")
                            }

                            Toggle("Verify after writing", isOn: Binding(
                                get: {
                                    guard viewModel.configuration.backupDestinations.indices.contains(index) else { return true }
                                    return viewModel.configuration.backupDestinations[index].verifyAfterWrite
                                },
                                set: { newValue in
                                    viewModel.setBackupVerifyAfterWrite(newValue, at: index)
                                }
                            ))
                            .controlSize(.small)
                            .disabled(viewModel.configuration.verificationMode == .off)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Date Sorting Section

    @ViewBuilder
    private var dateSortingSection: some View {
        GroupBox("Sort by Capture Date") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Toggle("Sort files into per-date folders", isOn: $viewModel.sortByDate)
                    Spacer()
                    if viewModel.isScanningDates {
                        ProgressView()
                            .controlSize(.small)
                    } else if viewModel.sortByDate && viewModel.dateGroups.isEmpty && !viewModel.allSourceImages.isEmpty {
                        Button("Scan Dates") {
                            viewModel.scanCaptureDates()
                        }
                        .controlSize(.small)
                    }
                }

                if viewModel.sortByDate {
                    Picker("Group date folders", selection: $viewModel.dateFolderGrouping) {
                        ForEach(ImportDateFolderGrouping.allCases, id: \.self) { grouping in
                            Text(grouping.displayName).tag(grouping)
                        }
                    }
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    Toggle("Put split shoots in subfolders", isOn: $viewModel.splitShootsIntoSubfolders)
                        .controlSize(.small)

                    if viewModel.dateGroups.isEmpty && !viewModel.isScanningDates {
                        Text("Click \"Scan Dates\" to detect capture dates from source files.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach($viewModel.dateGroups.identifiedElements(), id: \.wrappedValue.id) { $group in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 8) {
                                    Toggle("", isOn: $group.isIncluded)
                                        .labelsHidden()
                                        .help(group.isIncluded ? "Import this date folder" : "Skip this date folder")

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(group.dateString)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        Text("\(group.files.count) files")
                                            .font(.caption2)
                                            .foregroundStyle(.tertiary)
                                    }
                                    .frame(width: 100, alignment: .leading)

                                    let groupingPrefix = viewModel.folderPathGroupingPrefix(for: group)
                                    if !groupingPrefix.isEmpty {
                                        Text("\(groupingPrefix)/")
                                            .font(.callout)
                                            .foregroundStyle(.secondary)
                                    }
                                    TextField("Folder name", text: $group.folderName)
                                        .textFieldStyle(.roundedBorder)
                                        .font(.callout)
                                        .onSubmit { viewModel.ensureUniqueFolderNames() }
                                        .disabled(!group.isIncluded)

                                    let folderSuggestions = viewModel.suggestedFolders(for: group)
                                    if !folderSuggestions.isEmpty {
                                        Menu {
                                            ForEach(folderSuggestions, id: \.self) { folder in
                                                Button(folder.lastPathComponent) {
                                                    viewModel.useSuggestedFolder(folder, for: group.id)
                                                }
                                            }
                                        } label: {
                                            Image(systemName: "clock.arrow.circlepath")
                                        }
                                        .menuStyle(.borderlessButton)
                                        .fixedSize()
                                        .help("Use an existing folder for this capture date")
                                        .accessibilityLabel("Use an existing folder for this capture date")
                                        .disabled(!group.isIncluded)
                                    }

                                    if group.shootFolderName != nil {
                                        Text("/")
                                            .font(.callout)
                                            .foregroundStyle(.secondary)
                                        TextField("Shoot folder", text: Binding(
                                            get: { group.shootFolderName ?? "" },
                                            set: { group.shootFolderName = $0 }
                                        ))
                                        .textFieldStyle(.roundedBorder)
                                        .font(.callout)
                                        .frame(width: 110)
                                        .onSubmit { viewModel.ensureUniqueFolderNames() }
                                        .disabled(!group.isIncluded)
                                    }

                                    ImportThumbnailStripView(
                                        files: group.files,
                                        captureTimes: group.captureTimes,
                                        thumbnailService: thumbnailService,
                                        prefetchThumbnails: prefetchImportThumbnails,
                                        onPrefetchTimeout: handleSlowThumbnailPrefetch
                                    )

                                    if group.files.count > 1 {
                                        Button {
                                            splitTarget = group
                                        } label: {
                                            Image(systemName: "scissors")
                                        }
                                        .buttonStyle(.borderless)
                                        .help("Split this day into multiple shoots")
                                        .accessibilityLabel("Split this day into multiple shoots")
                                        .disabled(!group.isIncluded)
                                    }

                                    if viewModel.hasSiblingGroups(group) {
                                        Button {
                                            viewModel.mergeSiblings(of: group)
                                        } label: {
                                            Image(systemName: "arrow.triangle.merge")
                                        }
                                        .buttonStyle(.borderless)
                                        .help("Merge this day’s shoots back into one folder")
                                        .accessibilityLabel("Merge this day’s shoots")
                                        .disabled(!group.isIncluded)
                                    }
                                }
                                .opacity(group.isIncluded ? 1 : 0.55)

                                // Full destination preview & compact mission status for this group.
                                HStack(spacing: 8) {
                                    HStack(spacing: 4) {
                                        Image(systemName: group.isIncluded ? "folder" : "nosign")
                                        Text(group.isIncluded ? viewModel.folderPathPreview(for: group) : String(localized: "Skipped", comment: "Import date folder is excluded"))
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)

                                    if group.isIncluded && !missionStore.missions.isEmpty {
                                        compactGroupMissionChip(for: group)
                                    }
                                }
                                .padding(.leading, 132)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 6)
                            .background(
                                dropTargetedGroupID == group.id
                                    ? Color.green.opacity(0.18)
                                    : (activeTargetGroup?.id == group.id
                                        ? Color.accentColor.opacity(0.08)
                                        : Color.clear),
                                in: RoundedRectangle(cornerRadius: 7)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 7)
                                    .stroke(
                                        dropTargetedGroupID == group.id
                                            ? Color.green
                                            : (activeTargetGroup?.id == group.id
                                                ? Color.accentColor.opacity(0.35)
                                                : Color.clear),
                                        lineWidth: dropTargetedGroupID == group.id ? 2 : 1
                                    )
                            )
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if group.isIncluded {
                                    selectedMissionGroupID = group.id
                                }
                            }
                            .dropDestination(for: String.self) { items, _ in
                                guard group.isIncluded,
                                      let rawID = items.first,
                                      let missionID = UUID(uuidString: rawID),
                                      let mission = missionStore.missions.first(where: { $0.id == missionID }) else {
                                    return false
                                }
                                selectedMissionGroupID = group.id
                                viewModel.applyMission(mission, toGroupID: group.id)
                                return true
                            } isTargeted: { targeted in
                                if targeted && group.isIncluded {
                                    dropTargetedGroupID = group.id
                                } else if dropTargetedGroupID == group.id {
                                    dropTargetedGroupID = nil
                                }
                            }
                        }

                        Text("Re-scanning dates rebuilds these groups and discards manual shoot splits.")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)

                        Text(viewModel.dateFolderGrouping.description)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onChange(of: viewModel.sortByDate) { _, newValue in
            viewModel.refreshPreviousImportFolderSuggestions()
            if newValue && viewModel.dateGroups.isEmpty && !viewModel.allSourceImages.isEmpty {
                viewModel.scanCaptureDates()
            }
        }
        .onChange(of: viewModel.configuration.importTitle) { oldValue, newValue in
            // Keep auto-named per-date folders in sync with the title as the user types,
            // without forcing a re-scan. Manually-renamed groups are left untouched.
            viewModel.updateGroupFolderTitles(from: oldValue, to: newValue)
        }
        .sheet(item: $splitTarget) { group in
            let dayMissions = viewModel.missionSuggestions(for: group, missions: missionStore.missions)
                .map(\.mission)
            ImportSplitEditorView(
                group: group,
                thumbnailService: thumbnailService,
                plannedMissions: dayMissions,
                onSplit: { boundaries in
                    viewModel.splitGroup(group.id, boundaries: boundaries)
                },
                onMove: { fileURLs in
                    viewModel.splitOff(group.id, fileURLs: fileURLs)
                }
            )
            .frame(maxHeight: maxSheetHeight)
        }
    }

    // MARK: - File Type Section

    @ViewBuilder
    private var fileTypeSection: some View {
        GroupBox("File Types") {
            VStack(alignment: .leading, spacing: 8) {
                Picker("Filter", selection: Binding(
                    get: { viewModel.configuration.fileTypeFilter },
                    set: { newValue in
                        viewModel.configuration.fileTypeFilter = newValue
                        AppDefaults.store.set(newValue.rawValue, forKey: UserDefaultsKeys.importFileTypeFilter)
                        if viewModel.sortByDate {
                            viewModel.scanCaptureDates()
                        }
                    }
                )) {
                    ForEach(ImportFileTypeFilter.allCases, id: \.self) { filter in
                        Text(filter.displayName).tag(filter)
                    }
                }
                .pickerStyle(.segmented)

                if viewModel.configuration.fileTypeFilter == .both {
                    Toggle("Create RAW and JPEG sub-folders", isOn: $viewModel.configuration.createSubFolders)
                }

                if !viewModel.allSourceImages.isEmpty {
                    let photoCount = viewModel.selectedSourceFiles.count
                    let memoCount = viewModel.selectedVoiceMemoCount
                    let photos = Self.photoCountText(photoCount)
                    Text(memoCount == 0
                         ? String(localized: "\(photos) will be imported")
                         : String(localized: "\(photos) + \(Self.voiceMemoCountText(memoCount)) will be imported"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - After Import Section

    @ViewBuilder
    private var autoDraftSection: some View {
        GroupBox("After Import") {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(
                        "Auto Draft imported photos",
                        isOn: Binding(
                            get: { viewModel.configuration.autoDraftMode != .off },
                            set: { viewModel.configuration.autoDraftMode = $0 ? .fast : .off }
                        )
                    )

                    Text(
                        viewModel.configuration.autoDraftMode != .off
                            ? String(localized: "Runs face-aware Auto Draft in the background on imported photos.")
                            : ImportAutoDraftMode.off.description
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Divider()

                VStack(alignment: .leading, spacing: 4) {
                    Toggle("Scan faces automatically", isOn: $viewModel.configuration.autoFaceScanAfterImport)

                    Text(autoFaceScanDescription)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var autoFaceScanDescription: String {
        guard viewModel.configuration.autoFaceScanAfterImport else {
            return String(localized: "Leave face scanning manual after import.")
        }
        if !CoreMLFaceEmbedder.shared.availability.isAvailable {
            return String(localized: "Requires the AuraFace model (download in Settings ▸ Face Recognition) to run face scanning.")
        }
        if viewModel.configuration.autoDraftMode != .off {
            return String(localized: "Runs Auto Draft first, then starts face scanning automatically in the background (you can name groups while it scans).")
        }
        return String(localized: "Starts face scanning automatically in the background once import finishes (you can name groups while it scans).")
    }

    // MARK: - Advanced Options

    @ViewBuilder
    private var advancedOptionsSection: some View {
        GroupBox {
            DisclosureGroup(isExpanded: $showAdvancedOptions) {
                VStack(alignment: .leading, spacing: 16) {
                    conflictSection
                    verificationSection
                }
                .padding(.top, 12)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Label("Advanced Options", systemImage: "slider.horizontal.3")
                    if !showAdvancedOptions {
                        Text(advancedOptionsSummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var advancedOptionsSummary: String {
        return String(localized: "Conflicts: \(viewModel.configuration.conflictPolicy.displayName) · Verification: \(viewModel.configuration.verificationMode.displayName)")
    }

    @ViewBuilder
    private var conflictSection: some View {
        GroupBox("File Name Conflicts") {
            VStack(alignment: .leading, spacing: 8) {
                Picker("When destination file exists", selection: $viewModel.configuration.conflictPolicy) {
                    ForEach(ImportConflictPolicy.allCases, id: \.self) { policy in
                        Text(policy.displayName).tag(policy)
                    }
                }
                .pickerStyle(.segmented)

                Text(viewModel.configuration.conflictPolicy.description)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("Skip duplicates from previous same-day imports", isOn: $viewModel.configuration.skipPreviouslyImported)
                    .controlSize(.small)

                Text("Checks destination folders beginning with the same date, then requires a matching file name, size, and quick content checksum.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if viewModel.configuration.skipPreviouslyImported,
                   viewModel.configuration.conflictPolicy == .overwrite {
                    Text("With Overwrite, photos already imported to this same folder are copied again; ones imported elsewhere are still skipped.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Verification Section

    @ViewBuilder
    private var verificationSection: some View {
        GroupBox("Copy Verification") {
            VStack(alignment: .leading, spacing: 8) {
                Picker("Verify each file after copy", selection: $viewModel.configuration.verificationMode) {
                    ForEach(CopyVerificationMode.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

                Text(viewModel.configuration.verificationMode.description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var metadataSection: some View {
        GroupBox("IPTC Metadata") {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Apply metadata on import", isOn: $viewModel.configuration.applyMetadata)

                if viewModel.configuration.applyMetadata {
                    if !templates.isEmpty {
                        HStack {
                            Text("Template:")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Menu {
                                ForEach(templates) { template in
                                    Button(template.name) {
                                        // Option fills only empty fields; Shift appends.
                                        viewModel.applyTemplate(template, mode: .current)
                                    }
                                }
                            } label: {
                                Text("Choose Template...")
                                    .font(.caption)
                            }
                            .fixedSize()
                            Text("⌥ fill empty fields · ⇧ append")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }

                    metadataFields
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var metadataFields: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(settingsViewModel.visibleIPTCMetadataFieldsInOrder, id: \.self) { field in
                metadataFieldView(for: field)
            }

            let structuredSections = settingsViewModel.visibleStructuredEditorialSections
            if !structuredSections.isEmpty {
                StructuredEditorialMetadataEditor(
                    creatorContactInfo: $viewModel.configuration.metadata.creatorContactInfo,
                    locationsCreated: $viewModel.configuration.metadata.locationsCreated,
                    locationsShown: $viewModel.configuration.metadata.locationsShown,
                    visibleSections: structuredSections,
                    onChange: {},
                    onCommit: {}
                )
            }

            // Digital Source Type (matches MetadataPanel.classificationSection)
            VStack(alignment: .leading, spacing: 2) {
                Text("Digital Source Type")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("", selection: $viewModel.configuration.metadata.digitalSourceType) {
                    Text("None").tag(nil as DigitalSourceType?)
                    ForEach(DigitalSourceType.allCases, id: \.self) { type in
                        Text(type.displayName).tag(type as DigitalSourceType?)
                    }
                }
                .labelsHidden()
            }
            .metadataField(.digitalSourceType)
        }
    }

    @ViewBuilder
    private func metadataFieldView(for field: MetadataFieldID) -> some View {
        switch field {
        case .headline:
            // Headline reuses the import title from the Import Name section
            HStack(spacing: 4) {
                Text("Headline")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("(uses import title)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .metadataField(.headline)

        case .description:
            VStack(alignment: .leading, spacing: 2) {
                Text("Description")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextEditor(text: Binding(
                    get: { viewModel.configuration.metadata.description ?? "" },
                    set: { viewModel.configuration.metadata.description = $0.isEmpty ? nil : $0 }
                ))
                .font(.body)
                .padding(.horizontal, 3)
                .padding(.vertical, 6)
                .userResizableHeight(key: "import.description", defaultHeight: 68)
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(.quaternary))
            }
            .metadataField(.description)

        case .extendedDescription:
            VStack(alignment: .leading, spacing: 2) {
                Text("Extended Description")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextEditor(text: Binding(
                    get: { viewModel.configuration.metadata.extendedDescription ?? "" },
                    set: { viewModel.configuration.metadata.extendedDescription = $0.isEmpty ? nil : $0 }
                ))
                .font(.body)
                .padding(.horizontal, 3)
                .padding(.vertical, 6)
                .userResizableHeight(key: "import.extendedDescription", defaultHeight: 68)
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(.quaternary))
            }
            .metadataField(.extendedDescription)

        case .keywords:
            KeywordsEditor(
                label: String(localized: "Keywords"),
                keywords: $viewModel.configuration.metadata.keywords
            )
            .metadataField(.keywords)

        case .personShown:
            KeywordsEditor(
                label: String(localized: "Person Shown"),
                keywords: $viewModel.configuration.metadata.personShown
            )
            .metadataField(.personShown)

        case .organisationShownName:
            KeywordsEditor(
                label: String(localized: "Organisation Shown Name"),
                keywords: $viewModel.configuration.metadata.organisationsShownNames
            )
            .metadataField(.organisationShownName)

        case .organisationShownCode:
            KeywordsEditor(
                label: String(localized: "Organisation Shown Code"),
                keywords: $viewModel.configuration.metadata.organisationsShownCodes
            )
            .metadataField(.organisationShownCode)

        case .sceneCode:
            KeywordsEditor(
                label: String(localized: "Scene Code"),
                keywords: $viewModel.configuration.metadata.sceneCodes
            )
            .metadataField(.sceneCode)

        case .subjectCode:
            KeywordsEditor(
                label: String(localized: "Subject Code"),
                keywords: $viewModel.configuration.metadata.subjectCodes
            )
            .metadataField(.subjectCode)

        case .mediaTopic:
            KeywordsEditor(
                label: String(localized: "Media Topic"),
                keywords: Binding(
                    get: { viewModel.configuration.metadata.mediaTopics.map(\.editorValue) },
                    set: { values in
                        viewModel.configuration.metadata.mediaTopics = IPTCControlledVocabularyTerm.normalizedValues(
                            values.compactMap { IPTCControlledVocabularyTerm.mediaTopic(metadataValue: $0) }
                        )
                    }
                )
            )
            .metadataField(.mediaTopic)

        case .genre:
            KeywordsEditor(
                label: String(localized: "Genre"),
                keywords: Binding(
                    get: { viewModel.configuration.metadata.genres.map { $0.genreCode ?? $0.termIdentifier } },
                    set: { values in
                        viewModel.configuration.metadata.genres = IPTCControlledVocabularyTerm.normalizedValues(
                            values.compactMap { IPTCControlledVocabularyTerm.genre(metadataValue: $0) }
                        )
                    }
                )
            )
            .metadataField(.genre)

        case .copyright:
            EditableTextField(
                label: String(localized: "Copyright"),
                text: Binding(
                    get: { viewModel.configuration.metadata.copyright ?? "" },
                    set: { viewModel.configuration.metadata.copyright = $0.isEmpty ? nil : $0 }
                )
            )
            .metadataField(.copyright)

        case .creator:
            EditableTextField(
                label: String(localized: "Creator"),
                text: Binding(
                    get: { IPTCMetadata.creatorEditorValue(viewModel.configuration.metadata.creators) },
                    set: { viewModel.configuration.metadata.creators = IPTCMetadata.creators(fromEditorValue: $0) }
                )
            )
            .metadataField(.creator)

        case .rightsUsageTerms:
            VStack(alignment: .leading, spacing: 2) {
                Text("Rights Usage Terms")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextEditor(text: Binding(
                    get: { viewModel.configuration.metadata.rightsUsageTerms ?? "" },
                    set: { viewModel.configuration.metadata.rightsUsageTerms = $0.isEmpty ? nil : $0 }
                ))
                .font(.body)
                .padding(.horizontal, 3)
                .padding(.vertical, 6)
                .userResizableHeight(key: "import.rightsUsageTerms", defaultHeight: 68)
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(.quaternary))
            }
            .metadataField(.rightsUsageTerms)

        case .webStatementOfRights:
            EditableTextField(
                label: String(localized: "Web Statement of Rights"),
                text: Binding(
                    get: { viewModel.configuration.metadata.webStatementOfRights ?? "" },
                    set: { viewModel.configuration.metadata.webStatementOfRights = $0.isEmpty ? nil : $0 }
                )
            )
            .metadataField(.webStatementOfRights)

        case .digitalImageGUID:
            EditableTextField(
                label: String(localized: "Digital Image GUID"),
                text: Binding(
                    get: { viewModel.configuration.metadata.digitalImageGUID ?? "" },
                    set: { viewModel.configuration.metadata.digitalImageGUID = $0.isEmpty ? nil : $0 }
                )
            )
            .metadataField(.digitalImageGUID)

        case .imageSupplierImageID:
            EditableTextField(
                label: String(localized: "Image Supplier Image ID"),
                text: Binding(
                    get: { viewModel.configuration.metadata.imageSupplierImageID ?? "" },
                    set: { viewModel.configuration.metadata.imageSupplierImageID = $0.isEmpty ? nil : $0 }
                )
            )
            .metadataField(.imageSupplierImageID)

        case .imageSupplier:
            ImageSupplierMetadataEditor(
                suppliers: $viewModel.configuration.metadata.imageSuppliers,
                onChange: {},
                onCommit: {}
            )

        case .jobId:
            EditableTextField(
                label: String(localized: "Job ID"),
                text: Binding(
                    get: { viewModel.configuration.metadata.jobId ?? "" },
                    set: { viewModel.configuration.metadata.jobId = $0.isEmpty ? nil : $0 }
                )
            )
            .metadataField(.jobId)

        case .dateCreated:
            EditableTextField(
                label: String(localized: "Date Created"),
                text: Binding(
                    get: { viewModel.configuration.metadata.dateCreated ?? "" },
                    set: { viewModel.configuration.metadata.dateCreated = $0.isEmpty ? nil : $0 }
                )
            )
            .metadataField(.dateCreated)

        case .urgency:
            VStack(alignment: .leading, spacing: 2) {
                Text("Urgency")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("", selection: $viewModel.configuration.metadata.urgency) {
                    Text("None").tag(nil as Int?)
                    if let current = viewModel.configuration.metadata.urgency,
                       !(1...8).contains(current) {
                        Text("Invalid value (\(current))").tag(current as Int?)
                    }
                    ForEach(1...8, id: \.self) { urgency in
                        Text(urgency == 1 ? String(localized: "1 — Most urgent") : urgency == 8 ? String(localized: "8 — Least urgent") : String(urgency))
                            .tag(urgency as Int?)
                    }
                }
                .labelsHidden()
            }
            .metadataField(.urgency)

        case .creatorJobTitle:
            EditableTextField(
                label: String(localized: "Creator Job Title"),
                text: Binding(
                    get: { viewModel.configuration.metadata.creatorJobTitle ?? "" },
                    set: { viewModel.configuration.metadata.creatorJobTitle = $0.isEmpty ? nil : $0 }
                )
            )
            .metadataField(.creatorJobTitle)

        case .descriptionWriter:
            EditableTextField(
                label: String(localized: "Description Writer"),
                text: Binding(
                    get: { viewModel.configuration.metadata.descriptionWriter ?? "" },
                    set: { viewModel.configuration.metadata.descriptionWriter = $0.isEmpty ? nil : $0 }
                )
            )
            .metadataField(.descriptionWriter)

        case .credit:
            EditableTextField(
                label: String(localized: "Credit"),
                text: Binding(
                    get: { viewModel.configuration.metadata.credit ?? "" },
                    set: { viewModel.configuration.metadata.credit = $0.isEmpty ? nil : $0 }
                )
            )
            .metadataField(.credit)

        case .source:
            EditableTextField(
                label: String(localized: "Source"),
                text: Binding(
                    get: { viewModel.configuration.metadata.source ?? "" },
                    set: { viewModel.configuration.metadata.source = $0.isEmpty ? nil : $0 }
                )
            )
            .metadataField(.source)

        case .city:
            EditableTextField(
                label: String(localized: "City"),
                text: Binding(
                    get: { viewModel.configuration.metadata.city ?? "" },
                    set: { viewModel.configuration.metadata.city = $0.isEmpty ? nil : $0 }
                )
            )
            .metadataField(.city)

        case .sublocation:
            EditableTextField(
                label: String(localized: "Sublocation"),
                text: Binding(
                    get: { viewModel.configuration.metadata.sublocation ?? "" },
                    set: { viewModel.configuration.metadata.sublocation = $0.isEmpty ? nil : $0 }
                )
            )
            .metadataField(.sublocation)

        case .provinceState:
            EditableTextField(
                label: String(localized: "State / Province"),
                text: Binding(
                    get: { viewModel.configuration.metadata.provinceState ?? "" },
                    set: { viewModel.configuration.metadata.provinceState = $0.isEmpty ? nil : $0 }
                )
            )
            .metadataField(.provinceState)

        case .country:
            EditableTextField(
                label: String(localized: "Country"),
                text: Binding(
                    get: { viewModel.configuration.metadata.country ?? "" },
                    set: { viewModel.configuration.metadata.country = $0.isEmpty ? nil : $0 }
                )
            )
            .metadataField(.country)

        case .countryCode:
            VStack(alignment: .leading, spacing: 2) {
                Text("Country Code")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("", selection: $viewModel.configuration.metadata.countryCode) {
                    Text("None").tag(nil as String?)
                    if let current = viewModel.configuration.metadata.countryCode,
                       !ISO3166Country.isValidAlpha3(current) {
                        Text("Unknown code (\(current))").tag(current as String?)
                    }
                    ForEach(ISO3166Country.all.sorted {
                        $0.localizedName().localizedStandardCompare($1.localizedName()) == .orderedAscending
                    }) { country in
                        Text("\(country.localizedName()) (\(country.alpha3))")
                            .tag(country.alpha3 as String?)
                    }
                }
                .labelsHidden()
            }
            .metadataField(.countryCode)

        case .event:
            EditableTextField(
                label: String(localized: "Event"),
                text: Binding(
                    get: { viewModel.configuration.metadata.event ?? "" },
                    set: { viewModel.configuration.metadata.event = $0.isEmpty ? nil : $0 }
                )
            )
            .metadataField(.event)

        case .instructions:
            EditableTextField(
                label: String(localized: "Instructions"),
                text: Binding(
                    get: { viewModel.configuration.metadata.instructions ?? "" },
                    set: { viewModel.configuration.metadata.instructions = $0.isEmpty ? nil : $0 }
                )
            )
            .metadataField(.instructions)

        case .digitalSourceType:
            EmptyView()
        }
    }

    // MARK: - Footer

    @ViewBuilder
    private var formFooter: some View {
        HStack {
            if let reason = viewModel.importBlockingReason {
                Label(reason, systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .accessibilityLabel("Import unavailable. \(reason)")
            } else if attachedMissionsCount > 0 {
                let varsSuffix = viewModel.configuration.processVariables ? " · " + String(localized: "variables auto-processed") : ""
                Label(
                    attachedMissionsCount == 1
                        ? String(localized: "Ready · 1 planned mission will be applied on ingest\(varsSuffix)")
                        : String(localized: "Ready · \(attachedMissionsCount) planned missions will be applied on ingest\(varsSuffix)"),
                    systemImage: "checkmark.circle.fill"
                )
                .font(.caption)
                .foregroundStyle(.green)
            } else if viewModel.configuration.applyMetadata {
                let varsSuffix = viewModel.configuration.processVariables ? " · " + String(localized: "variables auto-processed") : ""
                Label(String(localized: "Ready · Manual IPTC metadata will be applied\(varsSuffix)"), systemImage: "tag.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button("Cancel") {
                viewModel.reset()
                onDismiss()
            }
            .keyboardShortcut(.cancelAction)

            Button("Import") {
                viewModel.startImport()
            }
            .accessibilityIdentifier("import.start")
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(viewModel.importBlockingReason != nil)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    // MARK: - Progress Content

    @ViewBuilder
    private var progressContent: some View {
        let backupCount = viewModel.configuration.backupDestinations.count
        let backupEnabled = backupCount > 0
        CopyProgressView(
            title: String(localized: "Copying files…"),
            primaryCopied: viewModel.processedFiles,
            totalFiles: viewModel.totalFiles,
            backupCopied: backupEnabled ? viewModel.backupCopiedFiles : nil,
            backupTotal: backupEnabled ? viewModel.totalFiles * backupCount : nil,
            backupFailed: viewModel.backupFailedFiles,
            verifiedCount: viewModel.verifiedFiles,
            mismatchedCount: viewModel.mismatchedFiles,
            currentFile: viewModel.currentFile,
            isApplyingMetadata: viewModel.importPhase == .applyingMetadata,
            metadataProcessed: viewModel.metadataProcessedFiles,
            metadataTotal: viewModel.metadataTotalFiles,
            onCancel: {
                viewModel.cancelImport()
            }
        )
    }

    // MARK: - Completion Content

    @ViewBuilder
    private var completionContent: some View {
        let cancelled = viewModel.importPhase == .cancelled
        let backupEnabled = !viewModel.configuration.backupDestinations.isEmpty
        VStack(spacing: 12) {
            VerificationSummaryView(
                title: String(localized: "Import Complete"),
                succeededLabel: String(localized: "imported", comment: "Inserted into '%lld of %lld imported'"),
                copiedFiles: viewModel.copiedFiles,
                totalFiles: viewModel.totalFiles,
                renamedFiles: viewModel.renamedFiles,
                skippedFiles: viewModel.skippedFiles,
                failedFiles: viewModel.failedFiles,
                verifiedFiles: viewModel.verifiedFiles,
                mismatchedFiles: viewModel.mismatchedFiles,
                backupCopiedFiles: viewModel.backupCopiedFiles,
                backupFailedFiles: viewModel.backupFailedFiles,
                backupEnabled: backupEnabled,
                failureRecords: viewModel.failureRecords,
                summaryLine: viewModel.importSummary,
                cancelled: cancelled
            )

            ImportEjectSourceRow(viewModel: viewModel)

            HStack(spacing: 12) {
                Button("Import More") {
                    viewModel.reset()
                }
                Button("Done") {
                    viewModel.reset()
                    onDismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.bottom)
        }
    }

    private func handleSlowThumbnailPrefetch() {
        guard prefetchImportThumbnails else { return }
        prefetchImportThumbnails = false
        showSlowThumbnailWarning = true
    }
}

/// Eject for the card or disk a finished import came from. Shown in the sidebar banner and on
/// the Import Complete screen; hidden when the source is on an internal disk.
struct ImportEjectSourceRow: View {
    let viewModel: ImportViewModel

    var body: some View {
        switch viewModel.sourceVolumeEjectState {
        case .ejected(let message):
            Label(message, systemImage: "checkmark.circle")
                .foregroundStyle(.secondary)
        case .failed(let message):
            VStack(spacing: 6) {
                Label(message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
                if let volume = viewModel.ejectableSourceVolume {
                    Button("Try Ejecting \(volume.displayName) Again", systemImage: "eject") {
                        viewModel.ejectSourceVolume()
                    }
                }
            }
            .padding(.horizontal)
        case .idle, .ejecting:
            if let volume = viewModel.ejectableSourceVolume {
                Button("Eject \(volume.displayName)", systemImage: "eject") {
                    viewModel.ejectSourceVolume()
                }
                .disabled(viewModel.sourceVolumeEjectState == .ejecting)
                .help(volume.companions.isEmpty
                      ? "Safely eject the card or disk you imported from"
                      : "Safely eject \(ListFormatter.localizedString(byJoining: volume.allVolumes.map(\.name)))")
            }
        }
    }
}
