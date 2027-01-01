import AppKit
import Observation

/// NSViewController managing the face group NSCollectionView with diffable data source and observation.
final class FaceGroupCollectionController: NSViewController, NSCollectionViewDelegateFlowLayout {

    enum Section { case main }

    enum FaceGroupItem: Hashable {
        case group(UUID)
    }

    enum NavigationDirection {
        case left, right, up, down
    }

    // MARK: - Dependencies

    let viewModel: FaceRecognitionViewModel
    let selectionState: FaceSelectionState
    let settingsViewModel: SettingsViewModel
    var callbacks = FaceGroupCardCallbacks()

    // MARK: - State

    private(set) var expandedGroupIDs: Set<UUID> = []
    private var collectionView: FaceGroupCollectionView!
    private var dataSource: NSCollectionViewDiffableDataSource<Section, FaceGroupItem>!
    private var observationTasks: [Task<Void, Never>] = []
    private var lastSnapshotGroupIDs: [UUID] = []
    /// The card a review queue last asked to see, and when. A decision in the queue changes the
    /// groups a moment later, which can move the card again, so it is revealed once more after
    /// data updates that soon after the request.
    private var lastRevealRequest: (groupID: UUID, time: Date)?
    /// The new-group card the grid shows now, to notice when the review queue changes it.
    private struct NewGroupKey: Equatable { let name: String; let faceID: UUID }
    private var lastNewGroup: NewGroupKey?
    private var lastGroupStates: [UUID: GroupState] = [:]

    private let maxVisibleFaces = 12
    private let minCardWidth: CGFloat = 300
    private let cardSpacing: CGFloat = 16
    private let gridPadding: CGFloat = 16

    /// Lightweight snapshot of group properties for change detection.
    private struct GroupState: Equatable {
        let name: String?
        let faceCount: Int
        let numberIDs: [UUID]
        let representativeFaceID: UUID
    }

    // MARK: - Init

    init(viewModel: FaceRecognitionViewModel, selectionState: FaceSelectionState, settingsViewModel: SettingsViewModel) {
        self.viewModel = viewModel
        self.selectionState = selectionState
        self.settingsViewModel = settingsViewModel
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError()
    }

    deinit {
        for task in observationTasks {
            task.cancel()
        }
        NotificationCenter.default.removeObserver(self)
    }

    /// Set once SwiftUI dismantles the hosting representable; stops observation immediately.
    private(set) var isTornDown = false

    func tearDown() {
        guard !isTornDown else { return }
        isTornDown = true
        for task in observationTasks {
            task.cancel()
        }
        observationTasks.removeAll()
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

        collectionView = FaceGroupCollectionView()
        collectionView.controller = self
        collectionView.isSelectable = false
        collectionView.backgroundColors = [.clear]

        let layout = FaceGroupWaterfallLayout()
        layout.minColumnWidth = minCardWidth
        layout.interitemSpacing = cardSpacing
        layout.lineSpacing = cardSpacing
        layout.sectionInset = NSEdgeInsets(top: gridPadding, left: gridPadding, bottom: gridPadding, right: gridPadding)
        layout.heightForItem = { [weak self] indexPath, width in
            self?.cardHeight(at: indexPath, width: width) ?? 120
        }
        layout.isFullWidthItem = { [weak self] indexPath in
            self?.isUnmatchedItem(at: indexPath) ?? false
        }
        collectionView.collectionViewLayout = layout

        collectionView.register(FaceGroupCardItem.self, forItemWithIdentifier: FaceGroupCardItem.identifier)
        collectionView.register(NewGroupCardItem.self, forItemWithIdentifier: NewGroupCardItem.identifier)

        // Register as drop target
        collectionView.registerForDraggedTypes([.string])
        collectionView.setDraggingSourceOperationMask(.move, forLocal: true)

        scrollView.documentView = collectionView
        self.view = scrollView
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        collectionView.delegate = self
        setupDataSource()
        startObservation()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(collectionView)
    }

    // MARK: - Data Source

    private func setupDataSource() {
        dataSource = NSCollectionViewDiffableDataSource<Section, FaceGroupItem>(
            collectionView: collectionView
        ) { [weak self] collectionView, indexPath, item -> NSCollectionViewItem? in
            guard let self else { return nil }

            guard case .group(let groupID) = item else { return nil }

            if groupID == FaceSelectionState.newGroupCardID {
                let cell = collectionView.makeItem(withIdentifier: NewGroupCardItem.identifier, for: indexPath)
                    as? NewGroupCardItem
                if let cell, let newGroup = self.selectionState.reviewNewGroup {
                    cell.configure(name: newGroup.name, faceID: newGroup.faceID, viewModel: self.viewModel)
                }
                return cell
            }

            let cell = collectionView.makeItem(
                withIdentifier: FaceGroupCardItem.identifier,
                for: indexPath
            ) as? FaceGroupCardItem
            guard let cell else { return nil }

            if let group = self.viewModel.group(byID: groupID) {
                // Merge external callbacks with internal expand handler
                var cardCallbacks = self.callbacks
                cardCallbacks.onToggleExpand = { [weak self] gid in
                    self?.toggleExpand(groupID: gid)
                }
                let isUnmatched = groupID == FaceRecognitionViewModel.unmatchedGroupID
                cell.configure(
                    group: group,
                    viewModel: self.viewModel,
                    selectionState: self.selectionState,
                    settingsViewModel: self.settingsViewModel,
                    isExpanded: isUnmatched || self.expandedGroupIDs.contains(groupID),
                    callbacks: cardCallbacks
                )
            }
            return cell
        }
    }

    // MARK: - Observation

    private func startObservation() {
        // 1. Data loop — watch sortedGroups and faceData
        // Capture the view model, not `self`, across the suspension so a dismantled controller
        // can deallocate instead of being pinned until the next face-data change.
        let viewModel = self.viewModel
        observationTasks.append(Task { [weak self] in
            while !Task.isCancelled {
                await awaitObservationChange {
                    _ = viewModel.sortedGroups
                    _ = viewModel.faceData
                    _ = viewModel.sortMode
                    _ = viewModel.matchDoubts
                }
                guard !Task.isCancelled, let self, !self.isTornDown else { return }
                self.applyDataUpdate()
            }
        })

        // 2. Selection loop — lightweight DispatchQueue.main.async
        observeSelection()

        // 3. Scroll-to-group requests from face bar, and the review queues' reveal requests
        observeScrollToGroup()
        observeRevealRequests()

        // 4. Focus restoration requests (e.g. after returning from full-screen preview)
        observeFocusRequests()

        // Restore keyboard focus to the face grid after native macOS Full Screen transitions
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowFullScreenStateDidChange(_:)),
            name: NSWindow.didEnterFullScreenNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowFullScreenStateDidChange(_:)),
            name: NSWindow.didExitFullScreenNotification, object: nil
        )

        // Trigger initial data load
        applyDataUpdate()
    }

    @objc private func windowFullScreenStateDidChange(_ notification: Notification) {
        guard !isTornDown,
              let window = view.window,
              notification.object as AnyObject? === window else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isTornDown,
                  !self.view.isHiddenOrHasHiddenAncestor,
                  let window = self.view.window,
                  window.isKeyWindow,
                  window.attachedSheet == nil,
                  !(window.firstResponder is NSText),
                  !(window.firstResponder is NSTextField) else { return }
            window.makeFirstResponder(self.collectionView)
        }
    }

    private func observeSelection() {
        withObservationTracking {
            _ = self.selectionState.selectedFaceIDs
            _ = self.selectionState.focusedFaceID
            _ = self.selectionState.selectedNumberID
            _ = self.selectionState.draggedFaceIDs
            _ = self.selectionState.keyboardArea
            _ = self.selectionState.reviewTarget
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                guard let self, !self.isTornDown else { return }
                let newGroup = self.selectionState.reviewNewGroup.map { NewGroupKey(name: $0.name, faceID: $0.faceID) }
                if newGroup != self.lastNewGroup { self.applyDataUpdate() }
                self.collectionView.refreshVisibleSelections()
                self.observeSelection()
            }
        }
    }

    private func observeScrollToGroup() {
        withObservationTracking {
            _ = self.selectionState.scrollToGroupID
        } onChange: { [weak self] in
            // Delay slightly to let any popover dismissal finish before scrolling
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                guard let self, !self.isTornDown else { return }
                if let groupID = self.selectionState.scrollToGroupID {
                    self.selectionState.scrollToGroupID = nil
                    self.scrollToGroup(groupID)
                }
                self.observeScrollToGroup()
            }
        }
    }

    private func observeRevealRequests() {
        withObservationTracking {
            _ = self.selectionState.revealRequestToken
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                guard let self, !self.isTornDown else { return }
                if let groupID = self.selectionState.revealGroupID {
                    self.lastRevealRequest = (groupID, Date())
                    self.reveal(groupID)
                }
                self.observeRevealRequests()
            }
        }
    }

    private func observeFocusRequests() {
        withObservationTracking {
            _ = self.selectionState.focusRequestToken
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                guard let self, !self.isTornDown else { return }
                if !self.view.isHiddenOrHasHiddenAncestor,
                   let window = self.view.window,
                   window.isKeyWindow,
                   window.attachedSheet == nil,
                   !(window.firstResponder is NSText),
                   !(window.firstResponder is NSTextField) {
                    window.makeFirstResponder(self.collectionView)
                }
                self.observeFocusRequests()
            }
        }
    }

    // MARK: - Data Updates

    private func applyDataUpdate() {
        let groups = viewModel.sortedGroups
        var newGroupIDs = groups.map(\.id)
        var newStates = Dictionary(uniqueKeysWithValues: groups.map { g in
            // Use the VISIBLE face count (after the live sharpness filter) so cards reconfigure
            // when the slider hides/shows faces, not just when the underlying group changes.
            (g.id, GroupState(name: g.name, faceCount: viewModel.faces(in: g).count, numberIDs: viewModel.confirmedNumbers(in: g).map(\.id), representativeFaceID: g.representativeFaceID))
        })
        // The group a jersey review answer would create, among the named groups where it will
        // be once it has its name.
        let newGroup = selectionState.reviewNewGroup
        lastNewGroup = newGroup.map { NewGroupKey(name: $0.name, faceID: $0.faceID) }
        if let newGroup {
            let namedCount = groups.prefix { $0.name != nil }.count
            let index = groups.prefix(namedCount).firstIndex {
                ($0.name ?? "").localizedCaseInsensitiveCompare(newGroup.name) == .orderedDescending
            } ?? namedCount
            newGroupIDs.insert(FaceSelectionState.newGroupCardID, at: index)
            newStates[FaceSelectionState.newGroupCardID] = GroupState(
                name: newGroup.name, faceCount: 1, numberIDs: [], representativeFaceID: newGroup.faceID)
        }

        // Find changed groups (property changes requiring reconfigure).
        // If a card is currently mid-rename (e.g., new faces streaming in during a live scan),
        // update it in place instead of reloading the item so AppKit doesn't tear down its text field.
        var editingCardsByGroupID: [UUID: FaceGroupCardView] = [:]
        for item in collectionView.visibleItems() {
            if let cardItem = item as? FaceGroupCardItem,
               cardItem.cardView.isCurrentlyEditingName,
               let gid = cardItem.cardView.groupID {
                editingCardsByGroupID[gid] = cardItem.cardView
            }
        }

        var changedIDs: [FaceGroupItem] = []
        var inPlaceHeightChanged = false
        if newGroup != nil, let old = lastGroupStates[FaceSelectionState.newGroupCardID],
           old != newStates[FaceSelectionState.newGroupCardID] {
            changedIDs.append(.group(FaceSelectionState.newGroupCardID))
        }
        for group in groups {
            if let old = lastGroupStates[group.id],
               old != newStates[group.id] {
                if let activeCard = editingCardsByGroupID[group.id] {
                    if old.faceCount != newStates[group.id]?.faceCount
                        || old.numberIDs.count != newStates[group.id]?.numberIDs.count {
                        inPlaceHeightChanged = true
                    }
                    var cardCallbacks = self.callbacks
                    cardCallbacks.onToggleExpand = { [weak self] gid in
                        self?.toggleExpand(groupID: gid)
                    }
                    let isUnmatched = group.id == FaceRecognitionViewModel.unmatchedGroupID
                    activeCard.configure(
                        group: group,
                        viewModel: self.viewModel,
                        selectionState: self.selectionState,
                        settingsViewModel: self.settingsViewModel,
                        isExpanded: isUnmatched || self.expandedGroupIDs.contains(group.id),
                        callbacks: cardCallbacks
                    )
                } else {
                    changedIDs.append(.group(group.id))
                }
            }
        }

        var snapshot = NSDiffableDataSourceSnapshot<Section, FaceGroupItem>()
        snapshot.appendSections([.main])
        snapshot.appendItems(newGroupIDs.map { .group($0) }, toSection: .main)

        if !changedIDs.isEmpty {
            snapshot.reloadItems(changedIDs)
        }

        let isStructuralChange = newGroupIDs != lastSnapshotGroupIDs
        let itemsAddedOrRemoved = isStructuralChange && Set(newGroupIDs) != Set(lastSnapshotGroupIDs)
        dataSource.apply(snapshot, animatingDifferences: itemsAddedOrRemoved)

        if inPlaceHeightChanged {
            collectionView.collectionViewLayout?.invalidateLayout()
        }

        lastSnapshotGroupIDs = newGroupIDs
        lastGroupStates = newStates

        // Markers arrive after the cards; update them in place so nothing reloads or flickers.
        for item in collectionView.visibleItems() {
            (item as? FaceGroupCardItem)?.cardView.refreshMatchDoubts()
        }

        beginPendingNameEditIfReady()

        if let request = lastRevealRequest, Date().timeIntervalSince(request.time) < 1.5 {
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isTornDown else { return }
                self.reveal(request.groupID)
            }
        }
    }

    // MARK: - Waterfall Layout Sizing

    /// Natural height for a card at the given resolved width — used by the waterfall layout.
    private func cardHeight(at indexPath: IndexPath, width: CGFloat) -> CGFloat {
        guard case .group(let groupID) = dataSource.itemIdentifier(for: indexPath) else {
            return 120
        }
        if groupID == FaceSelectionState.newGroupCardID {
            // As tall as a group with one face.
            return FaceGroupCardView.computeHeight(faceCount: 1, cardWidth: width, isExpanded: false,
                                                   maxVisibleFaces: maxVisibleFaces)
        }
        let isUnmatched = groupID == FaceRecognitionViewModel.unmatchedGroupID
        let faceCount = viewModel.group(byID: groupID).map {
            viewModel.faces(in: $0).count + viewModel.confirmedNumbers(in: $0).count
        } ?? 0
        // Unmatched group is always expanded.
        let isExpanded = isUnmatched || expandedGroupIDs.contains(groupID)
        return FaceGroupCardView.computeHeight(
            faceCount: faceCount,
            cardWidth: width,
            isExpanded: isExpanded,
            maxVisibleFaces: isUnmatched ? .max : maxVisibleFaces
        )
    }

    private func isUnmatchedItem(at indexPath: IndexPath) -> Bool {
        guard case .group(let groupID) = dataSource.itemIdentifier(for: indexPath) else { return false }
        return groupID == FaceRecognitionViewModel.unmatchedGroupID
    }

    // MARK: - Layout Invalidation on Resize

    /// Set while the user is live-dragging the review sidebar's width. Reflowing the grid on every
    /// pixel makes the cards stutter between column counts, so we hold the current layout steady
    /// during the drag and reflow once when it ends.
    var isResizing = false {
        didSet {
            guard oldValue != isResizing, !isResizing, isViewLoaded else { return }
            collectionView.collectionViewLayout?.invalidateLayout()
        }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        guard !isResizing else { return }
        collectionView.collectionViewLayout?.invalidateLayout()
    }

    // MARK: - Expand/Collapse

    func toggleExpand(groupID: UUID) {
        if expandedGroupIDs.contains(groupID) {
            expandedGroupIDs.remove(groupID)
        } else {
            expandedGroupIDs.insert(groupID)
        }

        // Reload the item and invalidate layout (height changed)
        var snapshot = dataSource.snapshot()
        snapshot.reloadItems([.group(groupID)])
        dataSource.apply(snapshot, animatingDifferences: false)
        collectionView.collectionViewLayout?.invalidateLayout()
    }

    // MARK: - Keyboard Navigation

    func navigateFace(direction: NavigationDirection, shift: Bool) {
        // Shift extends a selection of faces; plain arrows also step through number tiles.
        let allFaces = shift ? allVisibleTiles().filter { !$0.isNumber }.map(\.id) : allVisibleTiles().map(\.id)
        guard !allFaces.isEmpty else { return }

        let fallbackFaceID = allFaces[0]
        let currentFocusID = selectionState.selectedNumberID ?? selectionState.focusedFaceID ?? selectionState.selectedFaceIDs.first ?? fallbackFaceID
        guard let currentIndex = allFaces.firstIndex(of: currentFocusID) else {
            selectTile(fallbackFaceID)
            collectionView.refreshVisibleSelections()
            return
        }

        let columnsPerGroup = 3 // Approximate based on 90px face in ~300px cards
        let newIndex: Int
        switch direction {
        case .left:  newIndex = max(0, currentIndex - 1)
        case .right: newIndex = min(allFaces.count - 1, currentIndex + 1)
        case .up:    newIndex = max(0, currentIndex - columnsPerGroup)
        case .down:  newIndex = min(allFaces.count - 1, currentIndex + columnsPerGroup)
        }

        let newFaceID = allFaces[newIndex]

        if shift {
            selectionState.extendSelection(to: newFaceID, allFaces: allFaces)
        } else {
            selectTile(newFaceID)
        }

        // Update thumbnail replacement selection
        if let faceGroupID = viewModel.face(byID: newFaceID)?.groupID {
            viewModel.selectGroupForThumbnailReplacement(faceGroupID, faceID: newFaceID)
        }

        collectionView.refreshVisibleSelections()
        scrollToFace(newFaceID)
    }

    private func selectTile(_ id: UUID) {
        if viewModel.face(byID: id) != nil {
            selectionState.selectFace(id)
        } else {
            selectionState.selectNumber(id)
        }
    }

    /// The selected number tile and the group card showing it.
    private var selectedNumber: (number: NumberDetection, groupID: UUID)? {
        guard let id = selectionState.selectedNumberID else { return nil }
        for group in viewModel.sortedGroups {
            if let number = viewModel.confirmedNumbers(in: group).first(where: { $0.id == id }) {
                return (number, group.id)
            }
        }
        return nil
    }

    func openFullscreenForSelectedFace() {
        if let selectedNumber {
            callbacks.onOpenFullScreen?(selectedNumber.number.imageURL, selectedNumber.number.id)
            return
        }
        guard let faceID = selectionState.previewTargetFaceID,
              let face = viewModel.face(byID: faceID) else { return }
        callbacks.onOpenFullScreen?(face.imageURL, faceID)
    }

    func deleteSelectedFaces() {
        if let selectedNumber {
            // Same as "Remove" in its menu: the number leaves the group, no face data is deleted.
            viewModel.rejectNumberClaim(selectedNumber.number.id)
            selectionState.selectNumber(nil)
            return
        }
        guard !selectionState.selectedFaceIDs.isEmpty else { return }
        selectionState.isConfirmingFaceDeletion = true
    }

    /// ⌘G moves the selection to a new group; ⇧⌘G also opens the new group's name field.
    func createGroupFromSelection(andName: Bool = false) {
        guard !selectionState.selectedFaceIDs.isEmpty else { return }
        let newGroupID = viewModel.createNewGroup(withFaces: selectionState.selectedFaceIDs)
        selectionState.selectedFaceIDs.removeAll()
        selectionState.focusedFaceID = nil
        if andName, let newGroupID {
            selectionState.pendingNameEditGroupID = newGroupID
        }
    }

    /// Starts inline name editing on the group owning the currently focused face.
    @discardableResult
    func beginEditingFocusedGroupName() -> Bool {
        let focusedGroupID = selectedNumber?.groupID
            ?? selectionState.previewTargetFaceID.flatMap { viewModel.face(byID: $0)?.groupID }
        guard let groupID = focusedGroupID else { return false }
        if selectedNumber == nil, !lastSnapshotGroupIDs.contains(groupID),
           lastSnapshotGroupIDs.contains(FaceRecognitionViewModel.unmatchedGroupID),
           let faceID = selectionState.previewTargetFaceID {
            return nameUnmatchedFaces(focused: faceID)
        }
        return beginEditingName(ofGroup: groupID)
    }

    /// Return on a face in Unmatched Faces: the face (or the selection it's part of) gets a card
    /// of its own with the name field open, so it's named without going through the menu.
    private func nameUnmatchedFaces(focused faceID: UUID) -> Bool {
        let selected = selectionState.selectedFaceIDs
        let faceIDs = selected.contains(faceID) ? selected : [faceID]
        guard let newGroupID = viewModel.createNewGroup(withFaces: faceIDs) else { return false }
        selectionState.selectedFaceIDs.subtract(faceIDs)
        // The grid opens the new card's name field once the card exists.
        selectionState.pendingNameEditGroupID = newGroupID
        return true
    }

    /// Scrolls a group's card into view and opens its name field.
    @discardableResult
    private func beginEditingName(ofGroup groupID: UUID) -> Bool {
        guard groupID != FaceRecognitionViewModel.unmatchedGroupID,
              let index = lastSnapshotGroupIDs.firstIndex(of: groupID) else { return false }
        let indexPath = IndexPath(item: index, section: 0)
        collectionView.scrollToItems(at: [indexPath], scrollPosition: .centeredVertically)
        // A card scrolled in from off screen only exists after layout.
        collectionView.layoutSubtreeIfNeeded()
        if let cardItem = collectionView.item(at: indexPath) as? FaceGroupCardItem {
            cardItem.cardView.beginNameEditing()
            return true
        }
        return false
    }

    /// Opens the name field of a just-created group once its card is in the grid.
    private func beginPendingNameEditIfReady() {
        guard let groupID = selectionState.pendingNameEditGroupID,
              lastSnapshotGroupIDs.contains(groupID) else { return }
        selectionState.pendingNameEditGroupID = nil
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isTornDown else { return }
            self.beginEditingName(ofGroup: groupID)
        }
    }

    /// Assigns the 1-based Folder Priority slot (`1`–`9`) to the currently focused *unnamed* group,
    /// then advances selection to the next unnamed group for rapid mouse-less triage.
    @discardableResult
    func assignPrioritySlotToFocusedUnnamedGroup(_ oneBasedSlot: Int) -> Bool {
        let slots = viewModel.prioritizedPeopleSlots
        guard oneBasedSlot >= 1, oneBasedSlot <= slots.count else { return false }
        guard let faceID = selectionState.previewTargetFaceID,
              let face = viewModel.face(byID: faceID),
              let groupID = face.groupID,
              groupID != FaceRecognitionViewModel.unmatchedGroupID,
              let group = viewModel.group(byID: groupID) else { return false }
        let existingName = group.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard existingName.isEmpty else { return false }

        let nextUnnamedGroupID = nextUnnamedGroup(after: groupID)
        let targetName = slots[oneBasedSlot - 1].person.name
        viewModel.nameGroup(groupID, name: targetName)

        if let nextUnnamedGroupID {
            DispatchQueue.main.async { [weak self] in
                self?.scrollToGroup(nextUnnamedGroupID)
            }
        }
        return true
    }

    private func nextUnnamedGroup(after groupID: UUID) -> UUID? {
        let groups = viewModel.sortedGroups.filter { $0.id != FaceRecognitionViewModel.unmatchedGroupID }
        let unnamed = groups.filter { ($0.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").isEmpty }
        guard let currentIndex = unnamed.firstIndex(where: { $0.id == groupID }) else {
            return unnamed.first?.id
        }
        if currentIndex + 1 < unnamed.count {
            return unnamed[currentIndex + 1].id
        }
        if currentIndex > 0 {
            return unnamed[0].id
        }
        return nil
    }

    // MARK: - Helpers

    /// Every tile on screen or scrolled off it, in card order: a card's faces, then its numbers.
    private func allVisibleTiles() -> [(id: UUID, isNumber: Bool)] {
        var tiles: [(id: UUID, isNumber: Bool)] = []
        for group in viewModel.sortedGroups {
            let faces = viewModel.faces(in: group)
            let isUnmatched = group.id == FaceRecognitionViewModel.unmatchedGroupID
            let isExpanded = isUnmatched || expandedGroupIDs.contains(group.id)
            let visibleFaces = isExpanded ? faces : Array(faces.prefix(maxVisibleFaces))
            tiles += visibleFaces.map { ($0.id, false) }
            let numbers = viewModel.confirmedNumbers(in: group)
            let visibleNumbers = isExpanded ? numbers : Array(numbers.prefix(max(0, maxVisibleFaces - visibleFaces.count)))
            tiles += visibleNumbers.map { ($0.id, true) }
        }
        return tiles
    }

    private func scrollToFace(_ faceID: UUID) {
        // Find which group contains this face and scroll to that item
        guard let groupID = viewModel.face(byID: faceID)?.groupID ?? selectedNumber?.groupID,
              let index = lastSnapshotGroupIDs.firstIndex(of: groupID) else { return }
        let indexPath = IndexPath(item: index, section: 0)
        collectionView.scrollToItems(at: [indexPath], scrollPosition: .centeredVertically)
    }

    /// Scrolls the card a review queue asks about into view, unless it already is. Nothing is
    /// selected and the keyboard stays in the queue. A face left in a group of its own is shown
    /// in Unmatched. A card the grid doesn't have yet is revealed after the data update that
    /// brings it (see `lastRevealRequest`).
    private func reveal(_ groupID: UUID) {
        let displayedID: UUID? = {
            if lastSnapshotGroupIDs.contains(groupID) { return groupID }
            guard let faceID = viewModel.group(byID: groupID)?.faceIDs.first else { return nil }
            return viewModel.sortedGroups.first { $0.faceIDs.contains(faceID) }?.id
        }()
        guard let displayedID,
              let indexPath = dataSource.indexPath(for: .group(displayedID)),
              let scrollView = collectionView.enclosingScrollView,
              let layout = collectionView.collectionViewLayout else { return }
        collectionView.layoutSubtreeIfNeeded()
        guard let frame = layout.layoutAttributesForItem(at: indexPath)?.frame else { return }

        let clipView = scrollView.contentView
        let visible = clipView.documentVisibleRect
        // Room for the face and group counts over the bottom of the grid.
        let margin: CGFloat = 36
        if frame.minY >= visible.minY, frame.maxY <= visible.maxY - margin { return }
        // The top of a card taller than the grid, else the least scrolling that shows all of it.
        let targetY: CGFloat
        if frame.height + margin > visible.height || frame.minY < visible.minY {
            targetY = frame.minY - 8
        } else {
            targetY = frame.maxY + margin - visible.height
        }
        let contentHeight = max(collectionView.frame.height, layout.collectionViewContentSize.height)
        let maxY = max(0, contentHeight - visible.height)
        let origin = NSPoint(x: visible.minX, y: min(max(0, targetY), maxY))
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            clipView.animator().setBoundsOrigin(origin)
        }
    }

    /// Scroll to a group card and select its first face so space-bar works immediately.
    func scrollToGroup(_ groupID: UUID) {
        // The data source knows the new-group card that can sit among the groups. A group just
        // created from a popover may not be in it yet; then sortedGroups is the source of truth.
        guard let indexPath = dataSource.indexPath(for: .group(groupID))
                ?? viewModel.sortedGroups.firstIndex(where: { $0.id == groupID }).map({ IndexPath(item: $0, section: 0) })
        else { return }

        // Ensure layout is current before scrolling
        collectionView.collectionViewLayout?.invalidateLayout()
        collectionView.layoutSubtreeIfNeeded()

        collectionView.scrollToItems(at: [indexPath], scrollPosition: .centeredVertically)

        // Select the first face in this group so keyboard shortcuts work
        if let group = viewModel.group(byID: groupID),
           let firstFace = viewModel.faces(in: group).first {
            selectionState.selectFace(firstFace.id)
            collectionView.refreshVisibleSelections()
        }

        // Ensure the collection view is first responder for keyboard events
        view.window?.makeFirstResponder(collectionView)
    }
}
