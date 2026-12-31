import SwiftUI

struct FaceGroupDetailView: View {
    let group: FaceGroup
    @Bindable var viewModel: FaceRecognitionViewModel
    let settingsViewModel: SettingsViewModel
    @State private var editingName: String = ""
    @State private var isApplying = false
    @State private var mergeTargetID: UUID?
    @State private var selectedFaceIDs: Set<UUID> = []
    @State private var moveTargetID: UUID?
    @State private var showDeleteGroupAlert = false
    @State private var showMergePopover = false
    @State private var isAddingToKnownPeople = false
    @State private var knownPeopleRequestID: UUID?
    @State private var knownPeopleMessage: String?
    @FocusState private var nameFieldFocused: Bool
    var isExpanded: Bool = false
    var onSelectImages: ((Set<URL>) -> Void)?
    var onScrollToGroup: ((UUID) -> Void)?
    var onPhotosDeleted: ((Set<URL>) -> Void)?
    @Environment(\.dismiss) private var dismiss

    private var otherGroups: [FaceGroup] {
        viewModel.sortedGroups.filter { $0.id != group.id }
    }

    private var isUnmatched: Bool {
        group.id == FaceRecognitionViewModel.unmatchedGroupID
    }

    /// Faces a per-face context-menu action should apply to: the whole selection when the
    /// right-clicked face is part of it, otherwise just the clicked face.
    private func menuTargets(_ faceID: UUID) -> Set<UUID> {
        selectedFaceIDs.contains(faceID) ? selectedFaceIDs : [faceID]
    }

    private var trimmedName: String {
        editingName.trimmingCharacters(in: .whitespaces)
    }

    /// Type-ahead matches prioritizing the folder's Mission & Match Roster people (shown even
    /// before typing), followed by Quick List, Structured Person Shown, and Known People.
    private var nameSuggestions: [ApprovedListSuggestion] {
        _ = StructuredKeywordService.personShown.version  // observe for reactivity
        let query = trimmedName
        let prioritizedWithCodes = viewModel.prioritizedPeopleSlots.map {
            ($0.person.name, Optional($0.slotBadge), $0.shortcutCodes)
        }
        let dimmed = viewModel.assignedGroupNamesNormalized(excluding: group.id)
        let exactExcluded: Set<String> = query.isEmpty ? [] : [ApprovedListService.normalize(query)]
        if query.isEmpty {
            return ApprovedListService.prioritizedSuggestions(
                prefix: "",
                prioritizedWithCodes: prioritizedWithCodes,
                other: [],
                dimmedNormalized: dimmed,
                limit: 8
            )
        }
        let other = settingsViewModel.loadPersonShownList()
            + StructuredKeywordService.personShown.allSearchableNames()
            + KnownPeopleService.shared.getAllPeople().map(\.name)
        return ApprovedListService.prioritizedSuggestions(
            prefix: query,
            prioritizedWithCodes: prioritizedWithCodes,
            other: other,
            excludingNormalized: exactExcluded,
            dimmedNormalized: dimmed,
            limit: 8
        )
    }

    /// 4 columns of 60pt thumbnails fit the popover's fixed 340pt width
    /// (308pt content after padding).
    private static let gridColumnCount = 4
    private static let thumbnailSize: CGFloat = 60
    private static let gridSpacing: CGFloat = 8
    private static let gridMaxHeight: CGFloat = 160

    /// Rigid grid height so the thumbnails can never be compressed away when
    /// conditional sections (multi-select bar, name suggestions) appear — the
    /// popover must grow vertically instead.
    private func gridHeight(faceCount: Int) -> CGFloat {
        let rows = max(1, (faceCount + Self.gridColumnCount - 1) / Self.gridColumnCount)
        let height = CGFloat(rows) * Self.thumbnailSize + CGFloat(rows - 1) * Self.gridSpacing
        return min(height, Self.gridMaxHeight)
    }

    var body: some View {
        let faces = viewModel.faces(in: group)
        let imageCount = Set(faces.map(\.imageURL)).count

        VStack(alignment: .leading, spacing: 10) {
            // Header: title + close
            HStack {
                Text("Face Group")
                    .font(.headline)
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .help("Close")
                .accessibilityLabel("Close")
            }

            // Face grid with multi-select and context menu
            ScrollView {
                LazyVGrid(
                    columns: Array(
                        repeating: GridItem(.flexible(), spacing: Self.gridSpacing),
                        count: Self.gridColumnCount
                    ),
                    spacing: Self.gridSpacing
                ) {
                    ForEach(faces) { face in
                        faceThumbnail(face: face, canUngroup: faces.count > 1)
                    }
                }
            }
            .frame(height: gridHeight(faceCount: faces.count))

            // Multi-select action bar
            if !selectedFaceIDs.isEmpty {
                multiSelectBar(faceCount: faces.count)
            }

            Divider()

            // Name field with structured-name type-ahead
            TextField("Person name", text: $editingName)
                .textFieldStyle(.roundedBorder)
                .focused($nameFieldFocused)
                .onChange(of: editingName) { _, newValue in
                    // Names are single-line — strip any newlines.
                    let filtered = newValue.replacingOccurrences(of: "\n", with: "")
                        .replacingOccurrences(of: "\r", with: "")
                    if filtered != newValue { editingName = filtered }
                }
                .onSubmit { applyName() }

            if nameFieldFocused && !nameSuggestions.isEmpty {
                nameSuggestionsList
            }

            // Count + Apply
            HStack {
                Text(verbatim: "\(faces.count == 1 ? String(localized: "1 face") : String(localized: "\(faces.count) faces")) · \(imageCount == 1 ? String(localized: "1 image") : String(localized: "\(imageCount) images"))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button { applyName() } label: {
                    Image(systemName: "checkmark")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(trimmedName.isEmpty || isApplying)
                .help("Apply name")
                .accessibilityLabel("Apply name")
            }

            if !isUnmatched, viewModel.group(byID: group.id)?.name != nil {
                Button("Reset to Unnamed") {
                    nameFieldFocused = false
                    editingName = ""
                    viewModel.resetGroupName(group.id)
                    dismiss()
                }
                .disabled(isApplying || isAddingToKnownPeople)
                .help("Clear this group's name and identity link. Previously applied photo metadata is unchanged.")
            }

            if let message = knownPeopleMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.green)
            }

            Divider()

            // Icon action row
            HStack(spacing: 10) {
                if isUnmatched {
                    iconAction("square.split.2x2", help: "Add all unmatched faces to their own separate groups") {
                        viewModel.splitAllUnmatchedIntoGroups()
                        dismiss()
                    }
                }

                if isExpanded {
                    iconAction("arrow.down.to.line", help: "Scroll to group") {
                        onScrollToGroup?(group.id)
                    }
                } else {
                    iconAction("photo.on.rectangle", help: "Select images") {
                        onSelectImages?(viewModel.imageURLs(for: group))
                        dismiss()
                    }
                }

                iconAction(
                    "person.crop.circle.badge.plus",
                    help: "Add to Known People",
                    disabled: trimmedName.isEmpty || isAddingToKnownPeople
                ) {
                    addToKnownPeople()
                }

                // Set as Key Art — when exactly one face selected and not already representative
                if selectedFaceIDs.count == 1,
                   let faceID = selectedFaceIDs.first,
                   faceID != group.representativeFaceID {
                    iconAction("star", help: "Set selected face as key art") {
                        viewModel.setRepresentativeFace(faceID, forGroup: group.id)
                    }
                }

                if !otherGroups.isEmpty {
                    Button { showMergePopover.toggle() } label: {
                        Image(systemName: "arrow.triangle.merge")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Merge into another group")
                    .accessibilityLabel("Merge into another group")
                    .popover(isPresented: $showMergePopover, arrowEdge: .bottom) {
                        mergePopover
                    }
                }

                Spacer()

                Button(role: .destructive) { showDeleteGroupAlert = true } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Delete group & photos")
                .accessibilityLabel("Delete group & photos")
            }
        }
        // A running scan of this folder publishes its own snapshot; edits now would be lost.
        .disabled(viewModel.faceEditingPausedForScan())
        .overlay(alignment: .bottom) {
            if viewModel.faceEditingPausedForScan() { FaceScanEditingPausedNote() }
        }
        .padding()
        .frame(width: 340)
        // Force the popover to track the content's required height when
        // conditional sections appear, rather than compressing the layout.
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            editingName = group.name ?? ""
        }
        .alert(
            "Delete Group & Photos",
            isPresented: $showDeleteGroupAlert
        ) {
            Button("Delete Faces Only") {
                viewModel.deleteFaces(Set(group.faceIDs))
                dismiss()
            }
            Button("Move Photos to Trash", role: .destructive) {
                Task {
                    let result = await viewModel.deleteGroup(group.id, includePhotos: true)
                    onPhotosDeleted?(result.trashedPhotoURLs)
                    dismiss()
                    OperationIssueDetailsPresenter.presentTrashIssues(result)
                }
            }
            .disabled(viewModel.isScanning(folderURL: viewModel.displayedFolderURL))
            Button("Cancel", role: .cancel) {}
        } message: {
            let photoCount = viewModel.imageURLs(for: group).count
            Text("This will delete \(group.faceIDs.count) face(s) across \(photoCount) photo(s). Moving photos to Trash cannot be undone from this app.\n\n\(TrashOperationFeedback.recoveryGuidance)")
        }
    }

    // MARK: - Subviews

    private var nameSuggestionsList: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(nameSuggestions) { suggestion in
                Button {
                    editingName = suggestion.canonical
                    nameFieldFocused = false
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "person.crop.circle")
                            .foregroundStyle(suggestion.isDimmed ? .tertiary : .secondary)
                        Text(suggestion.canonical)
                            .foregroundStyle(suggestion.isDimmed ? .secondary : .primary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if let badge = suggestion.badge, !badge.isEmpty {
                            Text(badge)
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(suggestion.isDimmed ? Color.secondary : Color.accentColor)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(
                                    (suggestion.isDimmed ? Color.secondary : Color.accentColor).opacity(0.14),
                                    in: Capsule()
                                )
                        }
                    }
                    .contentShape(Rectangle())
                    .padding(.vertical, 4)
                    .padding(.horizontal, 8)
                }
                .buttonStyle(.plain)
            }
        }
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
    }

    @ViewBuilder
    private func multiSelectBar(faceCount: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()

            HStack {
                Text("\(selectedFaceIDs.count) selected")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Spacer()

                // Move selection into a single new group.
                iconAction("rectangle.badge.plus", help: "Move to new group", disabled: !isUnmatched && faceCount <= 1) {
                    viewModel.createNewGroup(withFaces: selectedFaceIDs)
                    selectedFaceIDs.removeAll()
                    dismiss()
                }

                // One new group per selected face.
                if selectedFaceIDs.count > 1 {
                    iconAction("square.split.2x2", help: "Add each face to its own new group") {
                        viewModel.createSeparateGroups(forFaces: selectedFaceIDs)
                        selectedFaceIDs.removeAll()
                        dismiss()
                    }
                }

                // "Remove from group" is meaningless for the synthetic unmatched pool.
                if !isUnmatched {
                    iconAction("rectangle.badge.minus", help: "Remove from group", disabled: faceCount <= 1) {
                        for faceID in selectedFaceIDs { viewModel.ungroupFace(faceID) }
                        selectedFaceIDs.removeAll()
                    }
                }

                iconAction("trash", help: "Delete selected faces", role: .destructive) {
                    viewModel.deleteFaces(selectedFaceIDs)
                    selectedFaceIDs.removeAll()
                }
            }

            if !otherGroups.isEmpty {
                HStack {
                    Picker("", selection: $moveTargetID) {
                        Text("Move to…").tag(nil as UUID?)
                        ForEach(otherGroups) { other in
                            Text(other.name ?? String(localized: "Unnamed (\(other.faceIDs.count))")).tag(other.id as UUID?)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: .infinity)

                    iconAction("arrow.turn.up.right", help: "Move to selected group", disabled: moveTargetID == nil) {
                        guard let targetID = moveTargetID else { return }
                        viewModel.moveFaces(selectedFaceIDs, toGroup: targetID)
                        selectedFaceIDs.removeAll()
                    }
                }
            }
        }
    }

    private var mergePopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Merge into")
                .font(.caption)
                .foregroundStyle(.secondary)
            Picker("", selection: $mergeTargetID) {
                Text("Select group…").tag(nil as UUID?)
                ForEach(otherGroups) { other in
                    Text(other.name ?? String(localized: "Unnamed (\(other.faceIDs.count))")).tag(other.id as UUID?)
                }
            }
            .labelsHidden()
            HStack {
                Spacer()
                Button("Merge") {
                    guard let targetID = mergeTargetID else { return }
                    viewModel.mergeGroups(sourceID: group.id, into: targetID)
                    showMergePopover = false
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(mergeTargetID == nil)
            }
        }
        .padding()
        .frame(width: 260)
    }

    /// A small bordered icon button used across the action rows.
    private func iconAction(
        _ systemImage: String,
        help: LocalizedStringKey,
        role: ButtonRole? = nil,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(role: role, action: action) {
            Image(systemName: systemImage)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(disabled)
        .help(help)
        .accessibilityLabel(help)
    }

    @ViewBuilder
    private func faceThumbnail(face: DetectedFace, canUngroup: Bool) -> some View {
        let isSelected = selectedFaceIDs.contains(face.id)

        let thumbnail = Group {
            if let image = viewModel.thumbnailImage(for: face.id) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 60, height: 60)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
            } else {
                RoundedRectangle(cornerRadius: 4)
                    .fill(.quaternary)
                    .frame(width: 60, height: 60)
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 4)
                .strokeBorder(isSelected ? Color.accentColor : Color.clear, lineWidth: 2)
        )
        .overlay(alignment: .bottomTrailing) {
            if isSelected {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(.white, Color.accentColor)
                    .padding(2)
            }
        }

        Button {
            if NSEvent.modifierFlags.contains(.command) {
                if selectedFaceIDs.contains(face.id) {
                    selectedFaceIDs.remove(face.id)
                } else {
                    selectedFaceIDs.insert(face.id)
                }
            } else {
                selectedFaceIDs.removeAll()
                selectedFaceIDs.insert(face.id)
            }
        } label: {
            thumbnail
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Face thumbnail")
        .accessibilityValue(isSelected ? "Selected" : "Not selected")
        .accessibilityHint("Select this face; hold Command to change a multi-selection")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .contextMenu {
            let targets = menuTargets(face.id)
            let plural = targets.count > 1

            if isUnmatched || canUngroup {
                Button(plural ? "Move \(targets.count) to New Group" : "Move to New Group") {
                    viewModel.createNewGroup(withFaces: targets)
                    selectedFaceIDs.subtract(targets)
                    dismiss()
                }
            }

            if plural {
                Button("Add \(targets.count) to Separate Groups") {
                    viewModel.createSeparateGroups(forFaces: targets)
                    selectedFaceIDs.subtract(targets)
                    dismiss()
                }
            }

            if !isUnmatched && canUngroup {
                Button(plural ? "Remove \(targets.count) from Group" : "Remove from Group") {
                    for faceID in targets { viewModel.ungroupFace(faceID) }
                    selectedFaceIDs.subtract(targets)
                }
            }

            Divider()
            Button(plural ? "Delete \(targets.count) Faces" : "Delete Face", role: .destructive) {
                selectedFaceIDs.subtract(targets)
                viewModel.deleteFaces(targets)
            }
        }
    }

    private func applyName() {
        let trimmed = trimmedName
        guard !trimmed.isEmpty else { return }

        isApplying = true
        viewModel.nameGroup(group.id, name: trimmed)
        // During a live scan, keep the name on the group as new faces arrive; writing Person Shown
        // to photo files happens via Apply once the scan finishes.
        if !viewModel.isScanning(folderURL: viewModel.faceData?.folderURL) {
            viewModel.applyNameToMetadata(groupID: group.id)
        }
        isApplying = false
        dismiss()
    }

    private func addToKnownPeople() {
        let trimmed = trimmedName
        guard !trimmed.isEmpty, !isAddingToKnownPeople else { return }

        let requestID = UUID()
        knownPeopleRequestID = requestID
        isAddingToKnownPeople = true
        knownPeopleMessage = nil

        // First apply the name to the group
        viewModel.nameGroup(group.id, name: trimmed)

        Task {
            do {
                let result = try await viewModel.addGroupToKnownPeople(groupID: group.id, name: trimmed)

                isAddingToKnownPeople = false
                guard knownPeopleRequestID == requestID, trimmedName == trimmed,
                      viewModel.group(byID: group.id) != nil else { return }
                if result.addedToExisting {
                    knownPeopleMessage = result.embeddingCount == 1
                        ? String(localized: "Added 1 sample to \(result.name)")
                        : String(localized: "Added \(result.embeddingCount) samples to \(result.name)")
                } else {
                    knownPeopleMessage = result.embeddingCount == 1
                        ? String(localized: "Added \(result.name) with 1 sample")
                        : String(localized: "Added \(result.name) with \(result.embeddingCount) samples")
                }

                // Clear message after delay
                Task {
                    try? await Task.sleep(for: .seconds(2))
                    if knownPeopleRequestID == requestID { knownPeopleMessage = nil }
                }
            } catch is CancellationError {
                isAddingToKnownPeople = false
            } catch {
                isAddingToKnownPeople = false
                guard knownPeopleRequestID == requestID, trimmedName == trimmed else { return }
                knownPeopleMessage = String(localized: "Failed: \(error.localizedDescription)")
            }
        }
    }
}
