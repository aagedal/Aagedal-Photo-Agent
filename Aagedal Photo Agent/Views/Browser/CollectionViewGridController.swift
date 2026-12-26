import AppKit
import Observation

/// The photo at the top of a grid's visible area and how far it was scrolled past, so a
/// rebuilt grid (with possibly a different column count) can return to the same place.
nonisolated struct GridScrollAnchor: Equatable, Sendable {
    let url: URL
    let offset: CGFloat
}

/// Computes per-item cell sizes for justified aspect-ratio rows in Organize:
/// every photo in a row shares the same image height and takes width proportional to its
/// displayed aspect ratio so horizontal spacing between actual thumbnails is uniform.
nonisolated enum BrowserJustifiedRowLayout {
    static let defaultAspectRatio: CGFloat = 1.5
    static let minAspectRatio: CGFloat = 0.45
    static let maxAspectRatio: CGFloat = 2.4

    static func clampedAspectRatio(for size: CGSize?) -> CGFloat {
        guard let size,
              size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else {
            return defaultAspectRatio
        }
        return min(max(size.width / size.height, minAspectRatio), maxAspectRatio)
    }

    static func computeItemSizes(
        aspectRatios: [CGFloat],
        containerWidth: CGFloat,
        targetImageHeight: CGFloat,
        interitemSpacing: CGFloat,
        gridPadding: CGFloat,
        cellInnerPadding: CGFloat,
        textAreaHeight: CGFloat
    ) -> [NSSize] {
        guard !aspectRatios.isEmpty else { return [] }
        let normalizedAspects: [CGFloat] = aspectRatios.map { aspect in
            aspect.isFinite && aspect > 0
                ? min(max(aspect, minAspectRatio), maxAspectRatio)
                : defaultAspectRatio
        }
        let usableWidth = max(floor(containerWidth - gridPadding * 2), 80)
        let horizontalPadding = cellInnerPadding * 2
        let minRowHeight = max(targetImageHeight * 0.68, 48)
        let maxRowHeight = targetImageHeight * 1.42

        func solvedRowHeight(aspects: ArraySlice<CGFloat>) -> CGFloat {
            let count = aspects.count
            let fixedOverhead = CGFloat(count) * horizontalPadding + CGFloat(max(count - 1, 0)) * interitemSpacing
            let sumAspect = aspects.reduce(0, +)
            guard sumAspect > 0 else { return targetImageHeight }
            return (usableWidth - fixedOverhead) / sumAspect
        }

        var result: [NSSize] = []
        result.reserveCapacity(normalizedAspects.count)
        var lastFullRowImageHeight: CGFloat?

        var rowStart = 0
        while rowStart < normalizedAspects.count {
            var rowEnd = rowStart
            var naturalWidth: CGFloat = 0

            while rowEnd < normalizedAspects.count {
                let aspect = normalizedAspects[rowEnd]
                let itemNatural = targetImageHeight * aspect + horizontalPadding
                let spacing = rowEnd > rowStart ? interitemSpacing : 0
                let candidateWidth = naturalWidth + spacing + itemNatural

                if rowEnd > rowStart && candidateWidth >= usableWidth {
                    // Choose between packing this item (shrinking row height) or ending the row
                    // before it (growing row height) based on whichever stays closer to target.
                    let heightWithout = solvedRowHeight(aspects: normalizedAspects[rowStart..<rowEnd])
                    let heightWith = solvedRowHeight(aspects: normalizedAspects[rowStart...rowEnd])
                    let errWithout = abs(heightWithout - targetImageHeight)
                    let errWith = abs(heightWith - targetImageHeight)
                    if errWith <= errWithout && heightWith >= minRowHeight {
                        rowEnd += 1
                    }
                    break
                }

                naturalWidth = candidateWidth
                rowEnd += 1
                if naturalWidth >= usableWidth {
                    break
                }
            }

            let isFinalRow = rowEnd == normalizedAspects.count
            let slice = normalizedAspects[rowStart..<rowEnd]
            let count = slice.count
            let rawHeight = solvedRowHeight(aspects: slice)

            let rowImageHeight: CGFloat
            let shouldFillRow: Bool
            let trailingReferenceHeight = lastFullRowImageHeight ?? targetImageHeight
            if count == 1 && rawHeight < minRowHeight {
                // In narrow panes, avoid clamping a single-item row up to minRowHeight,
                // which would create tall vertical letterboxing when width is capped to usableWidth.
                rowImageHeight = max(rawHeight, 24)
                shouldFillRow = true
            } else if isFinalRow && rawHeight > trailingReferenceHeight {
                // Keep an incomplete trailing row at the same scale as preceding full rows
                // (falling back to natural target height if it is the only row) rather than
                // stretching or shrinking leftover photos relative to the rows above.
                rowImageHeight = trailingReferenceHeight
                shouldFillRow = false
            } else {
                rowImageHeight = min(max(rawHeight, minRowHeight), maxRowHeight)
                shouldFillRow = rawHeight <= maxRowHeight
                if !isFinalRow {
                    lastFullRowImageHeight = rowImageHeight
                }
            }

            let cellHeight = (rowImageHeight + cellInnerPadding + textAreaHeight).rounded()
            var rowWidths: [CGFloat] = slice.map { aspect in
                let cellWidth = (rowImageHeight * aspect + horizontalPadding).rounded(.down)
                return max(cellWidth, horizontalPadding + 24)
            }

            // Ensure the row never exceeds usableWidth (preventing NSCollectionViewFlowLayout
            // accidental wrap) and absorb rounding remainder cleanly into the last cell.
            let maxSumWidths = usableWidth - CGFloat(max(count - 1, 0)) * interitemSpacing
            var totalWidths = rowWidths.reduce(0, +)
            if totalWidths > maxSumWidths {
                var excess = totalWidths - maxSumWidths
                for idx in stride(from: rowWidths.count - 1, through: 0, by: -1) where excess > 0 {
                    let minAllowed = horizontalPadding + 24
                    let reduction = min(excess, max(0, rowWidths[idx] - minAllowed))
                    rowWidths[idx] -= reduction
                    excess -= reduction
                }
                totalWidths = rowWidths.reduce(0, +)
            } else if shouldFillRow && totalWidths < maxSumWidths && !rowWidths.isEmpty {
                let remainder = maxSumWidths - totalWidths
                if remainder <= CGFloat(count) * 2 {
                    rowWidths[rowWidths.count - 1] += remainder
                }
            }

            for width in rowWidths {
                result.append(NSSize(width: width, height: cellHeight))
            }
            rowStart = rowEnd
        }

        return result
    }
}

/// NSViewController managing the NSCollectionView with a diffable data source.
final class CollectionViewGridController: NSViewController, NSCollectionViewDelegateFlowLayout, NSCollectionViewPrefetching {

    enum Section { case main }

    let viewModel: BrowserViewModel
    let commandRouter: AppCommandRouter
    /// Called when the user clicks into this grid — split-view container uses it to
    /// mark the pane active.
    var onFocus: (() -> Void)?
    /// Whether this grid belongs to the active split pane. Only the active pane's grid takes
    /// keyboard focus; an inactive pane appearing (e.g. a new split) must not steal it.
    var isActivePane = true {
        didSet {
            let collectionChanged = collectionView?.isActivePane != isActivePane
            collectionView?.isActivePane = isActivePane
            if isActivePane != oldValue || collectionChanged {
                collectionView?.refreshVisibleSelections(scrollToActive: false)
            }
            guard isActivePane, !oldValue else { return }
            // Activated from pane chrome or the tab bar: keyboard follows the active pane.
            DispatchQueue.main.async { [weak self] in self?.takeKeyboardFocusIfAppropriate() }
        }
    }
    var onExtractVideoStills: ((URL) -> Void)?
    var onImproveDescriptions: (() -> Void)?
    private var collectionView: ThumbnailCollectionView!
    private var dataSource: NSCollectionViewDiffableDataSource<Section, URL>!
    private var observationTasks: [Task<Void, Never>] = []
    private var lastSnapshotURLs: [URL] = []
    /// Rows as last handed to the data source, in snapshot order.
    private var lastImages: [ImageFile] = []
    private var lastVisibleOrderVersion: UInt64 = .max
    private var hasAppliedSnapshot = false
    /// `showOriginalThumbnails` as of the last data apply. Flipping it changes no row, so
    /// the row diff alone would leave every visible thumbnail in the old mode.
    private var lastShowOriginalThumbnails: Bool?
    private var lastDataApply: ContinuousClock.Instant?
    /// A grid rebuilt after leaving Develop inherits the active selection, but observation
    /// only reports future changes. Keep this pending until the first laid-out snapshot can
    /// scroll that already-selected image back into view.
    private var needsInitialSelectionRestore = true
    /// Pending until the first laid-out snapshot can restore `viewModel.gridScrollAnchor`.
    /// Selection restore waits for it, so it only scrolls when the photo is still off screen.
    private var needsScrollAnchorRestore = true
    /// In-flight speculative prefetch tasks, keyed by URL so `cancelPrefetchingForItemsAt` can
    /// actually stop work for items the user scrolled past before their decode started.
    private var prefetchTasks: [URL: Task<Void, Never>] = [:]

    private let baseMinWidth: CGFloat = 190
    /// Horizontal gap between thumbnails. Cells fill the row exactly, so this is the actual
    /// gap (not just a floor the layout pads out unevenly).
    private let interitemSpacing: CGFloat = 3
    /// Vertical gap between rows (a touch larger, since each row has a label strip below it).
    private let lineSpacing: CGFloat = 8
    private let gridPadding: CGFloat = 8
    /// Extra bottom inset so the final row's star ratings and color labels scroll cleanly
    /// above the floating folder-stats pill and zoom controls (with or without filenames).
    static let bottomOverlayClearance: CGFloat = 36
    /// Matches ThumbnailItemView's internal padding and label area, so cell-height math lines up.
    private let cellInnerPadding: CGFloat = 6
    private let baseImageHeight: CGFloat = 140
    private var currentTextAreaHeight: CGFloat {
        ThumbnailDisplayLayout.textAreaHeight(showFilenames: viewModel.showFilenames)
    }
    /// Last width we reflowed at, so `viewDidLayout` only re-lays-out on real width changes.
    private var lastLayoutWidth: CGFloat = 0
    /// Displayed aspect ratios learned from loaded/cached thumbnails for justified rows.
    private var cachedAspectRatios: [URL: CGFloat] = [:]
    /// Precomputed cell sizes for the current snapshot when `gridLayoutMode == .justified`.
    private var justifiedItemSizes: [NSSize] = []
    private var aspectReflowTask: Task<Void, Never>?

    init(viewModel: BrowserViewModel, commandRouter: AppCommandRouter) {
        self.viewModel = viewModel
        self.commandRouter = commandRouter
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    deinit {
        for task in observationTasks {
            task.cancel()
        }
        for task in prefetchTasks.values {
            task.cancel()
        }
        aspectReflowTask?.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    /// Set once SwiftUI dismantles the hosting representable. A dismantled grid stops all
    /// observation and prefetch work immediately (rather than whenever ARC gets to it) and must
    /// never touch shared view-model state such as the one-shot reveal request again.
    private(set) var isTornDown = false
    /// Number of data updates this grid has applied (diagnostics/tests).
    private(set) var dataApplyCount = 0

    /// Stops every observation loop and speculative prefetch. Called from
    /// `dismantleNSViewController`, which SwiftUI invokes when the grid is replaced (folder
    /// loads swap it for a progress view, workspace switches remove it).
    func tearDown() {
        guard !isTornDown else { return }
        saveScrollAnchor()
        isTornDown = true
        for task in observationTasks {
            task.cancel()
        }
        observationTasks.removeAll()
        for task in prefetchTasks.values {
            task.cancel()
        }
        prefetchTasks.removeAll()
        aspectReflowTask?.cancel()
        aspectReflowTask = nil
        if let collectionView {
            for item in collectionView.visibleItems() {
                (item as? ThumbnailCollectionViewItem)?.cancelTasks()
            }
            for indexPath in liveIndexPaths() {
                (collectionView.item(at: indexPath) as? ThumbnailCollectionViewItem)?.cancelTasks()
            }
        }
        NotificationCenter.default.removeObserver(self, name: .rawDecodeSettingsDidChange, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didEnterFullScreenNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didExitFullScreenNotification, object: nil)
    }

    // MARK: - View Lifecycle

    override func loadView() {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false

        collectionView = ThumbnailCollectionView()
        collectionView.viewModel = viewModel
        collectionView.commandRouter = commandRouter
        collectionView.onFocus = { [weak self] in self?.onFocus?() }
        collectionView.isActivePane = isActivePane
        collectionView.onExtractVideoStills = { [weak self] url in self?.onExtractVideoStills?(url) }
        collectionView.onImproveDescriptions = { [weak self] in self?.onImproveDescriptions?() }
        collectionView.isSelectable = false // We handle selection ourselves
        collectionView.backgroundColors = [.clear]
        collectionView.delegate = self
        collectionView.prefetchDataSource = self

        let layout = NSCollectionViewFlowLayout()
        layout.minimumInteritemSpacing = interitemSpacing
        layout.minimumLineSpacing = lineSpacing
        layout.sectionInset = NSEdgeInsets(
            top: gridPadding,
            left: gridPadding,
            bottom: gridPadding + Self.bottomOverlayClearance,
            right: gridPadding
        )
        updateLayoutItemSize(layout, scale: viewModel.thumbnailScale)
        collectionView.collectionViewLayout = layout

        collectionView.register(ThumbnailCollectionViewItem.self, forItemWithIdentifier: ThumbnailCollectionViewItem.identifier)

        scrollView.documentView = collectionView

        self.view = scrollView
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        setupDataSource()
        startObservation()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        takeKeyboardFocusIfAppropriate()
        if viewModel.shouldRestoreGridFocus {
            viewModel.shouldRestoreGridFocus = false
        }
        restoreScrollAnchorIfPossible()
        restoreInitialSelectionIfPossible()
        for item in collectionView.visibleItems() {
            (item as? ThumbnailCollectionViewItem)?.refreshVoiceMemoStatus()
        }
    }

    /// Filtering can recreate the grid when results reappear. Preserve an active text editor
    /// (especially toolbar search) instead of interrupting typing. In split view both grids
    /// appear together; only the active pane's grid may take focus.
    private func takeKeyboardFocusIfAppropriate() {
        guard isActivePane,
              !view.isHiddenOrHasHiddenAncestor,
              let window = view.window,
              window.isKeyWindow,
              window.attachedSheet == nil,
              window.firstResponder !== collectionView,
              !(window.firstResponder is NSText),
              !(window.firstResponder is NSTextField) else { return }
        window.makeFirstResponder(collectionView)
    }

    // MARK: - Data Source

    private func setupDataSource() {
        dataSource = NSCollectionViewDiffableDataSource<Section, URL>(
            collectionView: collectionView
        ) { [weak self] collectionView, indexPath, url -> NSCollectionViewItem? in
            guard let self else { return nil }
            let item = collectionView.makeItem(
                withIdentifier: ThumbnailCollectionViewItem.identifier,
                for: indexPath
            ) as? ThumbnailCollectionViewItem
            guard let item else { return nil }

            self.configureItem(item, url: url)
            return item
        }
    }

    private func configureItem(_ item: ThumbnailCollectionViewItem, url: URL) {
        guard let index = viewModel.urlToVisibleIndex[url],
              index < viewModel.visibleImages.count else { return }
        let imageFile = viewModel.visibleImages[index]
        guard imageFile.url == url else { return }

        let data = ThumbnailCellData(from: imageFile)
        let isSelected = viewModel.selectedImageIDs.contains(url)
        let isActive = isSelected && url == viewModel.lastClickedImageURL

        item.onThumbnailSizeResolved = { [weak self] resolvedURL, size in
            self?.recordResolvedThumbnailSize(size, for: resolvedURL)
        }
        item.configure(
            with: data,
            thumbnailService: viewModel.thumbnailService,
            showOriginals: viewModel.showOriginalThumbnails,
            imageFile: imageFile,
            isSelected: isSelected,
            isActive: isActive,
            isActivePane: isActivePane
        )
        item.thumbnailView.onAccessibilityPress = { [weak self] in
            self?.selectItemFromAccessibility(url)
        }
        item.thumbnailView.updateScale(viewModel.thumbnailScale)
        item.thumbnailView.updateDisplayOptions(viewModel.thumbnailDisplayOptions)
    }

    private func selectItemFromAccessibility(_ url: URL) {
        onFocus?()
        collectionView.applyDirectSelection(ids: [url], active: url)
        view.window?.makeFirstResponder(collectionView)
    }

    // MARK: - Observation

    private func startObservation() {
        // Every loop captures the view model, never `self`, across its suspension and
        // re-acquires a weak `self` after each change. Holding `self` while suspended kept every
        // replaced grid alive (and re-applying snapshots) for the rest of the session.
        let viewModel = self.viewModel

        // 1. Data loop — watch visibleImages and showOriginalThumbnails
        observationTasks.append(Task { [weak self] in
            while !Task.isCancelled {
                await awaitObservationChange {
                    _ = viewModel.visibleImages
                    _ = viewModel.showOriginalThumbnails
                }
                // Batch writes publish one row per awaited completion. Apply at most once per
                // display frame so a 2,000-photo rating run doesn't walk the grid per photo;
                // the latest rows are read after the wait, so nothing is dropped.
                let frame = Duration.milliseconds(16)
                if let last = self?.lastDataApply, last.duration(to: .now) < frame {
                    try? await Task.sleep(for: frame - last.duration(to: .now))
                }
                guard !Task.isCancelled, let self, !self.isTornDown else { return }
                self.applyDataUpdate(images: viewModel.visibleImages)
            }
        })

        // 2. Selection loop — watch selectedImageIDs and lastClickedImageURL
        // Uses lightweight DispatchQueue.main.async instead of Task continuations
        // to minimize latency. Direct calls from ThumbnailCollectionView handle
        // keyboard/mouse changes; this catches external selection changes (menus, etc.)
        observeSelection()

        // 3. Layout loop — watch thumbnailScale, gridLayoutMode, and display options
        observationTasks.append(Task { [weak self] in
            while !Task.isCancelled {
                await awaitObservationChange {
                    _ = viewModel.thumbnailScale
                    _ = viewModel.gridLayoutMode
                    _ = viewModel.showFilenames
                    _ = viewModel.colorLabelStyle
                    _ = viewModel.starRatingStyle
                }
                guard !Task.isCancelled, let self, !self.isTornDown else { return }
                self.updateLayout(scale: viewModel.thumbnailScale)
            }
        })

        // 4. Focus loop — watch shouldRestoreGridFocus
        observationTasks.append(Task { [weak self] in
            while !Task.isCancelled {
                await awaitObservationChange {
                    _ = viewModel.shouldRestoreGridFocus
                }
                guard !Task.isCancelled, let self, !self.isTornDown else { return }
                guard viewModel.shouldRestoreGridFocus else { continue }
                self.takeKeyboardFocusIfAppropriate()
                viewModel.shouldRestoreGridFocus = false
            }
        })

        // 5. Explicit reveal loop — ensure the active selected photo (e.g. the last photo viewed
        // in Full Screen) is painted as selected and scrolled fully into view on return.
        observationTasks.append(Task { [weak self] in
            while !Task.isCancelled {
                await awaitObservationChange {
                    _ = viewModel.scrollActiveItemRequestToken
                }
                guard !Task.isCancelled, let self, !self.isTornDown else { return }
                self.collectionView.refreshVisibleSelections(
                    selectedIDs: viewModel.selectedImageIDs,
                    activeURL: viewModel.lastClickedImageURL,
                    scrollToActive: false
                )
                self.scrollActiveItemIntoView()
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.isTornDown else { return }
                    self.scrollActiveItemIntoView()
                }
            }
        })

        // A new RAW decode profile drops the edited-thumbnail cache without changing any
        // row; re-render what is on screen instead of waiting for it to scroll back in.
        NotificationCenter.default.addObserver(
            self, selector: #selector(rawDecodeSettingsDidChange(_:)),
            name: .rawDecodeSettingsDidChange, object: nil
        )
        // Entering or exiting native macOS Full Screen resets the window's first responder
        // away from the grid, which otherwise stops Spacebar and arrow keys from working.
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowFullScreenStateDidChange(_:)),
            name: NSWindow.didEnterFullScreenNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowFullScreenStateDidChange(_:)),
            name: NSWindow.didExitFullScreenNotification, object: nil
        )

        // Trigger initial data load
        applyDataUpdate(images: viewModel.visibleImages)
    }

    @objc private func windowFullScreenStateDidChange(_ notification: Notification) {
        guard !isTornDown,
              let window = view.window,
              notification.object as AnyObject? === window else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isTornDown else { return }
            self.takeKeyboardFocusIfAppropriate()
        }
    }

    @objc private func rawDecodeSettingsDidChange(_ notification: Notification) {
        reconfigureVisibleItems()
    }

    /// Returns all currently instantiated item index paths: both visible items and any
    /// off-screen items AppKit already prepared in `preparedContentRect` ahead of scrolling.
    /// Bounded to O(visible), while ensuring prepared cells never scroll in with stale badges.
    private func liveIndexPaths() -> Set<IndexPath> {
        var paths = collectionView.indexPathsForVisibleItems()
        let prepared = collectionView.preparedContentRect
        if !prepared.isEmpty,
           let layout = collectionView.collectionViewLayout {
            for attrs in layout.layoutAttributesForElements(in: prepared)
                where attrs.representedElementCategory == .item {
                if let indexPath = attrs.indexPath {
                    paths.insert(indexPath)
                }
            }
        }
        return paths
    }

    /// Re-runs cell configuration for every on-screen/prepared item (thumbnail mode or decode
    /// settings changed for all rows at once).
    private func reconfigureVisibleItems() {
        for indexPath in liveIndexPaths() {
            // Index paths follow the applied snapshot, which can lag `visibleImages` inside the
            // update throttle; resolve the URL through the snapshot so no cell shows another photo.
            guard let item = collectionView.item(at: indexPath) as? ThumbnailCollectionViewItem,
                  let url = dataSource.itemIdentifier(for: indexPath) else { continue }
            configureItem(item, url: url)
        }
    }

    /// Lightweight observation for selection changes from external sources (menus, notifications).
    /// Re-registers itself after each change via DispatchQueue.main.async for minimal latency.
    private func observeSelection() {
        withObservationTracking {
            _ = self.viewModel.selectedImageIDs
            _ = self.viewModel.lastClickedImageURL
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                guard let self, !self.isTornDown else { return }
                self.updateVisibleSelections(
                    selectedIDs: self.viewModel.selectedImageIDs,
                    lastClicked: self.viewModel.lastClickedImageURL
                )
                self.observeSelection() // Re-register
            }
        }
    }

    // MARK: - Data Updates

    private func applyDataUpdate(images: [ImageFile]) {
        guard !isTornDown else { return }
        dataApplyCount &+= 1
        lastDataApply = .now
        // Consumed by every data update, so a stale request can't make a later refresh scroll.
        let userInitiated = viewModel.consumeRevealActiveRequest()
        let showOriginals = viewModel.showOriginalThumbnails
        let showOriginalsChanged = lastShowOriginalThumbnails.map { $0 != showOriginals } ?? false
        lastShowOriginalThumbnails = showOriginals
        if hasAppliedSnapshot, reconfigureInPlaceIfOrderUnchanged(images) {
            if showOriginalsChanged {
                cachedAspectRatios.removeAll()
                justifiedItemSizes = []
                reconfigureVisibleItems()
                if viewModel.gridLayoutMode == .justified {
                    scheduleJustifiedReflow()
                }
            }
            return
        }

        if showOriginalsChanged {
            cachedAspectRatios.removeAll()
        }
        if viewModel.gridLayoutMode == .justified {
            justifiedItemSizes = []
        }

        let newURLs = images.map(\.url)
        let oldStates = Dictionary(lastImages.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
        // Only pass currently visible or prepared changed URLs to `snapshot.reloadItems` —
        // uninstantiated off-screen cells read fresh data from `viewModel.visibleImages` when they scroll in.
        let visibleURLs = Set(
            liveIndexPaths().compactMap { dataSource.itemIdentifier(for: $0) }
        )
        var changedURLs: [URL] = []
        if !visibleURLs.isEmpty {
            for image in images where visibleURLs.contains(image.url) {
                if let old = oldStates[image.url], old != image {
                    changedURLs.append(image.url)
                }
            }
        }

        var snapshot = NSDiffableDataSourceSnapshot<Section, URL>()
        snapshot.appendSections([.main])
        snapshot.appendItems(newURLs, toSection: .main)

        if !changedURLs.isEmpty {
            snapshot.reloadItems(changedURLs)
        }

        let isStructuralChange = newURLs != lastSnapshotURLs
        let oldURLSet = Set(lastSnapshotURLs)
        let newURLSet = Set(newURLs)
        // Only animate incremental adds/removes within the same folder. Initial folder loads
        // and full folder replacements snap placeholders onto screen immediately without
        // animating hundreds of cell insertions, and immediately cancel stale folder decodes.
        let isFullReplacement = !hasAppliedSnapshot || oldURLSet.isEmpty || newURLSet.isDisjoint(with: oldURLSet)
        if isFullReplacement {
            for (url, task) in prefetchTasks where !newURLSet.contains(url) {
                task.cancel()
                prefetchTasks.removeValue(forKey: url)
            }
            for item in collectionView.visibleItems() {
                if let cell = item as? ThumbnailCollectionViewItem,
                   let currentURL = cell.currentURL,
                   !newURLSet.contains(currentURL) {
                    cell.cancelTasks()
                }
            }
        }
        let itemsAddedOrRemoved = isStructuralChange && newURLSet != oldURLSet
        let shouldAnimate = hasAppliedSnapshot && itemsAddedOrRemoved && !isFullReplacement
        let keepsActiveInView = hasAppliedSnapshot && isStructuralChange
            && shouldKeepActiveInView(oldURLs: lastSnapshotURLs, userInitiated: userInitiated)
        dataSource.apply(snapshot, animatingDifferences: shouldAnimate) { [weak self] in
            // Diffable-data-source completions can arrive while the surrounding SwiftUI
            // hosting view is still in its layout pass. Forcing AppKit layout here re-enters
            // NSHostingView. Let AppKit finish naturally, then restore the scroll position.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                // Reconcile selection without scrolling back to it when a metadata
                // refresh updates a snapshot while the user is browsing elsewhere.
                ThumbnailCollectionView.refreshSelection(
                    in: Array(self.collectionView.visibleItems()),
                    selectedIDs: self.viewModel.selectedImageIDs,
                    activeURL: self.viewModel.lastClickedImageURL,
                    isActivePane: self.isActivePane
                )
                if showOriginalsChanged { self.reconfigureVisibleItems() }
                self.restoreScrollAnchorIfPossible()
                self.restoreInitialSelectionIfPossible()
                if keepsActiveInView { self.scrollActiveItemIntoView() }
            }
        }

        lastSnapshotURLs = newURLs
        lastImages = images
        lastVisibleOrderVersion = viewModel.visibleOrderVersion
        hasAppliedSnapshot = true
    }

    /// A user-initiated change (sort/filter setting, the user's own rating/label, move or
    /// delete) keeps the selected photo in view. Refreshes, imports and background metadata
    /// re-sorts only follow it when it was on screen before, so a user who scrolled
    /// elsewhere (or is mid-momentum-scroll) is never pulled back.
    private func shouldKeepActiveInView(oldURLs: [URL], userInitiated: Bool) -> Bool {
        guard let activeURL = viewModel.lastClickedImageURL ?? viewModel.selectedImageIDs.first else {
            return false
        }
        if userInitiated { return true }
        guard let oldIndex = oldURLs.firstIndex(of: activeURL),
              let frame = collectionView.collectionViewLayout?
                .layoutAttributesForItem(at: IndexPath(item: oldIndex, section: 0))?.frame,
              let visibleRect = collectionView.enclosingScrollView?.documentVisibleRect else {
            return false
        }
        let intersection = frame.intersection(visibleRect)
        return !intersection.isNull && intersection.height >= frame.height / 2
    }

    /// Scrolls the active photo into view (minimum scroll; no-op when mostly visible).
    /// Resolved through the applied snapshot, which can lag `visibleImages`.
    private func scrollActiveItemIntoView() {
        guard view.window != nil,
              let activeURL = viewModel.lastClickedImageURL ?? viewModel.selectedImageIDs.first,
              let indexPath = dataSource.indexPath(for: activeURL) else { return }
        collectionView.scrollToItemIfNeeded(at: indexPath)
    }

    /// Rating/label/badge updates keep order and membership. Rebuilding and diffing an
    /// n-item snapshot for those is O(n) hashing per update; instead verify order in O(1)
    /// via `visibleOrderVersion` and only diff/reconfigure the currently visible cells.
    /// Off-screen rows read fresh data from `viewModel.visibleImages` when they scroll in.
    private func reconfigureInPlaceIfOrderUnchanged(_ images: [ImageFile]) -> Bool {
        guard images.count == lastImages.count else { return false }
        if viewModel.visibleOrderVersion != lastVisibleOrderVersion {
            for index in images.indices where images[index].url != lastImages[index].url {
                return false
            }
            lastVisibleOrderVersion = viewModel.visibleOrderVersion
        }
        let visibleIndexPaths = liveIndexPaths()
        var reconfiguredAny = false
        for indexPath in visibleIndexPaths {
            let index = indexPath.item
            guard index < images.count, index < lastImages.count else { continue }
            guard images[index] != lastImages[index],
                  let item = collectionView.item(at: indexPath) as? ThumbnailCollectionViewItem
            else { continue }
            configureItem(item, url: images[index].url)
            reconfiguredAny = true
        }
        lastImages = images
        guard reconfiguredAny else { return true }
        // Same post-update selection reconciliation the snapshot path performs.
        ThumbnailCollectionView.refreshSelection(
            in: Array(collectionView.visibleItems()),
            selectedIDs: viewModel.selectedImageIDs,
            activeURL: viewModel.lastClickedImageURL,
            isActivePane: isActivePane
        )
        return true
    }

    // MARK: - Selection Updates

    private func saveScrollAnchor() {
        guard hasAppliedSnapshot, let collectionView, let dataSource,
              let visible = collectionView.enclosingScrollView?.documentVisibleRect,
              visible.size != .zero else { return }
        let layout = collectionView.collectionViewLayout
        let top = collectionView.indexPathsForVisibleItems()
            .compactMap { path in layout?.layoutAttributesForItem(at: path).map { (path, $0.frame) } }
            .filter { $0.1.maxY > visible.minY }
            .min { ($0.1.minY, $0.0.item) < ($1.1.minY, $1.0.item) }
        guard let (indexPath, frame) = top, let url = dataSource.itemIdentifier(for: indexPath) else {
            viewModel.gridScrollAnchor = nil
            return
        }
        viewModel.gridScrollAnchor = GridScrollAnchor(url: url, offset: visible.minY - frame.minY)
    }

    private func restoreScrollAnchorIfPossible() {
        guard needsScrollAnchorRestore else { return }
        guard let anchor = viewModel.gridScrollAnchor else {
            needsScrollAnchorRestore = false
            return
        }
        guard hasAppliedSnapshot, view.window != nil,
              let scrollView = collectionView.enclosingScrollView,
              scrollView.contentView.bounds.size != .zero else { return }
        // A different folder (or a filter that hides the photo): nothing to return to.
        guard let indexPath = dataSource.indexPath(for: anchor.url) else {
            needsScrollAnchorRestore = false
            viewModel.gridScrollAnchor = nil
            return
        }
        guard let frame = collectionView.collectionViewLayout?.layoutAttributesForItem(at: indexPath)?.frame else {
            return
        }
        needsScrollAnchorRestore = false
        viewModel.gridScrollAnchor = nil
        let clip = scrollView.contentView
        let contentHeight = collectionView.collectionViewLayout?.collectionViewContentSize.height
            ?? collectionView.frame.height
        let maxY = max(contentHeight - clip.bounds.height, 0)
        let y = min(max(frame.minY + anchor.offset, 0), maxY)
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y))
        scrollView.reflectScrolledClipView(clip)
    }

    private func restoreInitialSelectionIfPossible() {
        guard needsInitialSelectionRestore, !needsScrollAnchorRestore,
              view.window != nil,
              let scrollView = collectionView.enclosingScrollView,
              scrollView.contentView.bounds.size != .zero,
              let activeURL = viewModel.lastClickedImageURL ?? viewModel.selectedImageIDs.first,
              let index = viewModel.urlToVisibleIndex[activeURL] else {
            return
        }

        let indexPath = IndexPath(item: index, section: 0)
        guard collectionView.numberOfSections > 0,
              index < collectionView.numberOfItems(inSection: 0),
              collectionView.collectionViewLayout?.layoutAttributesForItem(at: indexPath) != nil else {
            return
        }

        collectionView.scrollToItemIfNeeded(at: indexPath)
        needsInitialSelectionRestore = false
    }

    private func updateVisibleSelections(selectedIDs: Set<URL>, lastClicked: URL?) {
        if collectionView.consumeMatchingDirectSelection(selectedIDs: selectedIDs, activeURL: lastClicked) {
            return
        }
        collectionView.refreshVisibleSelections(selectedIDs: selectedIDs, activeURL: lastClicked)
    }

    // MARK: - Layout Updates

    private func updateLayout(scale: Double) {
        guard let layout = collectionView.collectionViewLayout as? NSCollectionViewFlowLayout else { return }
        updateLayoutItemSize(layout, scale: scale)

        // Update scale and display options on visible and prepared off-screen cells so
        // pre-prepared cells never scroll into view with stale display options or scale.
        let displayOptions = viewModel.thumbnailDisplayOptions
        for indexPath in liveIndexPaths() {
            guard let item = collectionView.item(at: indexPath) as? ThumbnailCollectionViewItem else { continue }
            item.thumbnailView.updateScale(scale)
            item.thumbnailView.updateDisplayOptions(displayOptions)
        }

        layout.invalidateLayout()
        // A thumbnail-size change reflows every row; keep the selected photo in view.
        DispatchQueue.main.async { [weak self] in self?.scrollActiveItemIntoView() }
    }

    private func updateLayoutItemSize(_ layout: NSCollectionViewFlowLayout, scale: Double) {
        let width = collectionView?.bounds.width ?? 0
        layout.itemSize = itemSize(forWidth: width, scale: scale)
        lastLayoutWidth = width
        rebuildJustifiedSizesIfNeeded(forWidth: width, scale: scale)
    }

    private func rebuildJustifiedSizesIfNeeded(forWidth containerWidth: CGFloat, scale: Double) {
        guard viewModel.gridLayoutMode == .justified else {
            justifiedItemSizes = []
            return
        }
        let images = viewModel.visibleImages
        let service = viewModel.thumbnailService
        let preferOriginal = viewModel.showOriginalThumbnails
        var aspects: [CGFloat] = []
        aspects.reserveCapacity(images.count)
        for image in images {
            let url = image.url
            if let cached = cachedAspectRatios[url] {
                aspects.append(cached)
            } else if let thumb = service.thumbnail(for: url, preferOriginal: preferOriginal) {
                let ratio = BrowserJustifiedRowLayout.clampedAspectRatio(for: thumb.size)
                cachedAspectRatios[url] = ratio
                aspects.append(ratio)
            } else {
                aspects.append(BrowserJustifiedRowLayout.defaultAspectRatio)
            }
        }
        justifiedItemSizes = BrowserJustifiedRowLayout.computeItemSizes(
            aspectRatios: aspects,
            containerWidth: containerWidth,
            targetImageHeight: baseImageHeight * scale,
            interitemSpacing: interitemSpacing,
            gridPadding: gridPadding,
            cellInnerPadding: cellInnerPadding,
            textAreaHeight: currentTextAreaHeight
        )
    }

    private func recordResolvedThumbnailSize(_ size: NSSize, for url: URL) {
        let ratio = BrowserJustifiedRowLayout.clampedAspectRatio(for: size)
        let previous = cachedAspectRatios[url]
        cachedAspectRatios[url] = ratio
        guard viewModel.gridLayoutMode == .justified else { return }
        if let previous, abs(previous - ratio) < 0.015 { return }
        scheduleJustifiedReflow()
    }

    private func scheduleJustifiedReflow() {
        guard aspectReflowTask == nil else { return }
        aspectReflowTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(32))
            guard let self, !self.isTornDown else { return }
            self.aspectReflowTask = nil
            guard self.viewModel.gridLayoutMode == .justified,
                  let layout = self.collectionView?.collectionViewLayout as? NSCollectionViewFlowLayout else {
                return
            }
            self.rebuildJustifiedSizesIfNeeded(
                forWidth: self.collectionView.bounds.width,
                scale: self.viewModel.thumbnailScale
            )
            layout.invalidateLayout()
        }
    }

    /// Fill-the-row item size: each cell grows so a row's leftover space is absorbed into the
    /// cells (giving uniform `interitemSpacing` gaps and even edges) instead of NSCollectionView
    /// dumping all of it between items. Height grows with width to preserve the image-box aspect.
    private func itemSize(forWidth containerWidth: CGFloat, scale: Double) -> NSSize {
        let target = baseMinWidth * scale
        let available = max(containerWidth - gridPadding * 2, target)
        let columns = max(1, Int((available + interitemSpacing) / (target + interitemSpacing)))
        let itemWidth = ((available - interitemSpacing * CGFloat(columns - 1)) / CGFloat(columns)).rounded(.down)
        let innerWidth = itemWidth - cellInnerPadding * 2
        let boxAspect = (baseMinWidth - cellInnerPadding * 2) / baseImageHeight
        let imageHeight = innerWidth / boxAspect
        let itemHeight = (imageHeight + cellInnerPadding + currentTextAreaHeight).rounded()
        return NSSize(width: itemWidth, height: itemHeight)
    }

    // MARK: - Reflow on width change (window resize, split-divider drag, sidebar toggle)

    override func viewDidLayout() {
        super.viewDidLayout()
        guard let layout = collectionView?.collectionViewLayout as? NSCollectionViewFlowLayout else { return }
        let width = collectionView.bounds.width
        guard abs(width - lastLayoutWidth) > 0.5 else { return }
        lastLayoutWidth = width
        layout.itemSize = itemSize(forWidth: width, scale: viewModel.thumbnailScale)
        rebuildJustifiedSizesIfNeeded(forWidth: width, scale: viewModel.thumbnailScale)
        layout.invalidateLayout()
    }

    // MARK: - NSCollectionViewDelegateFlowLayout

    func collectionView(_ collectionView: NSCollectionView, layout collectionViewLayout: NSCollectionViewLayout, sizeForItemAt indexPath: IndexPath) -> NSSize {
        if viewModel.gridLayoutMode == .justified {
            if justifiedItemSizes.count != viewModel.visibleImages.count {
                rebuildJustifiedSizesIfNeeded(
                    forWidth: collectionView.bounds.width,
                    scale: viewModel.thumbnailScale
                )
            }
            if indexPath.item < justifiedItemSizes.count {
                return justifiedItemSizes[indexPath.item]
            }
        }
        return itemSize(forWidth: collectionView.bounds.width, scale: viewModel.thumbnailScale)
    }

    // MARK: - NSCollectionViewPrefetching

    func collectionView(_ collectionView: NSCollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        guard !isTornDown else { return }
        let service = viewModel.thumbnailService
        let showOriginals = viewModel.showOriginalThumbnails
        for indexPath in indexPaths {
            guard indexPath.item < viewModel.visibleImages.count else { continue }
            let image = viewModel.visibleImages[indexPath.item]
            guard !image.isICloudDownloadPending else { continue }
            let url = image.url
            guard prefetchTasks[url] == nil else { continue }

            let needsOriginal = service.thumbnail(for: url, preferOriginal: showOriginals) == nil
            let settings = image.cameraRawSettings
            let needsEdited = !showOriginals
                && settings?.isEmpty == false
                && !service.hasEditedThumbnail(for: url)
            guard needsOriginal || needsEdited else { continue }
            let orientation = image.exifOrientation

            prefetchTasks[url] = Task { [weak self] in
                if needsOriginal {
                    _ = await service.loadThumbnail(for: url, priority: .prefetch)
                }
                // Pre-render edited thumbnails for images with develop edits, unless the user
                // scrolled this item out of the prefetch window in the meantime.
                if !Task.isCancelled, needsEdited, let settings {
                    _ = await service.renderEditedThumbnail(
                        for: url, settings: settings, exifOrientation: orientation, priority: .prefetch)
                }
                self?.prefetchTasks.removeValue(forKey: url)
            }
        }
    }

    func collectionView(_ collectionView: NSCollectionView, cancelPrefetchingForItemsAt indexPaths: [IndexPath]) {
        for indexPath in indexPaths {
            guard indexPath.item < viewModel.visibleImages.count else { continue }
            let url = viewModel.visibleImages[indexPath.item].url
            prefetchTasks.removeValue(forKey: url)?.cancel()
        }
    }
}
