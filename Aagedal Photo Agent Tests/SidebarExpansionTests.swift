import Foundation
import Testing
@testable import Aagedal_Photo_Agent

@MainActor
@Suite("Sidebar expansion")
struct SidebarExpansionTests {
    @Test("Wide sidebar prefetch is deduplicated and user expansion overtakes siblings")
    func boundedPrefetchPrioritizesExpansion() async throws {
        let root = URL(fileURLWithPath: "/virtual/sidebar")
        let children = (0..<200).map { root.appendingPathComponent("Child\($0)") }
        let scanner = SidebarScanGate()
        let viewModel = BrowserViewModel(subfolderLoader: { try await scanner.list($0) })
        viewModel.subfoldersByOpenFolder[root] = children
        viewModel.ensureSubfoldersLoaded(for: root)
        for _ in 0..<200 {
            if await scanner.calls.count == 1 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await scanner.calls == [children[0]])
        // Repeated requests and overlapping trees must share the same work.
        viewModel.ensureSubfoldersLoaded(for: root)
        viewModel.ensureSubfoldersLoaded(for: children[199])
        viewModel.ensureSubfoldersLoaded(for: children[199])
        #expect(await scanner.calls.count == 1)
        await scanner.release()
        for _ in 0..<200 {
            if viewModel.subfoldersByOpenFolder[children[198]] != nil { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let calls = await scanner.calls
        #expect(calls.count == children.count)
        #expect(Set(calls).count == children.count)
        #expect(Array(calls.prefix(2)) == [children[0], children[199]])
        #expect(viewModel.subfoldersByOpenFolder[children[199]] == [])
    }

    @Test("Removing a favorite rejects in-flight discovery and refresh", arguments: [false, true])
    func removedTreeRejectsPublication(refresh: Bool) async throws {
        let root = URL(fileURLWithPath: "/virtual/removed-sidebar")
        let children = (0..<4).map { root.appendingPathComponent("Child\($0)") }
        let scanner = SidebarScanGate()
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let viewModel = BrowserViewModel(favoritesDefaults: defaults,
                                        subfolderLoader: { try await scanner.list($0) })
        let favorite = FavoriteFolder(url: root)
        viewModel.favoriteFolders = [favorite]
        viewModel.subfoldersByOpenFolder[root] = children
        if refresh { viewModel.refreshSubfolders(for: root) }
        else { viewModel.ensureSubfoldersLoaded(for: root) }
        for _ in 0..<200 {
            if await scanner.calls.count == 1 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        viewModel.removeFavorite(favorite)
        await scanner.release()
        try await Task.sleep(for: .milliseconds(20))
        #expect(viewModel.subfoldersByOpenFolder[root] == nil)
        #expect(children.allSatisfy { viewModel.subfoldersByOpenFolder[$0] == nil })
        #expect(await scanner.calls == [refresh ? root : children[0]])
    }

    @Test("Failed sidebar discovery remains retryable instead of caching an empty folder")
    func failedDiscoveryRetries() async throws {
        let folder = URL(fileURLWithPath: "/virtual/retry")
        let scanner = SidebarRetryScanner()
        let viewModel = BrowserViewModel(subfolderLoader: { try await scanner.list($0) })
        viewModel.ensureSubfoldersLoaded(for: folder)
        for _ in 0..<200 {
            if await scanner.calls > 0 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        // Yield to allow the failed read's main-actor completion to clear admission.
        try await Task.sleep(for: .milliseconds(20))
        #expect(viewModel.subfoldersByOpenFolder[folder] == nil)
        viewModel.ensureSubfoldersLoaded(for: folder)
        for _ in 0..<200 {
            if viewModel.subfoldersByOpenFolder[folder] != nil { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await scanner.calls == 2)
        #expect(viewModel.subfoldersByOpenFolder[folder] == [])
    }

    @Test("Expanding a cached child discovers disclosure state for newly visible descendants")
    func cachedExpansionPrefetchesVisibleDescendants() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString, isDirectory: true)
        let child = root.appendingPathComponent("Child", isDirectory: true)
        let grandchild = child.appendingPathComponent("Grandchild", isDirectory: true)
        let descendant = grandchild.appendingPathComponent("Descendant", isDirectory: true)
        let empty = child.appendingPathComponent("Empty", isDirectory: true)
        try FileManager.default.createDirectory(at: descendant, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let viewModel = BrowserViewModel()
        viewModel.subfoldersByOpenFolder[root] = [child]
        viewModel.subfoldersByOpenFolder[child] = [grandchild, empty]
        #expect(viewModel.subfoldersByOpenFolder[grandchild] == nil)

        viewModel.toggleFolderExpansion(child, in: .locations)
        for _ in 0..<200 {
            if viewModel.subfoldersByOpenFolder[grandchild] != nil,
               viewModel.subfoldersByOpenFolder[empty] != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(viewModel.subfoldersByOpenFolder[grandchild]?.map { $0.resolvingSymlinksInPath() }
            == [descendant.resolvingSymlinksInPath()])
        #expect(viewModel.subfoldersByOpenFolder[empty] == [])
        #expect(viewModel.currentFolderURL == nil)
        #expect(viewModel.isExpanded(child, in: .locations))
        #expect(!viewModel.isExpanded(grandchild, in: .locations))
    }

    @Test("A nested favorite expands independently from the same folder's favorite root")
    func overlappingFavoritesHaveIndependentExpansion() {
        let picturesURL = URL(fileURLWithPath: "/Pictures", isDirectory: true)
        let testImagesURL = picturesURL.appendingPathComponent(
            "TestImages",
            isDirectory: true
        )
        let picturesFavorite = FavoriteFolder(url: picturesURL)
        let testImagesFavorite = FavoriteFolder(url: testImagesURL)
        let viewModel = BrowserViewModel()
        viewModel.favoriteFolders = [testImagesFavorite, picturesFavorite]
        viewModel.subfoldersByOpenFolder[testImagesURL] = [
            testImagesURL.appendingPathComponent("Exports", isDirectory: true)
        ]

        let nestedTree = SidebarTree.favorites(rootID: picturesFavorite.id)
        let rootTree = SidebarTree.favorites(rootID: testImagesFavorite.id)

        viewModel.toggleFolderExpansion(testImagesURL, in: nestedTree)

        #expect(viewModel.isExpanded(testImagesURL, in: nestedTree))
        #expect(!viewModel.isExpanded(testImagesURL, in: rootTree))

        viewModel.toggleFolderExpansion(testImagesURL, in: rootTree)

        #expect(viewModel.isExpanded(testImagesURL, in: nestedTree))
        #expect(viewModel.isExpanded(testImagesURL, in: rootTree))

        viewModel.toggleFolderExpansion(testImagesURL, in: nestedTree)

        #expect(!viewModel.isExpanded(testImagesURL, in: nestedTree))
        #expect(viewModel.isExpanded(testImagesURL, in: rootTree))
    }

    @Test("Overlapping expanded favorites give duplicate child URLs unique row IDs")
    func overlappingFavoritesHaveUniqueChildRowIDs() {
        let picturesFavoriteID = UUID()
        let testImagesFavoriteID = UUID()
        let childURL = URL(
            fileURLWithPath: "/Pictures/TestImages/Exports",
            isDirectory: true
        )

        let rowIDs = [
            SidebarFolderRowIdentity(
                tree: .favorites(rootID: picturesFavoriteID),
                url: childURL
            ),
            SidebarFolderRowIdentity(
                tree: .favorites(rootID: testImagesFavoriteID),
                url: childURL
            ),
        ]

        #expect(Set(rowIDs).count == 2)
    }

    @Test("A folder is revealed under the deepest Locations root that contains it")
    func locationRootContainment() {
        let home = SidebarLocation(url: URL(fileURLWithPath: "/Users/me", isDirectory: true),
                                   name: "me", kind: .home, isEjectable: false)
        let startup = SidebarLocation(url: URL(fileURLWithPath: "/", isDirectory: true),
                                      name: "Macintosh HD", kind: .startupVolume, isEjectable: false)
        let card = SidebarLocation(url: URL(fileURLWithPath: "/Volumes/CARD", isDirectory: true),
                                   name: "CARD", kind: .removableVolume, isEjectable: true)
        let roots = [home, startup, card]
        let root = { SidebarLocations.root(containing: URL(fileURLWithPath: $0), in: roots)?.url }
        #expect(root("/Users/me/Pictures/2026") == home.url)
        #expect(root("/Users/me") == home.url)
        #expect(root("/Users/meg/Pictures") == startup.url)
        #expect(root("/Volumes/CARD/DCIM") == card.url)
        #expect(root("/Volumes/CARD2/DCIM") == startup.url)
    }

    @Test("Revealing a folder expands every Locations level down to it, matching listed URLs")
    func revealExpandsLocationsTree() async throws {
        let home = URL(fileURLWithPath: "/virtual/home", isDirectory: true)
        let pictures = home.appendingPathComponent("Pictures", isDirectory: true)
        let year = pictures.appendingPathComponent("2026", isDirectory: true)
        let listing: [String: [URL]] = [home.path: [pictures], pictures.path: [year], year.path: []]
        let viewModel = BrowserViewModel(subfolderLoader: { listing[$0.standardizedFileURL.path] ?? [] })
        let locations = SidebarLocations(observesWorkspace: false, listRoots: {
            [SidebarLocation(url: home, name: "home", kind: .home, isEjectable: false)]
        })
        locations.refresh()
        await locations.waitForRefresh()

        // Opened from the Open panel: no trailing slash, unlike the listed directory URLs.
        viewModel.revealFolderInSidebar(URL(fileURLWithPath: "/virtual/home/Pictures/2026"), locations: locations)
        for _ in 0..<200 where viewModel.sidebarRevealRequest == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(viewModel.sidebarRevealRequest?.url == year)
        #expect(viewModel.isExpanded(home, in: .locations))
        #expect(viewModel.isExpanded(pictures, in: .locations))

        // A level the tree doesn't list (hidden, or gone) stops at the deepest visible folder.
        let first = viewModel.sidebarRevealRequest?.id
        viewModel.revealFolderInSidebar(year.appendingPathComponent(".hidden/inner"), locations: locations)
        for _ in 0..<200 where viewModel.sidebarRevealRequest?.id == first {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(viewModel.sidebarRevealRequest?.id != first)
        #expect(viewModel.sidebarRevealRequest?.url == year)
        #expect(!viewModel.isExpanded(year, in: .locations))
    }

    @Test("Opening a favorite or its subfolder doesn't move the Locations tree; other folders do")
    func favoritesAreNotRevealedInLocations() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SidebarReveal-\(UUID().uuidString)", isDirectory: true)
        let favorite = root.appendingPathComponent("Favorite", isDirectory: true)
        let inside = favorite.appendingPathComponent("Inside", isDirectory: true)
        let elsewhere = root.appendingPathComponent("Elsewhere", isDirectory: true)
        for folder in [inside, elsewhere] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let viewModel = BrowserViewModel(favoritesDefaults: defaults)
        viewModel.favoriteFolders = [FavoriteFolder(url: favorite)]
        var revealed: [URL] = []
        viewModel.onRevealFolderInSidebar = { revealed.append($0) }

        viewModel.loadFolder(url: favorite)
        viewModel.loadFolder(url: inside)
        viewModel.loadFolder(url: elsewhere)
        viewModel.loadFolder(url: elsewhere, revealInSidebar: false)

        #expect(revealed == [elsewhere])
    }

    @Test("Opening a favorite from a secondary tab does not expand Locations in the primary sidebar")
    func secondaryTabFavoriteDoesNotExpandLocations() async throws {
        let home = URL(fileURLWithPath: "/virtual/home", isDirectory: true)
        let pictures = home.appendingPathComponent("Pictures", isDirectory: true)
        let favorite = pictures.appendingPathComponent("FavoritesRoot", isDirectory: true)
        let nested = favorite.appendingPathComponent("Shoot", isDirectory: true)
        let other = pictures.appendingPathComponent("Other", isDirectory: true)
        let listing: [String: [URL]] = [
            home.path: [pictures],
            pictures.path: [favorite, other],
            favorite.path: [nested],
            nested.path: [],
            other.path: [],
        ]
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let sidebar = BrowserViewModel(
            favoritesDefaults: defaults,
            subfolderLoader: { listing[$0.standardizedFileURL.path] ?? [] }
        )
        sidebar.favoriteFolders = [FavoriteFolder(url: favorite)]

        let locations = SidebarLocations(observesWorkspace: false, listRoots: {
            [SidebarLocation(url: home, name: "home", kind: .home, isEjectable: false)]
        })
        locations.refresh()
        await locations.waitForRefresh()

        // Simulate a secondary tab (which has empty `favoriteFolders`) routing its reveal to `sidebar`.
        let secondaryTab = BrowserViewModel(subfolderLoader: { listing[$0.standardizedFileURL.path] ?? [] })
        secondaryTab.onRevealFolderInSidebar = { url in
            sidebar.revealFolderInSidebar(url, locations: locations)
        }

        // Opening the favorite or a descendant from the secondary tab must leave Locations untouched.
        secondaryTab.onRevealFolderInSidebar?(favorite)
        secondaryTab.onRevealFolderInSidebar?(nested)
        try await Task.sleep(for: .milliseconds(30))
        #expect(sidebar.sidebarRevealRequest == nil)
        #expect(!sidebar.isExpanded(home, in: .locations))
        #expect(!sidebar.isExpanded(pictures, in: .locations))
        #expect(!sidebar.isExpanded(favorite, in: .locations))

        // Opening a non-favorite from the secondary tab still reveals it in Locations.
        secondaryTab.onRevealFolderInSidebar?(other)
        for _ in 0..<200 where sidebar.sidebarRevealRequest == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(sidebar.sidebarRevealRequest?.url == other)
        #expect(sidebar.isExpanded(home, in: .locations))
        #expect(sidebar.isExpanded(pictures, in: .locations))
    }

    @Test("Explicit Show in Sidebar expands the most specific Favorite subtree or Locations and highlights the row")
    func explicitRevealIncludesFavoritesAndHighlights() async throws {
        let home = URL(fileURLWithPath: "/virtual/home", isDirectory: true)
        let pictures = home.appendingPathComponent("Pictures", isDirectory: true)
        let year = pictures.appendingPathComponent("2026", isDirectory: true)
        let shoot = year.appendingPathComponent("Moon", isDirectory: true)
        let other = home.appendingPathComponent("Downloads", isDirectory: true)
        let listing: [String: [URL]] = [
            home.path: [pictures, other],
            pictures.path: [year],
            year.path: [shoot],
            shoot.path: [],
            other.path: [],
        ]
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let sidebar = BrowserViewModel(
            favoritesDefaults: defaults,
            subfolderLoader: { listing[$0.standardizedFileURL.path] ?? [] }
        )
        let broadFavorite = FavoriteFolder(url: pictures)
        let specificFavorite = FavoriteFolder(url: year)
        sidebar.favoriteFolders = [broadFavorite, specificFavorite]

        let locations = SidebarLocations(observesWorkspace: false, listRoots: {
            [SidebarLocation(url: home, name: "home", kind: .home, isEjectable: false)]
        })
        locations.refresh()
        await locations.waitForRefresh()

        // Revealing a nested folder under overlapping favorites expands the most specific favorite.
        sidebar.revealFolderInSidebar(
            shoot,
            locations: locations,
            includeFavorites: true,
            highlight: true
        )
        for _ in 0..<200 where sidebar.sidebarRevealRequest == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(sidebar.sidebarRevealRequest?.tree == .favorites(rootID: specificFavorite.id))
        #expect(sidebar.sidebarRevealRequest?.url == shoot)
        #expect(sidebar.isExpanded(year, in: .favorites(rootID: specificFavorite.id)))
        #expect(!sidebar.isExpanded(home, in: .locations))
        #expect(sidebar.highlightedSidebarRow == SidebarFolderRowIdentity(
            tree: .favorites(rootID: specificFavorite.id),
            url: shoot
        ))

        // Revealing a favorite root itself targets that root without expanding it or Locations.
        let prevID = sidebar.sidebarRevealRequest?.id
        sidebar.revealFolderInSidebar(
            pictures,
            locations: locations,
            includeFavorites: true,
            highlight: true
        )
        for _ in 0..<200 where sidebar.sidebarRevealRequest?.id == prevID {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(sidebar.sidebarRevealRequest?.tree == .favorites(rootID: broadFavorite.id))
        #expect(sidebar.sidebarRevealRequest?.url == pictures)
        #expect(!sidebar.isExpanded(pictures, in: .favorites(rootID: broadFavorite.id)))
        #expect(!sidebar.isExpanded(home, in: .locations))

        // Revealing a folder outside Favorites expands Locations and highlights it there.
        let prevID2 = sidebar.sidebarRevealRequest?.id
        sidebar.revealFolderInSidebar(
            other,
            locations: locations,
            includeFavorites: true,
            highlight: true
        )
        for _ in 0..<200 where sidebar.sidebarRevealRequest?.id == prevID2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(sidebar.sidebarRevealRequest?.tree == .locations)
        #expect(sidebar.sidebarRevealRequest?.url == other)
        #expect(sidebar.isExpanded(home, in: .locations))
        #expect(sidebar.highlightedSidebarRow == SidebarFolderRowIdentity(tree: .locations, url: other))
    }

    @Test("Expanding a folder prioritizes its children ahead of queued speculative scans")
    func userExpansionPrioritizesChildrenOverSpeculativeBacklog() async throws {
        let backlogRoot = URL(fileURLWithPath: "/virtual/backlog", isDirectory: true)
        let backlogChildren = (0..<20).map { backlogRoot.appendingPathComponent("Other\($0)", isDirectory: true) }
        let targetParent = URL(fileURLWithPath: "/virtual/target", isDirectory: true)
        let targetChildren = [
            targetParent.appendingPathComponent("Alpha", isDirectory: true),
            targetParent.appendingPathComponent("Beta", isDirectory: true),
        ]
        let scanner = SidebarScanGate()
        let viewModel = BrowserViewModel(subfolderLoader: { try await scanner.list($0) })
        viewModel.subfoldersByOpenFolder[backlogRoot] = backlogChildren
        viewModel.subfoldersByOpenFolder[targetParent] = targetChildren

        // Start speculative background scan of an unrelated wide folder.
        viewModel.ensureSubfoldersLoaded(for: backlogRoot)
        for _ in 0..<200 {
            if await scanner.calls.count == 1 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await scanner.calls == [backlogChildren[0]])

        // User expands `targetParent`: its direct children must jump to the front in visual order.
        viewModel.toggleFolderExpansion(targetParent, in: .locations)
        await scanner.release()
        for _ in 0..<200 {
            if viewModel.subfoldersByOpenFolder[targetChildren[1]] != nil { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let calls = await scanner.calls
        #expect(Array(calls.prefix(3)) == [backlogChildren[0], targetChildren[0], targetChildren[1]])
    }

    @Test("Sidebar refresh picks up newly added subfolders inside an active unexpanded folder")
    func refreshExpandedSubfoldersUpdatesActiveUnexpandedFolder() async throws {
        let home = URL(fileURLWithPath: "/virtual/home", isDirectory: true)
        let shoot = home.appendingPathComponent("Shoot", isDirectory: true)
        let edited = shoot.appendingPathComponent("Edited", isDirectory: true)
        let storage = MutableSubfolderListing([
            home.path: [shoot],
            shoot.path: [],
        ])
        let sidebar = BrowserViewModel(subfolderLoader: { await storage.list($0) })
        let locations = SidebarLocations(observesWorkspace: false, listRoots: {
            [SidebarLocation(url: home, name: "home", kind: .home, isEjectable: false)]
        })
        locations.refresh()
        await locations.waitForRefresh()

        sidebar.subfoldersByOpenFolder[home] = [shoot]
        sidebar.subfoldersByOpenFolder[shoot] = []

        // A new subfolder appears on disk inside `shoot`, which was not expanded because it was empty.
        await storage.set([edited], for: shoot)
        sidebar.refreshExpandedSubfolders(
            locations: locations,
            activeFolders: [URL(fileURLWithPath: "/virtual/home/Shoot")] // no trailing slash
        )
        for _ in 0..<200 where sidebar.subfoldersByOpenFolder[shoot]?.isEmpty != false {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(sidebar.subfoldersByOpenFolder[shoot] == [edited])
    }

    @Test("Sidebar lookup and reveal tolerate trailing-slash differences and refresh stale cached parents")
    func trailingSlashLookupAndStaleParentReveal() async throws {
        let home = URL(fileURLWithPath: "/virtual/home", isDirectory: true)
        let shootWithSlash = home.appendingPathComponent("Shoot", isDirectory: true)
        let shootNoSlash = URL(fileURLWithPath: "/virtual/home/Shoot")
        let newlyCreated = shootWithSlash.appendingPathComponent("Edited_JPEG", isDirectory: true)

        let storage = MutableSubfolderListing([
            home.standardizedFileURL.path: [shootWithSlash],
            shootWithSlash.standardizedFileURL.path: [newlyCreated],
            newlyCreated.standardizedFileURL.path: [],
        ])
        let sidebar = BrowserViewModel(subfolderLoader: { await storage.list($0) })
        let locations = SidebarLocations(observesWorkspace: false, listRoots: {
            [SidebarLocation(url: home, name: "home", kind: .home, isEjectable: false)]
        })
        locations.refresh()
        await locations.waitForRefresh()

        // Seed stale empty cache under non-trailing-slash URL (Open Panel spelling).
        sidebar.subfoldersByOpenFolder[home] = [shootWithSlash]
        sidebar.subfoldersByOpenFolder[shootNoSlash] = []
        #expect(sidebar.cachedSubfolders(for: shootWithSlash) == [])

        // Explicit reveal of a newly created subfolder must re-list the stale parent once and
        // land on `newlyCreated` instead of stopping at `shootWithSlash`.
        sidebar.revealFolderInSidebar(newlyCreated, locations: locations, includeFavorites: true, highlight: true)
        for _ in 0..<200 where sidebar.sidebarRevealRequest?.url != newlyCreated {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(sidebar.sidebarRevealRequest?.url == newlyCreated)
        #expect(sidebar.cachedSubfolders(for: shootWithSlash) == [newlyCreated])
        #expect(sidebar.isExpanded(shootNoSlash, in: .locations))
        #expect(sidebar.isExpanded(shootWithSlash, in: .locations))
    }
}

private actor MutableSubfolderListing {
    private var entries: [String: [URL]]
    init(_ entries: [String: [URL]]) { self.entries = entries }
    func set(_ urls: [URL], for folder: URL) { entries[folder.standardizedFileURL.path] = urls }
    func list(_ folder: URL) -> [URL] { entries[folder.standardizedFileURL.path] ?? [] }
}

private actor SidebarScanGate {
    private(set) var calls: [URL] = []
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false

    func list(_ url: URL) async throws -> [URL] {
        calls.append(url)
        if calls.count == 1 && !released {
            await withCheckedContinuation { continuation = $0 }
        }
        return []
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

private actor SidebarRetryScanner {
    private(set) var calls = 0
    func list(_ url: URL) throws -> [URL] {
        calls += 1
        if calls == 1 { throw CocoaError(.fileReadNoPermission) }
        return []
    }
}
