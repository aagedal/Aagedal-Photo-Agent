import SwiftUI
import UniformTypeIdentifiers

struct FaceBarView: View {
    @Bindable var viewModel: FaceRecognitionViewModel
    @ObservedObject private var auraFaceComponent = AuraFaceComponentManager.shared
    let folderURL: URL?
    /// Read lazily (only by actions) so the bar does not depend on every row edit.
    let images: () -> [ImageFile]
    let settingsViewModel: SettingsViewModel
    var isExpanded: Bool = false
    var selectionState: FaceSelectionState?  // Passed from expanded view for drag detection
    var onSelectImages: ((Set<URL>) -> Void)?
    var onPhotosDeleted: ((Set<URL>) -> Void)?
    var onToggleExpanded: (() -> Void)?
    var onOpenPeopleDatabase: (() -> Void)?

    @AppStorage(UserDefaultsKeys.browserFaceBarCollapsed) private var isCollapsed = false
    @State private var selectedGroup: FaceGroup?
    @State private var nativeFaceReview: MCPNativeFaceScanReviewModel?
    @State private var showsNativeFaceReview = false
    @State private var nativeFaceReviewFolder: URL?
    @State private var multiSelectedGroupIDs: Set<UUID> = []
    @State private var isApplyingAllNames = false
    @State private var refinementCount = 0
    @State private var highlightedGroupID: UUID?
    @State private var isDraggingOverBar: Bool = false
    /// Set once Refine has been run this session with no further matches to apply, so the
    /// button settles into its "done" green checkmark. Reset when groups are (re)named or a
    /// new scan finishes, since that can make fresh matches available again.
    @State private var didRefine = false
    @State private var isHoveringDone = false
    @State private var isHoveringCollapsedBar = false

    /// Height of the face bar
    private let barHeight: CGFloat = 100

    private var imageURLs: [URL] {
        images().map(\.url)
    }

    private var isScanningCurrentFolder: Bool {
        viewModel.isScanning(folderURL: folderURL)
    }

    private var isMultiSelecting: Bool {
        multiSelectedGroupIDs.count >= 2
    }

    private var canUnmergeSelection: Bool {
        guard let data = viewModel.faceData else { return false }
        return multiSelectedGroupIDs.contains { id in
            data.groups.first(where: { $0.id == id })?.faceIDs.count ?? 0 > 1
        }
    }

    private func thumbnailFaceID(for group: FaceGroup) -> UUID {
        if group.id == viewModel.selectedThumbnailReplacementGroupID,
           let selectedFaceID = viewModel.selectedThumbnailReplacementFaceID,
           group.faceIDs.contains(selectedFaceID) {
            return selectedFaceID
        }
        return group.representativeFaceID
    }

    var body: some View {
        Group {
            if isCollapsed && !isExpanded {
                collapsedBar
            } else {
                expandedBar
            }
        }
        .sheet(isPresented: $showsNativeFaceReview, onDismiss: { nativeFaceReview?.dismiss() }) {
            if let nativeFaceReview {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Review Authorized Face Scan").font(.title2)
                    ScrollView { AutomationNativeFaceScanReviewView(model: nativeFaceReview, fixedFolder: nativeFaceReviewFolder, scanner: viewModel) }
                    HStack {
                        Spacer()
                        Button("Close") { showsNativeFaceReview = false }
                            .keyboardShortcut(.cancelAction)
                    }
                }.padding(20).frame(width: 640, height: 600)
            }
        }
        // Keep operation notices active even when the browse bar is hidden.
        .onChange(of: viewModel.errorMessage) { _, message in
            guard let message, !message.isEmpty else { return }
            OperationIssueDetailsPresenter.present(title: "Face Operation Needs Attention", message: message)
        }
        .onChange(of: viewModel.namedGroups.count) { _, _ in didRefine = false }
        .onChange(of: viewModel.isScanning) { _, scanning in
            if scanning { didRefine = false }
        }
    }

    private func setCollapsed(_ collapsed: Bool) {
        selectedGroup = nil
        multiSelectedGroupIDs.removeAll()
        withAnimation(.easeInOut(duration: 0.15)) {
            isCollapsed = collapsed
        }
    }

    private var collapsedBar: some View {
        Button {
            setCollapsed(false)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "chevron.down")
                Text("Faces")
            }
            .font(.system(size: 10))
            .foregroundStyle(isHoveringCollapsedBar ? Color.accentColor : Color.secondary)
            .padding(.horizontal, 10)
            .frame(height: 22)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(Color.primary.opacity(isHoveringCollapsedBar ? 0.07 : 0))
        .background(.bar)
        .onHover { isHoveringCollapsedBar = $0 }
        .onDisappear { isHoveringCollapsedBar = false }
        .help("Show face group bar")
        .accessibilityLabel("Show face group bar")
        .accessibilityIdentifier("face.showBrowseBar")
    }

    @ViewBuilder
    private var expandedBar: some View {
        let namedGroups = viewModel.namedGroups
        let unnamedGroups = viewModel.unnamedGroups
        let canApplyAllNames = viewModel.canApplyAllNames && !isScanningCurrentFolder && !isApplyingAllNames

        HStack(spacing: 6) {
            // Scan button (rescan/reset lives in its context menu and the expanded view's overflow menu)
            HStack(spacing: 2) {
                scanButton
                jerseyScanButton

                Button {
                    applyAllNamesToMetadata()
                } label: {
                    VStack(spacing: 1) {
                        if isApplyingAllNames {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "person.badge.plus")
                                .font(.system(size: 16))
                        }
                        Text("Apply")
                            .font(.system(size: 9))
                    }
                    .frame(width: 40, height: 48)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canApplyAllNames)
                .help(isScanningCurrentFolder
                      ? "Wait for the face scan to finish, then click Apply to write names to photos"
                      : "Apply all named faces to metadata")

                // Expand/collapse button
                if viewModel.canShowExpandedFaceManagement {
                    Button {
                        selectedGroup = nil
                        onToggleExpanded?()
                    } label: {
                        VStack(spacing: 1) {
                            Image(systemName: isExpanded ? "rectangle.compress.vertical" : "rectangle.expand.vertical")
                                .font(.system(size: 16))
                            Text(isExpanded ? "Less" : "More")
                                .font(.system(size: 9))
                        }
                        .frame(width: 36, height: 48)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(isExpanded ? "Collapse face manager" : "Expand face manager")
                }
            }

            Divider()
                .frame(height: 58)

            // Face group thumbnails: live interactive groups during normal scans,
            // non-interactive intermediate preview only when editing is paused (retained MCP scan).
            let editingPaused = viewModel.faceEditingPausedForScan(folderURL: folderURL)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    if editingPaused {
                        // Exclusive scan: show intermediate groups (non-interactive)
                        ForEach(viewModel.scanningGroups) { group in
                            FaceGroupThumbnail(
                                group: group,
                                image: viewModel.thumbnailImage(for: group.representativeFaceID),
                                isMultiSelected: false
                            )
                            .opacity(0.7)
                        }
                    } else {
                        // Named groups first (interactive with drop targets)
                        ForEach(namedGroups) { group in
                            faceGroupThumbnailWithActions(group: group)
                        }

                        // Divider between named and unnamed groups
                        if !namedGroups.isEmpty && !unnamedGroups.isEmpty {
                            Divider()
                                .frame(height: 70)
                        }

                        // Unnamed groups after divider
                        ForEach(unnamedGroups) { group in
                            faceGroupThumbnailWithActions(group: group)
                        }
                    }
                }
                .padding(.horizontal, 4)
            }
            .allowsHitTesting(!editingPaused)

            // Multi-select action bar
            if isMultiSelecting {
                Divider()
                    .frame(height: 58)

                VStack(spacing: 4) {
                    Button {
                        viewModel.mergeMultipleGroups(multiSelectedGroupIDs)
                        multiSelectedGroupIDs.removeAll()
                    } label: {
                        VStack(spacing: 1) {
                            Image(systemName: "arrow.triangle.merge")
                                .font(.system(size: 14))
                            Text("Merge")
                                .font(.system(size: 9))
                        }
                        .frame(width: 52, height: 28)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Button {
                        viewModel.ungroupMultiple(multiSelectedGroupIDs)
                        multiSelectedGroupIDs.removeAll()
                    } label: {
                        VStack(spacing: 1) {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.system(size: 14))
                            Text("Unmerge")
                                .font(.system(size: 9))
                        }
                        .frame(width: 52, height: 28)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!canUnmergeSelection)
                }

                Text("\(multiSelectedGroupIDs.count)")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }

            if let message = viewModel.errorMessage {
                HStack(spacing: 4) {
                    Button {
                        OperationIssueDetailsPresenter.present(title: "Face Operation Needs Attention", message: message)
                    } label: {
                        Label("Details", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                    .help("Review the complete face-operation error and any partial writes.")
                    .accessibilityLabel("Face operation needs attention: show complete details")
                    .accessibilityIdentifier("face.operationDetails")
                    Button {
                        if viewModel.errorMessage == message { viewModel.errorMessage = nil }
                    } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss face operation notice")
                }
            }

            Spacer()

            if !isExpanded {
                Button {
                    setCollapsed(true)
                } label: {
                    VStack(spacing: 1) {
                        Image(systemName: "chevron.up")
                            .font(.system(size: 14))
                        Text("Hide")
                            .font(.system(size: 9))
                    }
                    .frame(width: 36, height: 48)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Hide face group bar")
                .accessibilityLabel("Hide face group bar")
                .accessibilityIdentifier("face.hideBrowseBar")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .frame(height: barHeight)
        .background(.bar)
    }

    // MARK: - Face Group Thumbnail with Actions

    @ViewBuilder
    private func faceGroupThumbnailWithActions(group: FaceGroup) -> some View {
        FaceGroupThumbnail(
            group: group,
            image: viewModel.thumbnailImage(for: thumbnailFaceID(for: group)),
            isMultiSelected: multiSelectedGroupIDs.contains(group.id),
            isHighlighted: highlightedGroupID == group.id,
            isExpanded: true
        )
        .onTapGesture {
            if NSEvent.modifierFlags.contains(.command) {
                toggleMultiSelect(group.id)
            } else {
                multiSelectedGroupIDs.removeAll()
                selectedGroup = group
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(group.name ?? "Unnamed person")
        .accessibilityValue("\(group.faceIDs.count) \(group.faceIDs.count == 1 ? "face" : "faces")")
        .accessibilityAddTraits(multiSelectedGroupIDs.contains(group.id) ? [.isButton, .isSelected] : .isButton)
        .accessibilityHint("Name or rename this person")
        .accessibilityAction {
            multiSelectedGroupIDs.removeAll()
            selectedGroup = group
        }
        .contextMenu {
            if group.name != nil {
                Button("Reset to Unnamed") {
                    selectedGroup = nil
                    viewModel.resetGroupName(group.id)
                }
            }
        }
        .popover(isPresented: Binding<Bool>(
            get: { selectedGroup?.id == group.id },
            set: { newValue in if !newValue { selectedGroup = nil } }
        )) {
            FaceGroupDetailView(
                group: group,
                viewModel: viewModel,
                settingsViewModel: settingsViewModel,
                isExpanded: isExpanded,
                onSelectImages: onSelectImages,
                onScrollToGroup: isExpanded ? { groupID in
                    selectionState?.scrollToGroupID = groupID
                    selectedGroup = nil
                } : nil,
                onPhotosDeleted: onPhotosDeleted
            )
        }
        .onDrop(of: [.text], delegate: FaceBarDropDelegate(
            targetGroupID: group.id,
            viewModel: viewModel,
            selectionState: selectionState,
            highlightedGroupID: $highlightedGroupID,
            isDraggingOverBar: $isDraggingOverBar
        ))
    }

    private func toggleMultiSelect(_ id: UUID) {
        if multiSelectedGroupIDs.contains(id) {
            multiSelectedGroupIDs.remove(id)
        } else {
            multiSelectedGroupIDs.insert(id)
        }
    }

    @ViewBuilder
    private var scanButton: some View {
        Group {
            if !viewModel.faceModelAvailability.isAvailable {
                unavailableModelState
            } else if isScanningCurrentFolder {
                scanningButton
            } else if !viewModel.scanComplete {
                scanCameraButton
            } else if viewModel.canRefine && !didRefine {
                refineButton
            } else {
                doneButton
            }
        }
    }

    /// The optional model can be deliberately omitted from a package. Keep that decision visible
    /// in the primary face workflow instead of allowing every photo to fail as an ordinary scan.
    private var unavailableModelState: some View {
        VStack(spacing: 2) {
            if case .checking = viewModel.faceModelAvailability {
                ProgressView()
                    .controlSize(.small)
                Text("Checking")
                    .font(.system(size: 9))
            } else {
                Image(systemName: "person.crop.circle.badge.exclamationmark")
                    .font(.system(size: 20))
                    .foregroundStyle(.orange)
                Text("Unavailable")
                    .font(.system(size: 9))
            }
        }
        .frame(width: 64, height: 56)
        .help(viewModel.faceModelAvailability.detail)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(viewModel.faceModelAvailability.title)
        .accessibilityValue(viewModel.faceModelAvailability.detail)
    }

    /// Scanning in progress — click to cancel.
    private var scanningButton: some View {
        Button {
            viewModel.cancelScan()
        } label: {
            VStack(spacing: 2) {
                Image(systemName: "stop.circle.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(.red)
                Text(viewModel.scanProgress)
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
            }
            .frame(width: 56, height: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(viewModel.isCancellingScan)
        .help("Click to cancel face scan")
        .accessibilityLabel("Cancel face scan")
        .accessibilityValue(viewModel.scanProgress)
    }

    /// Not scanned yet → camera scan button.
    private var scanCameraButton: some View {
        Button {
            guard let folderURL else { return }
            let forceFullScan = NSEvent.modifierFlags.contains(.option)
            viewModel.scanFolder(imageURLs: imageURLs.filter { SupportedImageFormats.isSupported(url: $0) }, folderURL: folderURL, forceFullScan: forceFullScan)
        } label: {
            VStack(spacing: 2) {
                Image(systemName: "camera.viewfinder")
                    .font(.system(size: 20))
                Text("Faces")
                    .font(.system(size: 10))
            }
            .frame(width: 56, height: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("scanFaces")
        .disabled(viewModel.isScanning)
        .help(viewModel.isScanning
              ? "Another folder is being face-scanned. Follow or cancel it in Activity."
              : "Scan faces in new images without jersey OCR. Option+click to force a full face rescan.")
        .contextMenu { rescanMenuItems }
    }

    private var jerseyScanButton: some View {
        Button {
            guard let folderURL else { return }
            confirmFaceAndJerseyScan(viewModel: viewModel, imageURLs: imageURLs, folderURL: folderURL)
        } label: {
            VStack(spacing: 2) {
                Image(systemName: "tshirt")
                    .font(.system(size: 20))
                Text("Faces + Jerseys")
                    .font(.system(size: 9))
            }
            .frame(width: 82, height: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(folderURL == nil || viewModel.isScanning || !viewModel.faceModelAvailability.isAvailable)
        .help("Scan this folder for faces and jersey numbers. Jersey OCR takes longer than a face-only scan.")
        .accessibilityLabel("Scan faces and jersey numbers")
        .accessibilityIdentifier("scanFacesAndJerseys")
    }

    /// Scan done with both named & unnamed groups → Refine. Auto-merges confident matches,
    /// shows how many were absorbed, then settles into the green checkmark "done" state.
    private var refineButton: some View {
        Button {
            let applied = viewModel.refineAndApplyMatches()
            refinementCount = applied
            didRefine = true
            if applied > 0 {
                Task {
                    try? await Task.sleep(for: .seconds(5))
                    await MainActor.run { refinementCount = 0 }
                }
            }
        } label: {
            ZStack(alignment: .topTrailing) {
                VStack(spacing: 2) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 20))
                        .foregroundStyle(.blue)
                    Text("Refine")
                        .font(.system(size: 10))
                }
                .frame(width: 56, height: 56)

                if refinementCount > 0 {
                    Text("\(refinementCount)")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.blue)
                        .clipShape(Capsule())
                        .offset(x: 4, y: -2)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Auto-merge unnamed groups into matching named groups")
        .contextMenu { rescanMenuItems }
    }

    /// Refine complete (or nothing to refine) → green checkmark. Hover reveals a Rescan
    /// affordance; clicking scans for new images (Option-click forces a full rescan).
    private var doneButton: some View {
        Button {
            guard let folderURL else { return }
            let forceFullScan = NSEvent.modifierFlags.contains(.option)
            viewModel.scanFolder(imageURLs: imageURLs.filter { SupportedImageFormats.isSupported(url: $0) }, folderURL: folderURL, forceFullScan: forceFullScan)
        } label: {
            ZStack {
                if refinementCount > 0 {
                    Text("+\(refinementCount)")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.green)
                        .clipShape(Capsule())
                        .offset(x: 16, y: -16)
                }
                VStack(spacing: 2) {
                    Image(systemName: isHoveringDone ? "arrow.clockwise.circle" : "checkmark.circle.fill")
                        .font(.system(size: 20))
                        .foregroundStyle(isHoveringDone ? Color.accentColor : .green)
                    Text(isHoveringDone ? "Rescan" : "Done")
                        .font(.system(size: 10))
                        .foregroundStyle(isHoveringDone ? Color.accentColor : .secondary)
                }
                .frame(width: 56, height: 56)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHoveringDone = $0 }
        .accessibilityIdentifier("face.scanComplete")
        .disabled(viewModel.isScanning)
        .help(viewModel.isScanning
              ? "Another folder is being face-scanned. Follow or cancel it in Activity."
              : "Scan faces in new images without jersey OCR. Option+click to force a full face rescan.")
        .contextMenu { rescanMenuItems }
    }

    @ViewBuilder
    private var rescanMenuItems: some View {
        Button("Review Authorized Face Scan…") { openNativeFaceReview() }
            .disabled(viewModel.isScanning || nativeFaceReview?.isRunning == true)
            .accessibilityIdentifier("face.reviewAuthorizedScan")
        Divider()
        Button("Rescan Faces (Force Full)") {
            guard let folderURL else { return }
            viewModel.scanFolder(imageURLs: imageURLs.filter { SupportedImageFormats.isSupported(url: $0) }, folderURL: folderURL, forceFullScan: true)
        }
        .disabled(viewModel.isScanning)
        Button("Delete Face Data", role: .destructive) {
            guard let folderURL else { return }
            viewModel.deleteFaceData(for: folderURL)
        }
    }

    private func openNativeFaceReview() {
        guard let folderURL else { return }
        do {
            if ProcessInfo.processInfo.arguments.contains("--ui-testing"), UITestNativeInvocationConfiguration.current == nil {
                throw AutomationOperationRegistry.Failure.storageUnavailable
            }
            let operationDirectory = try UITestNativeInvocationConfiguration.current?.rootURL
                .appendingPathComponent("native-face-review-operations", isDirectory: true)
                ?? AutomationOperationRegistry.defaultStorageDirectory()
            nativeFaceReview = .native(scanner: viewModel,
                authorizationStore: UITestNativeInvocationConfiguration.current?.authorizationStore ?? MCPAuthorizationStore(),
                operationDirectory: operationDirectory,
                receiptDirectory: try MCPFaceScanReceiptStore.defaultStorageDirectory())
            nativeFaceReviewFolder = folderURL
            showsNativeFaceReview = true
        } catch {
            OperationIssueDetailsPresenter.present(title: "Face Review Unavailable", message: error.localizedDescription)
        }
    }

    private func applyAllNamesToMetadata() {
        guard !isApplyingAllNames else { return }
        isApplyingAllNames = true
        viewModel.applyAllNamesToMetadata(images: images(), folderURL: folderURL) {
            isApplyingAllNames = false
        }
    }
}

// MARK: - Merge Suggestions Popover

struct MergeSuggestionsPopover: View {
    @Bindable var viewModel: FaceRecognitionViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Merge Suggestions")
                .font(.headline)

            if viewModel.mergeSuggestions.isEmpty {
                Text("No suggestions")
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(viewModel.mergeSuggestions) { suggestion in
                            MergeSuggestionRow(suggestion: suggestion, viewModel: viewModel)
                        }
                    }
                }
                .frame(maxHeight: 300)
            }
        }
        .padding()
        .frame(width: 320)
    }
}

struct MergeSuggestionRow: View {
    let suggestion: MergeSuggestion
    @Bindable var viewModel: FaceRecognitionViewModel

    private var group1: FaceGroup? {
        viewModel.faceData?.groups.first { $0.id == suggestion.group1ID }
    }

    private var group2: FaceGroup? {
        viewModel.faceData?.groups.first { $0.id == suggestion.group2ID }
    }

    var body: some View {
        HStack(spacing: 12) {
            // Group 1 thumbnail
            groupThumbnail(group1)

            VStack(spacing: 2) {
                Image(systemName: "arrow.left.arrow.right")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Text("\(Int(suggestion.similarity * 100))%")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }

            // Group 2 thumbnail
            groupThumbnail(group2)

            Spacer()

            // Action buttons
            HStack(spacing: 6) {
                Button("Merge") {
                    viewModel.applyMergeSuggestion(suggestion)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button {
                    viewModel.dismissMergeSuggestion(suggestion)
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Dismiss merge suggestion")
                .help("Dismiss merge suggestion")
                .controlSize(.small)
            }
        }
        .padding(8)
        .background(Color(.controlBackgroundColor))
        .cornerRadius(8)
    }

    @ViewBuilder
    private func groupThumbnail(_ group: FaceGroup?) -> some View {
        if let group,
           let image = viewModel.thumbnailImage(for: group.representativeFaceID) {
            VStack(spacing: 2) {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 40, height: 40)
                    .clipShape(Circle())

                Text(group.name ?? "Unknown")
                    .font(.system(size: 9))
                    .lineLimit(1)
                    .frame(maxWidth: 50)
            }
        } else {
            Circle()
                .fill(Color.gray.opacity(0.3))
                .frame(width: 40, height: 40)
        }
    }
}

// MARK: - Face Bar Drop Delegate

struct FaceBarDropDelegate: DropDelegate {
    let targetGroupID: UUID
    let viewModel: FaceRecognitionViewModel
    let selectionState: FaceSelectionState?
    @Binding var highlightedGroupID: UUID?
    @Binding var isDraggingOverBar: Bool

    func dropEntered(info: DropInfo) {
        // Don't highlight if dragging within the same group
        if selectionState?.draggedGroupID != targetGroupID {
            highlightedGroupID = targetGroupID
        }
        isDraggingOverBar = true
    }

    func dropExited(info: DropInfo) {
        if highlightedGroupID == targetGroupID {
            highlightedGroupID = nil
        }
        // Only set isDraggingOverBar to false if we're exiting the entire bar area
        // This is handled by checking if we're still over any group
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        isDraggingOverBar = true
        return DropProposal(operation: .move)
    }

    func validateDrop(info: DropInfo) -> Bool {
        // Don't allow drop if the dragged faces are from this same group
        if selectionState?.draggedGroupID == targetGroupID {
            return false
        }
        return info.hasItemsConforming(to: [.text])
    }

    func performDrop(info: DropInfo) -> Bool {
        highlightedGroupID = nil
        isDraggingOverBar = false

        guard let item = info.itemProviders(for: [.text]).first else { return false }

        let targetID = targetGroupID
        let vm = viewModel
        let state = selectionState

        item.loadObject(ofClass: NSString.self) { object, _ in
            guard let string = object as? String else { return }

            Task { @MainActor in
                if string.hasPrefix("group:") {
                    // Group merge: "group:UUID" format from expanded view header drag
                    let groupIDString = String(string.dropFirst(6))
                    if let sourceGroupID = UUID(uuidString: groupIDString),
                       sourceGroupID != targetID {
                        vm.mergeGroups(sourceID: sourceGroupID, into: targetID)
                    }
                    state?.draggedGroupID = nil
                } else {
                    // Face move: comma-separated UUID strings
                    let ids = Set(string.split(separator: ",").compactMap { UUID(uuidString: String($0)) })
                    guard !ids.isEmpty else { return }

                    // Filter out faces already in the target group
                    let facesToMove = ids.filter { faceID in
                        vm.face(byID: faceID)?.groupID != targetID
                    }

                    vm.moveFaces(Set(facesToMove), toGroup: targetID)
                    state?.selectedFaceIDs.removeAll()
                    state?.draggedFaceIDs.removeAll()
                }
            }
        }

        return true
    }
}
