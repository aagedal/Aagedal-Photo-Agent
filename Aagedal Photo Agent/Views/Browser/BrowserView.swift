import SwiftUI

struct BrowserView: View {
    @Bindable var viewModel: BrowserViewModel
    @AppStorage(UserDefaultsKeys.browserAlwaysShowSubfolders)
    private var alwaysShowSubfolders = false
    @State private var extractionVideo: ExtractionVideo?
    @State private var descriptionBatchURLs: [URL] = []
    @State private var showingDescriptionBatch = false
    /// Active pane receives the shared face view model so only its isolated bottom-left
    /// overlay observes face counts without invalidating `ContentView` or inactive panes.
    var faceRecognitionViewModel: FaceRecognitionViewModel? = nil
    /// Fired when the user clicks into this grid (split-view pane focus).
    var onFocus: (() -> Void)? = nil
    /// Whether this is the active split pane. Only the active pane's grid takes keyboard
    /// focus, since app commands and the full-screen viewer act on the active pane.
    var isActivePane: Bool = true
    /// Routes a file-visibility change through the app-wide setting (all panes + Settings).
    /// Without it the change applies to this pane only.
    var selectFileVisibility: ((BrowserFileVisibility) -> Void)? = nil
    /// Routes sub-folder navigation through the window's editor-commit gate so uncommitted
    /// metadata edits are saved (or prompted) before switching folders.
    var openSubfolder: ((URL) -> Void)? = nil

    var body: some View {
        browserContent
            .accessibilityIdentifier("browser.workspace")
            .overlay(alignment: .top) {
                ContentSearchStatusBanner(viewModel: viewModel)
            }
            // Action failures should not evict a successfully loaded grid. Keep the
            // user's selection and scroll position intact and surface the error as a
            // recoverable banner instead. Folder-load failures still use the dedicated
            // empty-state presentation below because there is no usable grid to preserve.
            .overlay(alignment: .top) {
                if let error = viewModel.errorMessage {
                    errorBanner(error)
                        .padding(12)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.2), value: viewModel.errorMessage)
            // On the whole workspace (not just the grid) so it still shows when the operation
            // emptied the folder, e.g. after moving every photo to .Rejected.
            .overlay(alignment: .bottom) {
                if let notice = viewModel.fileOperationNotice {
                    fileOperationNoticeView(notice)
                        .padding(.bottom, 44)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.2), value: viewModel.fileOperationNotice)
            // Selected photos are what Clean Feed shows and what gets dragged out; read their
            // develop settings now in an isolated observer so selection changes don't invalidate
            // `BrowserView.body` or its toolbar items.
            .background(BrowserSelectionDevelopPrefetchObserver(viewModel: viewModel))
            .sheet(isPresented: $showingDescriptionBatch) {
                BatchDescriptionAssistantView(urls: descriptionBatchURLs, browser: viewModel)
            }
            .sheet(item: $extractionVideo) { video in
                VideoStillExtractionView(url: video.url) {
                    if let folder = viewModel.currentFolderURL { viewModel.loadFolder(url: folder) }
                }
            }
    }

    @ViewBuilder
    private var browserContent: some View {
        if viewModel.isLoading {
            ProgressView("Loading images...")
        } else if !viewModel.hasImages || viewModel.folderLoadErrorMessage != nil {
            // A folder that vanished after loading (ejected card, unmounted share) keeps its
            // rows in memory so editor state survives, but shows this state over the grid.
            if let error = viewModel.folderLoadErrorMessage {
                ContentUnavailableView {
                    Label(
                        error == BrowserViewModel.folderUnavailableMessage
                            ? "Folder Unavailable"
                            : "Couldn’t Open Folder",
                        systemImage: "exclamationmark.triangle"
                    )
                } description: {
                    Text(error)
                } actions: {
                    if let folderURL = viewModel.currentFolderURL {
                        Button("Retry") {
                            if viewModel.isCurrentFolderUnavailable, viewModel.hasImages {
                                // Rescan in place once it's back; rows and editor state stay.
                                Task { await viewModel.retryUnavailableFolder() }
                            } else {
                                viewModel.loadFolder(url: folderURL, revealInSidebar: false)
                            }
                        }
                    }
                    Button("Open Another Folder") {
                        viewModel.openFolder()
                    }
                    Button("Dismiss") {
                        viewModel.folderLoadErrorMessage = nil
                    }
                }
            } else if viewModel.currentFolderURL != nil,
                      viewModel.iCloudDownloadNotice == nil,
                      !viewModel.currentFolderSubfolders.isEmpty {
                emptyFolderSubfoldersView(subfolders: viewModel.currentFolderSubfolders)
            } else {
                ContentUnavailableView {
                    if viewModel.iCloudDownloadNotice != nil {
                        Label("Downloading from iCloud", systemImage: "icloud.and.arrow.down")
                    } else {
                        Label("No Images", systemImage: "photo.on.rectangle.angled")
                    }
                } description: {
                    if let notice = viewModel.iCloudDownloadNotice {
                        Text(notice)
                    } else if viewModel.currentFolderURL == nil {
                        Text("Open a folder to browse images")
                    } else {
                        Text("No supported images found in this folder")
                    }
                } actions: {
                    if viewModel.currentFolderURL != nil,
                       viewModel.iCloudDownloadNotice == nil,
                       viewModel.fileVisibility == .photos {
                        Button("Show Videos & Other Media") {
                            if let selectFileVisibility {
                                selectFileVisibility(.media)
                            } else {
                                viewModel.fileVisibility = .media
                            }
                        }
                    }
                    Button("Open Folder") {
                        viewModel.openFolder()
                    }
                }
            }
        } else {
            VStack(spacing: 0) {
                if alwaysShowSubfolders, !viewModel.currentFolderSubfolders.isEmpty {
                    BrowserSubfoldersBar(
                        subfolders: viewModel.currentFolderSubfolders,
                        onOpenSubfolder: { subfolder in
                            if let openSubfolder {
                                openSubfolder(subfolder)
                            } else {
                                onFocus?()
                                viewModel.loadFolder(url: subfolder, revealInSidebar: true)
                            }
                        }
                    )
                    Divider()
                }
                if let person = viewModel.personShownNameFilter {
                    BrowserPersonFilterBar(name: person) {
                        viewModel.personShownNameFilter = nil
                    }
                    Divider()
                }

                ZStack {
                    CollectionViewGridRepresentable(
                        viewModel: viewModel,
                        onFocus: onFocus,
                        isActivePane: isActivePane,
                        onImproveDescriptions: presentDescriptionBatch,
                        onExtractVideoStills: { url in extractionVideo = ExtractionVideo(url: url) }
                    )

                    // Bottom-left overlays isolated so progress/selection/count ticks don't
                    // invalidate `BrowserView.body` or `CollectionViewGridRepresentable`.
                    BrowserBottomLeftOverlays(
                        viewModel: viewModel,
                        faceRecognitionViewModel: faceRecognitionViewModel
                    )

                    // Thumbnail size slider isolated so dragging doesn't re-evaluate `BrowserView.body`.
                    BrowserThumbnailScaleSlider(viewModel: viewModel)

                    if viewModel.visibleImageCount == 0 {
                        ContentUnavailableView {
                            Label("No Results", systemImage: "magnifyingglass")
                        } description: {
                            Text("No images match the current search or filters.")
                        } actions: {
                            if viewModel.isFilteringActive {
                                Button("Clear Filters") {
                                    viewModel.clearFilters()
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color(nsColor: .windowBackgroundColor))
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func emptyFolderSubfoldersView(subfolders: [URL]) -> some View {
        let folderName = viewModel.currentFolderName ?? viewModel.currentFolderURL?.lastPathComponent ?? String(localized: "This Folder")
        ScrollView {
            VStack(spacing: 18) {
                VStack(spacing: 6) {
                    Image(systemName: "folder")
                        .font(.system(size: 36))
                        .foregroundStyle(.secondary)
                    Text("No Images in \(folderName)")
                        .font(.title3.weight(.semibold))
                    Text(subfolders.count == 1
                         ? "This folder contains 1 sub-folder. Choose one to open:"
                         : "This folder contains \(subfolders.count) sub-folders. Choose one to open:")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 150, maximum: 220), spacing: 10)],
                    spacing: 10
                ) {
                    ForEach(subfolders, id: \.self) { subfolder in
                        BrowserSubfolderSuggestionCard(subfolder: subfolder) {
                            if let openSubfolder {
                                openSubfolder(subfolder)
                            } else {
                                onFocus?()
                                viewModel.loadFolder(url: subfolder, revealInSidebar: true)
                            }
                        }
                    }
                }
                .frame(maxWidth: 720)

                HStack(spacing: 10) {
                    if viewModel.fileVisibility == .photos {
                        Button("Show Videos & Other Media") {
                            if let selectFileVisibility {
                                selectFileVisibility(.media)
                            } else {
                                viewModel.fileVisibility = .media
                            }
                        }
                    }
                    Button("Open Another Folder") {
                        viewModel.openFolder()
                    }
                }
                .controlSize(.regular)
            }
            .padding(28)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func presentDescriptionBatch() {
        descriptionBatchURLs = viewModel.selectedImages.filter { $0.isImageFile }.map(\.url)
        guard !descriptionBatchURLs.isEmpty else { return }
        showingDescriptionBatch = true
    }

    private func fileOperationNoticeView(_ notice: FileOperationNotice) -> some View {
        HStack(spacing: 8) {
            Label(notice.message, systemImage: notice.systemImage)
                .font(.callout)
            if let url = notice.revealURL {
                // Open the folder itself: `.Rejected` is hidden, so selecting it in its parent
                // would show nothing in a default Finder window.
                Button("Reveal in Finder") { NSWorkspace.shared.open(url) }
                    .controlSize(.small)
            }
            Button {
                viewModel.fileOperationNotice = nil
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.plain)
            .help("Dismiss")
            .accessibilityLabel("Dismiss notice")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 6))
        .task(id: notice.id) {
            try? await Task.sleep(for: .seconds(8))
            if viewModel.fileOperationNotice?.id == notice.id {
                viewModel.fileOperationNotice = nil
            }
        }
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(message.components(separatedBy: "\n").first ?? message)
                .font(.callout)
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Details…") {
                OperationIssueDetailsPresenter.present(title: String(localized: "Operation Needs Attention"), message: message)
            }
            .accessibilityLabel("Show complete operation details")
            .accessibilityIdentifier("browser.errorDetails")
            Button {
                viewModel.errorMessage = nil
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.plain)
            .help("Dismiss error")
            .accessibilityLabel("Dismiss error")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: 620)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
        .overlay {
            RoundedRectangle(cornerRadius: 9)
                .stroke(.orange.opacity(0.45), lineWidth: 1)
        }
        .shadow(radius: 5, y: 2)
    }

}

/// Toolbar search field isolated from `ContentView.body` and shared across split panes
/// so switching active split tabs never tears down and recreates `NSToolbar` items.
struct BrowserToolbarSearchField: View {
    @Bindable var viewModel: BrowserViewModel
    var returnsFocusToGrid: Bool = true
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 6) {
            BrowserSearchModeMenu(viewModel: viewModel)

            TextField(
                viewModel.searchMode == .content ? "Describe the photo" : "Search",
                text: $viewModel.searchText
            )
                .textFieldStyle(.roundedBorder)
                .frame(width: 200)
                .help(viewModel.searchMode == .content
                    ? "Find photos by describing what's in them, in any supported language"
                    : "Search filenames, people, keywords, and metadata")
                .focused($isFocused)
                .accessibilityIdentifier("browser.search")
                // Return/Escape hand the keyboard back to the grid so culling keys work
                // again (metadata panel convention: Escape ends editing, keeps the text).
                .onSubmit {
                    guard returnsFocusToGrid else { return }
                    returnFocusToGrid()
                }
                .onKeyPress(.escape) {
                    guard returnsFocusToGrid else { return .ignored }
                    // Escape cancels an input-method composition; let the text view handle it.
                    if (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() == true { return .ignored }
                    returnFocusToGrid()
                    return .handled
                }

            Button {
                viewModel.searchText = ""
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Clear search")
            .accessibilityLabel("Clear image search")
            .opacity(viewModel.searchText.isEmpty ? 0 : 1)
            .disabled(viewModel.searchText.isEmpty)
            .accessibilityHidden(viewModel.searchText.isEmpty)
        }
        .disabled(!viewModel.hasImages)
    }

    private func returnFocusToGrid() {
        isFocused = false
        viewModel.shouldRestoreGridFocus = true
    }
}

/// Chooses what the toolbar search matches: filename/metadata text or image content.
struct BrowserSearchModeMenu: View {
    @Bindable var viewModel: BrowserViewModel
    @Environment(\.openSettingsDestination) private var openSettingsDestination

    var body: some View {
        Menu {
            Picker("Search", selection: $viewModel.searchMode) {
                Text("Filenames & Metadata").tag(BrowserViewModel.SearchMode.metadata)
                Text("Image Content").tag(BrowserViewModel.SearchMode.content)
            }
            .pickerStyle(.inline)

            Divider()

            Toggle("Show All Photos Ranked", isOn: $viewModel.contentSearchShowsAllRanked)
                .disabled(viewModel.searchMode != .content)

            if let openSettingsDestination {
                Button("Content Search Settings…") {
                    openSettingsDestination(.general)
                }
            }
        } label: {
            Image(systemName: viewModel.searchMode == .content ? "sparkle.magnifyingglass" : "magnifyingglass")
        }
        .menuIndicator(.hidden)
        .fixedSize()
        .help(viewModel.searchMode == .content
            ? "Searching image content. Click to change what search matches."
            : "Searching filenames and metadata. Click to search image content instead.")
        .accessibilityLabel("Search mode")
        .accessibilityValue(viewModel.searchMode == .content
            ? String(localized: "Image Content")
            : String(localized: "Filenames & Metadata"))
    }
}

/// A toolbar-safe sort control with an explicit title. A bound `Picker` can lose its selected
/// title in the macOS 27 toolbar and may emit an unintended selection write as focus changes.
/// Menu buttons change the model only when the user actually chooses an item.
struct BrowserSortOrderMenu: View {
    @Bindable var viewModel: BrowserViewModel

    var body: some View {
        Menu {
            ForEach(BrowserViewModel.SortOrder.allCases, id: \.self) { order in
                Button {
                    viewModel.selectSortOrder(order)
                } label: {
                    if order == viewModel.sortOrder {
                        Label(order.browserMenuTitle, systemImage: "checkmark")
                    } else {
                        Text(order.browserMenuTitle)
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                if viewModel.isSortingBySimilarity {
                    ProgressView().controlSize(.small)
                }
                Text(viewModel.sortOrder.browserMenuTitle)
                    .lineLimit(1)
                    .frame(minWidth: 92, alignment: .leading)
                if let progress = viewModel.similarityScanProgress {
                    Text("\(progress.completed) / \(progress.total)")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("\(progress.completed) of \(progress.total) photos scanned")
                }
            }
        }
        .menuIndicator(.visible)
        .fixedSize(horizontal: true, vertical: false)
        .help(sortHelp)
        .accessibilityLabel("Sort order")
        .accessibilityValue(viewModel.similarityScanProgress.map {
            String(localized: "Similarity, \($0.completed) of \($0.total) photos scanned")
        } ?? viewModel.sortOrder.browserMenuTitle)
    }

    private var sortHelp: String {
        guard viewModel.sortOrder == .similarity else {
            return String(localized: "Sort by \(viewModel.sortOrder.browserMenuTitle)")
        }
        let reference = viewModel.similarityReferenceURL?.lastPathComponent
            ?? String(localized: "the first photo")
        return String(localized: "Sort by visual similarity to \(reference). Select a photo and choose Similarity again to change the reference. Uses original image pixels.")
    }
}

/// Shared filter popover reused by Browser, Metadata Review, and Develop so active filters
/// (including Quick Filters, Required Metadata, and Missing Field) stay visible and editable everywhere.
struct BrowserFilterMenu: View {
    @Bindable var viewModel: BrowserViewModel
    let includesFileVisibility: Bool
    var selectFileVisibility: ((BrowserFileVisibility) -> Void)? = nil
    @AppStorage(UserDefaultsKeys.browserAlwaysShowSubfolders)
    private var alwaysShowSubfolders = false
    @State private var isShowingPopover = false

    var body: some View {
        Button {
            isShowingPopover.toggle()
        } label: {
            Label(
                "Filters",
                systemImage: viewModel.isFilteringActive
                    ? "line.3.horizontal.decrease.circle.fill"
                    : "line.3.horizontal.decrease.circle"
            )
            .foregroundStyle(viewModel.isFilteringActive ? Color.accentColor : Color.primary)
        }
        .help("Filter images")
        // In Browser mode, stays enabled for an open folder with nothing visible so "Show"
        // can reveal videos or other files in a photos-empty folder.
        .disabled(includesFileVisibility ? (viewModel.currentFolderURL == nil) : !viewModel.hasImages)
        .popover(isPresented: $isShowingPopover, arrowEdge: .bottom) {
            BrowserFilterPopoverContent(
                viewModel: viewModel,
                includesFileVisibility: includesFileVisibility,
                selectFileVisibility: selectFileVisibility,
                alwaysShowSubfolders: $alwaysShowSubfolders
            )
        }
    }
}

private struct BrowserFilterPopoverContent: View {
    @Bindable var viewModel: BrowserViewModel
    let includesFileVisibility: Bool
    var selectFileVisibility: ((BrowserFileVisibility) -> Void)? = nil
    @Binding var alwaysShowSubfolders: Bool

    @State private var showMoreMissingFields = false
    @State private var hoveredQuickFilter: BrowserViewModel.QuickFilter?
    @State private var isClearHovered = false

    private static let primaryMissingFields: [MetadataFieldID] = [
        .headline, .description, .keywords, .personShown,
        .creator, .copyright, .city, .country,
    ]

    private static let extraMissingFields: [MetadataFieldID] = MetadataFieldID.userSelectable.filter {
        !primaryMissingFields.contains($0)
    }

    private var activeExtraFieldCount: Int {
        Self.extraMissingFields.filter { viewModel.missingFieldFilters.contains($0) }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(BrowserViewModel.QuickFilter.allCases, id: \.self) { filter in
                    quickFilterRow(filter)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 7) {
                segmentedFilterRow(
                    title: "Person Shown",
                    options: [
                        ("Any", BrowserViewModel.PersonShownFilter.any),
                        ("Has Person", .present),
                        ("No Person", .missing),
                    ],
                    selection: $viewModel.personShownFilter
                )
                if let person = viewModel.personShownNameFilter {
                    BrowserPersonFilterBar(name: person) {
                        viewModel.personShownNameFilter = nil
                    }
                }

                segmentedFilterRow(
                    title: "Edited",
                    options: [
                        ("Any", BrowserViewModel.EditedFilter.any),
                        ("Edited", .edited),
                        ("Unedited", .unedited),
                    ],
                    selection: $viewModel.editedFilter
                )

                segmentedFilterRow(
                    title: "Required",
                    options: [
                        ("Any", BrowserViewModel.RequiredMetadataFilter.any),
                        ("Complete", .complete),
                        ("Incomplete", .incomplete),
                    ],
                    selection: $viewModel.requiredMetadataFilter
                )
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Missing Specific Field(s):")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                FlowLayout(spacing: 5) {
                    ForEach(Self.primaryMissingFields, id: \.self) { field in
                        missingFieldChip(field)
                    }
                }

                if !Self.extraMissingFields.isEmpty {
                    let isExpanded = showMoreMissingFields
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            showMoreMissingFields.toggle()
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                            Text(activeExtraFieldCount > 0
                                 ? "More fields (\(activeExtraFieldCount) active)"
                                 : "More fields")
                                .font(.caption2)
                        }
                        .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .onAppear {
                        if activeExtraFieldCount > 0 {
                            showMoreMissingFields = true
                        }
                    }

                    if isExpanded {
                        ScrollView(.vertical) {
                            FlowLayout(spacing: 5) {
                                ForEach(Self.extraMissingFields, id: \.self) { field in
                                    missingFieldChip(field)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 2)
                        }
                        .frame(maxHeight: 112)
                    }
                }
            }

            if includesFileVisibility {
                Divider()

                VStack(alignment: .leading, spacing: 7) {
                    segmentedFilterRow(
                        title: "Show",
                        options: [
                            ("Photos" as LocalizedStringKey, BrowserFileVisibility.photos),
                            ("Media", .media),
                            ("All Files", .all),
                        ],
                        selection: Binding(
                            get: { viewModel.fileVisibility },
                            set: { newValue in
                                guard newValue != viewModel.fileVisibility else { return }
                                if let selectFileVisibility {
                                    selectFileVisibility(newValue)
                                } else {
                                    viewModel.fileVisibility = newValue
                                }
                            }
                        )
                    )

                    Toggle("Always Show Sub-folders", isOn: $alwaysShowSubfolders)
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                        .font(.caption)
                }
            }

            Divider()

            Button {
                viewModel.clearFilters()
            } label: {
                HStack {
                    Text("Clear All Filters")
                        .font(.callout)
                        .fontWeight(.medium)
                    Spacer()
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(isClearHovered && viewModel.isFilteringActive ? Color.primary.opacity(0.08) : Color.clear)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(viewModel.isFilteringActive ? .primary : .tertiary)
            .disabled(!viewModel.isFilteringActive)
            .onHover { hovering in
                isClearHovered = hovering
            }
        }
        .padding(10)
        .frame(width: 314)
    }

    private func quickFilterRow(_ filter: BrowserViewModel.QuickFilter) -> some View {
        let isSelected = viewModel.quickFilter == filter
        let isHovered = hoveredQuickFilter == filter

        return Button {
            viewModel.quickFilter = filter
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "checkmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 14, alignment: .center)
                    .opacity(isSelected ? 1 : 0)

                Text(filter.displayName)
                    .font(.callout)
                    .foregroundStyle(.primary)

                Spacer()
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(isHovered ? Color.primary.opacity(0.08) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering {
                hoveredQuickFilter = filter
            } else if hoveredQuickFilter == filter {
                hoveredQuickFilter = nil
            }
        }
    }

    private func segmentedFilterRow<Value: Equatable>(
        title: LocalizedStringKey,
        options: [(LocalizedStringKey, Value)],
        selection: Binding<Value>
    ) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: 84, alignment: .leading)

            HStack(spacing: 4) {
                ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                    let isSelected = selection.wrappedValue == option.1
                    Button {
                        selection.wrappedValue = option.1
                    } label: {
                        Text(option.0)
                            .font(.caption)
                            .fontWeight(isSelected ? .medium : .regular)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(isSelected ? Color.white : Color.primary.opacity(0.85))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(
                                RoundedRectangle(cornerRadius: 5)
                                    .fill(isSelected ? Color.accentColor : Color.primary.opacity(0.08))
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 5))
                    }
                    .buttonStyle(.plain)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private func missingFieldChip(_ field: MetadataFieldID) -> some View {
        let isSelected = viewModel.missingFieldFilters.contains(field)

        return Button {
            if isSelected {
                viewModel.missingFieldFilters.remove(field)
            } else {
                viewModel.missingFieldFilters.insert(field)
            }
        } label: {
            Text(field.displayName)
                .font(.caption)
                .fontWeight(isSelected ? .medium : .regular)
                .foregroundStyle(isSelected ? Color.white : Color.primary.opacity(0.85))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(isSelected ? Color.accentColor : Color.primary.opacity(0.05))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .strokeBorder(
                            isSelected ? Color.accentColor : Color.primary.opacity(0.16),
                            lineWidth: 0.75
                        )
                )
                .contentShape(RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
    }
}

/// Isolated overlay host so metadata-load progress, Auto Draft progress, and selection/count
/// updates re-evaluate only this lightweight strip rather than `BrowserView.body` and the grid.
private struct BrowserBottomLeftOverlays: View {
    var viewModel: BrowserViewModel
    var faceRecognitionViewModel: FaceRecognitionViewModel?

    var body: some View {
        let faceCount = faceRecognitionViewModel?.faceData?.faces.count ?? 0
        let faceGroupCount = faceRecognitionViewModel?.faceData?.groups.count ?? 0
        VStack(alignment: .leading, spacing: 6) {
            if let sortFeedback = viewModel.sortFeedback {
                Text(sortFeedback)
                    .font(.body.bold())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(.black.opacity(0.75), in: Capsule())
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            if let notice = viewModel.iCloudDownloadNotice {
                Label(notice, systemImage: "icloud.and.arrow.down")
                    .font(.callout)
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 6))
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if viewModel.isPreparingRename {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Preparing rename…").font(.callout)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 6))
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if let progress = viewModel.autoDevelopBatchProgress {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Label(
                            "\(progress.actionName) \(progress.completed)/\(progress.total)",
                            systemImage: "wand.and.stars"
                        )
                        .font(.callout)
                        .monospacedDigit()
                        Spacer(minLength: 8)
                        Button("Cancel") {
                            viewModel.cancelAutoDevelopBatch()
                        }
                        .font(.caption)
                        .buttonStyle(.plain)
                        .foregroundStyle(.red)
                    }
                    if !progress.currentFilename.isEmpty {
                        Text(progress.currentFilename)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    ProgressView(value: progress.fraction)
                }
                .frame(width: 240)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 6))
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .accessibilityLabel(
                    "\(progress.actionName), \(progress.completed) of \(progress.total) images"
                )
            }

            if let progress = viewModel.metadataLoadingProgress {
                VStack(alignment: .leading, spacing: 5) {
                    Label(
                        "Reading metadata \(progress.completed)/\(progress.total)",
                        systemImage: "info.circle"
                    )
                    .font(.callout)
                    ProgressView(value: progress.fraction)
                        .frame(width: 220)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 6))
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .accessibilityLabel(
                    "Reading metadata, \(progress.completed) of \(progress.total) images"
                )
            }

            ImageCountOverlayView(
                totalImageCount: viewModel.imageCount,
                visibleImageCount: viewModel.visibleImageCount,
                isFiltering: viewModel.isFilteringActive,
                selectedCount: viewModel.selectedImageCount,
                faceCount: faceCount,
                faceGroupCount: faceGroupCount
            )
        }
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        .animation(.easeInOut(duration: 0.2), value: viewModel.sortFeedback)
        .animation(.easeInOut(duration: 0.25), value: viewModel.iCloudDownloadNotice)
        .animation(.easeInOut(duration: 0.2), value: viewModel.metadataLoadingProgress)
        .animation(.easeInOut(duration: 0.2), value: viewModel.autoDevelopBatchProgress)
        .animation(.easeInOut(duration: 0.2), value: viewModel.isPreparingRename)
    }
}

/// Isolated observer so selection changes trigger on-demand develop-settings loads
/// without invalidating `BrowserView.body` or `CollectionViewGridRepresentable`.
private struct BrowserSelectionDevelopPrefetchObserver: View {
    var viewModel: BrowserViewModel

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: viewModel.selectedImageIDs) { _, selected in
                let active = viewModel.lastClickedImageURL.map { [$0] } ?? []
                viewModel.ensureDevelopSettingsLoaded(for: active + selected.prefix(24))
            }
    }
}

/// Isolated zoom slider and layout mode toggle so changing `thumbnailScale` or
/// `gridLayoutMode` doesn't invalidate `BrowserView.body`.
private struct BrowserThumbnailScaleSlider: View {
    @Bindable var viewModel: BrowserViewModel

    var body: some View {
        VStack {
            Spacer()
            HStack {
                Spacer()
                HStack(spacing: 6) {
                    HStack(spacing: 2) {
                        Button {
                            viewModel.gridLayoutMode = .uniform
                        } label: {
                            Image(systemName: "square.grid.2x2")
                                .font(.caption2)
                                .foregroundStyle(viewModel.gridLayoutMode == .uniform ? Color.accentColor : Color.secondary)
                                .padding(3)
                                .background(
                                    viewModel.gridLayoutMode == .uniform ? Color.accentColor.opacity(0.16) : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 4)
                                )
                        }
                        .buttonStyle(.plain)
                        .help("Uniform grid")
                        .accessibilityLabel("Uniform grid")
                        .accessibilityAddTraits(viewModel.gridLayoutMode == .uniform ? .isSelected : [])

                        Button {
                            viewModel.gridLayoutMode = .justified
                        } label: {
                            Image(systemName: "rectangle.3.group")
                                .font(.caption2)
                                .foregroundStyle(viewModel.gridLayoutMode == .justified ? Color.accentColor : Color.secondary)
                                .padding(3)
                                .background(
                                    viewModel.gridLayoutMode == .justified ? Color.accentColor.opacity(0.16) : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 4)
                                )
                        }
                        .buttonStyle(.plain)
                        .help("Proportional rows — equal spacing by aspect ratio")
                        .accessibilityLabel("Proportional rows")
                        .accessibilityAddTraits(viewModel.gridLayoutMode == .justified ? .isSelected : [])

                        Menu {
                            Toggle("Show Filenames", isOn: $viewModel.showFilenames)

                            Divider()

                            Picker("Color Labels", selection: $viewModel.colorLabelStyle) {
                                Text("Swatch Below Thumbnail").tag(BrowserColorLabelStyle.bar)
                                Text("Border Around Thumbnail").tag(BrowserColorLabelStyle.border)
                            }

                            Picker("Star Ratings", selection: $viewModel.starRatingStyle) {
                                Text("Separate Stars").tag(BrowserStarRatingStyle.stars)
                                Text("Compact Star with Number").tag(BrowserStarRatingStyle.compact)
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                                .font(.caption2)
                                .foregroundStyle(
                                    (!viewModel.showFilenames || viewModel.colorLabelStyle != .bar || viewModel.starRatingStyle != .stars)
                                        ? Color.accentColor
                                        : Color.secondary
                                )
                                .padding(3)
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .help("Thumbnail display options (filenames, color labels, star ratings)")
                        .accessibilityLabel("Thumbnail display options")
                    }

                    Divider()
                        .frame(height: 14)

                    HStack(spacing: 4) {
                        Image(systemName: "square.grid.3x3")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        Slider(value: $viewModel.thumbnailScale, in: 0.5...2.0, step: 0.1)
                            .frame(width: 120)
                            .accessibilityLabel("Thumbnail size")
                            .accessibilityValue("\(Int((viewModel.thumbnailScale * 100).rounded())) percent")
                        Image(systemName: "square.grid.2x2")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 6))
                .padding(8)
            }
        }
    }
}

/// Clickable folder card shown in the browse pane when an open folder has no images but contains sub-folders.
private struct BrowserSubfolderSuggestionCard: View {
    let subfolder: URL
    let onOpen: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 10) {
                Image(systemName: "folder.fill")
                    .font(.title2)
                    .foregroundStyle(Color.accentColor)
                Text(subfolder.lastPathComponent)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                Color.primary.opacity(isHovering ? 0.09 : 0.045),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(
                        isHovering ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.10),
                        lineWidth: 1
                    )
            )
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help("Open \(subfolder.lastPathComponent)")
        .contextMenu {
            Button("Open") { onOpen() }
            Button("Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([subfolder])
            }
        }
    }
}

/// Compact horizontal strip pinned above the thumbnail grid when "Always show sub-folders" is enabled.
private struct BrowserSubfoldersBar: View {
    let subfolders: [URL]
    let onOpenSubfolder: (URL) -> Void

    var body: some View {
        HStack(spacing: 8) {
            Label("Sub-folders (\(subfolders.count))", systemImage: "folder")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .fixedSize()

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(subfolders, id: \.self) { subfolder in
                        Button {
                            onOpenSubfolder(subfolder)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "folder.fill")
                                    .font(.caption)
                                    .foregroundStyle(Color.accentColor)
                                Text(subfolder.lastPathComponent)
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .stroke(Color.primary.opacity(0.10), lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                        .help("Open \(subfolder.lastPathComponent)")
                        .contextMenu {
                            Button("Open") { onOpenSubfolder(subfolder) }
                            Button("Reveal in Finder") {
                                NSWorkspace.shared.activateFileViewerSelecting([subfolder])
                            }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.65))
    }
}

private extension BrowserViewModel.SortOrder {
    /// Localized menu title; `rawValue` is persisted and stays English.
    var browserMenuTitle: String {
        switch self {
        case .name: String(localized: "Name", comment: "Sort order")
        case .dateCreated: String(localized: "Date Created", comment: "Sort order")
        case .dateModified: String(localized: "Date Modified", comment: "Sort order")
        case .dateAdded: String(localized: "Date Added", comment: "Sort order")
        case .rating: String(localized: "Rating", comment: "Sort order")
        case .label: String(localized: "Label", comment: "Sort order: by colour label")
        case .fileType: String(localized: "File Type", comment: "Sort order")
        case .similarity: String(localized: "Similarity", comment: "Sort order")
        case .manual: String(localized: "Manual", comment: "Sort order")
        }
    }
}


/// Shows that the grid is narrowed to one person (from the guest coverage list), with a way out.
struct BrowserPersonFilterBar: View {
    let name: String
    let onClear: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "person.crop.square")
                .foregroundStyle(.secondary)
            Text(String(localized: "Photos of \(name)", comment: "Browser: the grid only shows photos whose Person Shown names this person"))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Button {
                onClear()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help(String(localized: "Show all photos again"))
            .accessibilityLabel(String(localized: "Stop showing only photos of \(name)"))
        }
        .font(.callout)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
    }
}
