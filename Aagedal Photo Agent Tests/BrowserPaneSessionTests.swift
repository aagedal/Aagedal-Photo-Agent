import Foundation
import Testing
@testable import Aagedal_Photo_Agent

private nonisolated final class LockedURLs: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [URL] = []

    func append(_ url: URL) {
        lock.withLock { storage.append(url) }
    }

    var values: [URL] {
        lock.withLock { storage }
    }
}

private nonisolated func makeTestSecurityScopes(
    accessed: LockedURLs? = nil,
    bookmarksByURL: [URL: Data] = [:],
    resolutionsByData: [Data: BrowserFolderSecurityScopeStore.BookmarkResolution] = [:]
) -> BrowserFolderSecurityScopeStore {
    BrowserFolderSecurityScopeStore(
        accessStarter: { url in
            accessed?.append(url)
            return true
        },
        bookmarkCreator: { url in
            bookmarksByURL[BrowserPaneSessionSnapshot.normalizedFolderURL(url)]
        },
        bookmarkResolver: { data in
            resolutionsByData[data]
        }
    )
}

@Suite("Browser pane session persistence")
@MainActor
struct BrowserPaneSessionTests {
    private func makeDefaults() throws -> (UserDefaults, String) {
        let suiteName = "com.aagedal.photo-agent.tests.browser-session.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName)
    }

    private func makeTempDirectory(name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("photo-agent-session-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.standardizedFileURL
    }

    private func makeModel() -> BrowserPanesModel {
        BrowserPanesModel(
            primary: BrowserViewModel(),
            thumbnailService: ThumbnailService(),
            fullScreenImageCache: FullScreenImageCache()
        )
    }

    // MARK: - Snapshot sanitization & encoding

    @Test("Snapshot Codable round-trip preserves nested splits, fractions, tabs, primary, and active pane")
    func snapshotRoundTrip() throws {
        let p0 = UUID(), p1 = UUID(), p2 = UUID(), p3 = UUID()
        let folderA = URL(fileURLWithPath: "/tmp/session-a", isDirectory: true)
        let folderB = URL(fileURLWithPath: "/tmp/session-b", isDirectory: true)
        let folderC = URL(fileURLWithPath: "/tmp/session-c", isDirectory: true)

        let leftGroup = BrowserPaneSessionSnapshot.GroupNode(
            id: UUID(),
            paneIDs: [p0, p1],
            selectedPaneID: p1
        )
        let topRightGroup = BrowserPaneSessionSnapshot.GroupNode(
            id: UUID(),
            paneIDs: [p2],
            selectedPaneID: p2
        )
        let bottomRightGroup = BrowserPaneSessionSnapshot.GroupNode(
            id: UUID(),
            paneIDs: [p3],
            selectedPaneID: p3
        )
        let rightSplit = BrowserPaneSessionSnapshot.SplitNode(
            id: UUID(),
            axis: .vertical,
            children: [.group(topRightGroup), .group(bottomRightGroup)],
            fractions: [0.4, 0.6]
        )
        let rootSplit = BrowserPaneSessionSnapshot.SplitNode(
            id: UUID(),
            axis: .horizontal,
            children: [.group(leftGroup), .split(rightSplit)],
            fractions: [0.35, 0.65]
        )
        let snapshot = BrowserPaneSessionSnapshot(
            panes: [
                .init(id: p0, folderURL: folderA, bookmarkData: Data([0x01])),
                .init(id: p1, folderURL: folderB, bookmarkData: Data([0x02])),
                .init(id: p2, folderURL: folderC, bookmarkData: nil),
                .init(id: p3, folderURL: nil, bookmarkData: nil),
            ],
            primaryPaneID: p0,
            activePaneID: p2,
            root: .split(rootSplit)
        )

        let data = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(BrowserPaneSessionSnapshot.self, from: data)
        #expect(decoded == snapshot)
        #expect(decoded.sanitized(maxPaneCount: 8) == snapshot)
    }

    @Test("Sanitization flattens same-axis splits, drops duplicates/unknowns, caps count, and keeps primary")
    func sanitizationRepairsMalformedSnapshots() throws {
        let p0 = UUID(), p1 = UUID(), p2 = UUID(), p3 = UUID(), unknown = UUID()
        let innerSplit = BrowserPaneSessionSnapshot.SplitNode(
            id: UUID(),
            axis: .horizontal,
            children: [
                .group(.init(id: UUID(), paneIDs: [p1, p1, unknown], selectedPaneID: unknown)),
                .group(.init(id: UUID(), paneIDs: [p2], selectedPaneID: p2)),
            ],
            fractions: [1, 3]
        )
        let emptyGroup = BrowserPaneSessionSnapshot.GroupNode(
            id: UUID(),
            paneIDs: [unknown],
            selectedPaneID: unknown
        )
        let root = BrowserPaneSessionSnapshot.SplitNode(
            id: UUID(),
            axis: .horizontal,
            children: [
                .group(.init(id: UUID(), paneIDs: [p0], selectedPaneID: p0)),
                .split(innerSplit),
                .group(emptyGroup),
                .group(.init(id: UUID(), paneIDs: [p3], selectedPaneID: p3)),
            ],
            fractions: [0.5, 0.5, 0.1, 0.2] // mismatched/unnormalized
        )

        // Cap to 3 panes while requiring primary (p3, which is 4th in reading order) to survive.
        let snapshot = BrowserPaneSessionSnapshot(
            panes: [
                .init(id: p0, folderURL: URL(fileURLWithPath: "/tmp/a/../a", isDirectory: false), bookmarkData: nil),
                .init(id: p1, folderURL: nil, bookmarkData: nil),
                .init(id: p2, folderURL: nil, bookmarkData: nil),
                .init(id: p3, folderURL: nil, bookmarkData: nil),
            ],
            primaryPaneID: p3,
            activePaneID: unknown,
            root: .split(root)
        )

        let sanitized = try #require(snapshot.sanitized(maxPaneCount: 3))
        #expect(sanitized.panes.count == 3)
        #expect(sanitized.primaryPaneID == p3)
        #expect(sanitized.panes.map(\.id) == [p0, p1, p3])
        #expect(sanitized.panes[0].folderURL == URL(fileURLWithPath: "/tmp/a", isDirectory: true))
        guard case .split(let split) = sanitized.root else {
            Issue.record("Expected flattened horizontal split")
            return
        }
        #expect(split.axis == .horizontal)
        #expect(split.children.count == 3)
        let total = split.fractions.reduce(0, +)
        #expect(abs(total - 1.0) < 1e-9)
        #expect(sanitized.panes.contains { $0.id == sanitized.activePaneID })
    }

    @Test("Empty or completely invalid snapshot sanitizes to nil")
    func invalidSnapshotSanitizesToNil() {
        let missingID = UUID()
        let snapshot = BrowserPaneSessionSnapshot(
            panes: [],
            primaryPaneID: missingID,
            activePaneID: missingID,
            root: .group(.init(id: UUID(), paneIDs: [missingID], selectedPaneID: missingID))
        )
        #expect(snapshot.sanitized(maxPaneCount: 8) == nil)
    }

    @Test("Browser pane session key stays local and is excluded from iCloud preference sync")
    func sessionKeyExcludedFromCloudSync() {
        #expect(!PreferencesSyncService.syncedKeys.contains(UserDefaultsKeys.browserPaneSession))
    }

    // MARK: - Store bookmarks, stale refresh, unavailable folders, debounce

    @Test("Store resolves stale bookmarks to moved folders, retains security scope, and drops gone folders")
    func storeResolvesStaleBookmarksAndHandlesUnavailableFolders() async throws {
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let original = URL(fileURLWithPath: "/tmp/session-original", isDirectory: true)
        let moved = URL(fileURLWithPath: "/tmp/session-moved", isDirectory: true)
        let gone = URL(fileURLWithPath: "/tmp/session-unmounted", isDirectory: true)
        let staleBookmark = Data([0x10])
        let refreshedBookmark = Data([0x20])

        let p0 = UUID(), p1 = UUID()
        let persisted = BrowserPaneSessionSnapshot(
            panes: [
                .init(id: p0, folderURL: original, bookmarkData: staleBookmark),
                .init(id: p1, folderURL: gone, bookmarkData: Data([0x30])),
            ],
            primaryPaneID: p0,
            activePaneID: p0,
            root: .group(.init(id: UUID(), paneIDs: [p0, p1], selectedPaneID: p0))
        )
        defaults.set(try JSONEncoder().encode(persisted), forKey: UserDefaultsKeys.browserPaneSession)

        let accessed = LockedURLs()
        let scopes = makeTestSecurityScopes(
            accessed: accessed,
            bookmarksByURL: [moved: refreshedBookmark],
            resolutionsByData: [staleBookmark: .init(url: moved, isStale: true)]
        )

        let store = BrowserPaneSessionStore(
            defaults: defaults,
            securityScopes: scopes,
            folderAvailability: { url in
                url == moved ? .available : .gone
            }
        )

        let resolution = try #require(await store.resolveForRestore())
        #expect(accessed.values == [moved])
        #expect(resolution.didRefreshBookmarks)
        #expect(resolution.hadUnavailableFolders)
        #expect(resolution.snapshot.panes[0].folderURL == moved)
        #expect(resolution.snapshot.panes[0].bookmarkData == refreshedBookmark)
        // Missing/unmounted folder leaves its tab slot empty while preserving the tab layout.
        #expect(resolution.snapshot.panes[1].folderURL == nil)
        #expect(resolution.snapshot.panes[1].bookmarkData == nil)
    }

    @Test("Debounced saves flush synchronously on window close or termination")
    func debouncedSaveFlushesImmediately() throws {
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = BrowserPaneSessionStore(
            defaults: defaults,
            securityScopes: makeTestSecurityScopes(),
            saveDebounceDuration: .seconds(60)
        )

        let p0 = UUID(), p1 = UUID()
        let snapshot = BrowserPaneSessionSnapshot(
            panes: [
                .init(id: p0, folderURL: nil, bookmarkData: nil),
                .init(id: p1, folderURL: nil, bookmarkData: nil),
            ],
            primaryPaneID: p0,
            activePaneID: p1,
            root: .split(.init(
                id: UUID(),
                axis: .horizontal,
                children: [
                    .group(.init(id: UUID(), paneIDs: [p0], selectedPaneID: p0)),
                    .group(.init(id: UUID(), paneIDs: [p1], selectedPaneID: p1)),
                ],
                fractions: [0.3, 0.7]
            ))
        )

        store.save(snapshot, debounced: true)
        // Not written yet while debounce timer is pending.
        #expect(store.loadRawSnapshot() == nil)

        store.flushPendingSave()
        let loaded = try #require(store.loadRawSnapshot())
        #expect(loaded == snapshot)
    }

    // MARK: - End-to-end BrowserPanesModel save & restore

    @Test("Full tab/split layout, fractions, active pane, primary placement, and open folders survive relaunch")
    func fullLayoutAndFoldersRoundTripAcrossRelaunch() async throws {
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let folderA = try makeTempDirectory(name: "A")
        let folderB = try makeTempDirectory(name: "B")
        let folderC = try makeTempDirectory(name: "C")
        let folderD = try makeTempDirectory(name: "D")
        defer {
            for folder in [folderA, folderB, folderC, folderD] {
                try? FileManager.default.removeItem(at: folder)
            }
        }

        let bookmarkMap: [URL: Data] = [
            folderA: Data([0xA1]),
            folderB: Data([0xB2]),
            folderC: Data([0xC3]),
            folderD: Data([0xD4]),
        ]
        let resolutionMap: [Data: BrowserFolderSecurityScopeStore.BookmarkResolution] = [
            Data([0xA1]): .init(url: folderA, isStale: false),
            Data([0xB2]): .init(url: folderB, isStale: false),
            Data([0xC3]): .init(url: folderC, isStale: false),
            Data([0xD4]): .init(url: folderD, isStale: false),
        ]
        let scopes = makeTestSecurityScopes(
            bookmarksByURL: bookmarkMap,
            resolutionsByData: resolutionMap
        )

        let saveStore = BrowserPaneSessionStore(defaults: defaults, securityScopes: scopes)

        // Session 1: build a multi-group, nested-split layout where the primary pane is a hidden tab.
        let model1 = makeModel()
        model1.attachSessionStore(saveStore)
        let initialRestored = await model1.restoreSavedSession()
        #expect(initialRestored == nil)

        model1.primary.currentFolderURL = folderA
        let leftTab2 = try #require(model1.addTab())
        leftTab2.currentFolderURL = folderB
        let rightTop = try #require(model1.splitActive(.trailing))
        rightTop.currentFolderURL = folderC
        let rightBottom = try #require(model1.splitActive(.bottom))
        rightBottom.currentFolderURL = folderD
        _ = try #require(model1.addTab()) // empty tab beside rightBottom
        model1.activate(BrowserPaneID(rightBottom))

        // Customize root split fractions and flush.
        guard case .split(let rootSplit1) = model1.tree.root else {
            Issue.record("Expected horizontal split at root")
            return
        }
        model1.setFractions([0.35, 0.65], forSplit: rootSplit1.id)
        model1.flushPendingSessionSave()
        await saveStore.waitForPendingBookmarks()

        // Session 2: relaunch with a fresh BrowserPanesModel and fresh store reading the same defaults.
        let restoreStore = BrowserPaneSessionStore(defaults: defaults, securityScopes: scopes)
        let model2 = makeModel()
        var configuredCount = 0
        model2.configurePane = { _ in configuredCount += 1 }
        model2.attachSessionStore(restoreStore)

        let restoredActiveFolder = await model2.restoreSavedSession()
        #expect(restoredActiveFolder == folderD)
        #expect(model2.panes.count == 5)
        #expect(configuredCount == 4) // primary already existed; 4 extra panes created & configured
        #expect(model2.groupCount == 3)
        #expect(model2.active.currentFolderURL == folderD)

        // Root split axis and fractions match.
        guard case .split(let rootSplit2) = model2.tree.root else {
            Issue.record("Expected horizontal split at root after restore")
            return
        }
        #expect(rootSplit2.axis == .horizontal)
        #expect(abs(rootSplit2.fractions[0] - 0.35) < 1e-6)
        #expect(abs(rootSplit2.fractions[1] - 0.65) < 1e-6)

        // Primary pane kept its exact position as the first (hidden) tab of the left group!
        guard case .group(let leftGroup2) = rootSplit2.children[0] else {
            Issue.record("Expected left group")
            return
        }
        #expect(leftGroup2.paneIDs.count == 2)
        #expect(model2.isPrimary(leftGroup2.paneIDs[0]))
        #expect(leftGroup2.selectedPaneID == leftGroup2.paneIDs[1])

        // Hidden primary tab has its folder title ready immediately but defers scanning until shown.
        #expect(model2.primary.currentFolderURL == folderA)
        #expect(model2.primary.currentFolderName == folderA.lastPathComponent)
        #expect(model2.primary.hasDeferredFolderLoad)
        #expect(!model2.primary.isLoading)

        // Visible panes started loading immediately (not deferred).
        let leftFront = try #require(model2.pane(withID: leftGroup2.selectedPaneID))
        #expect(leftFront.currentFolderURL == folderB)
        #expect(!leftFront.hasDeferredFolderLoad)
        #expect(!model2.active.hasDeferredFolderLoad)

        // Switching to the deferred hidden tab immediately triggers its folder load.
        model2.activate(BrowserPaneID(model2.primary))
        #expect(!model2.primary.hasDeferredFolderLoad)
        #expect(model2.primary.isLoading)
    }

    @Test("Closing a front tab immediately loads the newly uncovered deferred background tab")
    func closingFrontTabLoadsUncoveredDeferredTab() async throws {
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let folderA = try makeTempDirectory(name: "uncover-A")
        let folderB = try makeTempDirectory(name: "uncover-B")
        defer {
            try? FileManager.default.removeItem(at: folderA)
            try? FileManager.default.removeItem(at: folderB)
        }

        let p0 = UUID(), p1 = UUID()
        let snapshot = BrowserPaneSessionSnapshot(
            panes: [
                .init(id: p0, folderURL: folderA, bookmarkData: nil),
                .init(id: p1, folderURL: folderB, bookmarkData: nil),
            ],
            primaryPaneID: p0,
            activePaneID: p1,
            root: .group(.init(id: UUID(), paneIDs: [p0, p1], selectedPaneID: p1))
        )
        defaults.set(try JSONEncoder().encode(snapshot), forKey: UserDefaultsKeys.browserPaneSession)

        let store = BrowserPaneSessionStore(defaults: defaults)
        let model = makeModel()
        model.attachSessionStore(store)
        _ = await model.restoreSavedSession()

        // Primary tab (folderA) is hidden behind p1 (folderB).
        #expect(model.primary.hasDeferredFolderLoad)
        let frontID = model.activePaneID
        #expect(!model.isPrimary(frontID))

        model.close(frontID)
        #expect(model.activePaneID == BrowserPaneID(model.primary))
        #expect(!model.primary.hasDeferredFolderLoad)
        #expect(model.primary.isLoading)
    }

    @Test("User opening a folder before async restore finishes aborts restore without clobbering user work")
    func earlyUserInteractionAbortsPendingRestore() async throws {
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let savedFolder = try makeTempDirectory(name: "saved")
        let userFolder = try makeTempDirectory(name: "user")
        defer {
            try? FileManager.default.removeItem(at: savedFolder)
            try? FileManager.default.removeItem(at: userFolder)
        }

        let p0 = UUID(), p1 = UUID()
        let saved = BrowserPaneSessionSnapshot(
            panes: [
                .init(id: p0, folderURL: savedFolder, bookmarkData: nil),
                .init(id: p1, folderURL: nil, bookmarkData: nil),
            ],
            primaryPaneID: p0,
            activePaneID: p0,
            root: .group(.init(id: UUID(), paneIDs: [p0, p1], selectedPaneID: p0))
        )
        defaults.set(try JSONEncoder().encode(saved), forKey: UserDefaultsKeys.browserPaneSession)

        let store = BrowserPaneSessionStore(defaults: defaults)
        let model = makeModel()
        model.attachSessionStore(store)

        // User opens a folder before restoreSavedSession() completes.
        model.primary.currentFolderURL = userFolder

        let restored = await model.restoreSavedSession()
        #expect(restored == nil)
        #expect(model.panes.count == 1)
        #expect(model.primary.currentFolderURL == userFolder)

        // And the user's new session was saved instead of the old one.
        let persisted = try #require(store.loadRawSnapshot())
        #expect(persisted.panes.count == 1)
        #expect(persisted.panes[0].folderURL == userFolder)
    }

    @Test("Launching while an external folder is unavailable preserves the saved session until the user edits")
    func unavailableFolderDoesNotOverwriteSavedSessionOnLaunch() async throws {
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let present = try makeTempDirectory(name: "present")
        defer { try? FileManager.default.removeItem(at: present) }
        let unmounted = URL(fileURLWithPath: "/Volumes/UnmountedDrive/Shoot", isDirectory: true)

        let p0 = UUID(), p1 = UUID()
        let saved = BrowserPaneSessionSnapshot(
            panes: [
                .init(id: p0, folderURL: present, bookmarkData: nil),
                .init(id: p1, folderURL: unmounted, bookmarkData: nil),
            ],
            primaryPaneID: p0,
            activePaneID: p0,
            root: .group(.init(id: UUID(), paneIDs: [p0, p1], selectedPaneID: p0))
        )
        defaults.set(try JSONEncoder().encode(saved), forKey: UserDefaultsKeys.browserPaneSession)

        let store = BrowserPaneSessionStore(
            defaults: defaults,
            securityScopes: makeTestSecurityScopes(bookmarksByURL: [present: Data([0x99])]),
            folderAvailability: { url in url == present ? .available : .gone }
        )
        let model = makeModel()
        model.attachSessionStore(store)
        _ = await model.restoreSavedSession()

        // The layout has both tabs, with the unmounted tab left cleanly empty...
        #expect(model.panes.count == 2)
        #expect(model.panes[0].currentFolderURL == present)
        #expect(model.panes[1].currentFolderURL == nil)

        // ...while the persisted defaults still remember the unmounted path if the user quits right away.
        let stillStored = try #require(store.loadRawSnapshot())
        #expect(stillStored.panes[1].folderURL == unmounted)
    }

    @Test("Relocating a deferred background tab's folder updates its deferred path without eagerly scanning")
    func relocatingDeferredTabUpdatesDeferredPath() {
        let oldRoot = URL(fileURLWithPath: "/tmp/reloc-old", isDirectory: true)
        let child = oldRoot.appendingPathComponent("day1", isDirectory: true)
        let newRoot = URL(fileURLWithPath: "/tmp/reloc-new", isDirectory: true)

        let vm = BrowserViewModel()
        vm.prepareDeferredRestoredFolder(url: child)
        #expect(vm.hasDeferredFolderLoad)
        #expect(!vm.isLoading)

        vm.followRelocatedFolder(from: oldRoot, to: newRoot)
        #expect(vm.hasDeferredFolderLoad)
        #expect(!vm.isLoading)
        #expect(vm.currentFolderURL == newRoot.appendingPathComponent("day1", isDirectory: true))
        #expect(vm.currentFolderName == "day1")
    }

    @Test("LastSessionImageStore persists edited/reviewed image path and safely ignores deleted or missing files")
    func lastSessionImageStoreRoundTripsAndHandlesMissingFiles() throws {
        let (defaults, suiteName) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(LastSessionImageStore.load(from: defaults) == nil)

        let folder = URL(fileURLWithPath: "/tmp/session-shoot", isDirectory: true)
        let img1 = folder.appendingPathComponent("IMG_0001.CR3")
        let img2 = folder.appendingPathComponent("IMG_0002.CR3")
        let deleted = folder.appendingPathComponent("IMG_9999.CR3")

        LastSessionImageStore.save(img2, to: defaults)
        #expect(LastSessionImageStore.load(from: defaults) == img2.standardizedFileURL)

        // Matches when present in the restored folder's visible images.
        #expect(
            LastSessionImageStore.matchingImageURL(
                savedImageURL: LastSessionImageStore.load(from: defaults),
                inFolder: folder,
                visibleImageURLs: [img1, img2]
            ) == img2
        )

        // Safely returns nil when the image was deleted or moved out of the folder.
        #expect(
            LastSessionImageStore.matchingImageURL(
                savedImageURL: deleted,
                inFolder: folder,
                visibleImageURLs: [img1, img2]
            ) == nil
        )

        // Safely returns nil when no folder was restored.
        #expect(
            LastSessionImageStore.matchingImageURL(
                savedImageURL: img2,
                inFolder: nil,
                visibleImageURLs: [img1, img2]
            ) == nil
        )

        LastSessionImageStore.save(nil, to: defaults)
        #expect(LastSessionImageStore.load(from: defaults) == nil)
    }
}
