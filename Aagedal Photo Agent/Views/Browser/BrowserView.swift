import SwiftUI

struct BrowserView: View {
    @Bindable var viewModel: BrowserViewModel
    @State private var extractionVideo: ExtractionVideo?
    @State private var descriptionBatchURLs: [URL] = []
    @State private var showingDescriptionBatch = false
    @FocusState private var searchFieldFocused: Bool
    var faceCount: Int = 0
    var faceGroupCount: Int = 0
    /// Fired when the user clicks into this grid (split-view pane focus).
    var onFocus: (() -> Void)? = nil
    /// Whether this is the active split pane. Only the active pane's grid takes keyboard
    /// focus, since app commands and the full-screen viewer act on the active pane.
    var isActivePane: Bool = true
    /// Whether this pane contributes the filter/sort/search toolbar items. In split view
    /// both panes are in the hierarchy, so only the active one provides them — otherwise
    /// the groups duplicate and overflow into the toolbar's "»" menu.
    var providesToolbar: Bool = true
    /// Routes a file-visibility change through the app-wide setting (all panes + Settings).
    /// Without it the change applies to this pane only.
    var selectFileVisibility: ((BrowserFileVisibility) -> Void)? = nil

    var body: some View {
        browserContent
            .accessibilityIdentifier("browser.workspace")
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
            .toolbar {
                if providesToolbar {
                    ToolbarSpacer(.flexible, placement: .automatic)

                    ToolbarItemGroup(placement: .automatic) {
                        ColorLabelFilterBar(selectedLabels: $viewModel.selectedColorLabels)
                            .disabled(!viewModel.hasImages)
                            .padding(8)
                    }


                    ToolbarItemGroup(placement: .automatic) {
                        StarRatingFilterBar(minimumRating: $viewModel.minimumStarRating)
                            .disabled(!viewModel.hasImages)
                            .padding(8)

                        filterMenu

                    }

                    ToolbarItemGroup(placement: .automatic) {

                        Button {
                            viewModel.sortReversed.toggle()
                        } label: {
                            Image(systemName: viewModel.sortReversed ? "arrow.up" : "arrow.down")
                        }
                        .help(viewModel.sortReversed ? "Sort ascending" : "Sort descending")
                        .accessibilityLabel(
                            viewModel.sortReversed ? "Sort ascending" : "Sort descending"
                        )
                        .disabled(viewModel.sortOrder == .manual)

                        BrowserSortOrderMenu(viewModel: viewModel)

                    }

                    ToolbarItemGroup(placement: .automatic) {
                        searchField
                    }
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
                    faceCount: faceCount,
                    faceGroupCount: faceGroupCount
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
                OperationIssueDetailsPresenter.present(title: "Operation Needs Attention", message: message)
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

    private var filterMenu: some View {
        BrowserFilterMenu(viewModel: viewModel, includesFileVisibility: true)
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            TextField("Search", text: $viewModel.searchText)
                .textFieldStyle(.roundedBorder)
                .frame(width: 200)
                .focused($searchFieldFocused)
                .accessibilityIdentifier("browser.search")
                // Return/Escape hand the keyboard back to the grid so culling keys work
                // again (metadata panel convention: Escape ends editing, keeps the text).
                .onSubmit { returnFocusToGrid() }
                .onKeyPress(.escape) {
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
        searchFieldFocused = false
        viewModel.shouldRestoreGridFocus = true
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
                        Label(order.rawValue, systemImage: "checkmark")
                    } else {
                        Text(order.rawValue)
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                if viewModel.isSortingBySimilarity {
                    ProgressView().controlSize(.small)
                }
                Text(viewModel.sortOrder.rawValue)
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
        .help(viewModel.sortOrder == .similarity
              ? "Sort by visual similarity to \(viewModel.similarityReferenceURL?.lastPathComponent ?? "the first photo"). Select a photo and choose Similarity again to change the reference. Uses original image pixels."
              : "Sort by \(viewModel.sortOrder.rawValue)")
        .accessibilityLabel("Sort order")
        .accessibilityValue(viewModel.similarityScanProgress.map {
            "Similarity, \($0.completed) of \($0.total) photos scanned"
        } ?? viewModel.sortOrder.rawValue)
    }
}

/// Shared filter menu reused by Browser, Metadata Review, and Develop so active filters
/// (including Required Metadata and Missing Field) stay visible and editable everywhere.
struct BrowserFilterMenu: View {
    @Bindable var viewModel: BrowserViewModel
    let includesFileVisibility: Bool

    var body: some View {
        Menu {
            if includesFileVisibility {
                Picker("Show", selection: $viewModel.fileVisibility) {
                    ForEach(BrowserFileVisibility.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                Divider()
            }

            Picker("Person Shown", selection: $viewModel.personShownFilter) {
                ForEach(BrowserViewModel.PersonShownFilter.allCases, id: \.self) { filter in
                    Text(filter.displayName).tag(filter)
                }
            }

            Picker("Edited", selection: $viewModel.editedFilter) {
                ForEach(BrowserViewModel.EditedFilter.allCases, id: \.self) { filter in
                    Text(filter.displayName).tag(filter)
                }
            }

            Picker("Required Metadata", selection: $viewModel.requiredMetadataFilter) {
                ForEach(BrowserViewModel.RequiredMetadataFilter.allCases, id: \.self) { filter in
                    Text(filter.displayName).tag(filter)
                }
            }

            Menu("Missing Field") {
                ForEach(MetadataFieldID.userSelectable, id: \.self) { field in
                    Toggle(field.displayName, isOn: Binding(
                        get: { viewModel.missingFieldFilters.contains(field) },
                        set: { isOn in
                            if isOn { viewModel.missingFieldFilters.insert(field) }
                            else { viewModel.missingFieldFilters.remove(field) }
                        }
                    ))
                }
            }

            Divider()

            Button("Clear Filters") {
                viewModel.clearFilters()
            }
            .disabled(!viewModel.isFilteringActive)
        } label: {
            Label(
                "Filters",
                systemImage: viewModel.isFilteringActive
                    ? "line.3.horizontal.decrease.circle.fill"
                    : "line.3.horizontal.decrease.circle"
            )
        }
        .help("Filter images")
        // In Browser mode, stays enabled for an open folder with nothing visible so "Show"
        // can reveal videos or other files in a photos-empty folder.
        .disabled(includesFileVisibility ? (viewModel.currentFolderURL == nil) : !viewModel.hasImages)
    }
}

/// Isolated overlay host so metadata-load progress, Auto Draft progress, and selection/count
/// updates re-evaluate only this lightweight strip rather than `BrowserView.body` and the grid.
private struct BrowserBottomLeftOverlays: View {
    var viewModel: BrowserViewModel
    let faceCount: Int
    let faceGroupCount: Int

    var body: some View {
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

/// Isolated zoom slider so dragging `thumbnailScale` doesn't invalidate `BrowserView.body`.
private struct BrowserThumbnailScaleSlider: View {
    @Bindable var viewModel: BrowserViewModel

    var body: some View {
        VStack {
            Spacer()
            HStack {
                Spacer()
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
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 6))
                .padding(8)
            }
        }
    }
}
