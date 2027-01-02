import SwiftUI
import UniformTypeIdentifiers
import AppKit

// MARK: - Selection State (Observable for fine-grained updates)

@Observable
final class FaceSelectionState {
    var selectedFaceIDs: Set<UUID> = [] {
        didSet { if !selectedFaceIDs.isEmpty, selectedNumberID != nil { selectedNumberID = nil } }
    }
    /// A selected jersey-number tile. Exclusive with faces: moving, grouping and deleting act on
    /// faces only, so a mixed selection would silently skip the numbers.
    private(set) var selectedNumberID: UUID?
    var draggedFaceIDs: Set<UUID> = []
    var draggedGroupID: UUID?
    var focusedFaceID: UUID?
    var selectionAnchorID: UUID?  // For shift-selection

    func isSelected(_ faceID: UUID) -> Bool {
        selectedFaceIDs.contains(faceID)
    }

    func isDragged(_ faceID: UUID) -> Bool {
        draggedFaceIDs.contains(faceID)
    }

    func isFocused(_ faceID: UUID) -> Bool {
        focusedFaceID == faceID
    }

    func toggleSelection(_ faceID: UUID, commandKey: Bool) {
        if commandKey {
            if selectedFaceIDs.contains(faceID) {
                selectedFaceIDs.remove(faceID)
            } else {
                selectedFaceIDs.insert(faceID)
            }
        } else {
            selectedFaceIDs.removeAll()
            selectedFaceIDs.insert(faceID)
        }
        focusedFaceID = faceID
        selectionAnchorID = faceID
    }

    /// Set by the face bar when in expanded mode to scroll to a group.
    var scrollToGroupID: UUID?
    /// A group whose name field the grid opens as soon as its card is shown ("Move to New Group
    /// and Name…"). Cleared by the grid once editing has started.
    var pendingNameEditGroupID: UUID?
    /// The group a review queue's question is about, which the grid scrolls into view without
    /// selecting anything or taking the keyboard.
    private(set) var revealGroupID: UUID?
    /// Bumped on every request, so asking for the same group again still scrolls back to it.
    private(set) var revealRequestToken: Int = 0

    func revealGroup(_ groupID: UUID) {
        revealGroupID = groupID
        revealRequestToken &+= 1
    }

    /// Where the open review question points, which the grid marks: the group a Yes puts the face
    /// in, merges into or names, or a group or player a Yes would create. Nil while no queue is open.
    enum ReviewTarget: Equatable {
        /// An existing group, with a short note on what a Yes does to it ("→ Nora Mørk").
        case group(UUID, note: String? = nil)
        /// A new group for the face, shown as a placeholder card where it will appear.
        case newGroup(name: String, faceID: UUID)
        /// A new confirmed player without a face group, shown in Confirmed players.
        case newPlayer(name: String)
    }

    var reviewTarget: ReviewTarget?

    /// The placeholder card's place in the grid's list of groups.
    static let newGroupCardID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!

    var reviewTargetGroupID: UUID? {
        if case .group(let id, _) = reviewTarget { id } else { nil }
    }

    var reviewTargetNote: String? {
        if case .group(_, let note) = reviewTarget { note } else { nil }
    }

    var reviewNewGroup: (name: String, faceID: UUID)? {
        if case .newGroup(let name, let faceID) = reviewTarget { (name, faceID) } else { nil }
    }

    var reviewNewPlayerName: String? {
        if case .newPlayer(let name) = reviewTarget { name } else { nil }
    }

    /// The card the grid scrolls to for the target.
    var reviewTargetCardID: UUID? {
        switch reviewTarget {
        case .group(let id, _): id
        case .newGroup: Self.newGroupCardID
        case .newPlayer, nil: nil
        }
    }
    /// Incremented when returning from full-screen preview so the face grid reclaims Spacebar focus.
    private(set) var focusRequestToken: Int = 0
    /// The same for the jersey review queue.
    private(set) var queueFocusRequestToken: Int = 0

    /// The two places whose keyboard shortcuts overlap.
    enum KeyboardArea { case faces, queue }
    /// Which of them receives key presses now; nil while neither does, such as when typing a name.
    private(set) var keyboardArea: KeyboardArea?
    @ObservationIgnored private var lastKeyboardArea = KeyboardArea.faces

    func keyboardAreaDidChange(_ area: KeyboardArea, isActive: Bool) {
        if isActive {
            lastKeyboardArea = area
            if keyboardArea != area { keyboardArea = area }
        } else if keyboardArea == area {
            keyboardArea = nil
        }
    }

    /// The queue went away, so nothing should be sent back to it.
    func queueDidClose() {
        keyboardAreaDidChange(.queue, isActive: false)
        lastKeyboardArea = .faces
        reviewTarget = nil
    }

    /// Hands the keyboard to `area`, or back to the one that had it last.
    func requestKeyboardFocus(_ area: KeyboardArea? = nil) {
        switch area ?? lastKeyboardArea {
        case .faces: focusRequestToken &+= 1
        case .queue: queueFocusRequestToken &+= 1
        }
    }

    /// The face to open when previewing the current selection (Spacebar or Preview button).
    /// Prefers the focused face if it is still selected, otherwise falls back to a selected face.
    var previewTargetFaceID: UUID? {
        if let focusedFaceID, selectedFaceIDs.contains(focusedFaceID) {
            return focusedFaceID
        }
        return selectedFaceIDs.first
    }

    /// Shows the question before the selected faces are deleted; there is no undo for that.
    var isConfirmingFaceDeletion = false

    func selectNumber(_ detectionID: UUID?) {
        if detectionID != nil {
            selectedFaceIDs.removeAll()
            focusedFaceID = nil
            selectionAnchorID = nil
        }
        selectedNumberID = detectionID
    }

    func selectFace(_ faceID: UUID) {
        selectedFaceIDs.removeAll()
        selectedFaceIDs.insert(faceID)
        focusedFaceID = faceID
        selectionAnchorID = faceID
    }

    func extendSelection(to faceID: UUID, allFaces: [UUID]) {
        guard let anchorID = selectionAnchorID,
              let anchorIndex = allFaces.firstIndex(of: anchorID),
              let targetIndex = allFaces.firstIndex(of: faceID) else {
            selectFace(faceID)
            return
        }

        let range = min(anchorIndex, targetIndex)...max(anchorIndex, targetIndex)
        selectedFaceIDs = Set(allFaces[range])
        focusedFaceID = faceID
    }
}

// MARK: - Main View

struct ExpandedFaceManagementView: View {
    @Bindable var viewModel: FaceRecognitionViewModel
    @ObservedObject private var auraFaceComponent = AuraFaceComponentManager.shared
    @Environment(\.openSettingsDestination) private var openSettingsDestination
    let settingsViewModel: SettingsViewModel
    @Bindable var selectionState: FaceSelectionState
    let folderURL: URL?
    let images: [ImageFile]
    /// Apply a colour label to a set of images (wired to the browser's metadata pipeline).
    var onLabelImages: ((Set<URL>, ColorLabel) -> Void)?
    var onClose: () -> Void
    var onPhotosDeleted: ((Set<URL>) -> Void)?
    /// The full-screen viewer covers this view, so its keyboard shortcuts must stay quiet.
    var isFullScreenOpen = false
    var onOpenFullScreen: ((URL, UUID?) -> Void)?
    /// Shows the browser grid narrowed to photos of this person (from guest coverage).
    var onShowPhotosOfPerson: ((String) -> Void)?
    @State private var groupToDelete: FaceGroup?
    @State private var showDeleteGroupAlert = false
    @State private var showDeleteAllFaceDataAlert = false
    @State private var showDeleteJerseyDataAlert = false
    @State private var showingNameListFilePicker = false
    @State private var nameFromTeamSheetGroup: NamedGroupTarget?
    @State private var showMatchSetup = false
    @State private var matchSetupInitialMode: MatchMode?
    @State private var showEventSetup = false
    @State private var lastQuickNaming: (groupID: UUID, name: String)?
    @State private var nameListImportMessage: String?
    /// True while the review sidebar is being live-resized — freezes the grid layout so cards don't
    /// stutter between column counts during the drag.
    @State private var sidebarResizing = false

    var body: some View {
        HStack(spacing: 0) {
            // Main face management area
            VStack(spacing: 0) {
                toolbar
                if let nameListImportMessage {
                    HStack {
                        Text(nameListImportMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                }
                Divider()
                if !effectiveModelAvailability.isAvailable {
                    expandedModelStatusBanner
                    Divider()
                }
                if editingPausedForScan {
                    HStack {
                        FaceScanEditingPausedNote()
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    Divider()
                } else if viewModel.isScanning(folderURL: folderURL) {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text(viewModel.scanningOnlyJerseyNumbers
                             ? "Scanning jersey numbers (\(viewModel.scanProgress)) — you can review numbers and name groups while it runs."
                             : "Scanning faces (\(viewModel.scanProgress)) — you can name, merge, and organize groups while it runs.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Stop") {
                            viewModel.cancelScan()
                        }
                        .controlSize(.small)
                        .disabled(viewModel.isCancellingScan)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    Divider()
                }
                Group {
                if viewModel.activeLens.isPeopleLens {
                    // Lens assists augment the shared people grouping below.
                    if viewModel.activeLens == .redCarpet {
                        RedCarpetAssistStrip(viewModel: viewModel)
                        Divider()
                    } else if viewModel.activeLens == .sports {
                        SportsAssistStrip(
                            viewModel: viewModel, folderURL: folderURL,
                            newPlayerName: selectionState.reviewNewPlayerName,
                            onOpenFullScreen: onOpenFullScreen
                        )
                        if !viewModel.confirmedPlayerCards.isEmpty || selectionState.reviewNewPlayerName != nil {
                            Divider()
                        }
                    }
                    // The match: Team 1 (and Team 2 for team sports) picked inline. The sort and
                    // sharpness filter moved to the window toolbar.
                    // The match row shows for a folder with a match, or whose photos have shirt
                    // numbers; anywhere else Match Setup… in the menu starts one.
                    if MatchRowVisibility.showsRow(
                        hasMatch: viewModel.hasMatchSetUp,
                        isSportsLens: viewModel.activeLens == .sports,
                        hasJerseyNumbers: viewModel.folderHasJerseyData,
                        isHidden: viewModel.folderPreferences.hidesMatchRow == true
                    ) {
                        MatchTeamPickerRow(
                            viewModel: viewModel,
                            folderURL: folderURL,
                            onHide: {
                                Task { await viewModel.updateFolderPreferences { $0.hidesMatchRow = true } }
                            }
                        ) { mode in
                            openMatchSetup(mode)
                        }
                        Divider()
                    }
                    EventDateSuggestionRow(
                        viewModel: viewModel,
                        folderURL: folderURL,
                        images: images,
                        onOpenSetup: { showEventSetup = true }
                    )
                    if viewModel.folderEvent != nil {
                        EventGuestListRow(
                            viewModel: viewModel,
                            images: images,
                            onSetUp: { showEventSetup = true },
                            onShowPhotos: onShowPhotosOfPerson
                        )
                        Divider()
                    }
                    if !viewModel.prioritizedPeopleSlots.isEmpty {
                        faceManagementPriorityStrip
                        Divider()
                    }
                    FaceGroupCollectionRepresentable(
                        viewModel: viewModel,
                        selectionState: selectionState,
                        settingsViewModel: settingsViewModel,
                        callbacks: FaceGroupCardCallbacks(
                            onDeleteGroup: { group in
                                groupToDelete = group
                                showDeleteGroupAlert = true
                            },
                            onChooseListFile: { showingNameListFilePicker = true },
                            onToggleExpand: nil, // Handled internally by controller
                            onOpenFullScreen: onOpenFullScreen,
                            onPhotosDeleted: onPhotosDeleted,
                            onNameFromTeamSheet: { groupID in
                                nameFromTeamSheetGroup = NamedGroupTarget(id: groupID)
                            }
                        ),
                        isResizing: sidebarResizing
                    )
                    .overlay(alignment: .bottomLeading) { countOverlay }
                } else {
                    // Expression: appearance-based collections, separate from the people
                    // grouping. Select faces and label the underlying photos.
                    ExpressionLensView(
                        viewModel: viewModel,
                        onOpenFullScreen: onOpenFullScreen,
                        onLabelImages: onLabelImages
                    )
                }
                }
                // The scan publishes its own snapshot when it finishes; edits made now would be lost.
                .disabled(editingPausedForScan)
                .allowsHitTesting(!editingPausedForScan)
            }
            // Review queue lives in a dedicated right-side bar in the Sports lens, so the triage
            // list is vertical, roomier, and keyboard-drivable. Confirmed players stay in the strip.
            // Once the numbers are done, the Sports lens shows the face queue instead, so the
            // faces still to name can be named there too.
            if viewModel.activeLens == .sports, showsJerseyQueue {
                SportsReviewSidebar(viewModel: viewModel,
                                    selectionState: selectionState,
                                    folderURL: folderURL,
                                    onSetUpMatch: { openMatchSetup(nil) },
                                    onOpenMatchSetup: { openMatchSetup($0) },
                                    onContinueWithoutMatch: {
                                        guard let folderURL else { return }
                                        Task { await viewModel.continueWithoutMatch(folderURL: folderURL) }
                                    },
                                    onOpenFullScreen: onOpenFullScreen,
                                    acceptsUndoShortcut: !isFullScreenOpen && !editingPausedForScan,
                                    onResizingChanged: { sidebarResizing = $0 })
                    .disabled(editingPausedForScan)
            } else if viewModel.activeLens.isPeopleLens {
                // Names Known People gave, possible known people, faces that may be in the
                // wrong group, and groups that may be one person — one question at a time.
                FaceReviewSidebar(viewModel: viewModel,
                                  selectionState: selectionState,
                                  images: images,
                                  folderURL: folderURL,
                                  settingsViewModel: settingsViewModel,
                                  onOpenFullScreen: onOpenFullScreen,
                                  acceptsUndoShortcut: !isFullScreenOpen && !editingPausedForScan,
                                  onResizingChanged: { sidebarResizing = $0 })
                    .disabled(editingPausedForScan)
            }
        }
        .onChange(of: selectionState.focusedFaceID) { _, newValue in
            updateThumbnailReplacementSelection(for: newValue)
        }
        .sheet(item: $nameFromTeamSheetGroup, onDismiss: { selectionState.requestKeyboardFocus(.faces) }) { target in
            NameFromTeamSheetView(viewModel: viewModel, groupID: target.id)
        }
        .sheet(isPresented: $showMatchSetup, onDismiss: {
            let toQueue = viewModel.activeLens == .sports && !viewModel.sportsReviewItems.isEmpty
            selectionState.requestKeyboardFocus(toQueue ? .queue : .faces)
        }) {
            MatchSetupView(viewModel: viewModel, folderURL: folderURL, initialMode: matchSetupInitialMode)
        }
        .sheet(isPresented: $showEventSetup, onDismiss: { selectionState.requestKeyboardFocus(.faces) }) {
            EventSetupView(
                viewModel: viewModel,
                folderURL: folderURL,
                captureDates: images.compactMap { $0.metadata?.captureDate }
            )
        }
        // The match button shows in every people lens, so the roster loads for each.
        .task(id: folderURL) {
            await RosterStore.shared.loadIfNeeded()
            if let folderURL, viewModel.matchRoster == nil {
                await viewModel.loadMatchRoster(for: folderURL)
            }
        }
        .alert(
            viewModel.folderHasJerseyData ? "Delete All Face & Jersey Data?" : "Delete All Face Data?",
            isPresented: $showDeleteAllFaceDataAlert
        ) {
            Button("Cancel", role: .cancel) {}
            Button(viewModel.folderHasJerseyData ? "Delete Face & Jersey Data" : "Delete Face Data", role: .destructive) {
                guard let folderURL else { return }
                viewModel.deleteFaceData(for: folderURL)
            }
        } message: {
            Text("This permanently removes all detected faces, group names, and jersey scans for this folder. The match setup is kept. Photos are not deleted.")
        }
        .deleteJerseyDataAlert(isPresented: $showDeleteJerseyDataAlert, viewModel: viewModel, folderURL: folderURL)
        .alert(
            "Delete Group & Photos",
            isPresented: $showDeleteGroupAlert,
            presenting: groupToDelete
        ) { group in
            Button("Delete Faces Only") {
                let faceIDs = Set(group.faceIDs)
                viewModel.deleteFaces(faceIDs)
                groupToDelete = nil
            }
            Button("Move Photos to Trash", role: .destructive) {
                Task {
                    let result = await viewModel.deleteGroup(group.id, includePhotos: true)
                    onPhotosDeleted?(result.trashedPhotoURLs)
                    groupToDelete = nil
                    OperationIssueDetailsPresenter.presentTrashIssues(result)
                }
            }
            .disabled(viewModel.isScanning(folderURL: folderURL))
            Button("Cancel", role: .cancel) {
                groupToDelete = nil
            }
        } message: { group in
            let photoCount = Set(group.faceIDs.compactMap { faceID in
                viewModel.face(byID: faceID)?.imageURL
            }).count
            Text("This will delete \(group.faceIDs.count) face(s) across \(photoCount) photo(s). Moving photos to Trash cannot be undone from this app.\n\n\(TrashOperationFeedback.recoveryGuidance)")
        }
        .fileImporter(
            isPresented: $showingNameListFilePicker,
            allowedContentTypes: [.plainText],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                Task {
                    do {
                        try await settingsViewModel.setPersonShownListURL(url)
                        nameListImportMessage = nil
                    } catch {
                        let description = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                        nameListImportMessage = String(localized: "Name list import failed: \(description)")
                    }
                }
            }
        }
    }

    private var focusedTargetGroupForQuickNaming: FaceGroup? {
        if let faceID = selectionState.previewTargetFaceID,
           let face = viewModel.face(byID: faceID),
           let groupID = face.groupID,
           groupID != FaceRecognitionViewModel.unmatchedGroupID,
           let group = viewModel.group(byID: groupID) {
            return group
        }
        return nil
    }

    /// Says which group a click on a priority name goes to. Nothing is named without a visible target.
    @ViewBuilder
    private func quickNamingTarget(_ group: FaceGroup?, isUnnamed: Bool) -> some View {
        if let group {
            if let image = viewModel.thumbnailImage(for: group.representativeFaceID) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 22, height: 22)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
            }
            if isUnnamed {
                let count = viewModel.faces(in: group).count
                Text(count == 1 ? "Name this person (1 face):" : "Name this person (\(count) faces):")
                    .font(.caption.weight(.semibold))
            } else {
                Text(group.name ?? "")
                    .font(.caption.weight(.semibold))
                if let last = lastQuickNaming, last.groupID == group.id, last.name == group.name {
                    Button("Undo") {
                        viewModel.resetGroupName(group.id)
                        lastQuickNaming = nil
                    }
                    .controlSize(.small)
                    .help("Make this group unnamed again")
                } else {
                    Text("already named").font(.caption).foregroundStyle(.secondary)
                }
            }
        } else {
            Text("Select a face to name its group:")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var faceManagementPriorityStrip: some View {
        let slots = viewModel.prioritizedPeopleSlots
        let assignedNames = viewModel.assignedGroupNamesNormalized(excluding: nil)
        let targetGroup = focusedTargetGroupForQuickNaming
        let targetIsUnnamed = (targetGroup?.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").isEmpty
        let canName = targetGroup != nil && targetIsUnnamed

        HStack(spacing: 8) {
            quickNamingTarget(targetGroup, isUnnamed: targetIsUnnamed)
                .fixedSize()
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(FolderPrioritizedSlot.visible(slots, limit: 20)) { slot in
                        let isAssigned = assignedNames.contains(ApprovedListService.normalize(slot.person.name))
                        Button {
                            // The group stays selected, so a second click can't name another one.
                            guard canName, let targetGroup else { return }
                            viewModel.nameGroup(targetGroup.id, name: slot.person.name)
                            lastQuickNaming = (targetGroup.id, slot.person.name)
                        } label: {
                            HStack(spacing: 4) {
                                Text("\(slot.slotNumber)")
                                    .font(.system(.caption2, design: .monospaced).weight(.bold))
                                    .foregroundStyle(isAssigned ? Color.secondary : Color.accentColor)
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 1)
                                    .background(
                                        (isAssigned ? Color.secondary : Color.accentColor).opacity(0.16),
                                        in: RoundedRectangle(cornerRadius: 3)
                                    )
                                Text(slot.person.name)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(isAssigned ? .secondary : .primary)
                                    .lineLimit(1)
                                if let rosterTag = slot.rosterTag {
                                    Text("@\(rosterTag)")
                                        .font(.system(.caption2, design: .monospaced))
                                        .foregroundStyle(isAssigned ? Color.secondary.opacity(0.8) : Color.accentColor.opacity(0.85))
                                }
                                if isAssigned {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 8, weight: .bold))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(
                                (isAssigned ? Color.secondary.opacity(0.08) : Color.accentColor.opacity(0.10)),
                                in: RoundedRectangle(cornerRadius: 5)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 5)
                                    .stroke(
                                        isAssigned ? Color.secondary.opacity(0.22) : Color.accentColor.opacity(0.28),
                                        lineWidth: 1
                                    )
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(!canName)
                        .opacity(canName ? 1 : 0.45)
                        .help(
                            canName
                                ? "Name the selected group \(slot.person.name)"
                                : targetGroup == nil
                                    ? "Select a face in an unnamed group first"
                                    : "The selected group already has a name. Press Return to edit it."
                        )
                    }
                }
            }
            Text("1–9 names it, then moves on · ↵ edits name")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private var effectiveModelAvailability: FaceRecognitionModelAvailability {
        let modelAvailability = viewModel.faceModelAvailability
        if modelAvailability.isAvailable {
            return modelAvailability
        }
        if auraFaceComponent.source == .none {
            switch auraFaceComponent.availability {
            case .downloading, .offline, .verificationFailed, .notInstalled, .checking:
                return auraFaceComponent.availability
            case .ready, .updateAvailable, .incompatible:
                break
            }
        }
        return modelAvailability
    }

    @ViewBuilder
    private var expandedModelStatusBanner: some View {
        switch effectiveModelAvailability {
        case .checking:
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Checking AuraFace face recognition model…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)

        case .downloading(let progress):
            let clamped = min(max(progress, 0), 1)
            HStack(spacing: 10) {
                Image(systemName: "arrow.down.circle")
                    .foregroundStyle(Color.accentColor)
                Text(clamped >= 0.95
                     ? "Preparing and compiling the AuraFace face recognition model on this Mac…"
                     : "Downloading AuraFace face recognition model (\(Int(clamped * 100))%) — face scanning will be ready automatically once complete.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                ProgressView(value: clamped, total: 1)
                    .controlSize(.small)
                    .frame(width: 120)
                Spacer()
                if let openSettingsDestination {
                    Button("Face Recognition Settings") {
                        openSettingsDestination(.faceRecognition)
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .accessibilityIdentifier("expandedFaces.modelDownloadingBanner")

        default:
            HStack(spacing: 10) {
                Image(systemName: effectiveModelAvailability == .offline
                      ? "icloud.slash"
                      : "person.crop.circle.badge.exclamationmark")
                    .foregroundStyle(.orange)
                Text(expandedModelMissingMessage)
                    .font(.caption)
                    .foregroundStyle(.primary)
                Spacer()
                if auraFaceComponent.canDownload {
                    Button(effectiveModelAvailability == .notInstalled ? "Download Model" : "Retry Download") {
                        auraFaceComponent.downloadConfirmed()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .accessibilityIdentifier("expandedFaces.downloadModel")
                }
                if let openSettingsDestination {
                    Button("Face Recognition Settings") {
                        openSettingsDestination(.faceRecognition)
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                    .accessibilityIdentifier("expandedFaces.openFaceSettings")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color.orange.opacity(0.08))
            .accessibilityIdentifier("expandedFaces.modelMissingBanner")
        }
    }

    private var expandedModelMissingMessage: String {
        switch effectiveModelAvailability {
        case .offline:
            String(localized: "The AuraFace face recognition model isn't downloaded yet and you appear to be offline. Connect to the internet to download it (~131 MB) for face scanning.")
        case .verificationFailed:
            auraFaceComponent.lastError ?? String(localized: "The AuraFace face recognition model could not be verified and was not installed.")
        default:
            String(localized: "The AuraFace face recognition model isn't downloaded yet. Download it (~131 MB from Hugging Face) to scan and match faces on this Mac.")
        }
    }

    private var editingPausedForScan: Bool {
        viewModel.faceEditingPausedForScan(folderURL: folderURL)
    }

    private func updateThumbnailReplacementSelection(for faceID: UUID?) {
        guard let faceID,
              let groupID = viewModel.face(byID: faceID)?.groupID else {
            viewModel.selectGroupForThumbnailReplacement(nil)
            return
        }
        viewModel.selectGroupForThumbnailReplacement(groupID, faceID: faceID)
    }

    // MARK: - Toolbar

    @ViewBuilder
    private var toolbar: some View {
        HStack {
            // Lens switcher. Face/Red Carpet/Sports share the editable people grouping with
            // different assists; Expression is its own appearance grouping. Hidden when only one
            // lens is available (e.g. the 2.0 Face-only build), so no lone segment shows.
            if viewModel.availableLenses.count > 1 {
                Picker("Lens", selection: $viewModel.activeLens) {
                    ForEach(viewModel.availableLenses, id: \.self) { lens in
                        Text(lens.displayName).tag(lens)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()

                Divider()
                    .frame(height: 16)
            }

            if viewModel.activeLens.isPeopleLens {
                Button {
                    viewModel.createNewGroup(withFaces: selectionState.selectedFaceIDs)
                    selectionState.selectedFaceIDs.removeAll()
                } label: {
                    Label("New Group", systemImage: "plus")
                }
                .labelStyle(.iconOnly)
                .help("New group from the selected faces")
                .disabled(selectionState.selectedFaceIDs.isEmpty)
            }

            SelectionActionsView(
                selectionState: selectionState,
                viewModel: viewModel,
                onOpenFullScreen: onOpenFullScreen
            )

            Spacer(minLength: 8)

            Menu {
                // The team sheets also name faces (the 1–9 slots), so the setup is in the Face lens too.
                if viewModel.activeLens.isPeopleLens {
                    Button("Match Setup…") { openMatchSetup(nil) }
                        .help("Teams, team sheets, shirt colours and the 1–9 naming slots")
                    if viewModel.hasMatchSetUp, let folderURL {
                        Button("Remove Match") {
                            Task { await viewModel.removeMatch(folderURL: folderURL) }
                        }
                        .help("This folder isn't a match: remove its teams or start list. Names already given to faces stay.")
                    }
                    Button("Set Up Guest List…") { showEventSetup = true }
                        .help("Pick an event whose guests are suggested first when naming faces")
                    Divider()
                }
                if viewModel.activeLens == .sports, viewModel.matchRoster?.isReady == true {
                    Button("Resolve Names") { viewModel.runSportsResolution() }
                        .help("Resolve numbers into player names; nothing is written until you confirm each claim")
                    Divider()
                }
                Button("Rescan Faces (Force Full)") {
                    guard let folderURL else { return }
                    viewModel.scanFolder(imageURLs: images.map(\.url).filter { SupportedImageFormats.isSupported(url: $0) }, folderURL: folderURL, forceFullScan: true)
                }
                .disabled(viewModel.isScanning)
                Button("Scan Jerseys Only") {
                    guard let folderURL else { return }
                    viewModel.addJerseyNumbers(imageURLs: images.map(\.url).filter { SupportedImageFormats.isSupported(url: $0) }, folderURL: folderURL)
                }
                .disabled(viewModel.isScanning || !viewModel.canAddJerseyNumbers(to: folderURL))
                Button("Scan Faces + Jerseys") {
                    guard let folderURL else { return }
                    startFaceAndJerseyScan(viewModel: viewModel, imageURLs: images.map(\.url), folderURL: folderURL)
                }
                .disabled(viewModel.isScanning)
                Button("Rescan Faces + Jerseys (Force Full)") {
                    guard let folderURL else { return }
                    startFaceAndJerseyScan(viewModel: viewModel, imageURLs: images.map(\.url), folderURL: folderURL,
                                           forceFullScan: true)
                }
                .disabled(viewModel.isScanning)
                Divider()
                Button("Delete Jersey Data…", role: .destructive) {
                    showDeleteJerseyDataAlert = true
                }
                .disabled(viewModel.isScanning || !viewModel.folderHasJerseyData)
                Button(viewModel.folderHasJerseyData ? "Delete Face & Jersey Data…" : "Delete Face Data…", role: .destructive) {
                    showDeleteAllFaceDataAlert = true
                }
                .disabled(viewModel.isScanning)
            } label: {
                Label("More", systemImage: "ellipsis.circle")
                    .labelStyle(.iconOnly)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Rescan, scan jerseys, or delete face or jersey data")
            .disabled(folderURL == nil)

            AppendNamesButton(viewModel: viewModel, images: images, folderURL: folderURL)

            Button {
                onClose()
            } label: {
                Label("Close", systemImage: "xmark")
            }
            .labelStyle(.iconOnly)
            .help("Close face management")
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
    }

    /// Opens the full Match Setup sheet, optionally starting in a given mode.
    /// Whether the Sports lens shows the jersey queue: while it has numbers to review, the match
    /// still needs setting up, a scan is adding numbers, the browser's filters hide some, or its
    /// last decision can still be undone with no face questions waiting. Otherwise the face queue
    /// takes its place.
    private var showsJerseyQueue: Bool {
        !viewModel.sportsReviewItems.isEmpty
            || viewModel.jerseyQueueNeedsMatch
            || viewModel.isScanningCurrentFolderWithJerseys
            || (viewModel.reviewPhotoScope != nil && !viewModel.allSportsReviewPhotoGroups.isEmpty)
            || (viewModel.lastReviewStep != nil && viewModel.faceReviewQueue.isEmpty)
    }

    private func openMatchSetup(_ mode: MatchMode?) {
        matchSetupInitialMode = mode
        showMatchSetup = true
    }

    /// Counts over the lower left of the groups, like the image count in the browser.
    @ViewBuilder
    private var countOverlay: some View {
        if let faceData = viewModel.faceData {
            // Sports shows the Face lens's own groups, so it has no stored grouping to count.
            let groupCount = faceData.groups(for: viewModel.activeLens == .sports ? .face : viewModel.activeLens).count
            let selectedFaces = selectionState.selectedFaceIDs.count
            let selectedNumber = selectionState.selectedNumberID.flatMap { id in
                faceData.numberDetections?.first { $0.id == id }
            }
            HStack(spacing: 8) {
                Text("\(faceData.faces.count) faces in \(groupCount) groups")
                if let selectedNumber {
                    Text("Jersey #\(selectedNumber.number) selected")
                } else if selectedFaces > 0 {
                    Text(selectedFaces == 1 ? "1 face selected" : "\(selectedFaces) faces selected")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 6))
            .padding(10)
            .allowsHitTesting(false)
        }
    }
}

// MARK: - Red Carpet Assist Strip

/// Clothing-assisted merge suggestions over the shared people grouping: pairs whose combined
/// face+clothing distance clears the Red Carpet threshold, surfaced for one-click merging.
extension View {
    /// Confirms "Delete Jersey Data", shared by the face bar's scan menu and the expanded view.
    func deleteJerseyDataAlert(
        isPresented: Binding<Bool>, viewModel: FaceRecognitionViewModel, folderURL: URL?
    ) -> some View {
        alert("Delete Jersey Data?", isPresented: isPresented) {
            Button("Cancel", role: .cancel) {}
            Button("Delete Jersey Data", role: .destructive) {
                guard let folderURL else { return }
                viewModel.deleteJerseyData(for: folderURL)
            }
        } message: {
            Text("This removes every jersey number found in this folder and your confirm, reject and correct decisions for them. Faces, groups, names and the match setup are kept, and names already written to photos stay. Scan Jerseys Only reads the numbers again.")
        }
    }
}

struct RedCarpetAssistStrip: View {
    @Bindable var viewModel: FaceRecognitionViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(FaceLens.redCarpet.caption)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }

            if viewModel.lensState(for: .redCarpet).status != .complete {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Preparing clothing data in the background…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if viewModel.mergeSuggestions.isEmpty {
                Text("No clothing-based merge suggestions for this folder.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(viewModel.mergeSuggestions) { suggestion in
                            SuggestionRow(suggestion: suggestion, viewModel: viewModel)
                                .frame(width: 300)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }
}

// MARK: - Sports Assist Strip

/// Jersey-number assist over the shared people grouping: set up the match teams, resolve
/// numbers into player names, re-run the number merge, and surface unmatched (back-turned)
/// number detections that have no face to attach to.
struct SportsAssistStrip: View {
    @Bindable var viewModel: FaceRecognitionViewModel
    let folderURL: URL?
    /// The player confirming the jersey queue's number would add, when they have no face group.
    var newPlayerName: String? = nil
    var onOpenFullScreen: ((URL, UUID?) -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Confirmed players — the names that Apply will write.
            let cards = viewModel.confirmedPlayerCards
            if !cards.isEmpty || newPlayerName != nil {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.seal")
                        .font(.caption2)
                        .foregroundStyle(.green)
                    Text("Confirmed players")
                        .font(.caption.weight(.medium))
                    Text("· written on Apply")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        // Where the jersey queue's number goes when its player has no face group.
                        if let newPlayerName { NewPlayerPlaceholderCard(name: newPlayerName) }
                        ForEach(cards) { card in
                            SportsPlayerCardView(card: card, viewModel: viewModel, onOpenFullScreen: onOpenFullScreen)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        // Nothing to show before a player is confirmed: no empty band above the groups.
        .padding(.vertical, viewModel.confirmedPlayerCards.isEmpty && newPlayerName == nil ? 0 : 6)
    }
}

// MARK: - Sports player card

/// The player confirming the queue's number would add: a dashed card in the queue's yellow.
private struct NewPlayerPlaceholderCard: View {
    let name: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "plus")
                .font(.body.weight(.semibold))
                .foregroundStyle(.yellow)
                .frame(width: 40, height: 40)
                .background(Color.yellow.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.caption.weight(.medium)).lineLimit(1)
                Text("New player").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.yellow, style: StrokeStyle(lineWidth: 2, dash: [5, 3])))
        .help("Confirming the number adds \(name) here. There is no face to give a group.")
    }
}

/// One confirmed player: face thumbnail (when a face is linked) badged with the jersey number in
/// the team colour. Right-click to remove the player (rejects their number claims).
private struct SportsPlayerCardView: View {
    let card: FaceRecognitionViewModel.SportsPlayerCard
    @Bindable var viewModel: FaceRecognitionViewModel
    var onOpenFullScreen: ((URL, UUID?) -> Void)?

    var body: some View {
        HStack(spacing: 8) {
            ZStack(alignment: .bottomTrailing) {
                Group {
                    if let faceID = card.representativeFaceID, let image = viewModel.thumbnailImage(for: faceID) {
                        Image(nsImage: image).resizable().scaledToFill()
                    } else {
                        Image(systemName: "person.fill")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(.quaternary.opacity(0.5))
                    }
                }
                .frame(width: 40, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(card.name)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Text(card.imageCount == 1 ? "1 photo" : "\(card.imageCount) photos")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
        .contextMenu {
            Button(role: .destructive) {
                viewModel.recordingReviewStep(.rejected, card.detectionIDs) {
                    for id in card.detectionIDs { viewModel.rejectNumberClaim(id) }
                }
            } label: {
                Label("Remove player (reject numbers)", systemImage: "person.fill.xmark")
            }
        }
        .help("Confirmed from jersey number — right-click to remove")
    }
}

// MARK: - Sports review sidebar

/// The review queue as a dedicated right-side bar: a vertical, keyboard-drivable triage list.
/// The active card is highlighted and shows its key hints inline — ↑↓ (or J/K) move, ⏎/Y confirm,
/// ⌫/N reject, H/A pick a side for ambiguous numbers, T switch to the other team's player, O/Space open the photo. Each decision
/// auto-advances to the next card. Confirmed players stay in the bottom strip; this bar only holds
/// what still needs a decision. Numbers nobody on the team sheets wears come last: ⏎ corrects them,
/// P names a player the sheet is missing, and ⇧⌫ rejects every reading of the same number.
private struct SportsReviewSidebar: View {
    @Bindable var viewModel: FaceRecognitionViewModel
    let selectionState: FaceSelectionState
    /// The folder the match is saved for; the inline team pickers need it.
    var folderURL: URL?
    var onSetUpMatch: () -> Void
    /// Opens Match Setup in a given mode (a start list for individual events).
    var onOpenMatchSetup: (MatchMode?) -> Void = { _ in }
    /// Reviews the numbers with no teams chosen.
    var onContinueWithoutMatch: () -> Void = {}
    var onOpenFullScreen: ((URL, UUID?) -> Void)?
    /// False while something else owns ⌘Z, such as the full-screen viewer.
    var acceptsUndoShortcut = true
    /// Reports whether the user is mid-drag on the resize handle, so the parent can freeze the grid.
    var onResizingChanged: (Bool) -> Void = { _ in }

    @AppStorage("sportsReviewSidebarWidth") private var width: Double = 340
    @AppStorage("reviewQueueExpandedWidth") private var expandedWidth: Double = 760
    @AppStorage(reviewQueueExpandedKey) private var isExpanded = false
    @State private var dragStartWidth: Double?
    @State private var focusedID: UUID?
    /// The number whose group was last scrolled to (see FaceReviewSidebar).
    @State private var revealedID: UUID?
    @State private var editingNumberForID: UUID?
    @State private var editingNumberInitialText: String?
    /// The card whose missing player is being named for the team sheet.
    @State private var namingPlayerForID: UUID?
    @State private var cursorPushed = false
    /// Set when the match's teams change: the queue re-sorts (matched numbers first), and maybe
    /// again once names resolve, so the top item stays selected until the user clicks or types.
    @State private var followsTopAfterMatchSetup = false
    /// The queue's order when the active card got focus, kept while it stays active: correcting
    /// a number or switching its team can sort the card into another section, and the list
    /// moving under the card being worked on is confusing. It re-sorts once the focus moves on.
    @State private var heldLayout: HeldLayout?
    /// Matches saved in neighbouring folders, for the team suggestions before a match is set up.
    @State private var recentMatches: [RecentFolderMatch] = []
    @State private var rosterStore = RosterStore.shared
    @State private var isApplyingSuggestion = false
    @FocusState private var keyboardFocused: Bool

    private struct HeldLayout {
        let focusID: UUID
        let groups: [FaceRecognitionViewModel.SportsReviewPhotoGroup.Layout]
    }

    /// The review queue in the order shown; see `heldLayout`.
    private var displayedGroups: [FaceRecognitionViewModel.SportsReviewPhotoGroup] {
        let live = viewModel.sportsReviewPhotoGroups
        // After a match setup the queue follows the re-sort to the top item.
        guard !followsTopAfterMatchSetup, let heldLayout, heldLayout.focusID == focusedID else { return live }
        return FaceRecognitionViewModel.SportsReviewPhotoGroup.arranged(live, holding: heldLayout.groups)
    }

    private var displayedItems: [FaceRecognitionViewModel.SportsReviewItem] {
        displayedGroups.flatMap(\.items)
    }

    private func holdLayout() {
        heldLayout = focusedID.map {
            HeldLayout(focusID: $0, groups: FaceRecognitionViewModel.SportsReviewPhotoGroup.layout(of: viewModel.sportsReviewPhotoGroups))
        }
    }

    private let minWidth: Double = 280
    private let maxWidth: Double = 540

    /// What the queue's order depends on in the match setup: the teams, their sheets, and sides.
    private struct MatchSetupKey: Equatable {
        let homeTeamID: UUID?
        let awayTeamID: UUID?
        let homeUpdated: Date?
        let awayUpdated: Date?
        let flipped: Bool
        let reviewsWithoutTeams: Bool
    }

    private var matchSetupKey: MatchSetupKey {
        let roster = viewModel.matchRoster
        return MatchSetupKey(
            homeTeamID: roster?.homeTeamID, awayTeamID: roster?.awayTeamID,
            homeUpdated: roster?.homeTeamSnapshot?.updatedAt, awayUpdated: roster?.awayTeamSnapshot?.updatedAt,
            flipped: roster?.clusterFlipped ?? false,
            reviewsWithoutTeams: roster?.isReviewingWithoutTeams ?? false
        )
    }

    private var isScanning: Bool { viewModel.isScanningCurrentFolderWithJerseys }

    /// Numbers can't be matched to players before the teams are chosen, unless the photographer
    /// chose to go on without them.
    private var needsMatch: Bool { viewModel.jerseyQueueNeedsMatch }

    var body: some View {
        let groups = displayedGroups
        let review = groups.flatMap(\.items)
        let hiddenByFilter = viewModel.reviewPhotoScope == nil
            ? 0 : viewModel.allSportsReviewPhotoGroups.reduce(0) { $0 + $1.items.count } - review.count
        let lastStep = viewModel.lastReviewStep
        // Where confirming the focused number puts it, marked in the grid.
        let reviewTarget = reviewTarget(for: review.first { $0.id == focusedID })
        // Stays open after the last item, so that decision can still be checked and undone, and
        // while the browser's filters hide numbers, so it says so.
        if !review.isEmpty || lastStep != nil || needsMatch || isScanning || hiddenByFilter > 0 {
            HStack(spacing: 0) {
                ReviewQueueResizeHandle(
                    width: isExpanded ? $expandedWidth : $width,
                    range: isExpanded ? 560...1400 : minWidth...maxWidth,
                    dragStartWidth: $dragStartWidth,
                    cursorPushed: $cursorPushed,
                    onResizingChanged: onResizingChanged
                )
                content(groups: groups, review: review, hiddenByFilter: hiddenByFilter)
                    .frame(width: isExpanded ? expandedWidth : width)
            }
            .background {
                UndoShortcutView(
                    canUndo: acceptsUndoShortcut && viewModel.canUndoReviewStepWithKeyboard,
                    canRedo: false,
                    onUndo: undoLast,
                    onRedo: {}
                )
            }
            .onChange(of: review.map(\.id)) { _, ids in
                // A list refresh mustn't move the card whose number is being typed.
                if followsTopAfterMatchSetup, editingNumberForID == nil, let first = ids.first {
                    focusedID = first
                    holdLayout()
                } else if focusedID == nil || !ids.contains(focusedID!) {
                    focusedID = ids.first
                }
            }
            .onChange(of: matchSetupKey) { _, _ in
                // Without this, the item selected before the setup stays selected and the list
                // scrolls to wherever the re-sort put it, often the middle.
                followsTopAfterMatchSetup = true
                focusedID = viewModel.sportsReviewPhotoGroups.first?.items.first?.id
            }
            .onAppear {
                if focusedID == nil { focusedID = review.first?.id }
                // The queue can appear while someone is typing a name.
                if !review.isEmpty, !(NSApp.keyWindow?.firstResponder is NSText) { keyboardFocused = true }
            }
            .onChange(of: keyboardFocused) { _, focused in
                selectionState.keyboardAreaDidChange(.queue, isActive: focused)
                // Only a number that moved on meanwhile; see FaceReviewSidebar.
                if focused, focusedID != revealedID { revealFocusedGroup() }
            }
            .onChange(of: focusedID) { _, _ in
                // Not while someone works in the grid (see FaceReviewSidebar).
                if selectionState.keyboardArea != .faces { revealFocusedGroup() }
            }
            .onChange(of: focusedID, initial: true) { _, _ in holdLayout() }
            .onChange(of: reviewTarget, initial: true) { _, target in
                selectionState.reviewTarget = target
            }
            .onChange(of: selectionState.queueFocusRequestToken) { _, _ in
                // A sheet or full-screen viewer can take the keyboard without this state noticing,
                // and setting it to the value it already has does nothing.
                keyboardFocused = false
                DispatchQueue.main.async { keyboardFocused = true }
            }
            .onChange(of: review.first { $0.id == focusedID }?.detection.imageURL, initial: true) { _, url in
                // The number's whole photo on the external clean feed.
                CleanFeedController.shared.setReviewPreview(url, owner: "jerseyReview")
            }
            .onDisappear {
                selectionState.queueDidClose()
                CleanFeedController.shared.setReviewPreview(nil, owner: "jerseyReview")
            }
        }
    }

    @ViewBuilder
    private func content(groups: [FaceRecognitionViewModel.SportsReviewPhotoGroup],
                         review: [FaceRecognitionViewModel.SportsReviewItem],
                         hiddenByFilter: Int) -> some View {
        let unlistedCounts = viewModel.unlistedNumberCounts
        VStack(spacing: 0) {
            if let step = viewModel.lastReviewStep {
                LastReviewStepBar(step: step, onOpenFullScreen: onOpenFullScreen, onUndo: undoLast)
                    .id(step.id)
                Divider()
            }
            header(reviewCount: review.count, hiddenByFilter: hiddenByFilter)
            Divider()
            if viewModel.isReviewingJerseysWithoutMatch { withoutMatchBanner }
            if review.isEmpty { emptyState(hiddenByFilter: hiddenByFilter) }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(groups) { group in
                            if group.items.count == 1, let item = group.items.first {
                                SportsReviewSidebarRow(
                                    item: item,
                                    siblingDetections: [],
                                    isActive: item.id == focusedID,
                                    hasKeyboard: keyboardFocused,
                                    isEditingNumber: editingNumberBinding(for: item.id),
                                    initialNumberEditText: editingNumberForID == item.id ? editingNumberInitialText : nil,
                                    isNamingPlayer: namingPlayerBinding(for: item.id),
                                    viewModel: viewModel,
                                    onOpenFullScreen: onOpenFullScreen,
                                    onActivate: { focusedID = item.id; keyboardFocused = true },
                                    onConfirm: { confirm(item) },
                                    onReject: { reject(item) },
                                    sameNumberCount: unlistedCounts[item.detection.number] ?? 0,
                                    onRejectSameNumber: { rejectSameNumber(item) },
                                    onAssign: { side in assign(side, to: item) },
                                    onSwitchTeam: { switchTeam(item) },
                                    onEndNumberEdit: restoreSidebarKeyboardFocus
                                )
                                .id(item.id)
                            } else {
                                SportsReviewPhotoGroupCard(
                                    group: group,
                                    focusedID: focusedID,
                                    hasKeyboard: keyboardFocused,
                                    editingNumberForID: $editingNumberForID,
                                    editingNumberInitialText: editingNumberInitialText,
                                    namingPlayerForID: $namingPlayerForID,
                                    viewModel: viewModel,
                                    onOpenFullScreen: onOpenFullScreen,
                                    onActivate: { id in focusedID = id; keyboardFocused = true },
                                    onConfirm: { confirm($0) },
                                    onReject: { reject($0) },
                                    unlistedCounts: unlistedCounts,
                                    onRejectSameNumber: { rejectSameNumber($0) },
                                    onAssign: { side, item in assign(side, to: item) },
                                    onSwitchTeam: { switchTeam($0) },
                                    onEndNumberEdit: restoreSidebarKeyboardFocus
                                )
                            }
                        }
                    }
                    .padding(8)
                }
                // Keeps the active card in view as the cards above it come and go.
                .onChange(of: FocusedPosition(id: focusedID, index: review.firstIndex { $0.id == focusedID })) { _, position in
                    guard let id = position.id else { return }
                    // Wait for the decided card to leave and the next one to grow into its large
                    // layout; scrolling against the old row heights overshoots.
                    DispatchQueue.main.async {
                        guard focusedID == id else { return }
                        withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(id, anchor: .center) }
                    }
                }
            }
            if !review.isEmpty { legend.opacity(keyboardFocused ? 1 : 0.45) }
        }
        .background(.background)
        // A click anywhere in the queue hands it the keyboard, not only one on a card.
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture().onEnded {
            followsTopAfterMatchSetup = false
            keyboardFocused = true
        })
        .focusable()
        .focusEffectDisabled()
        .focused($keyboardFocused)
        .onKeyPress { press in
            followsTopAfterMatchSetup = false
            return handleKey(press, items: displayedItems)
        }
    }

    @ViewBuilder
    private func emptyState(hiddenByFilter: Int) -> some View {
        if needsMatch {
            let count = viewModel.jerseyNumberCount
            VStack(spacing: 10) {
                Image(systemName: "tshirt").font(.title2).foregroundStyle(.secondary)
                Text("Set up the match to start reviewing").font(.callout.weight(.semibold))
                Text(Self.jerseyNumbersFoundText(count: count, isScanning: isScanning)
                     + String(localized: "Choose the teams, so the numbers can be matched to players.")
                     + (isScanning ? " " + String(localized: "You can do it while the scan runs.") : ""))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                let suggestions = teamSuggestions
                if !suggestions.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Suggested", comment: "Header above suggested matches in the jersey review queue")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(suggestions) { suggestion in
                            suggestionButton(suggestion)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                MatchTeamPickerRow(viewModel: viewModel, folderURL: folderURL,
                                   layout: .stacked, onOpenSetup: onOpenMatchSetup)
                Button("More Match Settings…", action: onSetUpMatch)
                    .buttonStyle(.link)
                    .font(.caption)
                    .help("Match Setup: team sheets, shirt colours and the 1–9 naming slots")
                if count > 0 {
                    Button("Continue Without Match", action: onContinueWithoutMatch)
                        .buttonStyle(.link)
                        .font(.caption)
                        .help("Review the numbers without choosing teams: correct or reject them, and name who wears each number. Every reading of a named number then suggests that name.")
                }
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(20)
            .frame(maxWidth: .infinity)
            .disabled(isApplyingSuggestion)
            .task(id: folderURL) {
                recentMatches = []
                await rosterStore.loadIfNeeded()
                guard let folderURL else { return }
                let found = await MatchTeamSuggestions.recentNeighbourMatches(around: folderURL)
                guard !Task.isCancelled else { return }
                recentMatches = found
            }
        } else if hiddenByFilter > 0 {
            Text(String(localized: "Nothing to review in the photos the browser's filters show.")
                 + " " + Self.numbersInOtherPhotosText(hiddenByFilter))
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(20)
                .frame(maxWidth: .infinity)
        } else if isScanning {
            Text("Numbers appear here while the photos are scanned.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(20)
                .frame(maxWidth: .infinity)
        }
    }

    /// Teams recognised in the folder and the matches of neighbouring folders.
    private var teamSuggestions: [MatchTeamSuggestions.Suggestion] {
        let groups = viewModel.faceData?.groups ?? []
        var personIDs = Set(groups.compactMap(\.knownPersonID))
        personIDs.formUnion(viewModel.knownPersonMatchByGroup.values.map(\.personID))
        personIDs.formUnion(viewModel.knownPersonSuggestions.map(\.personID))
        let names = (viewModel.faceData?.personShownSuggestionNames ?? [])
            + viewModel.knownPersonSuggestions.map(\.personName)
        return MatchTeamSuggestions.suggestions(
            library: rosterStore.allTeams(),
            folderPersonNames: names,
            folderKnownPersonIDs: personIDs,
            recentMatches: recentMatches
        )
    }

    private func suggestionButton(_ suggestion: MatchTeamSuggestions.Suggestion) -> some View {
        Button {
            applySuggestion(suggestion)
        } label: {
            HStack(spacing: 6) {
                TeamBadge(team: suggestion.home, height: 12)
                Text(suggestion.home.name).lineLimit(1).truncationMode(.middle)
                if let away = suggestion.away {
                    Text("vs", comment: "Between the two teams of a match").foregroundStyle(.secondary)
                    TeamBadge(team: away, height: 12)
                    Text(away.name).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 4)
                Text(Self.suggestionReasonText(suggestion.reason))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .font(.caption)
            .padding(.horizontal, 8).padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(String(localized: "Use this match for the folder"))
    }

    private static func suggestionReasonText(_ reason: MatchTeamSuggestions.Suggestion.Reason) -> String {
        switch reason {
        case .recognisedPlayers(let count):
            return count == 1
                ? String(localized: "1 player recognised", comment: "Why a match is suggested")
                : String(localized: "\(count) players recognised", comment: "Why a match is suggested")
        case .recentMatch(let folderName):
            return String(localized: "Used in “\(folderName)”", comment: "Why a match is suggested: it was set up for a neighbouring folder")
        }
    }

    /// Saves the suggested match the way the quick pick does, then resolves the numbers.
    private func applySuggestion(_ suggestion: MatchTeamSuggestions.Suggestion) {
        guard let folderURL, !isApplyingSuggestion else { return }
        isApplyingSuggestion = true
        Task {
            let saved = await viewModel.setMatchTeams(
                homeTeamID: suggestion.home.id, awayTeamID: suggestion.away?.id,
                swapsShirtColors: false, folderURL: folderURL
            )
            isApplyingSuggestion = false
            if saved { viewModel.runSportsResolution() }
        }
    }

    /// Reviewing without teams: what naming does here, and the way back to a proper match.
    private var withoutMatchBanner: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "tshirt").font(.caption).foregroundStyle(.secondary)
                Text(Self.withoutMatchText(namedCount: viewModel.folderPlayers.count))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button("Set Up Match…", action: onSetUpMatch)
                    .controlSize(.small)
                    .help("Choose the teams, so the numbers are matched to their team sheets")
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            Divider()
        }
    }

    private static func withoutMatchText(namedCount: Int) -> String {
        let base = String(localized: "No teams chosen. Name a number (P) and every reading of it suggests that name.")
        switch namedCount {
        case 0: return base
        case 1: return base + " " + String(localized: "1 number named in this folder.")
        default: return base + " " + String(localized: "\(namedCount) numbers named in this folder.")
        }
    }

    private static func numbersInOtherPhotosText(_ count: Int) -> String {
        count == 1
            ? String(localized: "1 number is in other photos.")
            : String(localized: "\(count) numbers are in other photos.")
    }

    /// "N jersey numbers found (so far). " with a trailing space, or empty when none were found.
    private static func jerseyNumbersFoundText(count: Int, isScanning: Bool) -> String {
        guard count > 0 else { return "" }
        let sentence: String
        if count == 1 {
            sentence = isScanning
                ? String(localized: "1 jersey number found so far.")
                : String(localized: "1 jersey number found.")
        } else {
            sentence = isScanning
                ? String(localized: "\(count) jersey numbers found so far.")
                : String(localized: "\(count) jersey numbers found.")
        }
        return sentence + " "
    }

    /// What to do next, in the header: choose teams, confirm numbers, or write the names. It
    /// only points at Write Names once something confirmed is waiting to be written.
    private func headerHint(reviewCount: Int) -> String {
        if needsMatch {
            return String(localized: "Choose the teams to match numbers to players", comment: "Jersey review queue header hint")
        }
        if reviewCount > 0 {
            return viewModel.matchRoster?.isReviewingWithoutTeams == true
                ? String(localized: "Confirm numbers, or name who wears them (P)", comment: "Jersey review queue header hint, reviewing without teams")
                : String(localized: "Confirm numbers to name their players", comment: "Jersey review queue header hint")
        }
        return viewModel.hasConfirmedPlayersToAppend
            ? String(localized: "Write Names puts confirmed names on photos")
            : String(localized: "Nothing confirmed to write yet", comment: "Jersey review queue header hint when Write Names has nothing to add")
    }

    private func header(reviewCount: Int, hiddenByFilter: Int) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "tray.full").font(.caption2).foregroundStyle(.secondary)
            Text("Review queue").font(.caption.weight(.semibold))
            Text(headerHint(reviewCount: reviewCount))
                .font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
            Spacer()
            if viewModel.reviewPhotoScope != nil {
                ReviewQueueFilterBadge(hiddenDescription: hiddenByFilter > 0
                                       ? Self.numbersInOtherPhotosText(hiddenByFilter)
                                       : nil)
            }
            if isScanning {
                ProgressView().controlSize(.mini)
                Text(viewModel.scanProgress)
                    .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                    .help("Still scanning. More numbers are added at the end.")
            }
            if reviewCount > 0 {
                Text("\(reviewCount)")
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(.tint, in: Capsule())
                    .foregroundStyle(.white)
            }
            ReviewQueueExpandButton(isExpanded: $isExpanded)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(.bar)
    }

    private var legend: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 8) {
                legendItem("↑↓", "move")
                legendItem("⏎", "confirm")
                legendItem("⌫", "reject")
                legendItem("E", "edit #")
                if viewModel.isReviewingJerseysWithoutMatch {
                    legendItem("P", "name")
                } else {
                    legendItem("H/A", "side")
                }
                legendItem("X", "expand")
                Spacer()
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
        }
    }

    /// Where confirming the number puts it: the player's group, the face's group that gets the
    /// player's name, or a new group or player. A number that can't be confirmed yet (no side or
    /// player) marks the group of the face it was read on.
    private func reviewTarget(for item: FaceRecognitionViewModel.SportsReviewItem?) -> FaceSelectionState.ReviewTarget? {
        guard let item else { return nil }
        let plan = item.canConfirm ? viewModel.jerseyGroupPlan(for: item.detection) : nil
        switch plan {
        case .existing(let groupID): return .group(groupID)
        case .moveFace(_, let groupID): return .group(groupID, note: String(localized: "+ this face", comment: "Review target note: the face will be added to this group"))
        case .nameGroup(let groupID, let name): return .group(groupID, note: "→ \(name)")
        case .newGroup(let faceID, let name): return .newGroup(name: name, faceID: faceID)
        case .newPlayer(let name): return .newPlayer(name: name)
        case nil:
            return item.detection.associatedFaceID
                .flatMap { viewModel.face(byID: $0)?.groupID }
                .map { .group($0) }
        }
    }

    /// Scrolls the face groups on the left to where confirming the focused number puts it.
    private func revealFocusedGroup() {
        let item = viewModel.sportsReviewItems.first { $0.id == focusedID }
        revealedID = focusedID
        switch reviewTarget(for: item) {
        case .group(let groupID, _): selectionState.revealGroup(groupID)
        case .newGroup: selectionState.revealGroup(FaceSelectionState.newGroupCardID)
        case .newPlayer, nil: break
        }
    }

    private func editingNumberBinding(for itemID: UUID) -> Binding<Bool> {
        Binding(
            get: { editingNumberForID == itemID },
            set: { isPresented in
                if isPresented {
                    focusedID = itemID
                    editingNumberForID = itemID
                } else if editingNumberForID == itemID {
                    editingNumberForID = nil
                    editingNumberInitialText = nil
                }
            }
        )
    }

    private func namingPlayerBinding(for itemID: UUID) -> Binding<Bool> {
        Binding(
            get: { namingPlayerForID == itemID },
            set: { isPresented in
                if isPresented {
                    focusedID = itemID
                    namingPlayerForID = itemID
                } else if namingPlayerForID == itemID {
                    namingPlayerForID = nil
                }
            }
        )
    }

    private func restoreSidebarKeyboardFocus() {
        editingNumberForID = nil
        editingNumberInitialText = nil
        namingPlayerForID = nil
        DispatchQueue.main.async {
            keyboardFocused = true
        }
    }

    private func legendItem(_ key: String, _ label: LocalizedStringKey) -> some View {
        HStack(spacing: 3) {
            KeyCap(key)
            Text(label).font(.system(size: 10)).foregroundStyle(.secondary)
        }
    }

    // MARK: Actions (each advances focus to the next still-pending card)

    private struct FocusedPosition: Equatable {
        let id: UUID?
        let index: Int?
    }

    private func nextFocus(after item: FaceRecognitionViewModel.SportsReviewItem,
                           in items: [FaceRecognitionViewModel.SportsReviewItem]) -> UUID? {
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return items.first?.id }
        if idx + 1 < items.count { return items[idx + 1].id }
        if idx - 1 >= 0 { return items[idx - 1].id }
        return nil
    }

    private func confirm(_ item: FaceRecognitionViewModel.SportsReviewItem) {
        let next = nextFocus(after: item, in: displayedItems)
        viewModel.confirmNumberClaim(item.detection.id)
        focusedID = next
        keyboardFocused = true
    }

    private func reject(_ item: FaceRecognitionViewModel.SportsReviewItem) {
        let next = nextFocus(after: item, in: displayedItems)
        viewModel.rejectNumberClaim(item.detection.id)
        focusedID = next
        keyboardFocused = true
    }

    /// Rejects this and every other unlisted reading of the same number.
    private func rejectSameNumber(_ item: FaceRecognitionViewModel.SportsReviewItem) {
        guard item.reason == .notOnTeamSheet else { return }
        let items = displayedItems
        let others = items.filter {
            $0.id == item.id || $0.reason != .notOnTeamSheet || $0.detection.number != item.detection.number
        }
        let next = nextFocus(after: item, in: others)
        viewModel.rejectUnlistedNumbers(item.detection.number)
        focusedID = next
        keyboardFocused = true
    }

    private func assign(_ side: TeamSide, to item: FaceRecognitionViewModel.SportsReviewItem) {
        let next = nextFocus(after: item, in: displayedItems)
        viewModel.assignSide(side, toNumberDetection: item.detection.id)
        focusedID = next
        keyboardFocused = true
    }

    /// Returns to the number that was put back, so it can be decided again.
    private func undoLast() {
        guard let id = viewModel.undoLastReviewStep() else { return }
        if viewModel.sportsReviewItems.contains(where: { $0.id == id }) { focusedID = id }
        keyboardFocused = true
    }

    /// Stays on the same card: the new name still needs a confirm.
    private func switchTeam(_ item: FaceRecognitionViewModel.SportsReviewItem) {
        viewModel.switchTeam(forNumberDetection: item.detection.id)
        focusedID = item.id
        keyboardFocused = true
    }

    private func rejectWithKeyboard(_ item: FaceRecognitionViewModel.SportsReviewItem, _ press: KeyPress) {
        if press.modifiers.contains(.shift), item.reason == .notOnTeamSheet {
            rejectSameNumber(item)
        } else {
            reject(item)
        }
    }

    private func handleKey(_ press: KeyPress,
                           items: [FaceRecognitionViewModel.SportsReviewItem]) -> KeyPress.Result {
        guard editingNumberForID == nil, namingPlayerForID == nil else { return .ignored }
        guard !items.isEmpty else { return .ignored }
        let idx = items.firstIndex { $0.id == focusedID } ?? 0
        let current = items[idx]

        switch press.key {
        case .upArrow:
            focusedID = items[max(0, idx - 1)].id; return .handled
        case .downArrow:
            focusedID = items[min(items.count - 1, idx + 1)].id; return .handled
        case .return:
            if current.canConfirm {
                confirm(current)
            } else if current.reason == .notOnTeamSheet, viewModel.isReviewingJerseysWithoutMatch {
                // Without teams, naming who wears the number is what the card is for.
                namingPlayerForID = current.id
            } else if current.reason == .notOnTeamSheet {
                editingNumberInitialText = nil
                editingNumberForID = current.id
            }
            return .handled
        // The Backspace key sends U+007F, while SwiftUI's `.delete` is U+0008.
        case .delete, .deleteForward, KeyEquivalent("\u{7F}"):
            rejectWithKeyboard(current, press); return .handled
        case .space:
            onOpenFullScreen?(current.detection.imageURL, current.detection.id); return .handled
        default:
            break
        }

        let lower = press.characters.lowercased()
        switch lower {
        case "k": focusedID = items[max(0, idx - 1)].id; return .handled
        case "j": focusedID = items[min(items.count - 1, idx + 1)].id; return .handled
        case "y": if current.canConfirm { confirm(current) }; return .handled
        case "n":
            rejectWithKeyboard(current, press); return .handled
        case "h": if current.reason == .ambiguousSide { assign(.home, to: current) }; return .handled
        case "a": if current.reason == .ambiguousSide { assign(.away, to: current) }; return .handled
        case "t": switchTeam(current); return .handled
        case "p":
            if current.reason == .notOnTeamSheet,
               viewModel.matchRoster?.isReady == true || viewModel.isReviewingJerseysWithoutMatch {
                namingPlayerForID = current.id
            }
            return .handled
        case "e", "c":
            editingNumberInitialText = nil
            editingNumberForID = current.id
            return .handled
        case "o": onOpenFullScreen?(current.detection.imageURL, current.detection.id); return .handled
        case "x": isExpanded.toggle(); return .handled
        default:
            if press.modifiers.isEmpty,
               lower.count == 1,
               let ch = lower.first,
               ch.isASCII, ch.isNumber {
                editingNumberInitialText = lower
                editingNumberForID = current.id
                return .handled
            }
            return .ignored
        }
    }
}

// MARK: - Last decision

/// The most recent decision, above the review queue: what was decided, and a way back.
private struct LastReviewStepBar: View {
    let step: FaceRecognitionViewModel.SportsReviewStep
    var onOpenFullScreen: ((URL, UUID?) -> Void)?
    var onUndo: () -> Void

    private var outcome: (text: String, symbol: String, tint: Color) {
        switch step.action {
        case .confirmed: (String(localized: "Confirmed"), "checkmark.circle.fill", .green)
        case .rejected: (String(localized: "Rejected"), "xmark.circle.fill", .red)
        case .pickedTeam: (String(localized: "Team picked"), "tshirt.fill", .secondary)
        case .switchedTeam: (String(localized: "Team switched"), "arrow.left.arrow.right", .secondary)
        case .corrected: (String(localized: "Number corrected"), "pencil", .secondary)
        }
    }

    var body: some View {
        if let detection = step.changes.first?.after {
            let outcome = outcome
            let name = detection.resolvedPlayerName.map { " \($0)" } ?? ""
            let count = step.changes.count > 1 ? " ×\(step.changes.count)" : ""
            HStack(spacing: 8) {
                Button { onOpenFullScreen?(detection.imageURL, detection.id) } label: {
                    NumberCropThumbnail(detection: detection, size: 32)
                }
                .buttonStyle(.plain)
                .help("Open \(detection.imageURL.lastPathComponent) in Full Screen")
                VStack(alignment: .leading, spacing: 1) {
                    Label(outcome.text, systemImage: outcome.symbol)
                        .font(.caption2)
                        .foregroundStyle(outcome.tint)
                    Text("#\(detection.number)\(name)\(count)")
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Button("Undo", action: onUndo)
                    .controlSize(.small)
                    .help("Undo this decision (⌘Z)")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
    }
}

// MARK: - Key cap

/// A tiny keyboard-key glyph, shown next to an action on the active review card so the shortcut
/// is discoverable in place rather than hidden in a help string.
struct KeyCap: View {
    let label: String
    let size: CGFloat
    /// Faded, for a shortcut that works once the list has keyboard focus.
    let dimmed: Bool
    /// Increased inside a prominent (accent-filled) button.
    @Environment(\.backgroundProminence) private var prominence

    init(_ label: String, size: CGFloat = 9, dimmed: Bool = false) {
        self.label = label
        self.size = size
        self.dimmed = dimmed
    }

    var body: some View {
        let prominent = prominence == .increased
        // Never `.opacity` on a prominent button: the faded layer is blended with the button's
        // vibrant label and parts of the glyph vanish. Fade the colours instead.
        if prominent {
            cap(prominent: true).foregroundStyle(Color.white.opacity(dimmed ? 0.55 : 1))
        } else {
            cap(prominent: false).opacity(dimmed ? 0.4 : 1)
        }
    }

    /// ⏎ as an SF Symbol image, never text: the ⏎ character draws past its own bounds, and
    /// `Text(Image(…))` next to a "Yes" label inside a Button lost part of the glyph (a SwiftUI
    /// text-rendering quirk that longer labels didn't trigger).
    @ViewBuilder private var glyph: some View {
        if label == "⏎" { Image(systemName: "return") } else { Text(label) }
    }

    private func cap(prominent: Bool) -> some View {
        let corner = max(3, size / 3)
        return glyph
            .font(.system(size: size, weight: .bold, design: .rounded))
            .padding(.horizontal, max(4, size * 0.45)).padding(.vertical, max(1, size * 0.12))
            // A plain fill, not a material: over a material the label is drawn vibrantly, and on a
            // prominent button that blending erased parts of the glyph.
            .background(prominent ? AnyShapeStyle(Color.white.opacity(dimmed ? 0.1 : 0.2)) : AnyShapeStyle(Color.primary.opacity(0.08)),
                        in: RoundedRectangle(cornerRadius: corner))
            .overlay(RoundedRectangle(cornerRadius: corner)
                .strokeBorder(prominent ? AnyShapeStyle(Color.white.opacity(dimmed ? 0.25 : 0.45)) : AnyShapeStyle(.secondary.opacity(0.4)),
                              lineWidth: 0.5))
            .compositingGroup()
            .fixedSize()
    }
}

// MARK: - Sports review photo group card

/// Visual container grouping multiple jersey detections from the same photo together so
/// photographers can immediately see every number detected in that frame.
private struct SportsReviewPhotoGroupCard: View {
    let group: FaceRecognitionViewModel.SportsReviewPhotoGroup
    let focusedID: UUID?
    let hasKeyboard: Bool
    @Binding var editingNumberForID: UUID?
    let editingNumberInitialText: String?
    @Binding var namingPlayerForID: UUID?
    @Bindable var viewModel: FaceRecognitionViewModel
    var onOpenFullScreen: ((URL, UUID?) -> Void)?
    var onActivate: (UUID) -> Void
    var onConfirm: (FaceRecognitionViewModel.SportsReviewItem) -> Void
    var onReject: (FaceRecognitionViewModel.SportsReviewItem) -> Void
    let unlistedCounts: [Int: Int]
    var onRejectSameNumber: (FaceRecognitionViewModel.SportsReviewItem) -> Void
    var onAssign: (TeamSide, FaceRecognitionViewModel.SportsReviewItem) -> Void
    var onSwitchTeam: (FaceRecognitionViewModel.SportsReviewItem) -> Void
    var onEndNumberEdit: () -> Void

    var body: some View {
        let allDetections = group.items.map(\.detection)
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Button {
                    onOpenFullScreen?(group.imageURL, nil)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "photo")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text(group.imageURL.lastPathComponent)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .buttonStyle(.plain)
                .help("Open \(group.imageURL.lastPathComponent) in Full Screen")

                Spacer(minLength: 4)

                Text("\(group.items.count) numbers")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(.quaternary, in: Capsule())
            }
            .padding(.horizontal, 4)
            .padding(.top, 2)

            ForEach(group.items) { item in
                let siblings = allDetections.filter { $0.id != item.detection.id }
                SportsReviewSidebarRow(
                    item: item,
                    siblingDetections: siblings,
                    isActive: item.id == focusedID,
                    hasKeyboard: hasKeyboard,
                    isEditingNumber: Binding(
                        get: { editingNumberForID == item.id },
                        set: { isPresented in
                            if isPresented {
                                onActivate(item.id)
                                editingNumberForID = item.id
                            } else if editingNumberForID == item.id {
                                onEndNumberEdit()
                            }
                        }
                    ),
                    initialNumberEditText: editingNumberForID == item.id ? editingNumberInitialText : nil,
                    isNamingPlayer: Binding(
                        get: { namingPlayerForID == item.id },
                        set: { isPresented in
                            if isPresented {
                                onActivate(item.id)
                                namingPlayerForID = item.id
                            } else if namingPlayerForID == item.id {
                                onEndNumberEdit()
                            }
                        }
                    ),
                    viewModel: viewModel,
                    onOpenFullScreen: onOpenFullScreen,
                    onActivate: { onActivate(item.id) },
                    onConfirm: { onConfirm(item) },
                    onReject: { onReject(item) },
                    sameNumberCount: unlistedCounts[item.detection.number] ?? 0,
                    onRejectSameNumber: { onRejectSameNumber(item) },
                    onAssign: { side in onAssign(side, item) },
                    onSwitchTeam: { onSwitchTeam(item) },
                    onEndNumberEdit: onEndNumberEdit
                )
                .id(item.id)
            }
        }
        .padding(6)
        .background(.quaternary.opacity(0.22), in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 1)
        }
    }
}

// MARK: - Sports review sidebar row

/// One claim awaiting confirmation in the side bar: the number crop, the player it would name, and
/// why it isn't auto-confirmed. The active row is accent-highlighted and shows its key hints next
/// to each action. Confirm writes the name on Apply; reject removes it; drag binds it to a person.
/// Subtle "double-check this" marker for a jersey number the text recognition was unsure about.
private struct UncertainReadingMark: View {
    var body: some View {
        Image(systemName: "questionmark.circle.fill")
            .symbolRenderingMode(.palette)
            .foregroundStyle(.white, .orange)
            .font(.system(size: 12))
            .opacity(0.9)
            .accessibilityLabel("Uncertain reading")
    }
}

private struct SportsReviewSidebarRow: View {
    let item: FaceRecognitionViewModel.SportsReviewItem
    var siblingDetections: [NumberDetection] = []
    let isActive: Bool
    /// Whether key presses reach the queue. The active card is dimmed while they go to the faces.
    let hasKeyboard: Bool
    @Binding var isEditingNumber: Bool
    var initialNumberEditText: String? = nil
    var isNamingPlayer: Binding<Bool> = .constant(false)
    @Bindable var viewModel: FaceRecognitionViewModel
    var onOpenFullScreen: ((URL, UUID?) -> Void)?
    var onActivate: () -> Void
    var onConfirm: () -> Void
    var onReject: () -> Void
    /// Unlisted readings of this same number, including this one.
    var sameNumberCount = 0
    var onRejectSameNumber: () -> Void = {}
    var onAssign: (TeamSide) -> Void
    var onSwitchTeam: () -> Void
    var onEndNumberEdit: () -> Void = {}
    @State private var hovering = false
    @AppStorage(reviewQueueExpandedKey) private var isExpanded = false
    @AppStorage("reviewQueueExpandedWidth") private var expandedWidth: Double = 760

    private var reasonText: String {
        item.detection.isUncertainReading && item.reason != .notOnTeamSheet ? String(localized: "Hard to read — check the number.") + " " + claimText : claimText
    }

    /// The active card of the expanded queue is read from further away: a big number badge and
    /// large buttons with large key hints.
    private var isLarge: Bool { isActive && isExpanded }
    private var keyCapSize: CGFloat { isLarge ? 13 : 9 }

    private var titleText: String {
        item.reason == .notOnTeamSheet
            ? "#\(item.detection.number)"
            : "#\(item.detection.number) → \(item.detection.resolvedPlayerName ?? "?")"
    }

    private var claimText: String {
        switch item.reason {
        case .numberOnly: String(localized: "number only — no face. Could be a supporter.")
        case .unconfirmedFace: String(localized: "face not yet identified — verify the number.")
        case .ambiguousSide: String(localized: "on both teams — pick a side.")
        case .notOnTeamSheet:
            viewModel.isReviewingJerseysWithoutMatch
                ? String(localized: "not named yet. Name who wears it (P), or correct the number if it was misread.")
                : String(localized: "nobody on the team sheet has this number. Correct it if it was misread.")
        }
    }

    var body: some View {
        Group {
            if isActive && isExpanded {
                // Expanded queue: the zoomed number and the whole frame side by side.
                HStack(alignment: .top, spacing: 12) {
                    cardContent.frame(width: 300)
                    NumberContextPreview(
                        detection: item.detection,
                        otherDetections: siblingDetections,
                        maxWidth: max(240, expandedWidth - 380),
                        maxHeight: 440
                    )
                    .frame(maxWidth: .infinity)
                    .reviewCardClick(activate: onActivate) { onOpenFullScreen?(item.detection.imageURL, item.detection.id) }
                    .help("Double-click to open the photo")
                }
            } else {
                cardContent
            }
        }
        .padding(8)
        .background(
            isActive ? AnyShapeStyle(Color.accentColor.opacity(hasKeyboard || isEditingNumber ? 0.15 : 0.05)) : AnyShapeStyle(.quaternary.opacity(0.4)),
            in: RoundedRectangle(cornerRadius: 8)
        )
        .overlay {
            if isActive {
                RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor.opacity(hasKeyboard || isEditingNumber ? 1 : 0.35), lineWidth: 1.5)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { onActivate() }
        .onDrag { NSItemProvider(object: NSString(string: "number:\(item.detection.id.uuidString)")) }
        .help("Click to make active, then use the keyboard — or drag onto a person to assign this number")
    }

    /// In the expanded queue the whole frame sits beside the card, so hovering adds nothing.
    private var hoverPreview: Binding<Bool> { isExpanded ? .constant(false) : $hovering }

    /// Expanded queue: the number as a big badge, with the player it would name below it.
    private var largeTitle: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("#\(item.detection.number)")
                .font(.system(size: 34, weight: .bold, design: .rounded).monospacedDigit())
                .padding(.horizontal, 12)
                .padding(.vertical, 2)
                .background(Color.accentColor.opacity(0.18), in: RoundedRectangle(cornerRadius: 10))
                .overlay {
                    RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor.opacity(0.55), lineWidth: 1)
                }
                .accessibilityLabel("Number \(item.detection.number)")
            if item.reason != .notOnTeamSheet {
                Text(item.detection.resolvedPlayerName ?? "?")
                    .font(.title2.weight(.semibold))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(reasonText)
                .font(.callout)
                .foregroundStyle(item.reason == .numberOnly ? .orange : .secondary)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var cardContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            if isActive {
                ActiveNumberContextImage(detection: item.detection)
                    .overlay(alignment: .bottomTrailing) {
                        if item.detection.isUncertainReading {
                            UncertainReadingMark().padding(5)
                        }
                    }
                    .reviewCardClick(activate: onActivate) {
                        onOpenFullScreen?(item.detection.imageURL, item.detection.id)
                    }
                    .onHover { hovering = $0 }
                    .popover(isPresented: hoverPreview, arrowEdge: .leading) {
                        NumberContextPreview(
                            detection: item.detection,
                            otherDetections: siblingDetections
                        ).padding(8)
                    }
                    .help("Detected number with surrounding context — hover for full frame, double-click to open the photo")

                if isLarge {
                    largeTitle
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(titleText)
                            .font(.callout.weight(.semibold))
                            .lineLimit(1)
                        Text(reasonText)
                            .font(.caption2)
                            .foregroundStyle(item.reason == .numberOnly ? .orange : .secondary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else {
                HStack(alignment: .top, spacing: 8) {
                    NumberCropThumbnail(detection: item.detection, size: 48)
                        .overlay(alignment: .bottomTrailing) {
                            if item.detection.isUncertainReading {
                                UncertainReadingMark().padding(2)
                            }
                        }
                        .reviewCardClick(activate: onActivate) {
                            onOpenFullScreen?(item.detection.imageURL, item.detection.id)
                        }
                        .onHover { hovering = $0 }
                        .popover(isPresented: hoverPreview, arrowEdge: .leading) {
                            NumberContextPreview(
                                detection: item.detection,
                                otherDetections: siblingDetections
                            ).padding(8)
                        }
                        .help("Detected number in context — hover to preview, double-click to open the photo")

                    VStack(alignment: .leading, spacing: 2) {
                        Text(titleText)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                        Text(reasonText)
                            .font(.caption2)
                            .foregroundStyle(item.reason == .numberOnly ? .orange : .secondary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
            }

            let otherTeam = item.reason == .ambiguousSide ? nil : viewModel.otherTeamMatch(for: item.detection)
            if isActive, item.reason != .ambiguousSide, let teams = viewModel.claimTeams(for: item.detection) {
                teamRow(current: teams.current, otherTeam: teams.other, otherPlayer: otherTeam)
            }
            // Someone the team sheet is missing: name them, and every reading of the number follows.
            if isActive, item.reason == .notOnTeamSheet, viewModel.isReviewingJerseysWithoutMatch {
                PlayerNamingButton(
                    number: item.detection.number,
                    teams: [],
                    initialSide: .home,
                    keyHint: "⏎",
                    hasKeyboard: hasKeyboard,
                    isLarge: isLarge,
                    isPresented: isNamingPlayer,
                    onDismiss: onEndNumberEdit
                ) { name, _ in
                    Task { await viewModel.addFolderPlayer(name: name, number: item.detection.number) }
                }
            } else if isActive, item.reason == .notOnTeamSheet, let match = viewModel.matchRoster, match.isReady {
                PlayerNamingButton(
                    number: item.detection.number,
                    teams: [TeamSide.home, .away].compactMap { side in match.team(for: side).map { (side, $0) } },
                    initialSide: viewModel.teamSheetSideForNewPlayer(item.detection),
                    keyHint: "P",
                    hasKeyboard: hasKeyboard,
                    isLarge: isLarge,
                    isPresented: isNamingPlayer,
                    onDismiss: onEndNumberEdit
                ) { name, side in
                    Task { await viewModel.addPlayerToTeamSheet(name: name, number: item.detection.number, side: side) }
                }
            }

            HStack(spacing: 6) {
                if item.reason == .ambiguousSide {
                    actionButton(title: "Home", systemImage: nil, key: "H", prominent: false) { onAssign(.home) }
                    actionButton(title: "Away", systemImage: nil, key: "A", prominent: false) { onAssign(.away) }
                } else if item.reason == .notOnTeamSheet {
                    actionButton(title: "Reject", systemImage: "xmark", key: "⌫", prominent: false, action: onReject)
                        .help("Not a player's number. It won't come back. (Backspace or N)")
                    if isActive, sameNumberCount > 1 {
                        // The expanded queue's large buttons don't fit the full title beside the others.
                        ViewThatFits(in: .horizontal) {
                            actionButton(title: "All \(sameNumberCount) × #\(item.detection.number)", systemImage: nil,
                                         key: "⇧⌫", prominent: false, action: onRejectSameNumber)
                            actionButton(title: "All \(sameNumberCount)", systemImage: nil,
                                         key: "⇧⌫", prominent: false, action: onRejectSameNumber)
                        }
                        .layoutPriority(1)
                            .help("Reject every #\(item.detection.number) that nobody on the team sheet wears (Shift-Backspace or Shift-N)")
                            .accessibilityLabel("Reject all \(sameNumberCount) readings of number \(item.detection.number)")
                    }
                } else {
                    actionButton(title: "Confirm", systemImage: "checkmark", key: "⏎", prominent: true, action: onConfirm)
                    actionButton(title: nil, systemImage: "xmark", key: "⌫", prominent: false, action: onReject)
                        .accessibilityLabel("Reject jersey match")
                        .help("Reject this jersey number match (Backspace or N)")
                    if !isActive, let otherTeam {
                        Button(action: onSwitchTeam) {
                            Image(systemName: "arrow.left.arrow.right")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Switch to #\(item.detection.number) \(otherTeam.playerName) (\(otherTeam.teamName))")
                        .accessibilityLabel("Switch team to \(otherTeam.teamName), \(otherTeam.playerName)")
                    }
                }
                Spacer(minLength: 0)
                NumberCorrectionButton(
                    current: item.detection.number,
                    keyHint: isActive
                        ? (item.reason == .notOnTeamSheet && !viewModel.isReviewingJerseysWithoutMatch ? "⏎" : "E")
                        : nil,
                    isLarge: isLarge,
                    externalPresented: $isEditingNumber,
                    initialText: initialNumberEditText,
                    onDismiss: onEndNumberEdit
                ) { newNumber in
                    viewModel.correctNumber(item.detection.id, to: newNumber)
                }
            }
        }
    }

    /// The team the number is read for, in its kit colour, and the switch to the other team's
    /// player with the same number (T). Without such a player there is nobody to switch to, and
    /// the row says so.
    @ViewBuilder
    private func teamRow(current: Team, otherTeam: Team?,
                         otherPlayer: FaceRecognitionViewModel.RosterNumberMatch?) -> some View {
        let font: Font = isLarge ? .body : .caption
        let currentLabel = HStack(spacing: isLarge ? 6 : 4) {
            if let emblem = current.emblem {
                TeamEmblemView(emblem: emblem, height: isLarge ? 12 : 9)
            } else {
                Circle()
                    .fill(Color(red: current.primaryColor.r, green: current.primaryColor.g, blue: current.primaryColor.b))
                    .overlay { Circle().strokeBorder(Color.primary.opacity(0.3), lineWidth: 0.5) }
                    .frame(width: isLarge ? 12 : 9, height: isLarge ? 12 : 9)
            }
            Text(current.name).font(font.weight(.medium)).lineLimit(1)
        }
        if let otherPlayer {
            Button(action: onSwitchTeam) {
                HStack(spacing: isLarge ? 6 : 4) {
                    currentLabel
                    Image(systemName: "arrow.left.arrow.right").font(font).foregroundStyle(.secondary)
                    Text("\(otherPlayer.teamName): \(otherPlayer.playerName)")
                        .font(font)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    KeyCap("T", size: keyCapSize, dimmed: !hasKeyboard)
                }
            }
            .buttonStyle(.bordered)
            .controlSize(isLarge ? .large : .small)
            .help("Right number, wrong team? Switch to #\(item.detection.number) \(otherPlayer.playerName) (\(otherPlayer.teamName)) (T)")
            .accessibilityLabel("Team \(current.name). Switch to \(otherPlayer.teamName), \(otherPlayer.playerName)")
        } else {
            HStack(spacing: isLarge ? 8 : 6) {
                currentLabel
                if let otherTeam {
                    Text("\(otherTeam.name) has no #\(item.detection.number)")
                        .font(isLarge ? .callout : .caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .help(otherTeam.map {
                String(localized: "Read as \(current.name)'s #\(item.detection.number). Nobody on \($0.name)'s team sheet wears that number, so there is no one to switch to.")
            } ?? String(localized: "Read as \(current.name)'s #\(item.detection.number)."))
            .accessibilityElement(children: .combine)
        }
    }

    @ViewBuilder
    private func actionButton(title: LocalizedStringKey?, systemImage: String?, key: String,
                              prominent: Bool, action: @escaping () -> Void) -> some View {
        let button = Button(action: action) {
            HStack(spacing: isLarge ? 6 : 4) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(isLarge ? .body.weight(.semibold) : nil)
                }
                if let title { Text(title).font(isLarge ? .body : .caption) }
                if isActive { KeyCap(key, size: keyCapSize, dimmed: !hasKeyboard) }
            }
        }
        .controlSize(isLarge ? .large : .small)
        // Truncation would hide the key hint first.
        .fixedSize()

        if prominent {
            button.buttonStyle(.borderedProminent)
        } else {
            button.buttonStyle(.bordered)
        }
    }
}

// MARK: - Name from team sheet

/// Identifiable wrapper so a group id can drive a `.sheet(item:)`.
private struct NamedGroupTarget: Identifiable { let id: UUID }

/// Sports lens: name a face group from the team sheets. Both sheets are shown in full so a name can
/// be clicked; typing a number (or part of a name) highlights the match and Return assigns it.
private struct NameFromTeamSheetView: View {
    @Bindable var viewModel: FaceRecognitionViewModel
    let groupID: UUID
    @Environment(\.dismiss) private var dismiss

    private let sheet: TeamSheet?
    private let initialText: String
    @State private var text: String
    /// Which of the matches Return assigns; ↑↓ moves it.
    @State private var matchIndex = 0

    init(viewModel: FaceRecognitionViewModel, groupID: UUID) {
        self.viewModel = viewModel
        self.groupID = groupID
        sheet = viewModel.teamSheet()
        initialText = viewModel.groupNumber(groupID).map(String.init) ?? ""
        _text = State(initialValue: initialText)
    }

    private var columns: [TeamSheet.Column] { sheet?.columns ?? [] }
    private var matches: [TeamSheet.Entry] { sheet?.matches(text) ?? [] }
    private var isSearching: Bool { !text.trimmingCharacters(in: .whitespaces).isEmpty }
    private var target: TeamSheet.Entry? {
        let matches = matches
        return matches.isEmpty ? nil : matches[min(matchIndex, matches.count - 1)]
    }

    private var hint: String {
        if !isSearching { return String(localized: "Click a name, or type a number and press Return.") }
        guard let target else { return String(localized: "Nobody on the team sheet matches.") }
        return matches.count > 1
            ? String(localized: "\(matches.count) matches — ↑↓ to choose, Return to assign.")
            : String(localized: "Return assigns \(target.name).")
    }

    private func assign(_ entry: TeamSheet.Entry) {
        if let player = entry.player {
            viewModel.nameGroup(groupID, from: player)
        } else {
            viewModel.nameGroup(groupID, name: entry.name)
        }
        dismiss()
    }

    var body: some View {
        let matchIDs = Set(matches.map(\.id))
        let targetID = target?.id
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                NumberEntryField(
                    initialText: initialText,
                    selectsAll: true,
                    placeholder: String(localized: "Number or name"),
                    text: $text,
                    onSubmit: { if let target { assign(target) } },
                    onCancel: { dismiss() },
                    onMove: { step in
                        guard !matches.isEmpty else { return }
                        matchIndex = (min(matchIndex, matches.count - 1) + step + matches.count) % matches.count
                    }
                )
                .frame(width: 160)
                Text(hint)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding()
            .onChange(of: text) { matchIndex = 0 }

            Divider()
            HStack(alignment: .top, spacing: 0) {
                ForEach(columns) { column in
                    if column.id != columns.first?.id { Divider() }
                    teamColumn(column, matchIDs: matchIDs, targetID: targetID)
                }
            }
            .frame(maxHeight: .infinity)

            Divider()
            HStack {
                Button("Cancel") { dismiss() }
                Spacer()
                Button("Assign Name") { if let target { assign(target) } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(target == nil)
            }
            .padding()
        }
        .frame(width: columns.count > 1 ? 640 : 420, height: 620)
    }

    private func teamColumn(_ column: TeamSheet.Column, matchIDs: Set<String>, targetID: String?) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(column.teamName)
                .font(.headline)
                .lineLimit(2)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 1) {
                        if column.entries.isEmpty {
                            Text("No players on this team sheet.").foregroundStyle(.secondary).padding()
                        }
                        ForEach(column.entries) { entry in
                            TeamSheetEntryRow(
                                entry: entry,
                                isTarget: entry.id == targetID,
                                isDimmed: isSearching && !matchIDs.contains(entry.id)
                            ) { assign(entry) }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
                }
                .onChange(of: targetID, initial: true) {
                    if let targetID, column.entries.contains(where: { $0.id == targetID }) {
                        proxy.scrollTo(targetID)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct TeamSheetEntryRow: View {
    let entry: TeamSheet.Entry
    let isTarget: Bool
    let isDimmed: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(entry.player.map { "\($0.number)" } ?? "")
                    .font(.body.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 26, alignment: .trailing)
                Text(entry.name).lineLimit(1)
                Spacer(minLength: 4)
                if let role = entry.role {
                    Text(role).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(
                isTarget ? Color.accentColor.opacity(0.35) : Color.primary.opacity(hovering ? 0.08 : 0),
                in: RoundedRectangle(cornerRadius: 5)
            )
            .contentShape(Rectangle())
            .opacity(isDimmed && !hovering ? 0.4 : 1)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Name this person \(entry.name)")
    }
}

// MARK: - Number context preview

/// On-screen size of the box drawn around a detected number. Text recognition returns a box that
/// hugs or clips the digits, so leave room for the outline and a margin to keep them readable.
private func numberMarkerSize(width: CGFloat, height: CGFloat) -> CGSize {
    let margin = 5 + 0.12 * height
    return CGSize(width: width + 2 * margin, height: height + 2 * margin)
}

private extension View {
    func frame(size: CGSize) -> some View { frame(width: size.width, height: size.height) }
}

/// The whole (downsampled) image with a box drawn around the detected number, so the number can
/// be judged in context — which player, where on the pitch — not just as an isolated crop.
private struct NumberContextPreview: View {
    let detection: NumberDetection
    var otherDetections: [NumberDetection] = []
    var maxWidth: CGFloat = 460
    var maxHeight: CGFloat = 380
    @State private var image: NSImage?
    @State private var pixelSize: CGSize = .zero

    private var fitted: CGSize {
        guard pixelSize.width > 0, pixelSize.height > 0 else { return CGSize(width: maxWidth, height: maxWidth * 0.66) }
        let aspect = pixelSize.width / pixelSize.height
        var w = maxWidth, h = maxWidth / aspect
        if h > maxHeight { h = maxHeight; w = maxHeight * aspect }
        return CGSize(width: w, height: h)
    }

    var body: some View {
        Group {
            if let image {
                let size = fitted
                let box = detection.boundingBox
                Image(nsImage: image)
                    .resizable()
                    .frame(width: size.width, height: size.height)
                    .overlay {
                        // Show sibling detections in the same frame subtly so the user can see
                        // every number auto-detect caught, while the active detection stays yellow.
                        ForEach(otherDetections) { sibling in
                            let sBox = sibling.boundingBox
                            ZStack(alignment: .topLeading) {
                                Rectangle().strokeBorder(Color.black.opacity(0.55), lineWidth: 3)
                                Rectangle().strokeBorder(Color.white.opacity(0.75), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                            }
                            .frame(size: numberMarkerSize(width: sBox.width * size.width,
                                                          height: sBox.height * size.height))
                            .overlay(alignment: .topLeading) {
                                // Sized to its text, not to the box, so a small box can't wrap "#31".
                                Text("#\(sibling.number)")
                                    .font(.system(size: 9, weight: .semibold, design: .rounded))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 1)
                                    .background(.black.opacity(0.65), in: Capsule())
                                    .fixedSize()
                                    .offset(y: -16)
                            }
                            .position(x: sBox.midX * size.width,
                                      y: (1 - sBox.midY) * size.height)
                        }

                        // Vision box is normalised, origin bottom-left → flip y for SwiftUI.
                        // Double stroke (dark under, yellow over) so the box reads on any background.
                        ZStack {
                            Rectangle().strokeBorder(Color.black.opacity(0.7), lineWidth: 4)
                            Rectangle().strokeBorder(Color.yellow, lineWidth: 2)
                        }
                        .frame(size: numberMarkerSize(width: box.width * size.width,
                                                      height: box.height * size.height))
                        .position(x: box.midX * size.width,
                                  y: (1 - box.midY) * size.height)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            } else {
                ProgressView()
                    .frame(width: maxWidth, height: maxWidth * 0.66)
            }
        }
        .task(id: detection.id) {
            if let cg = await NumberCropCache.shared.preview(imageURL: detection.imageURL) {
                pixelSize = CGSize(width: cg.width, height: cg.height)
                image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }
        }
    }
}

// MARK: - Number correction

/// Pencil button → popover to fix a misread number (OCR read "1" but the shirt shows "21").
/// Commits 0–99; the caller re-resolves the corrected number against the roster.
private struct NumberCorrectionButton: View {
    let current: Int
    var keyHint: String? = nil
    var isLarge = false
    var externalPresented: Binding<Bool>? = nil
    var initialText: String? = nil
    var onDismiss: (() -> Void)? = nil
    let onSet: (Int) -> Void
    @State private var localEditing = false
    @State private var text = ""
    /// The field itself. Return and Set read what it shows: `text` is only a mirror, and SwiftUI
    /// can re-run the popover's `onAppear` (resetting the mirror to the old number) while it's open.
    @State private var field = NumberEntryField.Reference()

    private var isPresentedBinding: Binding<Bool> {
        externalPresented ?? $localEditing
    }

    private static func parse(_ string: String) -> Int? {
        guard let n = Int(string.trimmingCharacters(in: .whitespaces)), (0...99).contains(n) else { return nil }
        return n
    }

    private var parsed: Int? { Self.parse(field.view?.stringValue ?? text) }

    private func commit() {
        if let n = parsed { onSet(n) }
        closePopover()
    }

    private func closePopover() {
        isPresentedBinding.wrappedValue = false
        onDismiss?()
    }

    var body: some View {
        Button {
            text = "\(current)"
            isPresentedBinding.wrappedValue = true
        } label: {
            HStack(spacing: isLarge ? 6 : 4) {
                Image(systemName: "pencil")
                    .font(isLarge ? .body.weight(.semibold) : nil)
                if let keyHint {
                    KeyCap(keyHint, size: isLarge ? 13 : 9)
                }
            }
        }
        .controlSize(isLarge ? .large : .small)
        .help(keyHint != nil ? "Correct the number (E, C, or type a digit)" : "Correct the number")
        .accessibilityLabel("Correct the number")
        .popover(isPresented: isPresentedBinding, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: isLarge ? 12 : 8) {
                Text("Correct number")
                    .font(isLarge ? .title3.weight(.semibold) : .caption.weight(.medium))
                HStack(spacing: isLarge ? 10 : 6) {
                    NumberEntryField(
                        initialText: initialText ?? "\(current)",
                        selectsAll: initialText == nil,
                        fontSize: isLarge ? 28 : nil,
                        reference: field,
                        text: $text,
                        onSubmit: commit,
                        onCancel: closePopover
                    )
                    .frame(width: isLarge ? 96 : 56)
                    Button("Set", action: commit)
                        .keyboardShortcut(.defaultAction)
                        .controlSize(isLarge ? .large : .regular)
                        .disabled(Self.parse(text) == nil)
                }
                if isLarge {
                    HStack(spacing: 6) {
                        KeyCap("⏎", size: 11)
                        Text("set").font(.caption).foregroundStyle(.secondary)
                        KeyCap("esc", size: 11)
                        Text("cancel").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(isLarge ? 18 : 12)
            .onAppear {
                // Only seeds the mirror; once the field exists its own text wins.
                if field.view == nil { text = initialText ?? "\(current)" }
            }
            .onDisappear {
                onDismiss?()
            }
        }
    }
}

/// "Name player…" for a number nobody on the team sheets wears → popover to add who it is to a
/// team sheet, on the team the number was read for unless another is picked.
private struct PlayerNamingButton: View {
    let number: Int
    let teams: [(side: TeamSide, team: Team)]
    let initialSide: TeamSide
    var keyHint: String? = nil
    var hasKeyboard = true
    var isLarge = false
    @Binding var isPresented: Bool
    var onDismiss: (() -> Void)? = nil
    let onAdd: (String, TeamSide) -> Void
    @State private var text = ""
    @State private var side: TeamSide?
    @State private var field = NumberEntryField.Reference()

    private var chosenSide: TeamSide {
        let side = side ?? initialSide
        return teams.contains { $0.side == side } ? side : (teams.first?.side ?? .home)
    }

    private var name: String {
        (field.view?.stringValue ?? text).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func commit() {
        guard !name.isEmpty else { return }
        onAdd(name, chosenSide)
        close()
    }

    private func close() {
        isPresented = false
        onDismiss?()
    }

    var body: some View {
        Button {
            isPresented = true
        } label: {
            HStack(spacing: isLarge ? 6 : 4) {
                Image(systemName: "person.badge.plus")
                    .font(isLarge ? .body.weight(.semibold) : nil)
                Text("Name player…").font(isLarge ? .body : .caption)
                if let keyHint { KeyCap(keyHint, size: isLarge ? 13 : 9, dimmed: !hasKeyboard) }
            }
        }
        .buttonStyle(.bordered)
        .controlSize(isLarge ? .large : .small)
        .fixedSize()
        .help(teams.isEmpty
              ? String(localized: "Name who wears #\(number) in this folder\(keyHint.map { " (\($0))" } ?? "")")
              : String(localized: "Add who wears #\(number) to the team sheet\(keyHint.map { " (\($0))" } ?? "")"))
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: isLarge ? 12 : 8) {
                Text(teams.isEmpty ? String(localized: "Who wears #\(number)?") : String(localized: "Add #\(number) to the team sheet"))
                    .font(isLarge ? .title3.weight(.semibold) : .caption.weight(.medium))
                if teams.count > 1 {
                    Picker("Team", selection: Binding(get: { chosenSide }, set: { side = $0 })) {
                        ForEach(teams, id: \.side) { entry in
                            Text(entry.team.name).tag(entry.side)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
                HStack(spacing: isLarge ? 10 : 6) {
                    NumberEntryField(
                        initialText: "",
                        selectsAll: true,
                        placeholder: String(localized: "Player name"),
                        fontSize: nil,
                        reference: field,
                        text: $text,
                        onSubmit: commit,
                        onCancel: close
                    )
                    .frame(width: isLarge ? 240 : 180)
                    Button("Add", action: commit)
                        .keyboardShortcut(.defaultAction)
                        .controlSize(isLarge ? .large : .regular)
                        .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if teams.isEmpty {
                    Text("Every #\(number) in this folder then suggests this name, still for you to confirm.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: isLarge ? 320 : 240, alignment: .leading)
                } else if let team = teams.first(where: { $0.side == chosenSide })?.team {
                    Text("Every #\(number) read for \(team.name) then names this player, still for you to confirm.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: isLarge ? 320 : 240, alignment: .leading)
                }
            }
            .padding(isLarge ? 18 : 12)
            .onAppear { side = nil }
            .onDisappear { onDismiss?() }
        }
    }
}

/// Number field that is ready to type in as soon as its popover opens: the current number is
/// selected (typing replaces it), or, when opened by typing a digit, the caret follows that digit.
/// SwiftUI's focus state sets the text and the focus in no fixed order, which lost the selection.
private struct NumberEntryField: NSViewRepresentable {
    let initialText: String
    let selectsAll: Bool
    var placeholder = "0–99"
    /// Larger digits for the expanded review queue; nil keeps the system size.
    var fontSize: CGFloat? = nil
    var reference: Reference? = nil
    @Binding var text: String
    let onSubmit: () -> Void
    let onCancel: () -> Void
    /// ↑ (-1) and ↓ (+1), when the caller has something to step through.
    var onMove: ((Int) -> Void)? = nil

    /// Lets the owner read the field's live text.
    final class Reference {
        weak var view: NSTextField?
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> Field {
        let field = Field()
        reference?.view = field
        if let fontSize {
            field.font = .monospacedDigitSystemFont(ofSize: fontSize, weight: .semibold)
            field.alignment = .center
        }
        field.stringValue = initialText
        field.initialText = initialText
        field.selectsAll = selectsAll
        field.placeholderString = placeholder
        field.bezelStyle = .roundedBezel
        field.delegate = context.coordinator
        field.setAccessibilityLabel(placeholder)
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        context.coordinator.parent = self
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: NumberEntryField
        init(_ parent: NumberEntryField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)): parent.onSubmit(); return true
            case #selector(NSResponder.cancelOperation(_:)): parent.onCancel(); return true
            case #selector(NSResponder.moveUp(_:)):
                guard let onMove = parent.onMove else { return false }
                onMove(-1); return true
            case #selector(NSResponder.moveDown(_:)):
                guard let onMove = parent.onMove else { return false }
                onMove(1); return true
            default: return false
            }
        }
    }

    final class Field: NSTextField {
        var initialText = ""
        var selectsAll = true

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
            guard let window else { return }
            // The popover may take key status, and reset the selection, after the field is added.
            NotificationCenter.default.addObserver(
                self, selector: #selector(beginEntry), name: NSWindow.didBecomeKeyNotification, object: window)
            DispatchQueue.main.async { [weak self] in self?.beginEntry() }
        }

        @objc private func beginEntry() {
            // Never move the selection under someone who has started typing.
            guard let window, stringValue == initialText else { return }
            if currentEditor() == nil { window.makeFirstResponder(self) }
            let length = (stringValue as NSString).length
            currentEditor()?.selectedRange = NSRange(location: selectsAll ? 0 : length, length: selectsAll ? length : 0)
        }
    }
}

// MARK: - Number crop thumbnail

/// A small crop of the detected number from the source image, so the read can be eyeballed
/// ("6" vs "8") rather than trusted. Falls back to the parsed digit while loading or if the
/// image can't be decoded.
private struct NumberCropThumbnail: View {
    let detection: NumberDetection
    var size: CGFloat = 40
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                Text("#\(detection.number)")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.quaternary.opacity(0.6))
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .task(id: detection.id) {
            if let cg = await NumberCropCache.shared.crop(imageURL: detection.imageURL, box: detection.boundingBox) {
                image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }
        }
    }
}

/// Larger, wider-context image rendered above the text & action buttons for the active item
/// in the jersey review queue, with a subtle box highlighting the detected number.
private struct ActiveNumberContextImage: View {
    let detection: NumberDetection
    @State private var crop: NumberCropService.ContextualCrop?
    @State private var nsImage: NSImage?

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Color.black.opacity(0.35)
                if let nsImage, let crop {
                    let container = proxy.size
                    let imgW = CGFloat(crop.image.width)
                    let imgH = CGFloat(crop.image.height)
                    let fitted = Self.fittedRect(imageWidth: imgW, imageHeight: imgH, in: container)
                    Image(nsImage: nsImage)
                        .resizable()
                        .frame(width: fitted.width, height: fitted.height)
                        .overlay {
                            let h = crop.highlightRect
                            if h.width > 0 && h.height > 0 {
                                ZStack {
                                    Rectangle().strokeBorder(Color.black.opacity(0.65), lineWidth: 3)
                                    Rectangle().strokeBorder(Color.yellow, lineWidth: 1.5)
                                }
                                .frame(size: numberMarkerSize(width: h.width * fitted.width,
                                                              height: h.height * fitted.height))
                                .position(
                                    x: h.midX * fitted.width,
                                    y: h.midY * fitted.height
                                )
                            }
                        }
                        .position(x: fitted.midX, y: fitted.midY)
                } else {
                    VStack(spacing: 4) {
                        ProgressView().controlSize(.small)
                        Text("#\(detection.number)")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 176)
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
        )
        .task(id: detection.id) {
            if let result = await NumberCropCache.shared.contextCrop(
                imageURL: detection.imageURL,
                box: detection.boundingBox
            ) {
                crop = result
                nsImage = NSImage(
                    cgImage: result.image,
                    size: NSSize(width: result.image.width, height: result.image.height)
                )
            }
        }
    }

    private static func fittedRect(imageWidth: CGFloat, imageHeight: CGFloat, in container: CGSize) -> CGRect {
        guard imageWidth > 0, imageHeight > 0, container.width > 0, container.height > 0 else {
            return CGRect(origin: .zero, size: container)
        }
        let scale = min(container.width / imageWidth, container.height / imageHeight)
        let width = imageWidth * scale
        let height = imageHeight * scale
        return CGRect(
            x: (container.width - width) / 2,
            y: (container.height - height) / 2,
            width: width,
            height: height
        )
    }
}

// MARK: - Expression Lens View

/// Appearance-based collections, separate from the people grouping: faces grouped by look
/// and expression. Click to select (⌘-click for multi), double-click to open the photo, and
/// apply a colour label to the selected faces' photos.
struct ExpressionLensView: View {
    @Bindable var viewModel: FaceRecognitionViewModel
    var onOpenFullScreen: ((URL, UUID?) -> Void)?
    var onLabelImages: ((Set<URL>, ColorLabel) -> Void)?

    @State private var selectedFaceIDs: Set<UUID> = []

    var body: some View {
        let state = viewModel.lensState(for: .expression)

        VStack(spacing: 0) {
            HStack {
                Text(FaceLens.expression.caption)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if selectedFaceIDs.isEmpty {
                    Text("Click to select • ⌘-click for multiple • double-click to open")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                } else {
                    selectionActions
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            Divider()

            switch state.status {
            case .complete where !state.groups.isEmpty:
                groupsGrid(state.groups)
            case .complete:
                placeholder(
                    systemImage: "person.2.slash",
                    title: "No expression groups",
                    detail: "No faces in this folder could be grouped by appearance."
                )
            case .embedding, .clustering:
                placeholder(
                    systemImage: "sparkles",
                    title: "Preparing expression groups…",
                    detail: "Computing in the background from the existing scan — no rescan needed.",
                    showsProgress: true
                )
            case .notStarted:
                placeholder(
                    systemImage: "camera.viewfinder",
                    title: "Not computed yet",
                    detail: viewModel.scanComplete
                        ? "Expression groups are computed automatically after a scan."
                        : "Scan the folder for faces first."
                )
            }
        }
    }

    private var selectedImageURLs: Set<URL> {
        Set(selectedFaceIDs.compactMap { viewModel.face(byID: $0)?.imageURL })
    }

    @ViewBuilder
    private var selectionActions: some View {
        HStack(spacing: 8) {
            Text("\(selectedFaceIDs.count) selected")
                .font(.caption)
                .foregroundStyle(.secondary)

            // Colour-label the selected faces' photos.
            HStack(spacing: 4) {
                ForEach(ColorLabel.allCases.filter { $0 != .none && $0 != .trash }, id: \.self) { label in
                    Button {
                        onLabelImages?(selectedImageURLs, label)
                    } label: {
                        Circle()
                            .fill(label.color ?? .gray)
                            .frame(width: 14, height: 14)
                    }
                    .buttonStyle(.plain)
                    .help(selectedImageURLs.count == 1
                          ? "Label 1 photo \(label.displayName)"
                          : "Label \(selectedImageURLs.count) photos \(label.displayName)")
                }
                Button {
                    onLabelImages?(selectedImageURLs, .none)
                } label: {
                    Circle()
                        .strokeBorder(.secondary, lineWidth: 1)
                        .frame(width: 14, height: 14)
                }
                .buttonStyle(.plain)
                .help("Remove label")
            }

            Button("Clear") {
                selectedFaceIDs.removeAll()
            }
            .controlSize(.small)
        }
    }

    @ViewBuilder
    private func groupsGrid(_ groups: [FaceGroup]) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(groups) { group in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(group.faceIDs.count == 1 ? "1 face" : "\(group.faceIDs.count) faces")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            Button("Select All") {
                                selectedFaceIDs.formUnion(group.faceIDs)
                            }
                            .controlSize(.mini)
                            .buttonStyle(.borderless)
                        }

                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 64), spacing: 4)], alignment: .leading, spacing: 4) {
                            ForEach(group.faceIDs, id: \.self) { faceID in
                                faceThumbnail(faceID)
                            }
                        }

                        Divider()
                    }
                }
            }
            .padding(12)
        }
    }

    @ViewBuilder
    private func faceThumbnail(_ faceID: UUID) -> some View {
        let isSelected = selectedFaceIDs.contains(faceID)
        Button {
            if NSEvent.modifierFlags.contains(.command) {
                if isSelected {
                    selectedFaceIDs.remove(faceID)
                } else {
                    selectedFaceIDs.insert(faceID)
                }
            } else {
                selectedFaceIDs = [faceID]
            }
        } label: {
            Group {
                if let image = viewModel.thumbnailImage(for: faceID) {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    Rectangle()
                        .fill(.quaternary)
                        .overlay {
                            Image(systemName: "person.fill")
                                .foregroundStyle(.secondary)
                        }
                }
            }
            .frame(width: 64, height: 64)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(Color.accentColor, lineWidth: 3)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Face thumbnail")
        .accessibilityValue(isSelected ? "Selected" : "Not selected")
        .accessibilityHint("Select this face; hold Command to change a multi-selection")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onTapGesture(count: 2) {
            if let face = viewModel.face(byID: faceID) {
                onOpenFullScreen?(face.imageURL, faceID)
            }
        }
        .accessibilityAction(named: "Open Full Screen") {
            if let face = viewModel.face(byID: faceID) {
                onOpenFullScreen?(face.imageURL, faceID)
            }
        }
    }

    @ViewBuilder
    private func placeholder(systemImage: String, title: LocalizedStringKey, detail: LocalizedStringKey, showsProgress: Bool = false) -> some View {
        VStack(spacing: 10) {
            Spacer()
            if showsProgress {
                ProgressView()
                    .controlSize(.regular)
            } else {
                Image(systemName: systemImage)
                    .font(.system(size: 32))
                    .foregroundStyle(.secondary)
            }
            Text(title)
                .font(.headline)
                .foregroundStyle(.secondary)
            Text(detail)
                .font(.caption)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .padding()
    }
}

// MARK: - Selection Info View (isolated to prevent toolbar re-renders)

/// Preview and delete for the selected faces or jersey number, as icon buttons. The counts are
/// in the overlay over the groups.
struct SelectionActionsView: View {
    @Bindable var selectionState: FaceSelectionState
    let viewModel: FaceRecognitionViewModel
    var onOpenFullScreen: ((URL, UUID?) -> Void)?

    private var previewFace: DetectedFace? {
        guard let faceID = selectionState.previewTargetFaceID else { return nil }
        return viewModel.face(byID: faceID)
    }

    private var selectedNumber: NumberDetection? {
        guard let id = selectionState.selectedNumberID else { return nil }
        return viewModel.faceData?.numberDetections?.first { $0.id == id }
    }

    var body: some View {
        // Previewing is Space or double-click; no toolbar button for it.
        if selectedNumber == nil, !selectionState.selectedFaceIDs.isEmpty {
            Button(role: .destructive) {
                selectionState.isConfirmingFaceDeletion = true
            } label: {
                Label("Delete \(selectionState.selectedFaceIDs.count)", systemImage: "trash")
            }
            .labelStyle(.iconOnly)
            .help(selectionState.selectedFaceIDs.count == 1
                  ? "Delete the 1 selected face from the face data"
                  : "Delete the \(selectionState.selectedFaceIDs.count) selected faces from the face data")
            .alert(
                selectionState.selectedFaceIDs.count == 1
                    ? "Delete 1 Face?"
                    : "Delete \(selectionState.selectedFaceIDs.count) Faces?",
                isPresented: $selectionState.isConfirmingFaceDeletion
            ) {
                Button("Cancel", role: .cancel) {}
                Button("Delete", role: .destructive) {
                    viewModel.deleteFaces(selectionState.selectedFaceIDs)
                    selectionState.selectedFaceIDs.removeAll()
                    selectionState.focusedFaceID = nil
                }
            } message: {
                Text("This permanently removes the selected face detections from this folder's face data. Photos are not deleted.")
            }
        }
    }
}

// MARK: - Suggestion Row

struct SuggestionRow: View {
    let suggestion: MergeSuggestion
    @Bindable var viewModel: FaceRecognitionViewModel

    private var group1: FaceGroup? {
        viewModel.group(byID: suggestion.group1ID)
    }

    private var group2: FaceGroup? {
        viewModel.group(byID: suggestion.group2ID)
    }

    var body: some View {
        HStack(spacing: 8) {
            // Group 1
            groupPreview(group1)

            // Similarity indicator
            VStack(spacing: 2) {
                Image(systemName: "arrow.left.arrow.right")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Text("\(Int(suggestion.similarity * 100))%")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .frame(width: 36)

            // Group 2
            groupPreview(group2)

            Spacer()

            // Actions
            VStack(spacing: 4) {
                Button {
                    viewModel.applyMergeSuggestion(suggestion)
                } label: {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
                .buttonStyle(.plain)
                .help("Merge groups")
                .accessibilityLabel("Merge groups")

                Button {
                    viewModel.dismissMergeSuggestion(suggestion)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Dismiss suggestion")
                .accessibilityLabel("Dismiss suggestion")
            }
        }
        .padding(8)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private func groupPreview(_ group: FaceGroup?) -> some View {
        VStack(spacing: 4) {
            if let group,
               let image = viewModel.thumbnailImage(for: group.representativeFaceID) {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 48, height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            } else {
                RoundedRectangle(cornerRadius: 6)
                    .fill(.quaternary)
                    .frame(width: 48, height: 48)
            }

            Text(group?.name ?? String(localized: "Unnamed", comment: "Face group without a name"))
                .font(.system(size: 10))
                .lineLimit(1)
                .frame(maxWidth: 60)
        }
    }
}
