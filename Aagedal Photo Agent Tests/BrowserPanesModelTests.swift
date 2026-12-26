import CoreGraphics
import Foundation
import Observation
import Testing
@testable import Aagedal_Photo_Agent

/// `withObservationTracking`'s onChange is @Sendable; it fires synchronously inside the
/// mutating call on this test's actor, so the lock only satisfies the compiler.
private nonisolated final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}

@Suite("Browser panes model")
@MainActor
struct BrowserPanesModelTests {
    private func makeModel() -> BrowserPanesModel {
        BrowserPanesModel(primary: BrowserViewModel(),
                          thumbnailService: ThumbnailService(),
                          fullScreenImageCache: FullScreenImageCache())
    }

    @Test func layoutSummariesFollowTabsSplitsAndClose() throws {
        let model = makeModel()
        let primary = BrowserPaneID(model.primary)
        #expect(model.visiblePaneIDs == [primary])
        #expect(model.groupCount == 1)

        let tab = try #require(model.addTab())
        #expect(model.visiblePaneIDs == [BrowserPaneID(tab)])
        #expect(model.groupCount == 1)

        let split = try #require(model.splitActive(.trailing))
        #expect(model.groupCount == 2)
        #expect(model.visiblePaneIDs == model.tree.visiblePaneIDs)
        #expect(model.visiblePaneIDs.contains(BrowserPaneID(split)))

        model.close(BrowserPaneID(split))
        #expect(model.groupCount == 1)
        #expect(model.visiblePaneIDs == model.tree.visiblePaneIDs)

        model.close(BrowserPaneID(tab))
        #expect(model.visiblePaneIDs == [primary])
    }

    /// Photos dragged from a non-primary grid onto a sidebar folder (bound to the primary pane)
    /// must move through the pane that lists them.
    @Test func sidebarPhotoDropsResolveToTheListingPane() throws {
        let model = makeModel()
        let left = URL(fileURLWithPath: "/tmp/panes-left", isDirectory: true)
        let right = URL(fileURLWithPath: "/tmp/panes-right", isDirectory: true)
        model.primary.currentFolderURL = left
        let split = try #require(model.splitActive(.trailing))
        split.currentFolderURL = right
        let photo = right.appendingPathComponent("a.jpg")

        #expect(model.primary.paneOwningImages?([photo], nil) === split)
        #expect(model.primary.paneOwningImages?([left.appendingPathComponent("b.jpg")], nil) === model.primary)
        #expect(model.primary.paneOwningImages?([URL(fileURLWithPath: "/tmp/elsewhere/c.jpg")], nil) == nil)

        // Two tabs on the same folder: the active one wins.
        let twin = try #require(model.addTab())
        twin.currentFolderURL = right
        model.activate(BrowserPaneID(twin))
        #expect(model.pane(owningImagesAt: [photo]) === twin)
    }

    /// Two inactive panes on the same folder, one hidden behind a tab: a drag from the visible
    /// one must move through it, and with no known source a visible owner beats a hidden one.
    @Test func sidebarPhotoDropsPreferTheDragSourceThenVisiblePanes() throws {
        let model = makeModel()
        let left = URL(fileURLWithPath: "/tmp/panes-left", isDirectory: true)
        let shared = URL(fileURLWithPath: "/tmp/panes-shared", isDirectory: true)
        model.primary.currentFolderURL = left
        // `hidden` is created first so a first-match fallback would pick it.
        let hidden = try #require(model.addTab())
        hidden.currentFolderURL = shared
        model.activate(BrowserPaneID(model.primary))
        let visible = try #require(model.splitActive(.trailing))
        visible.currentFolderURL = shared
        model.activate(BrowserPaneID(model.primary))
        #expect(!model.visiblePanes.contains { $0 === hidden })
        #expect(model.visiblePanes.contains { $0 === visible })
        let photo = shared.appendingPathComponent("a.jpg")

        #expect(model.pane(owningImagesAt: [photo]) === visible)

        visible.draggedImageURLs = [photo]
        let source = try #require(model.primary.paneDraggingImages?())
        #expect(source === visible)
        #expect(model.primary.paneOwningImages?([photo], source) === visible)
        visible.draggedImageURLs = []
        #expect(model.primary.paneDraggingImages?() == nil)
    }

    /// Banners from a pane's file operations show where the user is looking: in the pane while
    /// it's on screen, otherwise in the active pane.
    @Test func fileOperationErrorsFromHiddenPanesReachTheActivePane() throws {
        let model = makeModel()
        let hidden = try #require(model.addTab())
        model.activate(BrowserPaneID(model.primary))
        let visible = try #require(model.splitActive(.trailing))
        model.activate(BrowserPaneID(model.primary))

        visible.folderOperationErrorReporter?("on screen")
        #expect(visible.errorMessage == "on screen")

        hidden.folderOperationErrorReporter?("behind a tab")
        #expect(hidden.errorMessage == nil)
        #expect(model.active.errorMessage == "behind a tab")
    }

    /// A divider drag replaces `tree` every frame; views outside the grid read only the
    /// summaries, which must not invalidate while the arrangement itself is unchanged.
    @Test func resizingSplitsDoesNotInvalidateLayoutSummaries() throws {
        let model = makeModel()
        _ = try #require(model.splitActive(.trailing))
        guard case .split(let split) = model.tree.root else {
            Issue.record("expected a split root")
            return
        }

        let summariesChanged = Flag()
        withObservationTracking {
            _ = model.visiblePaneIDs
            _ = model.groupCount
        } onChange: {
            summariesChanged.set()
        }
        model.setFractions([0.3, 0.7], forSplit: split.id)
        model.setFractions([0.4, 0.6], forSplit: split.id)

        #expect(!summariesChanged.isSet)
        guard case .split(let resized) = model.tree.root else {
            Issue.record("expected a split root")
            return
        }
        #expect(resized.fractions == [0.4, 0.6])
    }

    /// View ▸ Show Next/Previous Tab walk every tab of every group in reading order and wrap.
    @Test func adjacentTabCyclingWalksReadingOrderAndWraps() throws {
        let model = makeModel()
        let primary = BrowserPaneID(model.primary)
        model.activateAdjacentPane(offset: 1)
        #expect(model.activePaneID == primary)

        let tab = BrowserPaneID(try #require(model.addTab()))
        let split = BrowserPaneID(try #require(model.splitActive(.trailing)))
        #expect(model.tree.paneIDs == [primary, tab, split])

        model.activateAdjacentPane(offset: 1)
        #expect(model.activePaneID == primary)
        model.activateAdjacentPane(offset: 1)
        #expect(model.activePaneID == tab)
        model.activateAdjacentPane(offset: -1)
        #expect(model.activePaneID == primary)
        model.activateAdjacentPane(offset: -1)
        #expect(model.activePaneID == split)

        // Cycling onto a background tab brings it to the front of its group.
        model.activateAdjacentPane(offset: 1)
        model.activateAdjacentPane(offset: 1)
        #expect(model.tree.group(containing: tab)?.selectedPaneID == tab)
    }

    /// Any tab (including the initial primary tab) can be closed; closing the primary promotes
    /// the next pane and carries over sidebar state, and closing the last tab opens a fresh empty tab.
    @Test func anyTabCanCloseAndClosingLastTabOpensFreshEmptyTab() throws {
        let model = makeModel()
        let first = model.primary
        let firstID = BrowserPaneID(first)
        let folderA = URL(fileURLWithPath: "/tmp/panes-close-a", isDirectory: true)
        let folderB = URL(fileURLWithPath: "/tmp/panes-close-b", isDirectory: true)
        let favorite = FavoriteFolder(url: folderA, bookmarkData: nil)
        first.currentFolderURL = folderA
        first.favoriteFolders = [favorite]
        first.expandedLocationFolders = [folderA]

        #expect(model.canCloseActivePane)

        // Add a second tab, then close the original primary tab.
        let second = try #require(model.addTab())
        let secondID = BrowserPaneID(second)
        second.currentFolderURL = folderB
        model.activate(firstID)
        #expect(model.canCloseActivePane)

        model.close(firstID)
        #expect(model.panes.count == 1)
        #expect(model.primary === second)
        #expect(model.activePaneID == secondID)
        #expect(model.primary.favoriteFolders == [favorite])
        #expect(model.primary.expandedLocationFolders == [folderA])
        #expect(model.primary.paneOwningImages != nil)

        // Closing the last remaining tab replaces it with a fresh empty tab while keeping sidebar state.
        model.close(secondID)
        #expect(model.panes.count == 1)
        #expect(model.primary !== second)
        #expect(model.primary.currentFolderURL == nil)
        #expect(model.activePaneID == BrowserPaneID(model.primary))
        #expect(model.primary.favoriteFolders == [favorite])
        #expect(model.primary.expandedLocationFolders == [folderA])
        #expect(model.primary.paneOwningImages != nil)
    }

    /// Sidebar folder operations run on the primary pane (it owns the sidebar), which may be a
    /// background tab; their failures must show in the pane the user is looking at.
    @Test func liveIDResolvesOnlyPanesThatAreStillOpen() throws {
        let model = makeModel()
        let tab = try #require(model.addTab())
        #expect(model.liveID(of: tab) == BrowserPaneID(tab))
        model.close(BrowserPaneID(tab))
        #expect(model.liveID(of: tab) == nil)
        #expect(model.liveID(of: nil) == nil)
        #expect(model.liveID(of: BrowserViewModel()) == nil)
    }

    @Test func sidebarFolderErrorsShowInTheActivePane() throws {
        let model = makeModel()
        let parent = URL(fileURLWithPath: "/tmp/panes-sidebar-parent", isDirectory: true)
        let child = parent.appendingPathComponent("child", isDirectory: true)

        model.primary.moveFolder(parent, into: child)
        #expect(model.primary.errorMessage == "Cannot move a folder into its own subfolder.")
        model.primary.errorMessage = nil

        let tab = try #require(model.addTab())
        model.primary.moveFolder(parent, into: child)
        #expect(tab.errorMessage == "Cannot move a folder into its own subfolder.")
        #expect(model.primary.errorMessage == nil)
    }

    /// Sidebar rows and Finder drags use directory URLs, whose `path(percentEncoded:)` ends in
    /// "/"; the own-subfolder guard used to compare `path + "/"` and never matched them.
    @Test func movingAFolderIntoItsOwnSubfolderIsRefusedForDirectoryAndPlainURLs() {
        let model = makeModel()
        let message = "Cannot move a folder into its own subfolder."
        let pairs: [(URL, URL)] = [
            (URL(fileURLWithPath: "/tmp/panes-move-a", isDirectory: true),
             URL(fileURLWithPath: "/tmp/panes-move-a/b/c", isDirectory: true)),
            (URL(fileURLWithPath: "/tmp/panes-move-a"), URL(fileURLWithPath: "/tmp/panes-move-a/b")),
        ]
        for (source, destination) in pairs {
            model.primary.errorMessage = nil
            model.primary.moveFolder(source, into: destination)
            #expect(model.primary.errorMessage == message)
        }
    }

    @Test func draggingSecondTabToPaneEdgeSplitsGroupInGlobalCoordinates() throws {
        let model = makeModel()
        let second = try #require(model.addTab())
        let secondID = BrowserPaneID(second)
        let group = try #require(model.tree.groups.first)

        let drag = BrowserPaneDragState()
        drag.containerFrame = CGRect(x: 200, y: 100, width: 800, height: 600)
        drag.tabBarFrames[group.id] = CGRect(x: 200, y: 100, width: 800, height: 28)
        drag.contentFrames[group.id] = CGRect(x: 200, y: 129, width: 800, height: 571)

        // Drag into the right 25% split zone of the pane in global coordinates.
        drag.update(dragging: secondID, at: CGPoint(x: 920, y: 400), tree: model.tree)
        #expect(drag.target?.groupID == group.id)
        #expect(drag.target?.edge == .trailing)

        let target = try #require(drag.finish())
        model.move(secondID, toGroup: target.groupID, edge: target.edge, tabIndex: target.tabIndex)
        #expect(model.groupCount == 2)

        drag.update(dragging: secondID, at: CGPoint(x: 920, y: 400), tree: model.tree)
        drag.cancel()
        #expect(drag.draggedPaneID == nil)
        #expect(drag.target == nil)
    }

    @Test("Technical metadata cache stays warm for open split folders and prunes closed ones")
    func technicalMetadataCachePrunesOnlyClosedFolders() {
        let state = SidebarTechnicalInspectorState()
        let folderA = URL(fileURLWithPath: "/tmp/split-cache-a", isDirectory: true)
        let folderB = URL(fileURLWithPath: "/tmp/split-cache-b", isDirectory: true)
        let folderC = URL(fileURLWithPath: "/tmp/split-cache-c", isDirectory: true)

        let urlA = folderA.appendingPathComponent("a.jpg")
        let urlB = folderB.appendingPathComponent("b.jpg")
        let urlC = folderC.appendingPathComponent("c.jpg")

        state.technicalMetadataCache[urlA] = TechnicalMetadata(from: ["Model": "Camera A"])
        state.technicalMetadataCache[urlB] = TechnicalMetadata(from: ["Model": "Camera B"])
        state.technicalMetadataCache[urlC] = TechnicalMetadata(from: ["Model": "Camera C"])

        state.pruneCache(keepingFolders: [folderA, folderB])

        #expect(state.technicalMetadataCache[urlA]?.camera == "Camera A")
        #expect(state.technicalMetadataCache[urlB]?.camera == "Camera B")
        #expect(state.technicalMetadataCache[urlC] == nil)
    }

    @Test("FaceRecognitionViewModel restores cached folder face data synchronously across split switches")
    func faceRecognitionWarmCacheRestoresSynchronously() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("face-warm-cache-\(UUID().uuidString)", isDirectory: true)
        let folderA = root.appendingPathComponent("folderA", isDirectory: true)
        let folderB = root.appendingPathComponent("folderB", isDirectory: true)
        try FileManager.default.createDirectory(at: folderA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folderB, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let faceID = UUID()
        let groupID = UUID()
        let photoURL = folderA.appendingPathComponent("sample.jpg")
        let face = DetectedFace(
            id: faceID,
            imageURL: photoURL,
            faceRect: CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2),
            featurePrintData: Data([0, 1, 2, 3]),
            embeddingProvenance: nil,
            groupID: groupID,
            detectedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let group = FaceGroup(
            id: groupID,
            name: "Ada",
            representativeFaceID: faceID,
            faceIDs: [faceID]
        )
        let folderAData = FolderFaceData(
            folderURL: folderA,
            faces: [face],
            groups: [group],
            lastScanDate: Date(timeIntervalSince1970: 1_700_000_000),
            scanComplete: true
        )
        try FaceDataStorageService().saveFaceData(folderAData)

        let viewModel = FaceRecognitionViewModel(
            readService: SwiftExifReadService(),
            writeEngine: SwiftExifWriteEngine()
        )
        viewModel.loadFaceData(for: folderA, cleanupPolicy: .never)
        await viewModel.waitForCurrentFaceDataLoad()
        #expect(viewModel.faceData?.groups.first?.name == "Ada")

        // Switch to folderB (no face data), then back to folderA.
        viewModel.loadFaceData(for: folderB, cleanupPolicy: .never)
        await viewModel.waitForCurrentFaceDataLoad()
        #expect(viewModel.faceData == nil)

        // Switching back to folderA must restore synchronously (before awaiting disk reload).
        viewModel.loadFaceData(for: folderA, cleanupPolicy: .never)
        #expect(viewModel.faceData?.groups.first?.name == "Ada")
        await viewModel.waitForCurrentFaceDataLoad()
        #expect(viewModel.faceData?.groups.first?.name == "Ada")

        // Pruning closed folders clears the warm cache so a closed folder no longer restores synchronously.
        viewModel.loadFaceData(for: folderB, cleanupPolicy: .never)
        await viewModel.waitForCurrentFaceDataLoad()
        viewModel.pruneWarmFolderCache(keeping: [folderB])
        viewModel.loadFaceData(for: folderA, cleanupPolicy: .never)
        #expect(viewModel.faceData == nil)
        await viewModel.waitForCurrentFaceDataLoad()
        #expect(viewModel.faceData?.groups.first?.name == "Ada")
    }

    @Test("DevelopMultiScopeView persists collapsed state and drag-reordered scope order")
    func developMultiScopeCollapseAndReorderPersistence() {
        // Collapsing all scopes encodes cleanly and decodes back to empty.
        let collapsedRaw = DevelopMultiScopeView.encodeModes([])
        #expect(DevelopMultiScopeView.decodeModes(collapsedRaw).isEmpty)

        // Empty/uninitialized raw falls back to default Waveform + Vectorscope.
        #expect(DevelopMultiScopeView.decodeModes("") == [.waveform, .vectorscope])

        // Reordering preserves all 4 scopes without duplicates and round-trips through storage.
        let initial = DevelopMultiScopeView.decodeOrder("")
        #expect(initial == [.waveform, .vectorscope, .parade, .chromaticity])

        let moved = DevelopMultiScopeView.reordered(initial, moving: .chromaticity, to: .waveform)
        #expect(moved == [.chromaticity, .waveform, .vectorscope, .parade])

        let encoded = DevelopMultiScopeView.encodeOrder(moved)
        #expect(DevelopMultiScopeView.decodeOrder(encoded) == moved)
    }

    @Test("BrowserJustifiedRowLayout normalizes non-finite/extreme aspects and avoids narrow single-item letterbox overshoot")
    func justifiedRowLayoutHandlesNonFiniteExtremeAndNarrowRows() throws {
        // Non-finite and non-positive aspect ratios fall back to defaultAspectRatio without NaN.
        let invalidSizes = BrowserJustifiedRowLayout.computeItemSizes(
            aspectRatios: [.nan, .infinity, -.infinity, 0, -2, 0.01, 100],
            containerWidth: 900,
            targetImageHeight: 160,
            interitemSpacing: 8,
            gridPadding: 12,
            cellInnerPadding: 6,
            textAreaHeight: 44
        )
        #expect(invalidSizes.count == 7)
        for size in invalidSizes {
            #expect(size.width.isFinite && size.width > 0)
            #expect(size.height.isFinite && size.height > 0)
        }

        // Single-item wide landscape in a narrow pane must scale height down to match the
        // capped width instead of clamping up to minRowHeight and creating tall letterboxing.
        let narrowSizes = BrowserJustifiedRowLayout.computeItemSizes(
            aspectRatios: [2.4],
            containerWidth: 180,
            targetImageHeight: 160,
            interitemSpacing: 8,
            gridPadding: 12,
            cellInnerPadding: 6,
            textAreaHeight: 44
        )
        let narrow = try #require(narrowSizes.first)
        // usableWidth = 156, horizontalPadding = 12, rawHeight = (156 - 12) / 2.4 = 60
        // cellHeight = 60 + 6 + 44 = 110 (well below minRowHeight 108.8 + 50 = 159).
        #expect(narrow.width <= 156)
        #expect(narrow.height == 110)

        // Extremely narrow container with large padding still stays finite and respects the 24pt floor.
        let floorSizes = BrowserJustifiedRowLayout.computeItemSizes(
            aspectRatios: [2.4],
            containerWidth: 90,
            targetImageHeight: 160,
            interitemSpacing: 8,
            gridPadding: 12,
            cellInnerPadding: 16,
            textAreaHeight: 44
        )
        let floored = try #require(floorSizes.first)
        #expect(floored.width.isFinite && floored.width <= 80)
        // 24pt image height floor + 16pt inner padding + 44pt text area = 84pt.
        #expect(floored.height == 84)

        // An incomplete trailing row matches the preceding full row's scale so identical-aspect
        // photos keep identical cell sizes across every row (including a lone last photo).
        let uniformAspectSizes = BrowserJustifiedRowLayout.computeItemSizes(
            aspectRatios: Array(repeating: 1.5, count: 10),
            containerWidth: 1100,
            targetImageHeight: 200,
            interitemSpacing: 3,
            gridPadding: 8,
            cellInnerPadding: 6,
            textAreaHeight: 44
        )
        #expect(uniformAspectSizes.count == 10)
        let first = try #require(uniformAspectSizes.first)
        let last = try #require(uniformAspectSizes.last)
        #expect(last.height == first.height)
        #expect(abs(last.width - first.width) <= 2)
    }

    @Test("ThumbnailCollectionView.scrollTargetFrame reveals the entire cell and rating/label strip above bottom clearance")
    func scrollTargetFrameRevealsWholeCellAndRatingStrip() {
        let visible = NSRect(x: 0, y: 100, width: 1000, height: 600)
        let clearance: CGFloat = 36 // effective visible Y is 100...664

        // Fully visible above bottom clearance -> no scroll.
        let fullyVisible = NSRect(x: 10, y: 200, width: 200, height: 220)
        #expect(ThumbnailCollectionView.scrollTargetFrame(
            forItemFrame: fullyVisible, visibleRect: visible, contentMaxY: 2000, bottomClearance: clearance
        ) == nil)

        // More than half visible (75% visible), but bottom 40pt (stars/label) sits behind the floating bottom bar -> scrolls down with clearance.
        let bottomClipped = NSRect(x: 10, y: 484, width: 200, height: 220) // maxY = 704 > 664
        let downTarget = ThumbnailCollectionView.scrollTargetFrame(
            forItemFrame: bottomClipped, visibleRect: visible, contentMaxY: 2000, bottomClearance: clearance
        )
        #expect(downTarget == NSRect(x: 10, y: 484, width: 200, height: 256))

        // Final row clamps extra clearance to bounds.maxY.
        let lastRowTarget = ThumbnailCollectionView.scrollTargetFrame(
            forItemFrame: bottomClipped, visibleRect: visible, contentMaxY: 724, bottomClearance: clearance
        )
        #expect(lastRowTarget == NSRect(x: 10, y: 484, width: 200, height: 240))

        // Partially clipped at the top (even if >50% visible) -> scrolls up cleanly to itemFrame without extra downward clearance.
        let topClipped = NSRect(x: 10, y: 50, width: 200, height: 220)
        let upTarget = ThumbnailCollectionView.scrollTargetFrame(
            forItemFrame: topClipped, visibleRect: visible, contentMaxY: 2000, bottomClearance: clearance
        )
        #expect(upTarget == topClipped)

        // Short viewport smaller than a single cell falls back to half-visibility without oscillating.
        let shortVisible = NSRect(x: 0, y: 100, width: 1000, height: 200) // effective height = 164 < 220
        let mostlyVisibleInShort = NSRect(x: 10, y: 110, width: 200, height: 220)
        #expect(ThumbnailCollectionView.scrollTargetFrame(
            forItemFrame: mostlyVisibleInShort, visibleRect: shortVisible, contentMaxY: 2000, bottomClearance: clearance
        ) == nil)
    }

    @Test("Leaving Full Screen keeps the last viewed photo selected and requests scrolling it into view")
    @MainActor
    func leavingFullScreenKeepsLastViewedPhotoSelectedAndRequestsScroll() {
        let model = BrowserViewModel()
        let folder = URL(fileURLWithPath: "/virtual/fullscreen-exit")
        let urls = ["a.jpg", "b.jpg", "c.jpg", "d.jpg"].map { folder.appendingPathComponent($0) }
        model.currentFolderURL = folder
        model.images = urls.map { ImageFile(url: $0) }
        model.batchUpdate {}
        model.applySelection(ids: [urls[0]], active: urls[0])
        model.gridScrollAnchor = GridScrollAnchor(url: urls[0], offset: 0)

        let tokenBefore = model.scrollActiveItemRequestToken
        model.isFullScreen = true
        #expect(model.stepFullScreen(by: 1) == .moved)
        #expect(model.stepFullScreen(by: 1) == .moved)
        #expect(model.fullScreenImage?.url == urls[2])

        model.isFullScreen = false
        #expect(model.selectedImageIDs == [urls[2]])
        #expect(model.lastClickedImageURL == urls[2])
        #expect(model.gridScrollAnchor == nil)
        #expect(model.scrollActiveItemRequestToken == tokenBefore + 1)
    }

    @Test("Promoting a primary pane before favorites finish loading triggers favorites reload")
    func adoptSidebarStateReloadsUnloadedFavorites() async throws {
        let suiteName = "BrowserPanesModelTests.favorites.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let favURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("panes-fav-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: favURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: favURL) }

        let encoded = try JSONEncoder().encode([FavoriteFolder(url: favURL, bookmarkData: nil)])
        defaults.set(encoded, forKey: UserDefaultsKeys.favoriteFolders)

        let oldPrimary = BrowserViewModel(favoritesDefaults: defaults)
        let promoted = BrowserViewModel(favoritesDefaults: defaults)
        #expect(!oldPrimary.hasLoadedFavorites)

        promoted.adoptSidebarState(from: oldPrimary)

        let deadline = ContinuousClock.now + .seconds(5)
        while !promoted.hasLoadedFavorites {
            guard ContinuousClock.now < deadline else {
                Issue.record("Timed out waiting for promoted primary to reload favorites")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(promoted.favoriteFolders.map(\.url.standardizedFileURL) == [favURL.standardizedFileURL])
    }
}
