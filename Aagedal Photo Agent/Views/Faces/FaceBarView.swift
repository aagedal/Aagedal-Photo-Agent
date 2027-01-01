import SwiftUI
import UniformTypeIdentifiers

struct FaceBarView: View {
    @Bindable var viewModel: FaceRecognitionViewModel
    @ObservedObject private var auraFaceComponent = AuraFaceComponentManager.shared
    @Environment(\.openSettingsDestination) private var openSettingsDestination
    let folderURL: URL?
    var hasImages: Bool = true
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
    @State private var showDeleteJerseyDataAlert = false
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
    @State private var isHoveringExpandBar = false
    @State private var isHoveringHideBar = false

    // Kept on the view model: this bar is rebuilt when the face manager expands or collapses.
    private var scanFacesEnabled: Bool { viewModel.scanFacesEnabled }
    private var scanJerseysEnabled: Bool { viewModel.scanJerseysEnabled }

    /// Compact height of the face bar strip
    private var barHeight: CGFloat { isExpanded ? 96 : 80 }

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
        .deleteJerseyDataAlert(isPresented: $showDeleteJerseyDataAlert, viewModel: viewModel, folderURL: folderURL)
        // Keep operation notices active even when the browse bar is hidden.
        .onChange(of: viewModel.errorMessage) { _, message in
            guard let message, !message.isEmpty else { return }
            OperationIssueDetailsPresenter.present(title: String(localized: "Face Operation Needs Attention"), message: message)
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

    /// Effective model availability for UI presentation: preserves explicit test/viewModel
    /// readiness while surfacing rich download progress and offline states from the component manager.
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

    private var collapsedBar: some View {
        Button {
            setCollapsed(false)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "chevron.down")
                Text("Faces")
                if case .downloading(let progress) = effectiveModelAvailability {
                    let clamped = min(max(progress, 0), 1)
                    ProgressView()
                        .controlSize(.mini)
                    Text(clamped >= 0.95
                         ? String(localized: "Preparing face model…")
                         : String(localized: "Downloading face model (\(Int(clamped * 100))%)"))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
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
        let isApplyingAllNames = isApplyingAllNames || viewModel.isAppendingAllNames
        let canApplyAllNames = viewModel.canApplyAllNames && !isScanningCurrentFolder && !isApplyingAllNames

        VStack(spacing: 0) {
            HStack(spacing: 6) {
                // Compact scan cluster: main Scan button + vertically stacked Face/Jersey icon toggles
                HStack(spacing: 4) {
                    scanButton
                    scanTargetToggles

                    Button {
                        applyAllNamesToMetadata()
                    } label: {
                        VStack(spacing: 1) {
                            if isApplyingAllNames {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "person.badge.plus")
                                    .font(.system(size: 15))
                            }
                            Text("Write\nNames")
                                .font(.system(size: 9))
                                .multilineTextAlignment(.center)
                                .lineSpacing(-1)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(width: 44, height: 52)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!canApplyAllNames)
                    .modifier(AppendNamesStatusDecoration(viewModel: viewModel, images: images,
                                                          isScanning: isScanningCurrentFolder))

                    if let onOpenPeopleDatabase {
                        Button {
                            onOpenPeopleDatabase()
                        } label: {
                            VStack(spacing: 2) {
                                Image(systemName: "person.text.rectangle")
                                    .font(.system(size: 15))
                                Text("People")
                                    .font(.system(size: 9))
                            }
                            .frame(width: 40, height: 48)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("People Database")
                        .accessibilityIdentifier("toolbar.peopleDatabase")
                        .help("Open Known People database")
                    }
                }

                Divider()
                    .frame(height: 52)

                // Face group thumbnails: live interactive groups during normal scans,
                // non-interactive intermediate preview only when editing is paused (retained MCP scan).
                let editingPaused = viewModel.faceEditingPausedForScan(folderURL: folderURL)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        if !effectiveModelAvailability.isAvailable {
                            faceBarModelNotice
                            if !namedGroups.isEmpty || !unnamedGroups.isEmpty || (editingPaused && !viewModel.scanningGroups.isEmpty) {
                                Divider()
                                    .frame(height: 52)
                                    .padding(.horizontal, 4)
                            }
                        }
                        if editingPaused {
                            // Exclusive scan: show intermediate groups (non-interactive)
                            ForEach(viewModel.scanningGroups) { group in
                                FaceGroupThumbnail(
                                    group: group,
                                    image: viewModel.thumbnailImage(for: group.representativeFaceID),
                                    isMultiSelected: false,
                                    isExpanded: isExpanded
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
                                    .frame(height: 56)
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
                        .frame(height: 52)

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
                            OperationIssueDetailsPresenter.present(title: String(localized: "Face Operation Needs Attention"), message: message)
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

            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .frame(height: barHeight)

            // Full-width slim disclosure strip directly below faces and above the browser
            if viewModel.canShowExpandedFaceManagement || !isExpanded {
                Divider()
                HStack(spacing: 0) {
                    Spacer(minLength: 0)

                    if viewModel.canShowExpandedFaceManagement {
                        Button {
                            selectedGroup = nil
                            if !isExpanded,
                               scanJerseysEnabled,
                               viewModel.faceData?.activeLens == nil,
                               viewModel.availableLenses.contains(.sports) {
                                viewModel.activeLens = .sports
                            }
                            onToggleExpanded?()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                                Text(isExpanded ? String(localized: "Collapse") : String(localized: "Expand"))
                            }
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(isHoveringExpandBar ? Color.accentColor : Color.secondary)
                            .padding(.horizontal, 12)
                            .frame(height: 18)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .background(Color.primary.opacity(isHoveringExpandBar ? 0.07 : 0))
                        .onHover { isHoveringExpandBar = $0 }
                        .onDisappear { isHoveringExpandBar = false }
                        .help(isExpanded ? String(localized: "Collapse face manager") : String(localized: "Expand face manager"))
                        .accessibilityLabel(isExpanded ? String(localized: "Collapse face manager") : String(localized: "Expand face manager"))
                    }

                    if viewModel.canShowExpandedFaceManagement && !isExpanded {
                        Divider()
                            .frame(height: 10)
                    }

                    if !isExpanded {
                        Button {
                            setCollapsed(true)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "chevron.up")
                                Text("Hide")
                            }
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(isHoveringHideBar ? Color.accentColor : Color.secondary)
                            .padding(.horizontal, 12)
                            .frame(height: 18)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .background(Color.primary.opacity(isHoveringHideBar ? 0.07 : 0))
                        .onHover { isHoveringHideBar = $0 }
                        .onDisappear { isHoveringHideBar = false }
                        .help("Hide face group bar")
                        .accessibilityLabel("Hide face group bar")
                        .accessibilityIdentifier("face.hideBrowseBar")
                    }

                    Spacer(minLength: 0)
                }
                .frame(height: 18)
            }
        }
        .background(.bar)
    }

    private var scanTargetToggles: some View {
        VStack(spacing: 4) {
            Button {
                viewModel.scanFacesEnabled.toggle()
            } label: {
                Image(systemName: "person.crop.circle")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(scanFacesEnabled ? Color.white : Color.secondary)
                    .frame(width: 22, height: 22)
                    .background(
                        scanFacesEnabled ? Color.accentColor : Color.primary.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: 5)
                    )
            }
            .buttonStyle(.plain)
            .disabled(viewModel.isScanning)
            .help(scanFacesEnabled ? String(localized: "Face scanning enabled (click to toggle)") : String(localized: "Face scanning disabled (click to enable)"))
            .accessibilityLabel("Toggle face scanning")
            .accessibilityValue(scanFacesEnabled ? String(localized: "On") : String(localized: "Off"))

            Button {
                viewModel.scanJerseysEnabled.toggle()
            } label: {
                Image(systemName: "tshirt")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(scanJerseysEnabled ? Color.white : Color.secondary)
                    .frame(width: 22, height: 22)
                    .background(
                        scanJerseysEnabled ? Color.accentColor : Color.primary.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: 5)
                    )
            }
            .buttonStyle(.plain)
            .disabled(viewModel.isScanning)
            .help(scanJerseysEnabled ? String(localized: "Jersey/bib OCR enabled (click to toggle)") : String(localized: "Jersey/bib OCR disabled (click to enable)"))
            .accessibilityLabel("Toggle jersey scanning")
            .accessibilityValue(scanJerseysEnabled ? String(localized: "On") : String(localized: "Off"))
        }
    }

    private var canStartConfiguredScan: Bool {
        folderURL != nil && hasImages && !viewModel.isScanning && viewModel.faceModelAvailability.isAvailable
            && (scanFacesEnabled || scanJerseysEnabled)
    }

    private func triggerConfiguredScan() {
        guard let folderURL else { return }
        let forceFullScan = NSEvent.modifierFlags.contains(.option)
        if scanJerseysEnabled, !scanFacesEnabled, viewModel.canAddJerseyNumbers(to: folderURL) {
            viewModel.addJerseyNumbers(
                imageURLs: imageURLs.filter { SupportedImageFormats.isSupported(url: $0) },
                folderURL: folderURL
            )
        } else if scanJerseysEnabled {
            startFaceAndJerseyScan(viewModel: viewModel, imageURLs: imageURLs, folderURL: folderURL,
                                   forceFullScan: forceFullScan)
        } else if scanFacesEnabled {
            viewModel.scanFolder(
                imageURLs: imageURLs.filter { SupportedImageFormats.isSupported(url: $0) },
                folderURL: folderURL,
                forceFullScan: forceFullScan
            )
        }
    }

    // MARK: - Face Group Thumbnail with Actions

    @ViewBuilder
    private func faceGroupThumbnailWithActions(group: FaceGroup) -> some View {
        FaceGroupThumbnail(
            group: group,
            image: viewModel.thumbnailImage(for: thumbnailFaceID(for: group)),
            isMultiSelected: multiSelectedGroupIDs.contains(group.id),
            isHighlighted: highlightedGroupID == group.id,
            isExpanded: isExpanded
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
        .accessibilityLabel(group.name ?? String(localized: "Unnamed person"))
        .accessibilityValue(group.faceIDs.count == 1 ? String(localized: "1 face") : String(localized: "\(group.faceIDs.count) faces"))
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
            if !effectiveModelAvailability.isAvailable {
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

    /// Surface live download progress or a direct download action when AuraFace isn't installed yet.
    @ViewBuilder
    private var unavailableModelState: some View {
        switch effectiveModelAvailability {
        case .checking:
            VStack(spacing: 2) {
                ProgressView()
                    .controlSize(.small)
                Text("Checking")
                    .font(.system(size: 9))
            }
            .frame(width: 64, height: 56)
            .help(effectiveModelAvailability.detail)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(effectiveModelAvailability.title)
            .accessibilityValue(effectiveModelAvailability.detail)

        case .downloading(let progress):
            let clamped = min(max(progress, 0), 1)
            VStack(spacing: 3) {
                ProgressView(value: clamped, total: 1)
                    .controlSize(.small)
                    .frame(width: 44)
                Text(clamped >= 0.95 ? String(localized: "Preparing", comment: "Face model download: finishing up") : "\(Int(clamped * 100))%")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .frame(width: 64, height: 56)
            .help(effectiveModelAvailability.detail)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Downloading face recognition model")
            .accessibilityValue(effectiveModelAvailability.detail)

        default:
            if auraFaceComponent.canDownload {
                Button {
                    auraFaceComponent.downloadConfirmed()
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: "arrow.down.circle")
                            .font(.system(size: 19))
                            .foregroundStyle(.orange)
                        Text("Download")
                            .font(.system(size: 9))
                    }
                    .frame(width: 64, height: 56)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Download the AuraFace face recognition model (~131 MB from Hugging Face).")
                .accessibilityLabel("Download AuraFace model")
                .accessibilityHint(effectiveModelAvailability.detail)
            } else {
                VStack(spacing: 2) {
                    Image(systemName: "person.crop.circle.badge.exclamationmark")
                        .font(.system(size: 20))
                        .foregroundStyle(.orange)
                    Text("Unavailable")
                        .font(.system(size: 9))
                }
                .frame(width: 64, height: 56)
                .help(effectiveModelAvailability.detail)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(effectiveModelAvailability.title)
                .accessibilityValue(effectiveModelAvailability.detail)
            }
        }
    }

    /// Clear inline status banner in the face group bar while AuraFace is downloading or missing.
    @ViewBuilder
    private var faceBarModelNotice: some View {
        switch effectiveModelAvailability {
        case .checking:
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Checking face recognition model…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .accessibilityIdentifier("faceBar.modelCheckingNotice")

        case .downloading(let progress):
            let clamped = min(max(progress, 0), 1)
            HStack(spacing: 10) {
                Image(systemName: "arrow.down.circle")
                    .font(.callout)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 3) {
                    Text(clamped >= 0.95
                         ? String(localized: "Preparing face recognition model…")
                         : String(localized: "Downloading face recognition model (\(Int(clamped * 100))%)"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .monospacedDigit()
                    ProgressView(value: clamped, total: 1)
                        .controlSize(.small)
                        .frame(width: 170)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Downloading face recognition model")
            .accessibilityValue(effectiveModelAvailability.detail)
            .accessibilityIdentifier("faceBar.modelDownloadingNotice")

        default:
            HStack(spacing: 10) {
                Image(systemName: effectiveModelAvailability == .offline
                      ? "icloud.slash"
                      : "person.crop.circle.badge.exclamationmark")
                    .font(.callout)
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(faceModelMissingTitle)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                    Text(faceModelMissingSubtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                if auraFaceComponent.canDownload {
                    Button(effectiveModelAvailability == .notInstalled ? String(localized: "Download") : String(localized: "Retry")) {
                        auraFaceComponent.downloadConfirmed()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .accessibilityIdentifier("faceBar.downloadModel")
                }
                if let openSettingsDestination {
                    Button("Settings…") {
                        openSettingsDestination(.faceRecognition)
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                    .accessibilityIdentifier("faceBar.openFaceSettings")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("faceBar.modelMissingNotice")
        }
    }

    private var faceModelMissingTitle: String {
        switch effectiveModelAvailability {
        case .offline:
            String(localized: "Face recognition model not downloaded (offline)")
        case .verificationFailed:
            String(localized: "Face recognition model download failed")
        default:
            String(localized: "Face recognition model isn't downloaded yet")
        }
    }

    private var faceModelMissingSubtitle: String {
        switch effectiveModelAvailability {
        case .offline:
            String(localized: "Connect to the internet to download AuraFace (~131 MB) and enable face scanning.")
        case .verificationFailed:
            auraFaceComponent.lastError ?? String(localized: "The downloaded AuraFace model could not be verified.")
        default:
            String(localized: "Download AuraFace (~131 MB from Hugging Face) to scan and match faces on this Mac.")
        }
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

    /// Not scanned yet → general scan button (uses Face / Jersey toggles beside it).
    private var scanCameraButton: some View {
        Button {
            triggerConfiguredScan()
        } label: {
            VStack(spacing: 2) {
                Image(systemName: "camera.viewfinder")
                    .font(.system(size: 18))
                Text("Scan")
                    .font(.system(size: 9.5))
            }
            .frame(width: 44, height: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("scanFaces")
        .disabled(!canStartConfiguredScan)
        .help(scanButtonTooltip)
        .contextMenu { rescanMenuItems }
    }

    private var scanButtonTooltip: String {
        if folderURL == nil {
            return String(localized: "Open a folder with photos to scan for faces.")
        }
        if !hasImages {
            return String(localized: "No photos in this folder to scan.")
        }
        if viewModel.isScanning {
            return String(localized: "Another folder is being face-scanned. Follow or cancel it in Activity.")
        }
        if !scanFacesEnabled && !scanJerseysEnabled {
            return String(localized: "Enable Faces or Jerseys next to Scan to start.")
        }
        if scanJerseysEnabled, viewModel.canAddJerseyNumbers(to: folderURL) {
            return scanFacesEnabled
                ? String(localized: "Scan new photos for faces and add jersey numbers, keeping your face groups and names. Option+click to rescan everything.")
                : String(localized: "Scan for jersey numbers only. Your face groups and names are kept.")
        }
        if scanJerseysEnabled {
            return String(localized: "Scan this folder for faces and jersey numbers (jersey OCR takes longer). Option+click to force a full rescan.")
        }
        return String(localized: "Scan faces in new images. Option+click to force a full face rescan.")
    }

    /// Scan done with both named & unnamed groups → Refine. Auto-merges confident matches,
    /// shows how many were absorbed, then settles into the green checkmark "done" state.
    private var refineButton: some View {
        Button {
            Task {
                let applied = await viewModel.refineAndApplyMatches()
                refinementCount = applied
                didRefine = true
                if applied > 0 {
                    try? await Task.sleep(for: .seconds(5))
                    refinementCount = 0
                }
            }
        } label: {
            ZStack(alignment: .topTrailing) {
                VStack(spacing: 2) {
                    if viewModel.isRefining {
                        ProgressView()
                            .controlSize(.small)
                            .frame(height: 24)
                    } else {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 20))
                            .foregroundStyle(.blue)
                    }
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
        .disabled(viewModel.isRefining)
        .help("Auto-merge unnamed groups into matching named groups")
        .contextMenu { rescanMenuItems }
    }

    /// Refine complete (or nothing to refine) → green checkmark. Hover reveals a Rescan
    /// affordance; clicking scans according to the Face/Jersey toggles (Option-click forces a full rescan).
    private var doneButton: some View {
        Button {
            triggerConfiguredScan()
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
                        .offset(x: 14, y: -14)
                }
                VStack(spacing: 2) {
                    Image(systemName: isHoveringDone ? "arrow.clockwise.circle" : "checkmark.circle.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(isHoveringDone ? Color.accentColor : .green)
                    Text(isHoveringDone ? String(localized: "Scan") : String(localized: "Done"))
                        .font(.system(size: 9.5))
                        .foregroundStyle(isHoveringDone ? Color.accentColor : .secondary)
                }
                .frame(width: 44, height: 48)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHoveringDone = $0 }
        .accessibilityIdentifier("face.scanComplete")
        .disabled(!canStartConfiguredScan)
        .help(scanButtonTooltip)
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
        .disabled(!hasImages || viewModel.isScanning)
        Button("Scan Jerseys Only") {
            guard let folderURL else { return }
            viewModel.addJerseyNumbers(imageURLs: imageURLs.filter { SupportedImageFormats.isSupported(url: $0) }, folderURL: folderURL)
        }
        .disabled(viewModel.isScanning || !viewModel.canAddJerseyNumbers(to: folderURL))
        Button("Rescan Faces + Jerseys (Force Full)") {
            guard let folderURL else { return }
            startFaceAndJerseyScan(viewModel: viewModel, imageURLs: imageURLs, folderURL: folderURL, forceFullScan: true)
        }
        .disabled(!hasImages || viewModel.isScanning)
        Divider()
        Button("Delete Jersey Data…", role: .destructive) {
            showDeleteJerseyDataAlert = true
        }
        .disabled(viewModel.isScanning || !viewModel.folderHasJerseyData)
        Button(viewModel.folderHasJerseyData ? String(localized: "Delete Face & Jersey Data") : String(localized: "Delete Face Data"), role: .destructive) {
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
            OperationIssueDetailsPresenter.present(title: String(localized: "Face Review Unavailable"), message: error.localizedDescription)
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
                if let reviewItemID = FaceRecognitionViewModel.faceReviewItemID(fromDragPayload: string) {
                    // A face or group dragged from a review-queue card: answers that card.
                    vm.dropFaceReviewItem(id: reviewItemID, onGroup: targetID)
                } else if string.hasPrefix("number:") {
                    // A jersey number from the Sports review queue: bind it to this person.
                    if let detectionID = UUID(uuidString: String(string.dropFirst(7))),
                       targetID != FaceRecognitionViewModel.unmatchedGroupID {
                        vm.bindNumberDetection(detectionID, toGroup: targetID)
                    }
                } else if string.hasPrefix("group:") {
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
