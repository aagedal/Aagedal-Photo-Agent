import Foundation
import AppKit
import os
import Translation

struct FileOperationNotice: Equatable, Identifiable {
    let id = UUID()
    let message: String
    var revealURL: URL?
    var systemImage = "checkmark.circle"
}

nonisolated struct MetadataReviewLoadedBaseline: Sendable {
    let metadata: IPTCMetadata
    let sidecar: MetadataSidecar?
    var creationEvidence: MetadataSidecarReplayCreationEvidence? = nil
}

struct MetadataReviewEditorState {
    let id: UUID
    let imageURL: URL
    let folderURL: URL
    var previous: IPTCMetadata
    var draft: IPTCMetadata
    var sidecar: MetadataSidecar?
    var latestRequestID: UUID?
    var latestCaptureID: UUID?
    var creationEvidence: MetadataSidecarReplayCreationEvidence?
    var textBuffers: [MetadataFieldID: String] = [:]
    var error: String?
    /// The browser source generation this baseline was loaded under. A lazy row reappearing
    /// under the same generation reuses a clean editor instead of re-reading the file.
    var sourceGeneration: UUID? = nil
}

/// Grid presentation mode in Organize: uniform equal-width cells or justified rows where
/// each cell's width matches the photo's aspect ratio for equal spacing between images.
nonisolated enum BrowserGridLayoutMode: String, CaseIterable, Sendable {
    case uniform
    case justified
}

/// How color labels are displayed on Organize thumbnails.
nonisolated enum BrowserColorLabelStyle: String, CaseIterable, Sendable {
    /// Swatch below thumbnail (bar when wide, automatically 1:1 square when narrow).
    case bar
    /// Crisp colored border wrapped tightly around the thumbnail image.
    case border
}

/// How star ratings are displayed on Organize thumbnails.
nonisolated enum BrowserStarRatingStyle: String, CaseIterable, Sendable {
    /// Separate stars (automatically switches to compact star-with-number when narrow).
    case stars
    /// Always show a single compact star containing the rating number.
    case compact
}

/// Value snapshot of Organize thumbnail display preferences passed to cells and layout.
nonisolated struct ThumbnailDisplayOptions: Equatable, Sendable {
    var showFilenames: Bool = true
    var colorLabelStyle: BrowserColorLabelStyle = .bar
    var starRatingStyle: BrowserStarRatingStyle = .stars
}

enum SidebarTree: Hashable {
    case favorites(rootID: UUID)
    /// The Locations tree: the home folder and mounted volumes (`SidebarLocations`).
    case locations
}

/// Asks the sidebar to scroll a revealed Favorites or Locations row into view. A new value
/// per request, so revealing the same folder twice scrolls twice.
struct SidebarRevealRequest: Equatable {
    let id = UUID()
    let tree: SidebarTree
    let url: URL

    init(tree: SidebarTree = .locations, url: URL) {
        self.tree = tree
        self.url = url
    }
}

struct FavoriteFolderExpansion: Hashable {
    let rootID: UUID
    let url: URL
}

@Observable
final class BrowserViewModel {
    struct MetadataLoadingProgress: Equatable {
        let completed: Int
        let total: Int

        var fraction: Double {
            guard total > 0 else { return 0 }
            return min(max(Double(completed) / Double(total), 0), 1)
        }
    }

    var images: [ImageFile] = [] {
        // Never reference `oldValue` here: doing so makes every `images[i].x = …` copy the
        // whole array (SE-0268). The previous URL identity lives in `imagesCascadeURLs`.
        didSet {
            if imageCount != images.count { imageCount = images.count }
            guard !suppressImagesCascade else {
                syncFullScreenImage()
                return
            }
            let urls = images.map(\.url)
            // Equal counts do not imply equal identities: rename/replacement keeps the
            // count but changes URL keys. Reusing the old sorted list would drop those rows.
            let sameURLs = urls == imagesCascadeURLs
            if !sameURLs {
                // The index is a pure function of the URL list, so only identity changes
                // rebuild (and re-publish) it.
                urlToImageIndex = Dictionary(uniqueKeysWithValues: urls.enumerated().map { ($1, $0) })
                imagesCascadeURLs = urls
            }
            syncFullScreenImage()
            guard !isBatchUpdating else { return }
            setNeedsSortRebuild(forceSort: !sameURLs)
        }
    }
    /// URL identity of `images` as of the last cascading assignment (or explicit index
    /// rebuild). Suppressed in-place edits never change URLs, so this stays current.
    @ObservationIgnored private var imagesCascadeURLs: [URL] = []
    /// Views that only need emptiness/count read these instead of `images`, so a rating
    /// change on one row doesn't re-evaluate them.
    private(set) var imageCount = 0
    var hasImages: Bool { imageCount > 0 }
    /// Scalar projections of `visibleImages` and `selectedImageIDs` so SwiftUI chrome
    /// (empty-results state, count overlays, workspace buttons) doesn't re-evaluate on
    /// every in-place metadata batch or single-row badge update.
    private(set) var visibleImageCount = 0
    private(set) var hasVisiblePhoto = false
    private(set) var selectedImageCount = 0
    /// Monotonically incremented whenever `visibleImages` membership or ordering changes,
    /// allowing `CollectionViewGridController` to detect in-place metadata updates in O(1).
    @ObservationIgnored private(set) var visibleOrderVersion: UInt64 = 0
    /// The same count, observed: for views that follow which photos the filters show, such as
    /// the face review queues. Read it only where a change should re-render.
    private(set) var visibleMembershipVersion: UInt64 = 0
    /// The row the full-screen viewer shows, published only when that row changes so
    /// edits to other rows don't re-evaluate the viewer. Kept current only while
    /// `isFullScreen` (re-synced on entry).
    private(set) var fullScreenImage: ImageFile?
    var selectedImageIDs: Set<URL> = [] {
        didSet {
            if selectedImageCount != selectedImageIDs.count {
                selectedImageCount = selectedImageIDs.count
            }
            if selectedImageIDs != oldValue {
                rebuildSelectedCache()
            }
            syncFullScreenImage()
        }
    }
    var lastClickedImageURL: URL? {
        didSet { syncFullScreenImage() }
    }
    /// Fixed end of a Shift-extended range (Finder/Photo Mechanic). Set by plain and
    /// Command selections; Shift extensions keep it so they can shrink as well as grow.
    @ObservationIgnored private(set) var selectionAnchorURL: URL?
    /// Set only around rebuilds caused by the user's own mutations (rating/label changes,
    /// moves, deletes). Those move a filtered-out active photo's selection to its neighbour;
    /// filter, search and refresh rebuilds keep the plain visible-selection reconciliation.
    @ObservationIgnored private var movesSelectionToNeighborOnRebuild = false
    /// While Compare is open, the Browser selection mirrors Compare's focused photo even when
    /// it no longer passes the filter (set by the window as it enters/leaves Compare).
    @ObservationIgnored var keepsSelectionThroughFilterChanges = false
    var currentFolderURL: URL? {
        didSet {
            if oldValue?.standardizedFileURL != currentFolderURL?.standardizedFileURL {
                activeFolderMissionContext = nil
                activeFolderMissionContextOwnerURL = nil
                activeFolderMatchRoster = nil
                activeFolderEventSetup = nil
                onCurrentFolderChanged?(currentFolderURL)
                if !hasDeferredFolderLoad {
                    refreshFolderMissionContext()
                }
            }
        }
    }
    var currentFolderName: String?
    /// Private mission context linked to the active folder (prioritized people, notes, contact).
    var activeFolderMissionContext: FolderMissionContext?
    /// The shoot root folder that owns `activeFolderMissionContext` (equals `currentFolderURL`,
    /// or its parent when viewing an import `RAW`/`JPEG` subfolder).
    var activeFolderMissionContextOwnerURL: URL?
    /// Per-folder Match/Event roster (loaded alongside mission context so sports/event players
    /// automatically appear in prioritized Person Shown and Face Group suggestions).
    var activeFolderMatchRoster: MatchRoster?
    /// The folder's guest list (`.face_data/event_setup.json`), loaded with the mission context.
    var activeFolderEventSetup: FolderEventSetup?
    @ObservationIgnored private var missionContextLoadTask: Task<Void, Never>?

    /// The event whose guests this folder prioritizes: its own guest list, else the event its
    /// mission references. Live library copy when it still exists, else the stored snapshot.
    var activeFolderEvent: PhotoEvent? {
        FolderEventResolver.event(
            setup: activeFolderEventSetup,
            missionEventID: activeFolderMissionContext?.eventID,
            library: EventStore.shared.allEvents()
        )
    }

    /// Prioritized people for this folder: explicit mission people first, then Match/Event
    /// Roster players, deduplicated case- and diacritic-insensitively with stable 1-based slots
    /// and roster jersey `@` mention tags.
    var prioritizedFolderSlots: [FolderPrioritizedSlot] {
        FolderPrioritizedPeopleMerger.slots(
            missionPeople: activeFolderMissionContext?.prioritizedPeople ?? [],
            matchRoster: activeFolderMatchRoster,
            eventGuests: activeFolderEvent?.guests ?? [],
            eventName: activeFolderEvent?.displayName
        )
    }

    var prioritizedFolderPeople: [(person: MissionPerson, badge: String)] {
        prioritizedFolderSlots.map { ($0.person, $0.badge) }
    }

    func refreshFolderMissionContext() {
        missionContextLoadTask?.cancel()
        guard let folderURL = currentFolderURL?.standardizedFileURL else {
            activeFolderMissionContext = nil
            activeFolderMissionContextOwnerURL = nil
            activeFolderMatchRoster = nil
            activeFolderEventSetup = nil
            return
        }
        missionContextLoadTask = Task { [weak self] in
            let loadedWithOwner = await FolderMissionContextService.shared.loadWithOwnerFolder(for: folderURL)
            guard !Task.isCancelled else { return }

            let ownerFolderURL = loadedWithOwner?.ownerFolderURL ?? folderURL
            var reconciledContext = loadedWithOwner?.context
            if let existing = reconciledContext {
                reconciledContext = await MissionPlanStore.shared.reconcileOpenedFolder(
                    ownerFolderURL,
                    loadedContext: existing
                )
            }
            guard !Task.isCancelled else { return }

            // Load Match/Event roster from the folder (or owning shoot folder for RAW/JPEG subfolders).
            var loadedRoster: MatchRoster?
            if case .loaded(let snapshot) = await MatchRosterService.shared.load(for: folderURL, requestID: UUID()),
               let roster = snapshot.roster {
                loadedRoster = roster
            } else if ownerFolderURL != folderURL,
                      case .loaded(let snapshot) = await MatchRosterService.shared.load(for: ownerFolderURL, requestID: UUID()) {
                loadedRoster = snapshot.roster
            }
            guard !Task.isCancelled else { return }
            let loadedEventSetup = await FolderEventSetupService.shared.loadWithOwnerFolder(for: folderURL)
            guard !Task.isCancelled else { return }

            await MainActor.run {
                guard let self,
                      self.currentFolderURL?.standardizedFileURL == folderURL else { return }
                self.activeFolderMissionContext = reconciledContext
                self.activeFolderMissionContextOwnerURL = reconciledContext != nil ? ownerFolderURL : folderURL
                self.activeFolderMatchRoster = loadedRoster
                self.activeFolderEventSetup = loadedEventSetup
            }
        }
    }
    /// Fired whenever `currentFolderURL` changes to a different standardized path so
    /// `BrowserPanesModel` can persist the updated open-folder session.
    @ObservationIgnored var onCurrentFolderChanged: ((URL?) -> Void)?
    /// Folder assigned to a restored background tab whose scan is deferred until the tab
    /// first becomes visible. Keeps startup I/O focused on on-screen panes while showing
    /// the tab's real title and preserving it if the app quits before the tab is clicked.
    private(set) var deferredRestoredFolderURL: URL?
    var hasDeferredFolderLoad: Bool { deferredRestoredFolderURL != nil }
    var isLoading = false
    var isFullScreen = false {
        didSet {
            syncFullScreenImage()
            if oldValue && !isFullScreen {
                reconcileSelectionOnFullScreenExit()
            }
            if !isFullScreen, deleteConfirmationFullScreenURL != nil {
                cancelDeleteConfirmation()
            }
        }
    }
    var shouldRestoreGridFocus = false
    /// Monotonic token bumped when the grid should explicitly reveal and scroll to the active
    /// selected photo (for example when leaving Full Screen after stepping through images).
    private(set) var scrollActiveItemRequestToken: Int = 0

    func requestScrollActiveItemIntoView() {
        scrollActiveItemRequestToken &+= 1
    }

    /// Ensures the last image viewed in Full Screen stays selected and becomes the active
    /// scroll target when returning to the browser grid.
    private func reconcileSelectionOnFullScreenExit() {
        if let viewedURL = fullScreenImage?.url, urlToVisibleIndex[viewedURL] != nil {
            if !selectedImageIDs.contains(viewedURL) {
                applySelection(ids: [viewedURL], active: viewedURL)
            } else if lastClickedImageURL != viewedURL {
                lastClickedImageURL = viewedURL
            }
        }
        gridScrollAnchor = nil
        requestScrollActiveItemIntoView()
    }
    /// Where this pane's grid was scrolled when SwiftUI last removed it (a split, a collapse,
    /// a tab move, leaving Develop). The next grid built for this pane scrolls back there.
    @ObservationIgnored var gridScrollAnchor: GridScrollAnchor?
    var iCloudDownloadNotice: String?
    /// Non-blocking second phase after the file grid appears. Exposed so the browser can
    /// explain why rating/label/metadata-dependent filters are still settling.
    var metadataLoadingProgress: MetadataLoadingProgress?

    struct FullScreenFaceNavigationItem {
        let imageURL: URL
        /// A face, or a jersey number (`NumberDetection.id`) in a photo without the face.
        let faceID: UUID
    }

    struct FullScreenFaceContext {
        let faceRecognitionViewModel: FaceRecognitionViewModel
        /// The face or jersey number to emphasize.
        var highlightedFaceID: UUID?
        let navigationItems: [FullScreenFaceNavigationItem]?
        let onNavigateToFace: ((UUID?) -> Void)?
    }

    @ObservationIgnored var fullScreenFaceContext: FullScreenFaceContext?
    var errorMessage: String?
    /// Where sidebar folder operations (new, rename, move, trash) and photo-move cancellations
    /// report failures. The sidebar is bound to the primary pane, which may be a background tab;
    /// `BrowserPanesModel` points the primary's at the active pane, and every other pane's at
    /// itself while on screen (else the active pane), so the banner shows where the user is
    /// looking. Nil: this pane.
    @ObservationIgnored var folderOperationErrorReporter: ((String) -> Void)?

    private func reportFolderOperationError(_ message: String) {
        if let folderOperationErrorReporter {
            folderOperationErrorReporter(message)
        } else {
            errorMessage = message
        }
    }
    /// Immutable visible-order selection handed to the shared single/batch rename sheet.
    var batchRenameSheetRequest: BatchRenameSheetRequest?
    /// Reserved for failures that prevent the current folder from producing a usable
    /// grid. Ordinary operation failures use `errorMessage` and remain non-modal.
    var folderLoadErrorMessage: String?
    var sortOrder: SortOrder = .name {
        didSet {
            if sortOrder != .similarity { resetSimilaritySort() }
            AppDefaults.store.set(sortOrder.rawValue, forKey: UserDefaultsKeys.thumbnailSortOrder)
            guard !isBatchUpdating else { return }
            requestRevealActive()
            setNeedsSortRebuild(forceSort: true)
            showSortFeedback()
        }
    }
    var sortReversed: Bool = false {
        didSet {
            AppDefaults.store.set(sortReversed, forKey: UserDefaultsKeys.thumbnailSortReversed)
            guard !isBatchUpdating else { return }
            requestRevealActive()
            setNeedsSortRebuild(forceSort: true)
            showSortFeedback()
        }
    }
    var sortFeedback: String?
    @ObservationIgnored private var sortFeedbackTask: Task<Void, Never>?
    var isSortingBySimilarity = false
    private(set) var similarityScanProgress: ImageSimilarityService.Progress?
    private(set) var similarityReferenceURL: URL?
    @ObservationIgnored private let similarityService = ImageSimilarityService()
    @ObservationIgnored private var similaritySortTask: Task<Void, Never>?
    @ObservationIgnored private var similarityInputs: [ImageSimilarityService.Input] = []
    @ObservationIgnored private var similarityOrder: [URL] = []
    @ObservationIgnored private var similarityRequestID = UUID()
    var favoriteFolders: [FavoriteFolder] = []
    var subfoldersByOpenFolder: [URL: [URL]] = [:]

    /// Direct non-hidden sub-folders of the currently open folder (populated when the folder loads).
    var currentFolderSubfolders: [URL] {
        guard let url = currentFolderURL else { return [] }
        return subfoldersByOpenFolder[url]
            ?? subfoldersByOpenFolder[url.standardizedFileURL]
            ?? []
    }
    var expandedFavoriteFolders: Set<FavoriteFolderExpansion> = []
    var expandedLocationFolders: Set<URL> = []
    /// Latest folder the sidebar tree expanded to; the sidebar scrolls it into view.
    var sidebarRevealRequest: SidebarRevealRequest?
    /// Transient accent flash on a sidebar row after an explicit "Show in Sidebar" action.
    var highlightedSidebarRow: SidebarFolderRowIdentity?
    @ObservationIgnored private var sidebarRevealTask: Task<Void, Never>?
    @ObservationIgnored private var sidebarHighlightClearTask: Task<Void, Never>?
    var manualOrder: [URL] = [] {
        didSet {
            guard !isBatchUpdating else { return }
            if sortOrder == .manual { setNeedsSortRebuild(forceSort: true) }
        }
    }
    @ObservationIgnored var draggedImageURLs: Set<URL> = []
    @ObservationIgnored private var lastSearchTextEdit: ContinuousClock.Instant?
    /// True only while the user is actively typing a search (shortly after the last
    /// keystroke). Auto-refresh defers during typing but must still run while a search
    /// stays applied, or tethered/imported files never appear.
    var isEditingSearchText: Bool {
        guard let lastSearchTextEdit else { return false }
        return ContinuousClock.now - lastSearchTextEdit < .seconds(1)
    }
    var searchText: String = "" {
        didSet {
            guard !isBatchUpdating else { return }
            lastSearchTextEdit = .now
            requestRevealActive()
            searchDebounceTask?.cancel()
            if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                setNeedsVisibleRebuild()
            } else {
                searchDebounceTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(200))
                    guard !Task.isCancelled else { return }
                    self?.setNeedsVisibleRebuild()
                }
            }
        }
    }
    /// What the search field matches: filenames and metadata text, or the pictures themselves
    /// (MobileCLIP content search, queries translated to English on-device).
    enum SearchMode: String, CaseIterable, Sendable {
        case metadata
        case content
    }
    var searchMode: SearchMode = .metadata {
        didSet {
            guard searchMode != oldValue else { return }
            AppDefaults.store.set(searchMode.rawValue, forKey: UserDefaultsKeys.browserSearchMode)
            if searchMode == .metadata { resetContentSearch() }
            requestRevealActive()
            setNeedsVisibleRebuild()
        }
    }
    /// Content search normally shows only good matches; this shows every photo, best first.
    var contentSearchShowsAllRanked = false {
        didSet {
            guard contentSearchShowsAllRanked != oldValue else { return }
            AppDefaults.store.set(contentSearchShowsAllRanked, forKey: UserDefaultsKeys.contentSearchShowsAllRanked)
            setNeedsVisibleRebuild()
        }
    }
    private(set) var contentSearchState: ContentSearchState = .idle
    /// Photos the current content query matched (before rating/label filters); nil while no
    /// ranked result exists.
    private(set) var contentSearchMatchCount: Int?
    /// Set to ask the window to download a translation language (the system shows its sheet).
    var translationDownloadConfiguration: TranslationSession.Configuration?
    @ObservationIgnored private var contentSearchScores: [URL: Float]?
    @ObservationIgnored private var contentSearchRequestKey: ContentSearchRequestKey?
    @ObservationIgnored private var contentSearchTask: Task<Void, Never>?
    @ObservationIgnored private var contentSearchRequestID = UUID()
    @ObservationIgnored private var contentSearchGeneration = 0
    @ObservationIgnored private var contentSearchLastPartialRefresh = ContinuousClock.now
    @ObservationIgnored var contentSearchIndex: ContentSearchIndex = .shared
    @ObservationIgnored var contentSearchModelIsInstalled: () -> Bool = { ContentSearchModelManager.shared.isInstalled }
    @ObservationIgnored var contentSearchPrepareQuery: @Sendable (String) async throws -> ContentSearchPreparedQuery = {
        try await ContentSearchQueryTranslator.prepare($0)
    }
    @ObservationIgnored var contentSearchEncodeQuery: @Sendable (String) async throws -> [Float] = {
        try await BrowserViewModel.encodeContentSearchQuery($0)
    }

    var isContentSearchActive: Bool {
        searchMode == .content && !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var minimumStarRating: StarRating = .none {
        didSet { if !isBatchUpdating { filterSettingDidChange() } }
    }
    var selectedColorLabels: Set<ColorLabel> = [] {
        didSet { if !isBatchUpdating { filterSettingDidChange() } }
    }
    var quickFilter: QuickFilter = .all {
        didSet { if !isBatchUpdating { filterSettingDidChange() } }
    }
    var personShownFilter: PersonShownFilter = .any {
        didSet { if !isBatchUpdating { filterSettingDidChange() } }
    }
    /// Shows only photos whose Person Shown names this person (matched like guest names: case,
    /// accents and spacing ignored). Set from the guest coverage list.
    var personShownNameFilter: String? {
        didSet { if !isBatchUpdating { filterSettingDidChange() } }
    }
    var editedFilter: EditedFilter = .any {
        didSet { if !isBatchUpdating { filterSettingDidChange() } }
    }
    /// Completeness check against the user's required-metadata fields (configured in Settings).
    var requiredMetadataFilter: RequiredMetadataFilter = .any {
        didSet { if !isBatchUpdating { filterSettingDidChange() } }
    }
    /// Fields the browser should filter to "missing". OR semantics, matching color-label selection:
    /// an image passes when it's missing at least one of these. Empty → inactive.
    var missingFieldFilters: Set<MetadataFieldID> = [] {
        didSet { if !isBatchUpdating { filterSettingDidChange() } }
    }

    @ObservationIgnored private var folderFilterStates: [URL: FolderFilterState] = [:]

    @ObservationIgnored private var thumbnailScalePersistTask: Task<Void, Never>?

    var thumbnailScale: Double = 1.0 {
        didSet {
            guard thumbnailScale != oldValue else { return }
            let scale = thumbnailScale
            thumbnailScalePersistTask?.cancel()
            thumbnailScalePersistTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                AppDefaults.store.set(scale, forKey: UserDefaultsKeys.thumbnailScale)
            }
        }
    }

    var gridLayoutMode: BrowserGridLayoutMode = .uniform {
        didSet {
            guard gridLayoutMode != oldValue else { return }
            AppDefaults.store.set(gridLayoutMode.rawValue, forKey: UserDefaultsKeys.browserGridLayoutMode)
        }
    }

    var showFilenames: Bool = true {
        didSet {
            guard showFilenames != oldValue else { return }
            AppDefaults.store.set(showFilenames, forKey: UserDefaultsKeys.browserShowFilenames)
        }
    }

    var colorLabelStyle: BrowserColorLabelStyle = .bar {
        didSet {
            guard colorLabelStyle != oldValue else { return }
            AppDefaults.store.set(colorLabelStyle.rawValue, forKey: UserDefaultsKeys.browserColorLabelStyle)
        }
    }

    var starRatingStyle: BrowserStarRatingStyle = .stars {
        didSet {
            guard starRatingStyle != oldValue else { return }
            AppDefaults.store.set(starRatingStyle.rawValue, forKey: UserDefaultsKeys.browserStarRatingStyle)
        }
    }

    var thumbnailDisplayOptions: ThumbnailDisplayOptions {
        ThumbnailDisplayOptions(
            showFilenames: showFilenames,
            colorLabelStyle: colorLabelStyle,
            starRatingStyle: starRatingStyle
        )
    }

    var fileVisibility: BrowserFileVisibility = .photos {
        didSet {
            guard fileVisibility != oldValue else { return }
            AppDefaults.store.set(fileVisibility.rawValue, forKey: UserDefaultsKeys.browserFileVisibility)
            AppDefaults.store.set(fileVisibility.legacyShowAllFiles, forKey: UserDefaultsKeys.showAllFiles)
            if let url = currentFolderURL, !hasDeferredFolderLoad { loadFolder(url: url) }
        }
    }

    var showOriginalThumbnails: Bool = false {
        didSet {
            AppDefaults.store.set(showOriginalThumbnails, forKey: UserDefaultsKeys.showOriginalThumbnails)
        }
    }

    var copiedCameraRawSettings: CameraRawSettings?
    var copiedIPTCMetadata: IPTCMetadata?

    let fileSystemService: FileSystemService
    /// Injected so split-view panes can share a single decode gate + NSCache rather than
    /// each pane spinning up its own (which would double concurrent decodes and thrash).
    let thumbnailService: ThumbnailService
    let metadataReadService = SwiftExifReadService()
    private let xmpSidecarLoadService: BrowserXMPSidecarLoadService
    private let hdrClassificationService: BrowserHDRClassificationService
    private let presentationFactsService: FullScreenImagePresentationFactsService
    private let pathContainmentService: SafePathContainmentService
    @ObservationIgnored private(set) var writeEngine: any MetadataWriteEngine = SwiftExifWriteEngine()
    /// Injected for the same reason as `thumbnailService` — sharing one IOSurface pool across
    /// panes avoids doubling full-screen-preview memory pressure.
    @ObservationIgnored let fullScreenImageCache: FullScreenImageCache
    /// Content token (size+mtime) the thumbnail caches were last populated under, per
    /// URL, surviving folder navigation. Lets `loadFolder` drop a stale thumbnail when a
    /// file was replaced at a path it previously occupied (delete + re-export) while the
    /// folder was inactive — the URL-keyed caches alone can't tell the file changed.
    /// Bounded (NSCache) so it can't grow without limit across a long session of folder
    /// hops; an evicted token at worst skips one stale-thumbnail invalidation, which the
    /// thumbnail NSCache self-heals on regeneration.
    @ObservationIgnored private let thumbnailContentTokens: NSCache<NSURL, NSString> = {
        let c = NSCache<NSURL, NSString>()
        c.countLimit = 20_000
        return c
    }()
    private struct RecentFolderSnapshotKey: Hashable {
        let folderPath: String
        let fileVisibility: BrowserFileVisibility
    }
    private struct RecentFolderSnapshot {
        let key: RecentFolderSnapshotKey
        let images: [ImageFile]
        let expiresAt: ContinuousClock.Instant
    }
    /// Short-lived metadata snapshots of recently visited folders so switching back and forth
    /// displays the grid and cached thumbnails on Frame 1 while disk reconciliation runs in
    /// the background.
    @ObservationIgnored private var recentFolderSnapshots: [RecentFolderSnapshot] = []
    private static let maxRecentFolderSnapshots = 6
    private static let recentFolderSnapshotTTL: Duration = ThumbnailService.defaultRecentFolderRetentionTTL
    private let sidecarService = MetadataSidecarService()
    private let xmpSidecarService = XMPSidecarService()

    private let logger = Logger(subsystem: "com.aagedal.photo-agent", category: "BrowserViewModel")
    private let perfLog = Logger(subsystem: "com.aagedal.photo-agent", category: "MetadataPerf")
    @ObservationIgnored var onImagesDeleted: ((Set<URL>) -> Void)?
    /// Set on the primary pane (which serves the sidebar): finds the pane showing dragged photos,
    /// so a drop on a sidebar folder moves them through the pane that lists them, preferring the
    /// pane the drag started in (the second argument).
    @ObservationIgnored var paneOwningImages: (([URL], BrowserViewModel?) -> BrowserViewModel?)?
    /// Set on the primary pane: the pane whose grid has a photo drag in flight, if any.
    @ObservationIgnored var paneDraggingImages: (() -> BrowserViewModel?)?
    @ObservationIgnored private let imageTrashHandler: any ImageTrashHandling

    @ObservationIgnored private var searchDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var imageMutationTask: Task<Void, Never>?
    @ObservationIgnored private var metadataReviewMutationPreparationTask: Task<Void, Never>?
    @ObservationIgnored private var isApplyingPreparedReviewMutation = false
    @ObservationIgnored private var needsSortRebuild = false
    @ObservationIgnored private var needsVisibleRebuild = false
    @ObservationIgnored private var needsForceSortOnRebuild = false
    @ObservationIgnored private var rebuildCoalesceTask: Task<Void, Never>?
    @ObservationIgnored private var isBatchUpdating = false
    @ObservationIgnored private(set) var lastRefreshModifiedURLs: Set<URL> = []

    /// Clear after the auto-refresh modifier has processed the modified URLs,
    /// so stale entries don't trigger repeated metadata reloads.
    func clearLastRefreshModifiedURLs() {
        lastRefreshModifiedURLs = []
    }
    @ObservationIgnored private var isAutoRefreshing = false
    @ObservationIgnored private let refreshSidecarLoader: @Sendable (URL) async -> [URL: MetadataSidecar]
    @ObservationIgnored private var autoRefreshRequestID: UUID?
    @ObservationIgnored private var isRenameQuiesced = false
    @ObservationIgnored private var isMetadataLoading = false
    @ObservationIgnored private var metadataLoadRequestID: UUID?
    @ObservationIgnored private var metadataProgressID: UUID?
    @ObservationIgnored private var pendingMetadataURLs: Set<URL> = []
    /// Photos with an on-demand develop-settings read in flight (`ensureDevelopSettingsLoaded`).
    @ObservationIgnored private var developSettingsReadsInFlight: Set<URL> = []
    @ObservationIgnored private var retinaPreCacheTask: Task<Void, Never>?
    @ObservationIgnored private var retinaPreCacheRequestID: UUID?
    @ObservationIgnored private var suppressImagesCascade = false
    @ObservationIgnored private var pendingMetadataDrainTask: Task<Void, Never>?
    @ObservationIgnored private var autoRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var folderOrientationLoadRequestID: UUID?
    @ObservationIgnored private var folderOrientationTask: Task<Void, Never>?
    /// Identity of the running eager orientation pass (nil when none is running).
    @ObservationIgnored private var eagerOrientationPassID: UUID?
    /// Rows whose orientation an authoritative source (metadata batch, pending draft,
    /// rotation, refresh) wrote while the eager pass runs. The pass never overwrites them,
    /// even when the authoritative value happens to equal the pass's starting value.
    @ObservationIgnored private var eagerOrientationAuthoritativeURLs: Set<URL> = []
    @ObservationIgnored private var refreshOrientationLoadRequestID: UUID?
    @ObservationIgnored private var fieldMutationTask: Task<Void, Never>?
    @ObservationIgnored private var fieldMutationBatchesInFlight = 0
    /// True while browser rating/label/rotation writes are still running. Their own
    /// FSEvents echoes are folded into one folder refresh after the queue drains.
    var hasFieldMutationWritesInFlight: Bool { fieldMutationBatchesInFlight > 0 }
    /// Photos whose queued rating/label/rotation write has not finished yet.
    @ObservationIgnored private(set) var pendingFieldMutationWriteCount = 0
    /// "Ratings/labels: 120 remaining" for the quit "Saving Changes…" prompt, or nil when idle.
    var fieldMutationActivityDescription: String? {
        guard hasFieldMutationWritesInFlight else { return nil }
        let remaining = max(pendingFieldMutationWriteCount, 1)
        return String(localized: "Ratings/labels: \(remaining) remaining")
    }
    @ObservationIgnored private var fieldMutationDisplayID = UUID()
    @ObservationIgnored private var tagReadRevisions: [URL: UUID] = [:]
    @ObservationIgnored private var fieldMutationRequestIDs: [URL: [String: UUID]] = [:]
    @ObservationIgnored private var fieldMutationFallbacks: [URL: [String: (displayID: UUID, image: ImageFile, unresolved: [MetadataFieldMutationWriteResult])]] = [:]
    @ObservationIgnored private let injectedFieldMutationWriter: (@Sendable (MetadataFieldMutationWriteRequest) async -> MetadataFieldMutationWriteResult)?
    @ObservationIgnored private let fieldMutationModeResolver: @MainActor (Bool, Bool) -> MetadataWriteMode
    private(set) var fieldMutationResults: [MetadataFieldMutationWriteResult] = []
    private(set) var metadataReviewEditors: [String: MetadataReviewEditorState] = [:]
    private(set) var metadataReviewLoading: Set<String> = []
    private(set) var metadataReviewLoadErrors: [String: String] = [:]
    private var metadataReviewFreezeOwners: [String: UUID] = [:]
    @ObservationIgnored private var metadataReviewLoadIDs: [String: UUID] = [:]
    /// The Review row whose field currently has keyboard focus in this browser. Only that editor
    /// owns the key window's input-method composition, so only it refuses a capture for it.
    @ObservationIgnored private(set) var metadataReviewFocusedKey: String?
    /// Resolved review keys per URL; resolving symlinks on every row render was measurable.
    @ObservationIgnored private var metadataReviewKeyCache: [URL: String] = [:]
    @ObservationIgnored private let metadataReviewBaselineLoader: (@Sendable (URL, URL) async throws -> MetadataReviewLoadedBaseline)?
    let metadataReviewCoordinator: CaptionWorkspaceFlushCoordinator
    @ObservationIgnored private var batchReadTask: Task<Void, Never>?
    /// Reset All Edits writes run to completion even when the folder changes: cancelling one
    /// halfway would leave some photos reset on disk and others not, with nothing reported.
    @ObservationIgnored private var resetEditsTask: Task<Void, Never>?
    @ObservationIgnored private var autoDevelopBatchTask: Task<Void, Never>?
    @ObservationIgnored private var autoDevelopBatchGeneration: UInt64 = 0
    @ObservationIgnored private var autoDevelopCompletionHandlers: [@MainActor (BatchOperationResult) -> Void] = []
    @ObservationIgnored private var autoDevelopPhotoUpdatedHandler: (@MainActor (URL, CameraRawSettings?, AutoDevelopBatchPersistenceResult?) -> Void)?
    /// True while this pane's active Auto Draft queue spans more than one folder (e.g., a
    /// multi-folder post-import batch). Closing Tab 1 must not cancel work owned by Tabs 2..N.
    @ObservationIgnored private(set) var hasMultiFolderAutoDevelopBatch = false
    @ObservationIgnored private var recentAutoDevelopModifiedURLs: Set<URL> = []
    @ObservationIgnored private var pendingAutoDevelopQueue: [AutoDevelopBatchQueueItem] = []
    @ObservationIgnored private var queuedAutoDevelopURLs: Set<URL> = []
    @ObservationIgnored private var activeAutoDevelopURL: URL?
    @ObservationIgnored private var autoDevelopCompletedCount: Int = 0
    @ObservationIgnored private var autoDevelopTotalCount: Int = 0
    @ObservationIgnored private var autoDevelopCurrentFilename: String = ""
    @ObservationIgnored private var autoDevelopCurrentActionName: String = String(localized: "Auto Draft")
    var autoDevelopBatchProgress: AutoDevelopBatchProgress?
    var isRunningAutoDevelopBatch: Bool { autoDevelopBatchProgress != nil }

    /// Count of selected photos that are eligible to start or be appended to the Auto Draft queue.
    func autoDraftEligibleCountForSelection() -> Int {
        selectedImages.lazy
            .filter { image in
                image.isImageFile
                    && !image.isICloudDownloadPending
                    && !self.queuedAutoDevelopURLs.contains(image.url)
                    && self.activeAutoDevelopURL != image.url
            }
            .count
    }

    /// Destructive IPTC removal runs serialized and is never cancelled by folder navigation.
    @ObservationIgnored private var removeIPTCTask: Task<Void, Never>?
    @ObservationIgnored private var removeIPTCPreflightTask: Task<Void, Never>?
    @ObservationIgnored private var removeIPTCPreflightRequestID: UUID?
    @ObservationIgnored private var pendingStatusRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var renamePlanningTask: Task<Void, Never>?
    @ObservationIgnored private var renamePlanningRequestID: UUID?
    /// Transient success/info notice for file operations without their own sheet (e.g. Move
    /// Rejected to Folder), optionally offering to reveal the affected folder in Finder.
    var fileOperationNotice: FileOperationNotice?
    /// True while Rename… resolves voice-memo companions before its sheet can open.
    private(set) var isPreparingRename = false
    @ObservationIgnored private let voiceMemoRenamePlanningService: VoiceMemoRenamePlanningService

    @ObservationIgnored private let favoritesDefaults: UserDefaults
    @ObservationIgnored private let favoriteBookmarkService: FavoriteFolderBookmarkService
    @ObservationIgnored private var favoritesDidLoad = false
    @ObservationIgnored private var favoriteLoadRequestID = UUID()
    @ObservationIgnored private var favoriteLoadTask: Task<Void, Never>?

    private let favoritesKey = UserDefaultsKeys.favoriteFolders

    private(set) var sortedImages: [ImageFile] = []
    /// Cached projection of `sortedImages.filter(\.isImageFile)`, rebuilt alongside `sortedImages`
    /// so workspace presenters don't allocate a filtered copy on every `ContentView.body` pass.
    private(set) var imageOnlySortedImages: [ImageFile] = []
    private(set) var urlToSortedIndex: [URL: Int] = [:]
    private(set) var urlToImageIndex: [URL: Int] = [:]
    private(set) var visibleImages: [ImageFile] = []
    private(set) var urlToVisibleIndex: [URL: Int] = [:]

    var isFilteringActive: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || minimumStarRating != .none
            || !selectedColorLabels.isEmpty
            || quickFilter != .all
            || personShownFilter != .any
            || personShownNameFilter != nil
            || editedFilter != .any
            || requiredMetadataFilter != .any
            || !missingFieldFilters.isEmpty
    }

    @ObservationIgnored private(set) var selectedImagesCache: [ImageFile] = []
    @ObservationIgnored private var urlToSelectedIndex: [URL: Int] = [:]
    /// Scene-owned handoff used when this pane adds a root that the primary pane's
    /// shared sidebar must also register.
    @ObservationIgnored var onRevealFolderInSidebar: ((URL) -> Void)?
    /// Notifies the sidebar-owning primary pane when any pane discovers subfolders for a folder
    /// (on folder load or refresh), so secondary tabs keep the left sidebar immediately current.
    @ObservationIgnored var onSubfoldersDiscovered: ((URL, [URL]) -> Void)?

    init(thumbnailService: ThumbnailService = ThumbnailService(),
         fullScreenImageCache: FullScreenImageCache = FullScreenImageCache(),
         imageTrashHandler: any ImageTrashHandling = SystemImageTrashHandler(),
         fileSystemService: FileSystemService = FileSystemService(),
         xmpSidecarLoadService: BrowserXMPSidecarLoadService = BrowserXMPSidecarLoadService(),
         hdrClassificationService: BrowserHDRClassificationService = .shared,
         presentationFactsService: FullScreenImagePresentationFactsService = .shared,
         pathContainmentService: SafePathContainmentService = .shared,
         voiceMemoRenamePlanningService: VoiceMemoRenamePlanningService = .shared,
         favoritesDefaults: UserDefaults = AppDefaults.store,
         favoriteBookmarkService: FavoriteFolderBookmarkService = .shared,
         fieldMutationWriter: (@Sendable (MetadataFieldMutationWriteRequest) async -> MetadataFieldMutationWriteResult)? = nil,
         fieldMutationModeResolver: @escaping @MainActor (Bool, Bool) -> MetadataWriteMode = {
             MetadataWriteMode.current(forC2PA: $0, isRaw: $1)
         },
         metadataReviewBaselineLoader: (@Sendable (URL, URL) async throws -> MetadataReviewLoadedBaseline)? = nil,
         metadataReviewCoordinator: CaptionWorkspaceFlushCoordinator = .shared,
         subfolderLoader: (@Sendable (URL) async throws -> [URL])? = nil,
         refreshSidecarLoader: @escaping @Sendable (URL) async -> [URL: MetadataSidecar] = {
             await MetadataSidecarService().loadAllSidecars(in: $0)
         }) {
        self.metadataReviewBaselineLoader = metadataReviewBaselineLoader
        self.metadataReviewCoordinator = metadataReviewCoordinator
        self.injectedFieldMutationWriter = fieldMutationWriter
        self.fieldMutationModeResolver = fieldMutationModeResolver
        // Use a dedicated FileSystemService actor for sidebar directory listings so
        // expanding/revealing folders in the sidebar never queues behind heavy folder
        // image scans or thousands of EXIF orientation reads on `fileSystemService`.
        let sidebarDirectoryService = FileSystemService()
        self.subfolderLoader = subfolderLoader ?? { try await sidebarDirectoryService.listSubfolders(at: $0) }
        self.refreshSidecarLoader = refreshSidecarLoader
        self.thumbnailService = thumbnailService
        self.fullScreenImageCache = fullScreenImageCache
        self.imageTrashHandler = imageTrashHandler
        self.fileSystemService = fileSystemService
        self.xmpSidecarLoadService = xmpSidecarLoadService
        self.hdrClassificationService = hdrClassificationService
        self.presentationFactsService = presentationFactsService
        self.pathContainmentService = pathContainmentService
        self.voiceMemoRenamePlanningService = voiceMemoRenamePlanningService
        self.favoritesDefaults = favoritesDefaults
        self.favoriteBookmarkService = favoriteBookmarkService
        if let raw = AppDefaults.store.string(forKey: UserDefaultsKeys.thumbnailSortOrder),
           let stored = SortOrder(rawValue: raw) {
            sortOrder = stored
        }
        sortReversed = AppDefaults.store.bool(forKey: UserDefaultsKeys.thumbnailSortReversed)
        if let rawMode = AppDefaults.store.string(forKey: UserDefaultsKeys.browserSearchMode),
           let storedMode = SearchMode(rawValue: rawMode) {
            searchMode = storedMode
        }
        contentSearchShowsAllRanked = AppDefaults.store.bool(forKey: UserDefaultsKeys.contentSearchShowsAllRanked)
        let storedScale = AppDefaults.store.double(forKey: UserDefaultsKeys.thumbnailScale)
        if storedScale >= 0.5 && storedScale <= 2.0 {
            thumbnailScale = storedScale
        }
        if let rawLayout = AppDefaults.store.string(forKey: UserDefaultsKeys.browserGridLayoutMode),
           let storedLayout = BrowserGridLayoutMode(rawValue: rawLayout) {
            gridLayoutMode = storedLayout
        }
        if AppDefaults.store.object(forKey: UserDefaultsKeys.browserShowFilenames) != nil {
            showFilenames = AppDefaults.store.bool(forKey: UserDefaultsKeys.browserShowFilenames)
        }
        if let rawColorStyle = AppDefaults.store.string(forKey: UserDefaultsKeys.browserColorLabelStyle),
           let storedColorStyle = BrowserColorLabelStyle(rawValue: rawColorStyle) {
            colorLabelStyle = storedColorStyle
        }
        if let rawStarStyle = AppDefaults.store.string(forKey: UserDefaultsKeys.browserStarRatingStyle),
           let storedStarStyle = BrowserStarRatingStyle(rawValue: rawStarStyle) {
            starRatingStyle = storedStarStyle
        }
        self.showOriginalThumbnails = AppDefaults.store.bool(forKey: UserDefaultsKeys.showOriginalThumbnails)
        self.fileVisibility = BrowserFileVisibility.saved()
    }

    deinit {
        similaritySortTask?.cancel()
        sortFeedbackTask?.cancel()
        searchDebounceTask?.cancel()
        rebuildCoalesceTask?.cancel()
        retinaPreCacheTask?.cancel()
        loadFolderTask?.cancel()
        pendingMetadataDrainTask?.cancel()
        removeIPTCPreflightTask?.cancel()
        autoRefreshTask?.cancel()
        batchReadTask?.cancel()
        renamePlanningTask?.cancel()
        favoriteLoadTask?.cancel()
        subfolderLoadTask?.cancel()
        subfolderRefreshTask?.cancel()
        folderOrientationTask?.cancel()
        folderOrientationLoadRequestID = nil
        refreshOrientationLoadRequestID = nil
        imageMutationTask?.cancel()
        metadataReviewMutationPreparationTask?.cancel()
        autoDevelopBatchTask?.cancel()
        missionContextLoadTask?.cancel()
        sidebarRevealTask?.cancel()
        sidebarHighlightClearTask?.cancel()
        thumbnailScalePersistTask?.cancel()
        pendingStatusRefreshTask?.cancel()
    }

    var selectedImages: [ImageFile] { selectedImagesCache }

    /// The given photos this folder currently knows to carry Content Credentials. C2PA detection
    /// finishes after a photo is first listed, so metadata saves add this to the editor's facts.
    func c2paURLs(among urls: [URL]) -> Set<URL> {
        Set(urls.filter { url in
            guard let index = validImageIndex(for: url), images.indices.contains(index) else { return false }
            return images[index].hasC2PA
        })
    }

    var firstSelectedImage: ImageFile? {
        guard let firstID = selectedImageIDs.first else { return nil }
        if let index = validImageIndex(for: firstID) { return images[index] }
        return nil
    }

    /// Same resolution the viewer used to compute from `images` (active row if selected,
    /// else the first selected row), applied only when the resolved row differs. O(1).
    private func syncFullScreenImage() {
        // Outside full screen nothing reads it; entering full screen re-syncs. Leaving the
        // last value in place keeps a closing viewer from seeing a transient nil.
        guard isFullScreen else { return }
        func indexed(_ url: URL) -> ImageFile? {
            guard let index = validImageIndex(for: url), images.indices.contains(index),
                  images[index].url == url else { return nil }
            return images[index]
        }
        var resolved: ImageFile?
        if let active = lastClickedImageURL, selectedImageIDs.contains(active) {
            resolved = indexed(active)
        }
        if resolved == nil, let first = selectedImageIDs.first {
            resolved = indexed(first)
        }
        if resolved != fullScreenImage { fullScreenImage = resolved }
    }

    private func rebuildSortedCache(forceSort: Bool = true) {
        let needsSort = forceSort || sortOrder == .rating || sortOrder == .label || sortOrder == .similarity
        if needsSort {
            let sorted: [ImageFile]
            // Key sorts apply the reverse toggle to the key only, so equal keys always stay
            // in ascending filename order (Finder/Photo Mechanic) instead of directory order.
            var reversalApplied = false
            let images = self.images
            switch sortOrder {
            case .name:
                sorted = filenameOrder().order.map { images[$0] }
            case .dateCreated:
                sorted = sortedWithNameTieBreak(descending: true) { $0.dateCreated }
                reversalApplied = true
            case .dateModified:
                sorted = sortedWithNameTieBreak(descending: true) { $0.dateModified }
                reversalApplied = true
            case .dateAdded:
                sorted = sortedWithNameTieBreak(descending: true) { $0.dateAdded }
                reversalApplied = true
            case .rating:
                sorted = sortedWithNameTieBreak(descending: true) { $0.starRating.rawValue }
                reversalApplied = true
            case .label:
                sorted = sortedWithNameTieBreak(descending: false) { $0.colorLabel.shortcutIndex ?? 0 }
                reversalApplied = true
            case .fileType:
                sorted = Self.fileTypeSorted(images, nameRank: filenameOrder().rank)
            case .similarity:
                updateSimilaritySortIfNeeded()
                let byURL = Dictionary(uniqueKeysWithValues: images.map { ($0.url, $0) })
                let ordered = Set(similarityOrder)
                sorted = similarityOrder.compactMap { byURL[$0] }
                    + similarityNameOrderedImages().filter { !ordered.contains($0.url) }
            case .manual:
                // Manual order is session-only (every folder load clears it); files the
                // user hasn't arranged fall back to name order, never raw directory order.
                let byName = filenameOrder().order.map { images[$0] }
                if manualOrder.isEmpty {
                    sorted = byName
                } else {
                    let imagesByURL = Dictionary(uniqueKeysWithValues: images.map { ($0.url, $0) })
                    // `manualOrder` can briefly hold a URL twice (a file deleted outside the
                    // app, then another renamed onto its name). A repeated row would trap
                    // `urlToSortedIndex` below and the grid's diffable snapshot, so emit each once.
                    var emitted = Set<URL>()
                    var result = manualOrder.compactMap { url -> ImageFile? in
                        guard emitted.insert(url).inserted else { return nil }
                        return imagesByURL[url]
                    }
                    let manualSet = Set(manualOrder)
                    result.append(contentsOf: byName.filter { !manualSet.contains($0.url) })
                    sorted = result
                }
            }
            let final = (sortReversed && sortOrder != .manual && !reversalApplied) ? sorted.reversed() : sorted
            sortedImages = Array(final)
            imageOnlySortedImages = sortedImages.filter(\.isImageFile)
            urlToSortedIndex = Dictionary(uniqueKeysWithValues: sortedImages.enumerated().map { ($1.url, $0) })
        } else {
            // Same images, just updated properties — refresh sortedImages in existing order
            // using the already-maintained `urlToImageIndex` instead of allocating a new dictionary.
            var refreshed: [ImageFile] = []
            refreshed.reserveCapacity(sortedImages.count)
            for row in sortedImages {
                if let index = validImageIndex(for: row.url) {
                    refreshed.append(images[index])
                }
            }
            sortedImages = refreshed
            imageOnlySortedImages = refreshed.filter(\.isImageFile)
        }
        rebuildVisibleCache()
    }

    /// Sorts by a precomputed key, breaking ties by the cached filename rank rather than a
    /// `localizedStandardCompare` per comparison (identical order, far fewer string compares).
    private func sortedWithNameTieBreak<Key: Comparable>(
        descending: Bool,
        by key: (ImageFile) -> Key
    ) -> [ImageFile] {
        let descending = descending != sortReversed
        let images = self.images
        let keys = images.map(key)
        let rank = filenameOrder().rank
        return images.indices.sorted { lhs, rhs in
            if keys[lhs] != keys[rhs] { return descending ? keys[lhs] > keys[rhs] : keys[lhs] < keys[rhs] }
            return rank[lhs] < rank[rhs]
        }.map { images[$0] }
    }

    /// Sorting indices by precomputed keys yields the same permutation as sorting the rows
    /// with the equivalent comparator (same stable algorithm, same comparison results),
    /// without moving large `ImageFile` values on every swap.
    static func reordered<Key>(_ rows: [ImageFile], by key: (ImageFile) -> Key,
                               _ areInIncreasingOrder: (Key, Key) -> Bool) -> [ImageFile] {
        let keys = rows.map(key)
        return rows.indices.sorted { areInIncreasingOrder(keys[$0], keys[$1]) }.map { rows[$0] }
    }

    /// Stable `localizedStandardCompare` filename permutation of `rows`.
    static func filenameSortPermutation(_ rows: [ImageFile]) -> [Int] {
        rows.indices.sorted {
            rows[$0].filename.localizedStandardCompare(rows[$1].filename) == .orderedAscending
        }
    }

    /// Extension order, then filename. `nameRank` (from `filenameSortPermutation`) replaces
    /// the per-comparison filename compare: it orders localized-different names identically
    /// and orders localized-equal names by listing position, which is what the stable sort
    /// kept for them.
    static func fileTypeSorted(_ rows: [ImageFile], nameRank: [Int]) -> [ImageFile] {
        let extensions = rows.map { $0.url.pathExtension.lowercased() }
        return rows.indices.sorted { lhs, rhs in
            if extensions[lhs] != extensions[rhs] {
                return extensions[lhs].localizedStandardCompare(extensions[rhs]) == .orderedAscending
            }
            return nameRank[lhs] < nameRank[rhs]
        }.map { rows[$0] }
    }

    /// Filename orders depend only on the URL list, so the localized comparisons run once
    /// per listing change rather than on every reverse toggle, file-type sort or
    /// similarity rebuild. `order` is the stable `localizedStandardCompare` permutation of
    /// `images`; `rank[i]` is row i's position in it (ties keep listing order, as before).
    @ObservationIgnored private var filenameOrderCache: (urls: [URL], order: [Int], rank: [Int])?
    @ObservationIgnored private var similarityNameOrderCache: (urls: [URL], order: [Int])?

    private func filenameOrder() -> (order: [Int], rank: [Int]) {
        let images = self.images
        let urls = images.map(\.url)
        if let cache = filenameOrderCache, cache.urls == urls { return (cache.order, cache.rank) }
        let order = Self.filenameSortPermutation(images)
        var rank = [Int](repeating: 0, count: images.count)
        for (position, index) in order.enumerated() { rank[index] = position }
        filenameOrderCache = (urls, order, rank)
        return (order, rank)
    }

    /// `images` in `similarityNameOrder` (a total order, so filtering this list equals
    /// sorting a filtered subset).
    private func similarityNameOrderedImages() -> [ImageFile] {
        let images = self.images
        let urls = images.map(\.url)
        if let cache = similarityNameOrderCache, cache.urls == urls { return cache.order.map { images[$0] } }
        let order = images.indices.sorted { Self.similarityNameOrder(images[$0], images[$1]) }
        similarityNameOrderCache = (urls, order)
        return order.map { images[$0] }
    }

    private func showSortFeedback() {
        sortFeedbackTask?.cancel()
        sortFeedback = sortOrder.overlayDescription(reversed: sortReversed)
        sortFeedbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.sortFeedback = nil
        }
    }

    private func setNeedsSortRebuild(forceSort: Bool = true) {
        needsSortRebuild = true
        if forceSort { needsForceSortOnRebuild = true }
        scheduleCoalescedRebuild()
    }

    private func setNeedsVisibleRebuild() {
        needsVisibleRebuild = true
        scheduleCoalescedRebuild()
    }

    private func filterSettingDidChange() {
        requestRevealActive()
        setNeedsVisibleRebuild()
    }

    /// The stored requirement levels and minimum lengths the visible list was last filtered
    /// with. Compared as raw bytes so unrelated defaults changes cost no decoding or rebuild.
    @ObservationIgnored private var appliedRequirementPreferences: [Data?]?

    /// Called on any defaults change: rebuilds the grid only when a Required Metadata filter
    /// is active and the requirement settings it depends on actually changed.
    func metadataRequirementsMayHaveChanged(defaults: UserDefaults = AppDefaults.store) {
        let current = [
            defaults.data(forKey: UserDefaultsKeys.metadataRequirementLevels),
            defaults.data(forKey: UserDefaultsKeys.metadataMinimumLengths),
        ]
        defer { appliedRequirementPreferences = current }
        // Unknown (nil) counts as changed: at most one extra rebuild, never a missed one.
        guard requiredMetadataFilter != .any, appliedRequirementPreferences != current else { return }
        setNeedsVisibleRebuild()
    }

    @ObservationIgnored private var revealActiveRequestedAt: ContinuousClock.Instant?

    /// Marks the next grid update as caused by the user (sort/filter setting, their own
    /// rating/label, move or delete): the grid then scrolls the active photo into view.
    /// Refreshes and background metadata re-sorts don't request it, so they never pull a
    /// user who scrolled elsewhere back to the selection.
    func requestRevealActive() {
        revealActiveRequestedAt = .now
    }

    /// Read once per grid data update. A request expires after a second so a user action
    /// that changed nothing structural can't make a later refresh scroll.
    func consumeRevealActiveRequest() -> Bool {
        defer { revealActiveRequestedAt = nil }
        guard let requested = revealActiveRequestedAt else { return false }
        return ContinuousClock.now - requested < .seconds(1)
    }

    private func scheduleCoalescedRebuild() {
        guard rebuildCoalesceTask == nil else { return }
        rebuildCoalesceTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.rebuildCoalesceTask = nil
            self.flushRebuild()
        }
    }

    private func flushRebuild() {
        if needsSortRebuild {
            let forceSort = needsForceSortOnRebuild
            needsSortRebuild = false
            needsVisibleRebuild = false
            needsForceSortOnRebuild = false
            rebuildSortedCache(forceSort: forceSort)
        } else if needsVisibleRebuild {
            needsVisibleRebuild = false
            rebuildVisibleCache()
        }
    }

    private func rebuildNow() {
        rebuildCoalesceTask?.cancel()
        rebuildCoalesceTask = nil
        flushRebuild()
    }

    func batchUpdate(_ block: () -> Void) {
        isBatchUpdating = true
        block()
        isBatchUpdating = false
        requestRevealActive()
        // The per-property didSets are gated on `!isBatchUpdating`, so the changes above
        // requested no rebuild. Mark one explicitly, otherwise `rebuildNow()` finds no
        // pending flag and the grid keeps showing the pre-batch filtered set (e.g. Clear
        // Filters appeared to do nothing). A pending sort rebuild still takes precedence
        // in `flushRebuild()` and also refreshes the visible cache.
        needsVisibleRebuild = true
        rebuildNow()
    }

    private func rebuildVisibleCache() {
        let previousVisible = visibleImages
        let anchor = lastClickedImageURL ?? selectedImageIDs.first
        var filtered = isFilteringActive ? applyFilters(to: sortedImages) : sortedImages
        updateContentSearchIfNeeded()
        if isContentSearchActive {
            filtered = applyContentSearchRanking(to: filtered)
        } else if contentSearchMatchCount != nil {
            contentSearchMatchCount = nil
        }
        let orderChanged: Bool = {
            guard filtered.count == previousVisible.count else { return true }
            for i in filtered.indices where filtered[i].url != previousVisible[i].url {
                return true
            }
            return false
        }()
        if orderChanged {
            visibleOrderVersion &+= 1
            visibleMembershipVersion &+= 1
        }
        visibleImages = filtered
        if visibleImageCount != filtered.count {
            visibleImageCount = filtered.count
        }
        let nextHasVisiblePhoto = filtered.contains(where: \.isImageFile)
        if hasVisiblePhoto != nextHasVisiblePhoto {
            hasVisiblePhoto = nextHasVisiblePhoto
        }
        urlToVisibleIndex = Dictionary(uniqueKeysWithValues: filtered.enumerated().map { ($1.url, $0) })

        if keepsSelectionThroughFilterChanges {
            // Compare shows (and rates) its focused photo even after it left the filter; the
            // Browser selection and metadata editor stay on it rather than a neighbour.
            rebuildSelectedCache()
            return
        }
        if let anchor,
           isFullScreen || movesSelectionToNeighborOnRebuild,
           urlToVisibleIndex[anchor] == nil {
            let previousVisibleURLs = previousVisible.map(\.url)
            if previousVisibleURLs.contains(anchor) {
                // Rating/labelling (or moving/deleting) the active photo out of the active filter
                // must not drop the selection: in the grid the next culling key would do nothing
                // and → would jump to the first photo; full screen would go black. Photo Mechanic
                // moves on to the next photo (else the previous one) in the old order. A plain
                // filter or search change keeps the previous behaviour (visible selection only).
                let survivors = selectedImageIDs.filter { urlToVisibleIndex[$0] != nil }
                if !survivors.isEmpty {
                    // A partly filtered-out multi-selection keeps its survivors (full screen keeps
                    // stepping through them); the active photo moves to the nearest survivor.
                    let notSurviving = Set(previousVisibleURLs).subtracting(survivors)
                    let active = Self.closestSurvivingImageURL(
                        in: previousVisibleURLs,
                        around: anchor,
                        deleting: notSurviving
                    ) ?? survivors.first
                    if survivors != selectedImageIDs {
                        selectedImageIDs = survivors
                    } else {
                        rebuildSelectedCache()
                    }
                    if let selectionAnchorURL, survivors.contains(selectionAnchorURL) {
                        // The Shift anchor survived; keep extending from it.
                    } else {
                        selectionAnchorURL = active
                    }
                    lastClickedImageURL = active
                    return
                }
                let removedURLs = Set(previousVisibleURLs.filter { urlToVisibleIndex[$0] == nil })
                if let replacementURL = Self.closestSurvivingImageURL(
                    in: previousVisibleURLs,
                    around: anchor,
                    deleting: removedURLs
                ) ?? filtered.first?.url {
                    applySelection(ids: [replacementURL], active: replacementURL)
                    return
                }
                if isFullScreen {
                    // No images satisfy the filter anymore, so there is nothing valid for
                    // the full-screen window to display.
                    selectedImageIDs = []
                    lastClickedImageURL = nil
                    isFullScreen = false
                    return
                }
            }
        }

        if !selectedImageIDs.isEmpty {
            let intersection = selectedImageIDs.filter { urlToVisibleIndex[$0] != nil }
            if intersection != selectedImageIDs {
                selectedImageIDs = intersection
            } else {
                rebuildSelectedCache()
            }
        } else {
            selectedImagesCache = []
            urlToSelectedIndex = [:]
        }
        if let anchor = lastClickedImageURL, urlToVisibleIndex[anchor] == nil {
            lastClickedImageURL = nil
        }
    }

    /// The live in-memory CameraRaw edit settings for a file, if it is currently loaded.
    /// Used by the export/publish pipeline to render the edits the user is seeing, even
    /// before they've been flushed to a sidecar.
    func currentCameraRawSettings(for url: URL) -> CameraRawSettings? {
        guard let index = validImageIndex(for: url) else { return nil }
        return images[index].cameraRawSettings
    }

    private func rebuildSelectedCache() {
        guard !selectedImageIDs.isEmpty else {
            selectedImagesCache = []
            urlToSelectedIndex = [:]
            return
        }
        selectedImagesCache = selectedImageIDs.compactMap { url in
            guard let index = validImageIndex(for: url) else { return nil }
            return images[index]
        }
        urlToSelectedIndex = Dictionary(uniqueKeysWithValues: selectedImagesCache.enumerated().map { ($1.url, $0) })
        preCacheSelectedRetinaImage()
    }

    /// The loaded photo at `url`: O(1) through `urlToImageIndex`, falling back to the linear
    /// scan only while that index is stale, so the result always equals
    /// `images.first(where: { $0.url == url })`. Cheap enough for SwiftUI body evaluation.
    func image(at url: URL) -> ImageFile? {
        if let index = validImageIndex(for: url) { return images[index] }
        return images.first(where: { $0.url == url })
    }

    /// `urlToImageIndex[url]`, but only while it still points at that photo. The index is
    /// not rebuilt while `suppressImagesCascade` is held, so never trust it blindly.
    func validImageIndex(for url: URL) -> Int? {
        guard let index = urlToImageIndex[url], images.indices.contains(index),
              images[index].url == url else { return nil }
        return index
    }

    /// Moves, duplicates and trash change the file inventory, and can land while
    /// `loadBasicMetadata` holds `suppressImagesCascade` across an await — then the
    /// `images` didSet skips the index rebuild. Rebuild identity, sorted/visible caches and
    /// the selection explicitly so later index readers never target a neighbour.
    private func reindexAfterInventoryChange() {
        imagesCascadeURLs = images.map(\.url)
        urlToImageIndex = Dictionary(
            uniqueKeysWithValues: imagesCascadeURLs.enumerated().map { ($1, $0) }
        )
        setNeedsSortRebuild(forceSort: true)
        rebuildMovingSelectionToNeighbor { rebuildNow() }
    }

    /// Runs a rebuild caused by the user's own mutation (see `movesSelectionToNeighborOnRebuild`).
    private func rebuildMovingSelectionToNeighbor(_ rebuild: () -> Void) {
        requestRevealActive()
        let previous = movesSelectionToNeighborOnRebuild
        movesSelectionToNeighborOnRebuild = true
        defer { movesSelectionToNeighborOnRebuild = previous }
        rebuild()
    }

    private func preCacheSelectedRetinaImage() {
        retinaPreCacheTask?.cancel()
        retinaPreCacheTask = nil
        retinaPreCacheRequestID = nil

        // The loupe owns the foreground decode and adjacent prefetch while open.
        // Starting another retina render here doubles work on every navigation.
        guard !isFullScreen, selectedImageIDs.count == 1,
              let url = selectedImageIDs.first,
              SupportedImageFormats.isViewableImage(url: url),
              let index = validImageIndex(for: url) else { return }
        // Full screen opens with edits rendered unless "show originals" is on —
        // pre-cache into the matching slot (an edited render must NEVER land in
        // the unedited slot, or stale edits shadow the original). View-only formats
        // (e.g. PSD/PSB) always view their unedited composite image.
        let isSupportedPhoto = SupportedImageFormats.isSupported(url: url)
        let isEdited = isSupportedPhoto && !showOriginalThumbnails
        let showsOriginal = !isSupportedPhoto || showOriginalThumbnails
        let imageFile = images[index]
        let screenScale = NSScreen.main?.backingScaleFactor ?? 2.0
        let screenLogicalPx = max(NSScreen.main?.frame.width ?? 3840,
                                   NSScreen.main?.frame.height ?? 2160)
        let screenMaxPx = screenLogicalPx * screenScale
        let requestID = UUID()
        retinaPreCacheRequestID = requestID
        let presentationFactsService = presentationFactsService
        let fullScreenImageCache = fullScreenImageCache

        retinaPreCacheTask = Task(priority: .utility) { [weak self] in
            // Let rapid grid navigation settle before starting a sensor decode.
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled, self?.isFullScreen == false else { return }
            let factsResult = await presentationFactsService.load(
                imageURL: url,
                requestID: requestID
            )
            guard !Task.isCancelled,
                  let self,
                  self.retinaPreCacheRequestID == requestID,
                  self.selectedImageIDs.count == 1,
                  self.selectedImageIDs.contains(url),
                  case .loaded(let facts) = factsResult,
                  facts.requestID == requestID,
                  facts.imageURL == url else { return }

            let orientation: Int
            if isSupportedPhoto {
                orientation = imageFile.pendingFieldNames.contains("Orientation")
                    ? imageFile.exifOrientation : (facts.sidecarOrientation ?? imageFile.exifOrientation)
            } else {
                orientation = facts.fileOrientation ?? 1
            }
            let rawCameraRaw = showsOriginal
                ? nil
                : (imageFile.cameraRawSettings ?? facts.sidecarCameraRaw)
            // Apply the exact same HDR normalization as FullScreenImageView so native-HDR
            // edited photos hit the cache instead of missing due to renderToken mismatch.
            let cameraRaw = FullScreenImageCache.hdrNormalized(
                rawCameraRaw,
                isNativeHDR: isSupportedPhoto && imageFile.isNativeHDR
            )
            let renderToken = FullScreenImageCache.renderToken(
                settings: cameraRaw,
                isEdited: isEdited
            )
            guard fullScreenImageCache.cachedImage(
                for: url,
                orientation: orientation,
                renderToken: renderToken,
                isEdited: isEdited
            ) == nil else { return }

            // Track this decode in `fullScreenImageCache` so opening Full Screen while it is
            // in flight awaits and reuses it via `awaitPrefetchedImage(...)` instead of starting
            // a second concurrent decode of the same photo.
            _ = await fullScreenImageCache.runTrackedPreCache(
                for: url,
                orientation: orientation,
                renderToken: renderToken,
                isEdited: isEdited
            ) {
                await FullScreenImageCache.decodedEditedPreview(
                    for: url, settings: cameraRaw, orientation: orientation, screenMaxPx: screenMaxPx
                )
            }
        }
    }

    private struct ImageFilterContext {
        let query: String
        let requiredFields: Set<MetadataFieldID>
        let requiredLevels: MetadataRequirements.Levels
        let minimumLengths: MetadataRequirements.MinimumLengths
    }

    private func makeImageFilterContext() -> ImageFilterContext {
        // Content search ranks by picture instead (see `applyContentSearchRanking`).
        let query = searchMode == .content
            ? ""
            : searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard requiredMetadataFilter != .any else {
            return ImageFilterContext(
                query: query,
                requiredFields: [],
                requiredLevels: [:],
                minimumLengths: [:]
            )
        }

        let requiredFields = MetadataRequirements.requireFields(from: AppDefaults.store)
        return ImageFilterContext(
            query: query,
            requiredFields: requiredFields,
            requiredLevels: Dictionary(uniqueKeysWithValues: requiredFields.map { ($0, .require) }),
            minimumLengths: MetadataRequirements.loadMinimumLengths(from: AppDefaults.store)
        )
    }

    private func imagePassesFilter(_ image: ImageFile, context: ImageFilterContext) -> Bool {
        if image.starRating.rawValue < minimumStarRating.rawValue {
            return false
        }
        if !selectedColorLabels.isEmpty && !selectedColorLabels.contains(image.colorLabel) {
            return false
        }
        switch quickFilter {
        case .all:
            break
        case .rawOnly:
            if !SupportedImageFormats.isRaw(url: image.url) { return false }
        case .hasMetadata:
            if image.metadata?.hasDescriptiveContent != true { return false }
        case .missingCaption:
            let hasCaption = !(image.metadata?.description?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            if hasCaption { return false }
        case .hasC2PA:
            if !image.hasC2PA { return false }
        }
        switch personShownFilter {
        case .any:
            break
        case .missing:
            if !image.personShown.isEmpty { return false }
        case .present:
            if image.personShown.isEmpty { return false }
        }
        if let personShownNameFilter,
           !EventCoverage.photo(image.personShown, shows: personShownNameFilter) {
            return false
        }
        switch editedFilter {
        case .any:
            break
        case .edited:
            if !image.hasDevelopEdits && !image.hasCropEdits { return false }
        case .unedited:
            if image.hasDevelopEdits || image.hasCropEdits { return false }
        }
        // Required-metadata completeness against the user's configured fields. A nil metadata record
        // counts every field as missing, so such images are "incomplete" unless nothing is required.
        if requiredMetadataFilter != .any {
            let missingAny: Bool
            if let meta = image.metadata {
                missingAny = context.requiredFields.contains {
                    MetadataRequirements.fieldFails(
                        $0,
                        in: meta,
                        levels: context.requiredLevels,
                        minimumLengths: context.minimumLengths
                    )
                }
            } else {
                missingAny = !context.requiredFields.isEmpty
            }
            switch requiredMetadataFilter {
            case .any: break
            case .complete: if missingAny { return false }
            case .incomplete: if !missingAny { return false }
            }
        }
        // "Missing field" submenu — OR semantics: pass if missing at least one selected field.
        if !missingFieldFilters.isEmpty {
            let meta = image.metadata
            let missesOne = missingFieldFilters.contains { field in
                meta.map { field.isEmpty(in: $0) } ?? true
            }
            if !missesOne { return false }
        }
        guard !context.query.isEmpty else { return true }
        if image.filenameLowercased.contains(context.query) {
            return true
        }
        if image.personShownLowercased.contains(where: { $0.contains(context.query) }) {
            return true
        }
        if image.keywordsLowercased.contains(where: { $0.contains(context.query) }) {
            return true
        }
        // Search IPTC metadata fields (title, description, creator, city, country, event) via the
        // pre-lowercased blob built when metadata was assigned — `query` is already lowercased, so
        // this is a single substring scan instead of six locale-folding searches per image.
        if image.metadataSearchLowercased.contains(context.query) {
            return true
        }
        return false
    }

    private func applyFilters(to images: [ImageFile]) -> [ImageFile] {
        let context = makeImageFilterContext()
        return images.filter { imagePassesFilter($0, context: context) }
    }

    func clearFilters() {
        batchUpdate {
            searchText = ""
            minimumStarRating = .none
            selectedColorLabels.removeAll()
            quickFilter = .all
            personShownFilter = .any
            personShownNameFilter = nil
            editedFilter = .any
            requiredMetadataFilter = .any
            missingFieldFilters.removeAll()
        }
    }

    func openFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false

        guard panel.runModal() == .OK, let url = panel.url else { return }
        loadFolder(url: url)
    }

    @ObservationIgnored private var loadFolderTask: Task<Void, Never>?

    /// Cancels every in-flight load/refresh/metadata task of the current folder so stale
    /// results can't land after the browser moved on (another folder or no folder at all).
    private func cancelCurrentFolderWork() {
        resetSimilaritySort()
        fieldMutationDisplayID = UUID()
        metadataReviewKeyCache.removeAll()

        // Cancel any in-flight folder load to prevent stale results overwriting
        loadFolderTask?.cancel()
        tagReadRevisions.removeAll()
        cancelRenamePlanning()
        pendingMetadataDrainTask?.cancel()
        autoRefreshTask?.cancel()
        autoRefreshRequestID = nil
        isAutoRefreshing = false
        batchReadTask?.cancel()
        folderOrientationTask?.cancel()
        folderOrientationTask = nil
        missionContextLoadTask?.cancel()
        missionContextLoadTask = nil
        eagerOrientationPassID = nil
        eagerOrientationAuthoritativeURLs.removeAll()
        folderOrientationLoadRequestID = nil
        refreshOrientationLoadRequestID = nil
        // Reset in case the cancelled task's metadata loop left this true,
        // otherwise the images.didSet below won't rebuild urlToImageIndex.
        suppressImagesCascade = false
    }

    /// Cancels non-durable background read and UI tasks when closing a browser tab so the
    /// closed pane stops consuming CPU/I/O, while preserving user-initiated write tasks
    /// (`fieldMutationTask`, `imageMutationTask`, `folderMutationTask`,
    /// `resetEditsTask`, `removeIPTCTask`) so in-flight mutations finish durably.
    func cancelBackgroundReadTasksForClose() {
        loadFolderTask?.cancel()
        loadFolderTask = nil
        autoRefreshTask?.cancel()
        autoRefreshTask = nil
        autoRefreshRequestID = nil
        isAutoRefreshing = false
        batchReadTask?.cancel()
        batchReadTask = nil
        pendingMetadataDrainTask?.cancel()
        pendingMetadataDrainTask = nil
        pendingMetadataURLs.removeAll()
        similaritySortTask?.cancel()
        similaritySortTask = nil
        retinaPreCacheTask?.cancel()
        retinaPreCacheTask = nil
        folderOrientationTask?.cancel()
        folderOrientationTask = nil
        eagerOrientationPassID = nil
        folderOrientationLoadRequestID = nil
        refreshOrientationLoadRequestID = nil
        subfolderLoadTask?.cancel()
        subfolderLoadTask = nil
        subfolderLoadTaskID = nil
        subfolderLoadQueue.removeAll(keepingCapacity: false)
        subfolderLoadQueueIndex = 0
        pendingSubfolderLoads.removeAll(keepingCapacity: false)
        subfolderRefreshTask?.cancel()
        subfolderRefreshTask = nil
        subfolderRefreshTaskID = nil
        missionContextLoadTask?.cancel()
        missionContextLoadTask = nil
        sidebarRevealTask?.cancel()
        sidebarRevealTask = nil
        searchDebounceTask?.cancel()
        searchDebounceTask = nil
        rebuildCoalesceTask?.cancel()
        rebuildCoalesceTask = nil
        sortFeedbackTask?.cancel()
        sortFeedbackTask = nil
        pendingStatusRefreshTask?.cancel()
        pendingStatusRefreshTask = nil
        isLoading = false
        isMetadataLoading = false
    }

    /// Clears the per-folder display state on a folder switch.
    private func clearCurrentFolderState() {
        errorMessage = nil
        folderLoadErrorMessage = nil
        iCloudDownloadNotice = nil
        metadataLoadingProgress = nil
        metadataProgressID = nil
        metadataLoadRequestID = nil
        isMetadataLoading = false
        pendingMetadataURLs.removeAll()
        images = []
        selectedImageIDs.removeAll()
        lastClickedImageURL = nil
        selectionAnchorURL = nil
        manualOrder.removeAll()
    }

    /// Records a restored folder for a hidden background tab without scanning it yet.
    /// The tab immediately shows its folder name/tooltip and loads on first visibility.
    func prepareDeferredRestoredFolder(url: URL) {
        cancelCurrentFolderWork()
        deferredRestoredFolderURL = url
        currentFolderURL = url
        currentFolderName = url.lastPathComponent
        isLoading = false
        clearCurrentFolderState()
    }

    /// Starts loading a deferred restored folder once the pane becomes visible on screen.
    @discardableResult
    func loadDeferredFolderIfNeeded() -> Bool {
        guard let url = deferredRestoredFolderURL else { return false }
        deferredRestoredFolderURL = nil
        loadFolder(url: url, revealInSidebar: false, trackInRecentFolders: false)
        refreshFolderMissionContext()
        return true
    }

    private func saveRecentFolderSnapshot(
        folderURL: URL,
        images: [ImageFile],
        now: ContinuousClock.Instant = .now
    ) {
        recentFolderSnapshots.removeAll { $0.expiresAt <= now }
        let key = RecentFolderSnapshotKey(
            folderPath: folderURL.resolvingSymlinksInPath().standardizedFileURL.path,
            fileVisibility: fileVisibility
        )
        recentFolderSnapshots.removeAll { $0.key == key }
        guard !images.isEmpty else { return }
        recentFolderSnapshots.append(RecentFolderSnapshot(
            key: key,
            images: images,
            expiresAt: now + Self.recentFolderSnapshotTTL
        ))
        while recentFolderSnapshots.count > Self.maxRecentFolderSnapshots {
            recentFolderSnapshots.removeFirst()
        }
    }

    private func recentFolderSnapshot(
        for folderURL: URL,
        now: ContinuousClock.Instant = .now
    ) -> [ImageFile]? {
        recentFolderSnapshots.removeAll { $0.expiresAt <= now }
        let key = RecentFolderSnapshotKey(
            folderPath: folderURL.resolvingSymlinksInPath().standardizedFileURL.path,
            fileVisibility: fileVisibility
        )
        guard let index = recentFolderSnapshots.firstIndex(where: { $0.key == key }) else {
            return nil
        }
        let entry = recentFolderSnapshots.remove(at: index)
        recentFolderSnapshots.append(entry)
        return entry.images
    }

    private func removeRecentFolderSnapshot(for folderURL: URL) {
        let path = folderURL.resolvingSymlinksInPath().standardizedFileURL.path
        recentFolderSnapshots.removeAll { $0.key.folderPath == path }
    }

    func loadFolder(url: URL, revealInSidebar: Bool = true, trackInRecentFolders: Bool = true) {
        AppStartupSignposts.shared.firstFolderLoadStarted()
        cancelCurrentFolderWork()
        deferredRestoredFolderURL = nil

        // Snapshot the departing folder's metadata and retain its already-decoded thumbnails
        // for a short window so switching back and forth reuses previews immediately.
        if let previousFolder = currentFolderURL,
           !isLoading,
           folderLoadErrorMessage == nil,
           !images.isEmpty {
            saveRecentFolderSnapshot(folderURL: previousFolder, images: images)
            thumbnailService.retainFolderThumbnails(
                for: previousFolder,
                urls: images.map(\.url)
            )
        }

        saveCurrentFilterState()

        let previousSameFolderImages: [ImageFile] =
            currentFolderURL?.standardizedFileURL.path == url.standardizedFileURL.path
            ? images : []
        let cachedImages = recentFolderSnapshot(for: url)

        currentFolderURL = url
        currentFolderName = url.lastPathComponent
        clearCurrentFolderState()
        fullScreenImageCache.clearAll()

        restoreFilterState(for: url)

        if let cachedImages, !cachedImages.isEmpty {
            // Returning to a recently visited folder: show the cached grid + retained
            // thumbnails immediately while the background scan reconciles disk changes.
            images = cachedImages
            rebuildNow()
            isLoading = false
        } else {
            isLoading = true
        }

        // Expand the Locations tree down to the folder, whichever entry point opened it (tap,
        // Open Recent, drag-and-drop, import). Favorites (roots and their descendants) already
        // have a sidebar home. The scene routes this to the primary pane, which owns the
        // sidebar, even when another split-view pane opened the folder.
        if revealInSidebar && !isAtOrBelowFavorite(url) {
            onRevealFolderInSidebar?(url)
        }

        // Interrupted embedded writes can leave hidden staging folders behind; clean old ones.
        PrimaryStagingDirectorySweeper.sweepInBackground(folder: url)

        // Track in Recent Folders concurrently so security-scoped bookmark creation never
        // blocks directory enumeration and placeholder display.
        if trackInRecentFolders {
            Task(priority: .utility) {
                await RecentFoldersStore.shared.track(url)
            }
        }

        let seedByURL: [URL: ImageFile] = {
            let source = cachedImages ?? previousSameFolderImages
            return Dictionary(source.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
        }()

        loadFolderTask = Task {
            do {
                try Task.checkCancellation()
                // Phase 1: Scan folder and show placeholder grid immediately
                let scanResult = try await fileSystemService.scanFolderWithStatus(at: url, includeAllFiles: fileVisibility == .all, includeMedia: fileVisibility == .media)
                var files = scanResult.files
                guard !Task.isCancelled, self.currentFolderURL == url else { return }
                self.iCloudDownloadNotice = scanResult.hasDeferredICloudItems
                    ? Self.iCloudDownloadMessage(for: scanResult.deferredICloudItemCount)
                    : nil
                // Reconcile against the recent-folder snapshot (or same-folder reload): carry
                // over already-loaded metadata/edits/orientations for files whose size, mtime,
                // and sidecar mtime are unchanged so returning to a folder doesn't flash
                // unedited thumbnails or re-read unchanged files.
                var carriedOverMetadataURLs: Set<URL> = []
                for index in files.indices {
                    let scanned = files[index]
                    if let prev = seedByURL[scanned.url] {
                        let unchanged = !scanned.isICloudDownloadPending
                            && !prev.isICloudDownloadPending
                            && Self.thumbnailContentToken(for: prev) == Self.thumbnailContentToken(for: scanned)
                        if unchanged {
                            files[index].exifOrientation = prev.exifOrientation
                            if prev.developSettingsLoaded && prev.metadata != nil {
                                files[index].starRating = prev.starRating
                                files[index].colorLabel = prev.colorLabel
                                files[index].hasC2PA = prev.hasC2PA
                                files[index].hasDevelopEdits = prev.hasDevelopEdits
                                files[index].hasCropEdits = prev.hasCropEdits
                                files[index].cropRegion = prev.cropRegion
                                files[index].cameraRawSettings = prev.cameraRawSettings
                                files[index].developSettingsLoaded = true
                                files[index].isNativeHDR = prev.isNativeHDR
                                files[index].metadata = prev.metadata
                                files[index].personShown = prev.personShown
                                files[index].keywords = prev.keywords
                                carriedOverMetadataURLs.insert(scanned.url)
                            } else if prev.developSettingsLoaded {
                                // Only develop settings were loaded on demand (basic metadata has not
                                // run yet): keep develop/crop fields without skipping `loadBasicMetadata`.
                                files[index].hasDevelopEdits = prev.hasDevelopEdits
                                files[index].hasCropEdits = prev.hasCropEdits
                                files[index].cropRegion = prev.cropRegion
                                files[index].cameraRawSettings = prev.cameraRawSettings
                                files[index].developSettingsLoaded = true
                            }
                        }
                    } else if let existingIndex = self.validImageIndex(for: scanned.url) {
                        files[index].exifOrientation = self.images[existingIndex].exifOrientation
                    }
                }
                self.reconcileThumbnailCaches(against: files)
                self.images = files
                self.rebuildNow()
                if !files.isEmpty {
                    self.isLoading = false
                    AppStartupSignposts.shared.firstFolderLoadReady(itemCount: files.count)
                }

                // Phase 2: The filesystem actor retains a Dispatch worker for directory I/O.
                // Await it directly so replacing the folder propagates cancellation to the scan.
                // It runs before the eager orientation pass below, which shares that actor:
                // one directory listing should not queue behind thousands of header reads.
                let discoveredSubfolders = try? await subfolderLoader(url)
                guard !Task.isCancelled, self.currentFolderURL == url else { return }
                if let discoveredSubfolders {
                    let key = self.matchingCachedSubfolderKey(for: url)
                    self.setCachedSubfolders(discoveredSubfolders, for: key)
                    if !discoveredSubfolders.isEmpty && !self.isAtOrBelowFavorite(url) {
                        self.expandedLocationFolders.insert(key)
                    }
                    self.prefetchGrandchildren(of: key)
                    self.onSubfoldersDiscovered?(url, discoveredSubfolders)
                }
                if files.isEmpty {
                    self.isLoading = false
                    AppStartupSignposts.shared.firstFolderLoadReady(itemCount: 0)
                }

                // Phase 1.5: Read display orientations in the background, in grid order. Not
                // awaited: the JSON sidecar and metadata passes below set the authoritative
                // orientation themselves, and base thumbnails apply sidecar orientation at
                // generation time. This only gets the model value in place sooner for
                // full-screen/edit entry, so it must not hold up the rest of folder open.
                self.startEagerFolderOrientationLoad(folderURL: url)

                // Phase 3: Load sidecars and apply pending overrides
                let initialSidecarJournalGeneration = MetadataSidecarWriteJournal.shared.generation
                let allSidecars = await sidecarService.loadAllSidecars(in: url)
                let allSidecarsByCanonicalPath = Dictionary(
                    allSidecars.map { ($0.key.resolvingSymlinksInPath().standardizedFileURL.path, $0.value) },
                    uniquingKeysWith: { first, _ in first }
                )
                var updated = self.images
                for i in updated.indices {
                    let sidecar = allSidecars[updated[i].url]
                        ?? allSidecarsByCanonicalPath[updated[i].url.resolvingSymlinksInPath().standardizedFileURL.path]
                    let hadPendingMetadataChanges = seedByURL[updated[i].url]?.hasPendingMetadataChanges == true
                    if let sidecar, sidecar.pendingChanges {
                        updated[i].hasPendingMetadataChanges = true
                        updated[i].pendingFieldNames = extractPendingFieldNames(from: sidecar)
                        applySidecarCropAndDevelopState(to: &updated[i], sidecar: sidecar)
                        carriedOverMetadataURLs.remove(updated[i].url)
                    } else {
                        updated[i].hasPendingMetadataChanges = false
                        updated[i].pendingFieldNames = []
                        if hadPendingMetadataChanges {
                            carriedOverMetadataURLs.remove(updated[i].url)
                        }
                    }
                }
                guard !Task.isCancelled, self.currentFolderURL == url else { return }
                self.images = updated
                self.rebuildNow()

                // Phase 4: Load metadata for new, changed, or previously incomplete files.
                // Thumbnails and display previews are decoded only for visible/prefetched
                // items instead of warming the entire folder into bounded memory caches.
                let metadataURLs = self.images
                    .filter {
                        $0.isImageFile
                            && !$0.isICloudDownloadPending
                            && !carriedOverMetadataURLs.contains($0.url)
                    }
                    .map(\.url)
                if !metadataURLs.isEmpty {
                    await loadBasicMetadata(
                        for: metadataURLs,
                        cachedSidecars: allSidecars,
                        cachedSidecarsJournalGeneration: initialSidecarJournalGeneration,
                        showsProgress: true
                    )
                }
            } catch {
                guard !Task.isCancelled, self.currentFolderURL == url else {
                    AppStartupSignposts.shared.firstFolderLoadFailed()
                    return
                }
                self.removeRecentFolderSnapshot(for: url)
                self.images = []
                self.rebuildNow()
                self.folderLoadErrorMessage = Self.folderLoadMessage(for: error)
                self.isLoading = false
                AppStartupSignposts.shared.firstFolderLoadFailed()
            }
        }
    }

    /// A refused access prompt surfaces as a bare "no permission" error; say where to grant it.
    nonisolated static func folderLoadMessage(for error: Error) -> String {
        let message = error.localizedDescription
        let ns = error as NSError
        let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError
        let denied = (ns.domain == NSCocoaErrorDomain && ns.code == NSFileReadNoPermissionError)
            || [ns, underlying].contains { error in
                guard let error, error.domain == NSPOSIXErrorDomain else { return false }
                return error.code == Int(EPERM) || error.code == Int(EACCES)
            }
        guard denied else { return message }
        return message + " " + String(localized: "If you declined access, allow Aagedal Photo Agent in System Settings \u{2192} Privacy & Security \u{2192} Files and Folders (or Full Disk Access), then open the folder again.")
    }

    /// Stable identity of a file's bytes, from the scan's size+mtime (no extra I/O).
    /// Source bytes and sidecar revisions both affect preview content. Reuse cached
    /// variants across navigation only while their scanned revisions remain unchanged.
    nonisolated private static func thumbnailContentToken(for file: ImageFile) -> String {
        let sidecar = file.sidecarModified.map { String($0.timeIntervalSinceReferenceDate) } ?? "none"
        return "\(file.fileSize)|\(file.dateModified.timeIntervalSinceReferenceDate)|xmp=\(sidecar)"
    }

    nonisolated private static func iCloudDownloadMessage(for deferredItemCount: Int) -> String {
        if deferredItemCount == 1 {
            return String(localized: "An iCloud file is downloading. Thumbnails will appear as soon as the file is ready.")
        }
        return String(localized: "\(deferredItemCount) iCloud files are downloading. Thumbnails will appear as soon as the files are ready.")
    }

    /// Drop URL-keyed thumbnail caches for files whose bytes changed since we last
    /// cached them (e.g. a render replaced at the same path, or an external XMP edit
    /// while this folder was inactive). Sidecars can change both edited pixels and the
    /// original thumbnail's display orientation. Unchanged files retain both variants.
    /// Tokens persist across navigation, covering changes the active refresh never saw.
    func reconcileThumbnailCaches(against files: [ImageFile]) {
        for file in files {
            let token = Self.thumbnailContentToken(for: file)
            let key = file.url as NSURL
            if let previous = thumbnailContentTokens.object(forKey: key), (previous as String) != token {
                thumbnailService.invalidateThumbnail(for: file.url)
            }
            thumbnailContentTokens.setObject(token as NSString, forKey: key)
        }
    }

    static let folderUnavailableMessage = String(localized: "This folder is no longer available — the volume may have been ejected.")

    nonisolated enum FolderAvailability: Equatable, Sendable {
        case available
        /// ENOENT/ENOTDIR: deleted, or its volume (card, share) is no longer mounted.
        case gone
        /// Any other stat failure (EACCES, ETIMEDOUT/ENOTCONN while SMB reconnects…): not
        /// proof the folder is gone, so the grid stays as it is.
        case undetermined
    }

    /// Off the main actor: a stat on a dead network mount can block.
    @concurrent nonisolated static func folderAvailability(_ url: URL) async -> FolderAvailability {
        folderAvailabilityNow(url)
    }

    nonisolated static func folderAvailabilityNow(_ url: URL) -> FolderAvailability {
        var info = stat()
        if stat(url.path, &info) == 0 {
            return (info.st_mode & S_IFMT) == S_IFDIR ? .available : .gone
        }
        switch errno {
        case ENOENT, ENOTDIR: return .gone
        default: return .undetermined
        }
    }

    /// True while the displayed folder is known to be gone. Photo commands (ratings, labels,
    /// templates…) are ignored meanwhile instead of acting on the hidden rows.
    var isCurrentFolderUnavailable: Bool {
        folderLoadErrorMessage == Self.folderUnavailableMessage
    }

    /// Shows the folder-unavailable state (Retry / Open Another Folder) when the displayed
    /// folder vanished: an ejected card, an unmounted share or a deleted folder. Rows,
    /// selection and the metadata editor are left untouched, so unsaved edits are never
    /// discarded; saving them goes through the normal write-failure path.
    func verifyCurrentFolderAvailability() async {
        guard let folderURL = currentFolderURL else { return }
        let availability = await Self.folderAvailability(folderURL)
        guard currentFolderURL == folderURL else { return }
        switch availability {
        case .gone:
            folderLoadErrorMessage = Self.folderUnavailableMessage
        case .available:
            if isCurrentFolderUnavailable { folderLoadErrorMessage = nil }
        case .undetermined:
            break
        }
    }

    /// Retry from the folder-unavailable state: once the folder is back, rescan it in place
    /// (rows, selection and editor state kept) instead of reloading from scratch.
    func retryUnavailableFolder() async {
        await verifyCurrentFolderAvailability()
        guard currentFolderURL != nil, !isCurrentFolderUnavailable else { return }
        refreshCurrentFolderIfNeeded()
    }

    /// `excludingNewURLs` names files a refresh must not add yet (an import's copies whose
    /// sidecar/template finisher hasn't run). Rows already shown are never removed by it.
    @discardableResult
    func refreshCurrentFolderIfNeeded(
        onComplete: ((Set<URL>) -> Void)? = nil,
        excludingNewURLs: (@MainActor () -> Set<URL>)? = nil
    ) -> Bool {
        guard let folderURL = currentFolderURL else { return false }
        guard !isLoading, !isMetadataLoading, !isAutoRefreshing, !isRenameQuiesced else { return false }
        isAutoRefreshing = true
        autoRefreshTask?.cancel()
        refreshOrientationLoadRequestID = nil

        let requestID = UUID()
        autoRefreshRequestID = requestID
        autoRefreshTask = Task {
            var completedModifiedURLs: Set<URL> = []
            defer {
                if self.autoRefreshRequestID == requestID {
                    self.autoRefreshRequestID = nil
                    self.isAutoRefreshing = false
                }
                onComplete?(completedModifiedURLs)
            }

            guard self.canPublishRefresh(requestID, in: folderURL) else { return }
            let scanResult: FileSystemService.FolderScanResult
            do {
                scanResult = try await fileSystemService.scanFolderWithStatus(at: folderURL, includeAllFiles: fileVisibility == .all, includeMedia: fileVisibility == .media)
            } catch {
                // A failed scan is usually transient, but an ejected card, unmounted share or
                // deleted folder never recovers; show that instead of a silently stale grid.
                guard !Task.isCancelled, self.canPublishRefresh(requestID, in: folderURL) else { return }
                await self.verifyCurrentFolderAvailability()
                return
            }
            guard self.canPublishRefresh(requestID, in: folderURL) else { return }
            if self.folderLoadErrorMessage == Self.folderUnavailableMessage {
                self.folderLoadErrorMessage = nil
            }
            if let discoveredSubfolders = try? await subfolderLoader(folderURL),
               self.canPublishRefresh(requestID, in: folderURL) {
                let key = self.matchingCachedSubfolderKey(for: folderURL)
                if self.cachedSubfolders(for: key) != discoveredSubfolders {
                    self.setCachedSubfolders(discoveredSubfolders, for: key)
                    self.prefetchGrandchildren(of: key)
                }
                self.onSubfoldersDiscovered?(folderURL, discoveredSubfolders)
            }
            self.iCloudDownloadNotice = scanResult.hasDeferredICloudItems
                ? Self.iCloudDownloadMessage(for: scanResult.deferredICloudItemCount)
                : nil
            let existingByURL = Dictionary(uniqueKeysWithValues: images.map { ($0.url, $0) })
            let scanned: [ImageFile]
            if let excluded = excludingNewURLs?(), !excluded.isEmpty {
                scanned = scanResult.files.filter {
                    existingByURL[$0.url] != nil || !excluded.contains($0.url.standardizedFileURL)
                }
            } else {
                scanned = scanResult.files
            }

            let existingURLs = Set(existingByURL.keys)
            let scannedURLs = Set(scanned.map(\.url))

            var merged: [ImageFile] = []
            merged.reserveCapacity(scanned.count)
            var newURLs: [URL] = []
            var modifiedURLs: [URL] = []
            // Sidecar-only changes (e.g. ACR rotated/edited a RAW): the image file's
            // size/mtime are untouched, only the adjacent `.xmp` moved. Handled apart
            // from content changes so we re-read the sidecar *in place* instead of
            // pre-clearing develop state — pre-clearing would flash the develop-edited
            // RAWs on our own sidecar writes (rotate/rating/caption), which also bump
            // the sidecar mtime.
            var sidecarChangedURLs: [URL] = []
            var creationDatesChanged = false
            // Rows rebuilt from the scan (anything else reuses the existing row verbatim).
            var rebuiltURLs: Set<URL> = []

            for item in scanned {
                if let existing = existingByURL[item.url] {
                    if existing.dateCreated != item.dateCreated {
                        creationDatesChanged = true
                    }
                    let contentModified = existing.fileSize != item.fileSize
                        || existing.dateModified != item.dateModified
                    let sidecarChanged = !contentModified
                        && existing.sidecarModified != item.sidecarModified
                    if !contentModified, !sidecarChanged,
                       existing.dateCreated == item.dateCreated,
                       existing.dateAdded == item.dateAdded,
                       existing.isICloudDownloadPending == item.isICloudDownloadPending {
                        // Every scanned field matches, so the copy below would rebuild an
                        // identical value — including the derived lowercased search text
                        // that the metadata/keyword/person didSets recompute. Most refreshes
                        // touch few files; reuse the row instead of rebuilding n of them.
                        merged.append(existing)
                        continue
                    }
                    rebuiltURLs.insert(item.url)
                    var updated = item
                    updated.starRating = existing.starRating
                    updated.colorLabel = existing.colorLabel
                    updated.hasC2PA = existing.hasC2PA
                    updated.hasDevelopEdits = existing.hasDevelopEdits
                    updated.hasCropEdits = existing.hasCropEdits
                    updated.cropRegion = existing.cropRegion
                    updated.cameraRawSettings = existing.cameraRawSettings
                    updated.developSettingsLoaded = existing.developSettingsLoaded
                    updated.exifOrientation = existing.exifOrientation
                    updated.isNativeHDR = existing.isNativeHDR
                    updated.hasPendingMetadataChanges = existing.hasPendingMetadataChanges
                    updated.pendingFieldNames = existing.pendingFieldNames
                    updated.metadata = existing.metadata
                    updated.personShown = existing.personShown
                    updated.keywords = existing.keywords
                    if contentModified {
                        if recentAutoDevelopModifiedURLs.remove(item.url) != nil {
                            // Our own Auto Draft paired-JPEG write updated the file's mtime/size;
                            // preserve the freshly computed develop settings and review flag.
                        } else {
                            // File changed on disk — clear stale develop/crop state so
                            // thumbnails reflect the actual file content
                            updated.cameraRawSettings = nil
                            updated.developSettingsLoaded = false
                            updated.hasDevelopEdits = false
                            updated.hasCropEdits = false
                            updated.cropRegion = nil
                            modifiedURLs.append(item.url)
                        }
                    } else if sidecarChanged {
                        if recentAutoDevelopModifiedURLs.remove(item.url) != nil {
                            // Our own Auto Draft sidecar write updated the .xmp mtime; in-memory
                            // state and edited thumbnail cache were already refreshed on completion.
                        } else {
                            // Keep the in-memory develop/orientation state as-is; the metadata
                            // reload below re-reads the sidecar and updates it in place, so a
                            // value that didn't actually change (our own write) causes no churn.
                            sidecarChangedURLs.append(item.url)
                        }
                    }
                    merged.append(updated)
                } else {
                    // Orientation is read off the main actor after the merge loop (see
                    // below) so a slow/network file can't block the UI with synchronous
                    // per-file CGImageSource I/O on the MainActor.
                    merged.append(item)
                    newURLs.append(item.url)
                }
            }

            let removedURLs = existingURLs.subtracting(scannedURLs)
            if newURLs.isEmpty && modifiedURLs.isEmpty && sidecarChangedURLs.isEmpty && removedURLs.isEmpty && !creationDatesChanged {
                return
            }
            guard self.currentFolderURL == folderURL else { return }

            // Read orientations for newly-appeared files off the main actor (mirrors the
            // initial-load eager read) so new thumbnails render upright immediately without
            // blocking the UI on per-file CGImageSource I/O.
            if !newURLs.isEmpty {
                let newURLSet = Set(newURLs)
                let newURLsWithoutSidecar = Set(merged.lazy
                    .filter { newURLSet.contains($0.url) && $0.sidecarModified == nil }
                    .map(\.url))
                guard let orientationSnapshot = await loadOrientationSnapshot(
                    for: newURLs,
                    owner: .refresh,
                    urlsWithoutSidecar: newURLsWithoutSidecar
                ) else {
                    return
                }
                guard self.canPublishRefresh(requestID, in: folderURL) else { return }
                for url in newURLs { noteAuthoritativeOrientation(for: url) }
                let orientations = orientationSnapshot.orientations
                if !orientations.isEmpty {
                    for index in merged.indices {
                        if let orientation = orientations[merged[index].url] {
                            if merged[index].exifOrientation != orientation {
                                logger.info("[\(merged[index].url.lastPathComponent, privacy: .private(mask: .hash))] eager orientation (refresh newURLs) \(merged[index].exifOrientation) → \(orientation)")
                            }
                            merged[index].exifOrientation = orientation
                        }
                    }
                }
            }

            let allSidecars = await refreshSidecarLoader(folderURL)
            guard self.canPublishRefresh(requestID, in: folderURL) else { return }
            for index in merged.indices {
                let url = merged[index].url
                if let sidecar = allSidecars[url], sidecar.pendingChanges {
                    merged[index].hasPendingMetadataChanges = true
                    merged[index].pendingFieldNames = extractPendingFieldNames(from: sidecar)
                } else {
                    merged[index].hasPendingMetadataChanges = false
                    merged[index].pendingFieldNames = []
                }
            }

            // `merged` was built from the rows as they were before the orientation/sidecar
            // awaits. Rebase it on the live rows so ratings, labels, metadata batches, Auto
            // Draft completions and develop loads that landed meanwhile are not overwritten
            // by the pre-suspension snapshot.
            let liveByURL = Dictionary(self.images.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
            let contentModifiedURLs = Set(modifiedURLs)
            for index in merged.indices {
                let url = merged[index].url
                guard existingByURL[url] != nil, let live = liveByURL[url] else { continue }
                let hasPending = merged[index].hasPendingMetadataChanges
                let pendingNames = merged[index].pendingFieldNames
                if !rebuiltURLs.contains(url) {
                    merged[index] = live
                } else {
                    merged[index].starRating = live.starRating
                    merged[index].colorLabel = live.colorLabel
                    merged[index].hasC2PA = live.hasC2PA
                    merged[index].exifOrientation = live.exifOrientation
                    merged[index].isNativeHDR = live.isNativeHDR
                    merged[index].metadata = live.metadata
                    merged[index].personShown = live.personShown
                    merged[index].keywords = live.keywords
                    // A file rewritten on disk deliberately dropped its develop state above.
                    if !contentModifiedURLs.contains(url) {
                        merged[index].cameraRawSettings = live.cameraRawSettings
                        merged[index].developSettingsLoaded = live.developSettingsLoaded
                        merged[index].hasDevelopEdits = live.hasDevelopEdits
                        merged[index].hasCropEdits = live.hasCropEdits
                        merged[index].cropRegion = live.cropRegion
                    }
                }
                if merged[index].hasPendingMetadataChanges != hasPending {
                    merged[index].hasPendingMetadataChanges = hasPending
                }
                if merged[index].pendingFieldNames != pendingNames {
                    merged[index].pendingFieldNames = pendingNames
                }
            }

            self.images = merged
            // A folder load's metadata phase can start while this refresh is suspended; its
            // `suppressImagesCascade` makes the didSet skip the URL index rebuild, which would
            // leave `urlToImageIndex` pointing past the end of (or at the wrong) rows.
            if suppressImagesCascade {
                reindexAfterInventoryChange()
            }
            // A rewritten file (often the app's own caption/rating write — the watcher can't
            // tell) lost its known develop settings above. Re-read the ones that were known
            // right away instead of queueing them behind the folder's metadata batch, so
            // Clean Feed and drag-out don't wait on it.
            let previouslyKnown = modifiedURLs.filter { existingByURL[$0]?.developSettingsLoaded == true }
            if !previouslyKnown.isEmpty {
                ensureDevelopSettingsLoaded(for: previouslyKnown)
            }
            if creationDatesChanged && sortOrder == .dateCreated {
                setNeedsSortRebuild(forceSort: true)
            }

            // Invalidate thumbnail + full-screen caches for changed files so they
            // regenerate with the current pixels/orientation (a sidecar rotation
            // changes the rendered orientation without touching the file). For
            // sidecar-only changes this is a one-time drop — the new mtime is now
            // stored, so an unchanged value won't re-trigger next cycle.
            let changedURLs = modifiedURLs + sidecarChangedURLs
            for url in changedURLs {
                thumbnailService.invalidateThumbnail(for: url)
                fullScreenImageCache.invalidateImage(for: url)
            }

            self.lastRefreshModifiedURLs = Set(changedURLs)
            completedModifiedURLs = self.lastRefreshModifiedURLs

            let pendingICloudURLs = Set(scanned.filter(\.isICloudDownloadPending).map(\.url))
            let metadataRefreshURLs = (newURLs + changedURLs).filter { !pendingICloudURLs.contains($0) }
            if !metadataRefreshURLs.isEmpty {
                pendingMetadataURLs.formUnion(metadataRefreshURLs)
                drainPendingMetadataIfNeeded()
            }
        }
        return true
    }

    private func canPublishRefresh(_ requestID: UUID, in folderURL: URL) -> Bool {
        !Task.isCancelled && autoRefreshRequestID == requestID
            && !isRenameQuiesced && currentFolderURL == folderURL
    }

    /// Freeze the browser snapshot before the executor starts moving files. A cancelled scan
    /// may finish its filesystem work, but its request identity can no longer publish results.
    func beginRenameQuiescence() {
        isRenameQuiesced = true
        autoRefreshRequestID = nil
        autoRefreshTask?.cancel()
        autoRefreshTask = nil
        refreshOrientationLoadRequestID = nil
        isAutoRefreshing = false
    }

    func endRenameQuiescence() {
        isRenameQuiesced = false
    }

    /// Files per eager-orientation actor hop. Small enough that other work on the
    /// filesystem actor (grandchild listings) interleaves and results land progressively.
    private static let eagerOrientationChunkSize = 200

    /// Reads display orientations (sidecar first, then the embedded header) right after the
    /// folder scan, in grid order and in chunks, publishing each chunk as it lands. Runs
    /// alongside the JSON sidecar and metadata passes instead of gating them.
    ///
    /// Photos the scan's directory listing showed have no `.xmp` skip the sidecar probe.
    /// A chunk result only fills in a row whose orientation is still the value it had when
    /// the pass started: a metadata batch, a pending orientation draft or a user rotation
    /// that landed meanwhile is authoritative and is never overwritten by this early read.
    /// Those writers record the row in `eagerOrientationAuthoritativeURLs`, which also
    /// covers an authoritative value equal to the starting value and a row whose scan-time
    /// "no .xmp" fact went stale (a rotation that created a sidecar).
    private func startEagerFolderOrientationLoad(folderURL: URL) {
        folderOrientationTask?.cancel()
        folderOrientationTask = nil
        eagerOrientationPassID = nil
        eagerOrientationAuthoritativeURLs.removeAll()
        let eligible = images.filter { $0.isImageFile && !$0.isICloudDownloadPending }
        guard !eligible.isEmpty else { return }
        let passID = UUID()
        eagerOrientationPassID = passID
        let urlsWithoutSidecar = Set(eligible.lazy.filter { $0.sidecarModified == nil }.map(\.url))
        var baseline: [URL: Int] = [:]
        baseline.reserveCapacity(eligible.count)
        for file in eligible { baseline[file.url] = file.exifOrientation }
        let orderedURLs = gridPrioritizedURLs(eligible.map(\.url))

        folderOrientationTask = Task { [weak self] in
            defer { self?.finishEagerOrientationPass(passID) }
            let chunkSize = Self.eagerOrientationChunkSize
            for chunkStart in stride(from: 0, to: orderedURLs.count, by: chunkSize) {
                // Checked before `loadOrientationSnapshot` claims the folder-load request
                // identity, so a superseded pass can never steal it from its replacement.
                guard let self, !Task.isCancelled, self.currentFolderURL == folderURL,
                      self.eagerOrientationPassID == passID else { return }
                let chunk = Array(orderedURLs[chunkStart..<min(chunkStart + chunkSize, orderedURLs.count)])
                guard let snapshot = await self.loadOrientationSnapshot(
                    for: chunk,
                    owner: .folderLoad,
                    urlsWithoutSidecar: urlsWithoutSidecar
                ) else { return }
                guard !Task.isCancelled, self.currentFolderURL == folderURL,
                      self.eagerOrientationPassID == passID else { return }
                self.applyEagerOrientations(snapshot.orientations, baseline: baseline)
            }
        }
    }

    private func finishEagerOrientationPass(_ passID: UUID) {
        guard eagerOrientationPassID == passID else { return }
        eagerOrientationPassID = nil
        eagerOrientationAuthoritativeURLs.removeAll()
    }

    /// Records that an authoritative source just wrote `url`'s orientation (or decided it),
    /// so a still-running eager pass leaves the row alone. No-op when no pass is running.
    private func noteAuthoritativeOrientation(for url: URL) {
        guard eagerOrientationPassID != nil else { return }
        eagerOrientationAuthoritativeURLs.insert(url)
    }

    /// Test seam: waits for the current eager orientation pass, if any.
    func waitForEagerOrientationPass() async { await folderOrientationTask?.value }

    private func applyEagerOrientations(_ orientations: [URL: Int], baseline: [URL: Int]) {
        guard !orientations.isEmpty else { return }
        // A metadata load can hold the cascade suppressed across awaits; restore its state.
        let wasSuppressed = suppressImagesCascade
        suppressImagesCascade = true
        var changedURLs: [URL] = []
        for (url, orientation) in orientations {
            guard !eagerOrientationAuthoritativeURLs.contains(url),
                  let index = validImageIndex(for: url),
                  let original = baseline[url],
                  images[index].exifOrientation == original,
                  orientation != original,
                  !images[index].pendingFieldNames.contains("Orientation"),
                  !hasActiveOrientationMutation(for: url)
            else { continue }
            logger.info("[\(url.lastPathComponent, privacy: .private(mask: .hash))] eager orientation (loadFolder) \(original) → \(orientation)")
            // See applyBatchMetadataResults: drop model-orientation-derived
            // renders produced under the old value.
            thumbnailService.invalidateEditedThumbnail(for: url)
            fullScreenImageCache.invalidateImage(for: url)
            images[index].exifOrientation = orientation
            changedURLs.append(url)
        }
        suppressImagesCascade = wasSuppressed
        guard !changedURLs.isEmpty else { return }
        publishMetadataBatch(for: changedURLs, sortKeyChanged: false)
    }

    /// Orders `urls` the way the grid shows them (visible rows first, then the rest of
    /// the sorted folder, then anything else) so background passes reach what the user
    /// is looking at first. Pure in-memory reordering; the set of URLs is unchanged.
    private func gridPrioritizedURLs(_ urls: [URL]) -> [URL] {
        guard urls.count > 1 else { return urls }
        let requested = Set(urls)
        var seen = Set<URL>()
        seen.reserveCapacity(urls.count)
        var ordered: [URL] = []
        ordered.reserveCapacity(urls.count)
        for image in visibleImages where requested.contains(image.url) && seen.insert(image.url).inserted {
            ordered.append(image.url)
        }
        if ordered.count < requested.count {
            for image in sortedImages where requested.contains(image.url) && seen.insert(image.url).inserted {
                ordered.append(image.url)
            }
        }
        if ordered.count < urls.count {
            for url in urls where seen.insert(url).inserted {
                ordered.append(url)
            }
        }
        return ordered
    }

    private enum OrientationLoadOwner {
        case folderLoad
        case refresh
    }

    /// Requests one immutable orientation snapshot from the Browser's serialized
    /// filesystem actor. A replacement folder load rotates the identity before it can
    /// issue new I/O, closing the A → B → A stale-publication case in addition to
    /// ordinary task cancellation.
    private func loadOrientationSnapshot(
        for urls: [URL],
        owner: OrientationLoadOwner,
        urlsWithoutSidecar: Set<URL> = []
    ) async -> FileSystemService.DisplayOrientationSnapshot? {
        let requestID = UUID()
        switch owner {
        case .folderLoad:
            folderOrientationLoadRequestID = requestID
        case .refresh:
            refreshOrientationLoadRequestID = requestID
        }
        let snapshot = await fileSystemService.displayOrientationSnapshot(
            for: urls,
            requestID: requestID,
            urlsWithoutSidecar: urlsWithoutSidecar
        )
        guard !Task.isCancelled,
              isCurrentOrientationRequest(requestID, owner: owner),
              snapshot.requestID == requestID,
              snapshot.requestedFileCount == urls.count,
              snapshot.completion == .complete
        else {
            return nil
        }
        return snapshot
    }

    private func isCurrentOrientationRequest(
        _ requestID: UUID,
        owner: OrientationLoadOwner
    ) -> Bool {
        switch owner {
        case .folderLoad:
            folderOrientationLoadRequestID == requestID
        case .refresh:
            refreshOrientationLoadRequestID == requestID
        }
    }

    /// Reads IPTC/XMP basic metadata for the given URLs in batches of 50 and merges
    /// each batch into `self.images`, in grid order so visible rows fill in first.
    ///
    /// Each batch's JSON sidecars are resolved off-main alongside its XMP read, from one
    /// listing of `.photo_metadata`; the result is authoritative for the batch, so a photo
    /// without a sidecar costs no filesystem probe on the MainActor. Pass `cachedSidecars`
    /// when the caller already loaded the folder's sidecars (initial-load path): carriers
    /// still present are reused instead of re-read, and sidecars created since are read.
    private func loadBasicMetadata(
        for requestedURLs: [URL],
        cachedSidecars: [URL: MetadataSidecar] = [:],
        cachedSidecarsJournalGeneration: UInt64? = nil,
        showsProgress: Bool = false
    ) async {
        guard metadataReadService.isAvailable else { return }
        guard !requestedURLs.isEmpty else { return }
        if isMetadataLoading {
            pendingMetadataURLs.formUnion(requestedURLs)
            return
        }
        let urls = gridPrioritizedURLs(requestedURLs)
        let requestID = UUID()
        metadataLoadRequestID = requestID
        isMetadataLoading = true
        let folderURL = currentFolderURL
        let progressID: UUID? = showsProgress ? UUID() : nil
        if let progressID {
            metadataProgressID = progressID
            metadataLoadingProgress = MetadataLoadingProgress(completed: 0, total: urls.count)
        }
        defer {
            if metadataLoadRequestID == requestID {
                metadataLoadRequestID = nil
                isMetadataLoading = false
                if let progressID, metadataProgressID == progressID {
                    metadataLoadingProgress = nil
                    metadataProgressID = nil
                }
                drainPendingMetadataIfNeeded()
            }
        }

        do {
            try metadataReadService.start()
        } catch {
            return
        }

        // Process in batches — apply each batch directly to self.images so concurrent
        // user edits (rating/label changes) are not overwritten by a stale snapshot.
        // Suppress the images didSet cascade during the loop to avoid N/batchSize
        // redundant sort + filter + UI rebuild cycles; do a single rebuild at the end.
        let batchSize = 50
        let totalBatches = (urls.count + batchSize - 1) / batchSize
        let totalBatchStart = ContinuousClock.now
        perfLog.info("[BrowserVM] loadBasicMetadata START — \(urls.count) images, \(totalBatches) batches")

        suppressImagesCascade = true
        defer {
            // A folder switch resets this flag for its replacement request. Do not let the
            // superseded task's deferred cleanup disable batching in that newer request.
            if metadataLoadRequestID == requestID {
                suppressImagesCascade = false
            }
        }
        let cachedSidecarsByCanonicalPath: [String: MetadataSidecar] = cachedSidecars.isEmpty
            ? [:]
            : Dictionary(
                cachedSidecars.map { ($0.key.resolvingSymlinksInPath().standardizedFileURL.path, $0.value) },
                uniquingKeysWith: { first, _ in first }
            )
        for batchStart in stride(from: 0, to: urls.count, by: batchSize) {
            guard !Task.isCancelled, currentFolderURL == folderURL else { return }
            let batchEnd = min(batchStart + batchSize, urls.count)
            let batchURLs = Array(urls[batchStart..<batchEnd])
            let tagRevisions = captureTagReadRevisions(for: batchURLs)
            let batchIndex = batchStart / batchSize
            let batchTimer = ContinuousClock.now

            do {
                async let xmpDataLoad = xmpSidecarLoadService.load(
                    imageURLs: batchURLs,
                    requestID: requestID
                )
                async let hdrClassification = hdrClassificationService.classify(
                    imageURLs: batchURLs,
                    requestID: requestID
                )
                // Captured before the listing below, so any carrier write that lands after it
                // (while this batch is in flight) is reported at apply time and re-read then.
                let sidecarJournalGeneration = MetadataSidecarWriteJournal.shared.generation
                var reusableSidecars: [URL: MetadataSidecar] = [:]
                if !cachedSidecars.isEmpty {
                    for url in batchURLs {
                        if let cached = cachedSidecars[url]
                            ?? cachedSidecarsByCanonicalPath[url.resolvingSymlinksInPath().standardizedFileURL.path] {
                            reusableSidecars[url] = cached
                        }
                    }
                }
                let canReuseAuthoritativeSidecars = cachedSidecarsJournalGeneration != nil
                    && cachedSidecarsJournalGeneration == sidecarJournalGeneration
                async let jsonSidecarLoad: [URL: MetadataSidecar]? = canReuseAuthoritativeSidecars
                    ? reusableSidecars
                    : Self.loadBatchJSONSidecars(
                        sidecarService,
                        for: batchURLs,
                        in: folderURL,
                        reusing: reusableSidecars
                    )
                let results = try await metadataReadService.readBatchBasicMetadata(urls: batchURLs)
                let xmpLoadResult = await xmpDataLoad
                let hdrClassificationResult = await hdrClassification
                let batchSidecars = await jsonSidecarLoad
                guard !Task.isCancelled,
                      currentFolderURL == folderURL,
                      metadataLoadRequestID == requestID,
                      case .complete(let xmpSnapshot) = xmpLoadResult,
                      xmpSnapshot.requestID == requestID,
                      case .complete(let hdrSnapshot) = hdrClassificationResult,
                      hdrSnapshot.requestID == requestID,
                      hdrSnapshot.requestedURLs == batchURLs,
                      hdrSnapshot.isComplete
                else { return }
                let imageAspects = Dictionary(uniqueKeysWithValues: results.compactMap { dict -> (URL, Double)? in
                    guard let sourcePath = dict[MetadataDictKey.sourceFile] as? String,
                          let aspect = metadataDictPixelAspect(dict) else { return nil }
                    return (URL(fileURLWithPath: sourcePath), aspect)
                })
                let xmpMetadataMap = await Self.parseXMPSidecarMetadataBatch(
                    xmpSnapshot.dataByImageURL,
                    imageAspects: imageAspects
                )
                guard !Task.isCancelled,
                      currentFolderURL == folderURL,
                      metadataLoadRequestID == requestID
                else { return }
                let batchMs = batchTimer.elapsedMilliseconds()
                perfLog.info("[BrowserVM] batch \(batchIndex)/\(totalBatches) DONE — \(batchURLs.count) files in \(batchMs)ms")
                let previousSortValues = batchURLs.compactMap { url -> (URL, StarRating, ColorLabel)? in
                    guard let index = validImageIndex(for: url) else { return nil }
                    return (url, images[index].starRating, images[index].colorLabel)
                }
                // Same actor turn as the merge below: nothing can write between this check
                // and the per-row decision.
                let sidecarsWrittenDuringBatch = MetadataSidecarWriteJournal.shared.urlsWritten(
                    since: sidecarJournalGeneration,
                    among: batchURLs
                )
                applyBatchMetadataResults(
                    results,
                    to: &images,
                    localIndex: urlToImageIndex,
                    cachedSidecars: batchSidecars ?? [:],
                    sidecarsAreAuthoritative: batchSidecars != nil,
                    staleSidecarURLs: sidecarsWrittenDuringBatch,
                    xmpMetadataMap: xmpMetadataMap,
                    nativeHDRByURL: hdrSnapshot.isHDRByImageURL,
                    tagRevisionsAtRead: tagRevisions
                )
                markDevelopSettingsLoadedWithoutFileMetadata(
                    batchURLs: batchURLs,
                    results: results,
                    xmpMetadataMap: xmpMetadataMap
                )
                let sortKeyChanged = previousSortValues.contains { url, rating, label in
                    guard let index = validImageIndex(for: url) else { return false }
                    return (sortOrder == .rating && rating != images[index].starRating)
                        || (sortOrder == .label && label != images[index].colorLabel)
                }
                publishMetadataBatch(for: batchURLs, sortKeyChanged: sortKeyChanged)
            } catch {
                logger.warning("Batch metadata load failed (batch at offset \(batchStart)): \(error.localizedDescription)")
            }
            if let progressID, metadataProgressID == progressID {
                metadataLoadingProgress = MetadataLoadingProgress(
                    completed: batchEnd,
                    total: urls.count
                )
            }
        }
        guard !Task.isCancelled,
              currentFolderURL == folderURL,
              metadataLoadRequestID == requestID
        else { return }
        let totalMs = totalBatchStart.elapsedMilliseconds()
        perfLog.info("[BrowserVM] loadBasicMetadata DONE — \(urls.count) images in \(totalMs)ms")
    }

    /// Parses already-read sidecars outside the main actor. The embedded metadata aspect
    /// is preferred for angled-crop conversion; only sidecars that need an aspect and lack
    /// one in the embedded metadata touch the image header as a fallback.
    private nonisolated static func parseXMPSidecarMetadataBatch(
        _ dataByURL: [URL: Data],
        imageAspects: [URL: Double]
    ) async -> [URL: IPTCMetadata] {
        let service = XMPSidecarService()
        return await withTaskGroup(of: (URL, IPTCMetadata?).self) { group in
            for (url, data) in dataByURL {
                group.addTask {
                    guard !Task.isCancelled else { return (url, nil) }
                    let metadata = service.loadSidecar(
                        fromData: data,
                        imageAspect: { imageAspects[url] ?? ImagePixelAspect.aspect(at: url) }
                    )
                    // A RAW+JPEG pair's stem sidecar carries the RAW's develop settings; the
                    // JPEG keeps its own (Adobe convention), so drop crs for it here.
                    return (url, PhotoSidecarOwnership.applyingDevelopOwnership(metadata, for: url))
                }
            }

            var result: [URL: IPTCMetadata] = [:]
            result.reserveCapacity(dataByURL.count)
            for await (url, metadata) in group {
                if let metadata { result[url] = metadata }
            }
            return result
        }
    }

    /// Resolves one metadata batch's JSON sidecars on the sidecar filesystem actor. Returns
    /// nil (non-authoritative) only when there is no folder to resolve against.
    private nonisolated static func loadBatchJSONSidecars(
        _ service: MetadataSidecarService,
        for urls: [URL],
        in folderURL: URL?,
        reusing cached: [URL: MetadataSidecar]
    ) async -> [URL: MetadataSidecar]? {
        guard let folderURL else { return nil }
        return await service.loadSidecarsForBrowserBatch(urls, in: folderURL, reusing: cached)
    }

    private func drainPendingMetadataIfNeeded() {
        guard !isMetadataLoading else { return }
        guard !pendingMetadataURLs.isEmpty else { return }
        let urls = Array(pendingMetadataURLs)
        pendingMetadataURLs.removeAll()
        pendingMetadataDrainTask?.cancel()
        pendingMetadataDrainTask = Task { [weak self] in
            await self?.loadBasicMetadata(for: urls)
        }
    }

    /// On-demand develop read for photos whose settings the metadata batch has not reached yet
    /// (the selected photo, the Clean Feed photo, a dragged photo, a file just rewritten on disk).
    /// The batch reads 50 photos at a time in grid order and queues new work behind the running
    /// load, so in a large folder a selected photo could otherwise stay "unknown" for minutes —
    /// leaving Clean Feed black and drag-out refused. Reads the embedded block and the sidecar
    /// with the full parser and reconciles them exactly as the export does
    /// (`ExportCameraRawSourcePolicy.persisted`). At most `limit` photos per call.
    func ensureDevelopSettingsLoaded(for urls: [URL], limit: Int = 24) {
        var targets: [URL] = []
        var modificationDates: [URL: Date] = [:]
        for url in urls where targets.count < limit {
            guard let index = validImageIndex(for: url) else { continue }
            let image = images[index]
            guard !image.developSettingsLoaded, image.isImageFile, !image.isICloudDownloadPending,
                  !developSettingsReadsInFlight.contains(url) else { continue }
            targets.append(url)
            modificationDates[url] = image.dateModified
        }
        guard !targets.isEmpty else { return }
        developSettingsReadsInFlight.formUnion(targets)
        Task { [weak self] in
            await self?.readAndApplyDevelopSettings(targets, modificationDates: modificationDates)
            self?.developSettingsReadsInFlight.subtract(targets)
        }
    }

    /// Awaitable `ensureDevelopSettingsLoaded` without the per-call limit, for a command that
    /// needs every photo's develop state before it shows anything (Advanced Export's preview
    /// would otherwise show a not-yet-loaded photo unedited — and as SDR — while the export
    /// itself re-reads the persisted edit).
    func loadDevelopSettings(for urls: [URL]) async {
        var targets: [URL] = []
        var modificationDates: [URL: Date] = [:]
        for url in urls {
            guard let index = validImageIndex(for: url) else { continue }
            let image = images[index]
            guard !image.developSettingsLoaded, image.isImageFile,
                  !image.isICloudDownloadPending else { continue }
            targets.append(url)
            modificationDates[url] = image.dateModified
        }
        guard !targets.isEmpty else { return }
        await readAndApplyDevelopSettings(targets, modificationDates: modificationDates)
    }

    private func readAndApplyDevelopSettings(
        _ targets: [URL],
        modificationDates: [URL: Date]
    ) async {
        let folderURL = currentFolderURL
        let embedded = (try? await metadataReadService.readBatchFullMetadata(
            urls: targets, stopsWhenCancelled: false
        )) ?? [:]
        let sidecars = await Self.readSidecarDevelopSettings(for: targets)
        guard currentFolderURL == folderURL else { return }
        // Mutate in place via `updateImagesInPlace` so setting `cameraRawSettings` and
        // `developSettingsLoaded` doesn't fire `images.didSet` (O(N) URL map) twice per photo.
        updateImagesInPlace(targets) { image in
            guard !image.developSettingsLoaded,
                  image.dateModified == modificationDates[image.url] else { return }
            let resolved = ExportCameraRawSourcePolicy.persisted(
                imageURL: image.url,
                sidecar: sidecars[image.url],
                embedded: embedded[image.url]?.cameraRaw
            )
            image.cameraRawSettings = resolved
            image.hasDevelopEdits = resolved?.hasEffectiveEdits == true
            self.applySidecarCropState(to: &image, cameraRaw: resolved)
            image.developSettingsLoaded = true
        }
    }

    @concurrent
    private nonisolated static func readSidecarDevelopSettings(for urls: [URL]) async -> [URL: CameraRawSettings] {
        let service = XMPSidecarService()
        var result: [URL: CameraRawSettings] = [:]
        for url in urls where !Task.isCancelled {
            if let settings = service.loadDevelopSettings(for: url), !settings.isEmpty {
                result[url] = settings
            }
        }
        return result
    }

    /// A file whose embedded-metadata read failed has no result dict, so the batch merge never
    /// reaches it. Its sidecar was still read: apply the sidecar's develop settings (a redaction
    /// may live only there) and mark the settings known, so Clean Feed and drag-out stop waiting
    /// on a load that will not come.
    func markDevelopSettingsLoadedWithoutFileMetadata(
        batchURLs: [URL],
        results: [[String: Any]],
        xmpMetadataMap: [URL: IPTCMetadata]
    ) {
        let returned = Set(results.compactMap { dict -> URL? in
            guard let path = dict[MetadataDictKey.sourceFile] as? String else { return nil }
            return URL(fileURLWithPath: path)
        })
        for url in batchURLs where !returned.contains(url) {
            guard let index = validImageIndex(for: url), !images[index].developSettingsLoaded else { continue }
            if images[index].cameraRawSettings == nil,
               let sidecarSettings = xmpMetadataMap[url]?.cameraRaw, !sidecarSettings.isEmpty {
                images[index].cameraRawSettings = sidecarSettings
            }
            images[index].developSettingsLoaded = true
        }
    }

    /// Apply parsed batch metadata results to the local ImageFile array.
    /// Shared by full-folder reload and incremental (pending URL) reload paths.
    func applyBatchMetadataResults(
        _ results: [[String: Any]],
        to updated: inout [ImageFile],
        localIndex: [URL: Int],
        cachedSidecars: [URL: MetadataSidecar] = [:],
        sidecarsAreAuthoritative: Bool = false,
        staleSidecarURLs: Set<URL> = [],
        xmpMetadataMap: [URL: IPTCMetadata] = [:],
        nativeHDRByURL: [URL: Bool],
        tagRevisionsAtRead: [URL: UUID]? = nil
    ) {
        for dict in results {
            guard let sourcePath = dict[MetadataDictKey.sourceFile] as? String else { continue }
            let sourceURL = URL(fileURLWithPath: sourcePath)

            // Bounds-check: localIndex can become stale when images are modified during
            // an async metadata await (e.g. user switches folder while batch is in-flight).
            // The URL check also rejects an index left behind by a move/duplicate that
            // landed while the cascade (and so the index rebuild) was suppressed.
            if let index = localIndex[sourceURL], index < updated.count, updated[index].url == sourceURL {
                let changedDuringRead = tagRevisionsAtRead.map { $0[sourceURL] != tagReadRevisions[sourceURL] } ?? false
                let pendingRating = changedDuringRead || fieldMutationRequestIDs[sourceURL]?["rating"] != nil ? updated[index].starRating : nil
                let pendingLabel = changedDuringRead || fieldMutationRequestIDs[sourceURL]?["label"] != nil ? updated[index].colorLabel : nil
                if let rating = dict[MetadataDictKey.rating] as? Int,
                   let starRating = StarRating(rawValue: rating) {
                    updated[index].starRating = starRating
                }
                updated[index].colorLabel = ColorLabel.fromMetadataLabel(dict[MetadataDictKey.label] as? String)
                updated[index].hasC2PA = TechnicalMetadata.dictHasC2PA(dict)
                updated[index].hasDevelopEdits = hasDevelopEdits(in: dict)
                updated[index].hasCropEdits = hasCropEdits(in: dict)
                let previousOrientation = updated[index].exifOrientation
                noteAuthoritativeOrientation(for: sourceURL)
                updated[index].exifOrientation = parseIntValue(dict[MetadataDictKey.orientation]) ?? 1
                updated[index].isNativeHDR = nativeHDRByURL[sourceURL] == true
                    || (AppDefaults.store.bool(forKey: UserDefaultsKeys.rawRenderAsHDR) && SupportedImageFormats.isRaw(url: sourceURL))
                updated[index].cropRegion = cropRegion(in: dict, exifOrientation: updated[index].exifOrientation)
                // The file's embedded develop block, parsed with the shared full parser so
                // masks (incl. Anonymizer redactions), the global Anonymizer, watermark layers,
                // film emulation and layer order survive a reload. Under Professional (and
                // always for a RAW+JPEG pair's JPEG) this is where a JPEG's develop lives;
                // every thumbnail, preview and export fallback reads this copy.
                let parsedFromFile = iptcMetadataFromDict(dict)
                let embeddedSettings = parsedFromFile.cameraRaw
                updated[index].cameraRawSettings = embeddedSettings
                updated[index].developSettingsLoaded = true

                // XMP I/O and XML parsing completed off-main before this model merge.
                let xmpMeta = xmpMetadataMap[sourceURL]

                // metadata reads CRS from the image file itself but NOT from the
                // adjacent .xmp sidecar where edited CameraRaw settings are stored.
                // For RAW files, the XMP sidecar is the authoritative CRS source —
                // replace rather than merge to avoid stale embedded values leaking
                // through nil sidecar fields (e.g. Adobe omitting Temperature).
                if SupportedImageFormats.isRaw(url: sourceURL) {
                    if let xmpCRS = xmpMeta?.cameraRaw, !xmpCRS.isEmpty {
                        // The sidecar is parsed with the full parser (masks included), so it
                        // replaces the in-memory copy wholesale.
                        let finalCRS = xmpCRS
                        updated[index].cameraRawSettings = finalCRS
                        applySidecarCropState(to: &updated[index], cameraRaw: finalCRS)
                    } else {
                        // The sidecar holds no develop settings — the RAW is unedited or
                        // was cleared externally (e.g. an ACR reset). Since the sidecar is
                        // authoritative for RAW, drop any stale in-memory edits rather than
                        // leaving them. (No-op on first load, where CRS is already nil.)
                        updated[index].cameraRawSettings = nil
                        applySidecarCropState(to: &updated[index], cameraRaw: nil)
                    }
                } else if let xmpCRS = xmpMeta?.cameraRaw, !xmpCRS.isEmpty {
                    // Non-RAW develop edits also persist to the .xmp sidecar — the file is
                    // never rewritten by the editor. Apply the sidecar CRS so the in-memory
                    // state (and the develop-edit badge via applySidecarCropState) survive a
                    // background folder reload, which otherwise resets them to the file's
                    // embedded crs (empty for sidecar-only edits). Unlike RAW we DON'T clear
                    // on an absent/empty sidecar: a non-RAW file can legitimately carry
                    // embedded crs (e.g. an ACR-edited JPEG), already loaded from the dict above.
                    // Same reconciliation as the inspector, Develop paste and export: embedded
                    // masks show through a sidecar block that has none. (A RAW+JPEG pair's JPEG
                    // never gets here — `applyingDevelopOwnership` dropped the RAW's crs.)
                    let finalCRS = EffectiveMetadataResolver.reconciledDevelopSettings(
                        sidecar: xmpCRS, embedded: embeddedSettings
                    )
                    updated[index].cameraRawSettings = finalCRS
                    applySidecarCropState(to: &updated[index], cameraRaw: finalCRS)
                }

                // XMP sidecar rating/label/orientation overrides — written by
                // writeToXMPSidecar mode for C2PA images (and any other images
                // using that mode).  Metadata only reads from the image file,
                // not adjacent .xmp files.
                if let xmpMeta {
                    if let xmpRating = xmpMeta.rating,
                       let starRating = StarRating(rawValue: xmpRating) {
                        updated[index].starRating = starRating
                    }
                    if let xmpLabel = xmpMeta.label {
                        updated[index].colorLabel = ColorLabel.fromMetadataLabel(xmpLabel)
                    }
                    if let xmpOrientation = xmpMeta.exifOrientation {
                        updated[index].exifOrientation = xmpOrientation
                        // Recompute crop region with corrected orientation, preserving sidecar CRS
                        // crops (authoritative for RAW and sidecar-edited files).
                        if let crs = updated[index].cameraRawSettings {
                            applySidecarCropState(to: &updated[index], cameraRaw: crs)
                        } else {
                            updated[index].cropRegion = cropRegion(
                                in: dict, exifOrientation: xmpOrientation)
                        }
                    }
                }
                if hasActiveOrientationMutation(for: sourceURL) { updated[index].exifOrientation = previousOrientation }
                if updated[index].exifOrientation != previousOrientation {
                    let newOrientation = updated[index].exifOrientation
                    let dictOrientation = parseIntValue(dict[MetadataDictKey.orientation]) ?? -1
                    logger.info("[\(sourceURL.lastPathComponent, privacy: .private(mask: .hash))] batch metadata orientation \(previousOrientation) → \(newOrientation) (dict=\(dictOrientation), xmp=\(xmpMeta?.exifOrientation ?? -1))")
                    // Renders keyed off the model orientation (edited grid thumbs, loupe
                    // prefetch/warm entries) were produced under the old value — drop them
                    // or the loupe serves a stale-orientation frame until something else
                    // forces a re-render. Base thumbnails/previews read the sidecar at
                    // generation time and don't need this.
                    thumbnailService.invalidateEditedThumbnail(for: sourceURL)
                    fullScreenImageCache.invalidateImage(for: sourceURL)
                }

                // Populate the descriptive IPTC record for the grid. Without this, `metadata`
                // stays nil on a fresh folder load — only the inspector filled it lazily on
                // selection — so the metadata search blob was empty and the Required Metadata
                // filter judged every image "incomplete" (hiding them all under "Has required
                // metadata"). Mirror the inspector's merge (`loadMetadataSnapshot`): a
                // descriptive sidecar IS the record (clears stick), a develop-only sidecar
                // overlays additively.
                var descriptive = parsedFromFile
                if let xmpMeta {
                    descriptive = xmpMeta.hasDescriptiveContent
                        ? descriptive.replacingDescriptiveFields(from: xmpMeta)
                        : descriptive.merged(preferring: xmpMeta)
                }
                updated[index].metadata = descriptive
                updated[index].personShown = descriptive.personShown
                updated[index].keywords = descriptive.keywords

                applyPendingSidecarOverrides(
                    to: &updated,
                    for: sourceURL,
                    index: index,
                    // A carrier written after the batch's listing is re-read from disk now.
                    cachedSidecar: staleSidecarURLs.contains(sourceURL) ? nil : cachedSidecars[sourceURL],
                    cacheIsAuthoritative: sidecarsAreAuthoritative && !staleSidecarURLs.contains(sourceURL)
                )
                // Background reads can finish while a field write is suspended. Keep the
                // accepted optimistic value until its own verified completion or rollback.
                if let pendingRating { updated[index].starRating = pendingRating }
                if let pendingLabel { updated[index].colorLabel = pendingLabel }
            }
        }
    }

    private func parseStringOrArray(_ value: Any?) -> [String] {
        if let array = value as? [String] {
            return array
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        if let str = value as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? [] : [trimmed]
        }
        return []
    }

    private func hasDevelopEdits(in dict: [String: Any]) -> Bool {
        // A crs block marked AlreadyApplied="True" is baked into the exported pixels
        // (our own export, or ACR's rendered JPEG from RAW) — it documents history,
        // not live develop edits, so it must not light up the edited badge.
        if crsIsAlreadyApplied(in: dict) {
            return false
        }
        if parseBoolValue(dict[MetadataDictKey.crsHasSettings]) == true {
            return true
        }
        // Crop is handled by the identity-aware check below — a full-frame crop (or
        // merely opening the crop tool, which persists crsHasCrop=True with a
        // 0,0,1,1 rect) is a no-op and must not light the edited badge.
        let numericKeys: [String] = [
            MetadataDictKey.crsExposure2012,
            MetadataDictKey.crsContrast2012,
            MetadataDictKey.crsHighlights2012,
            MetadataDictKey.crsShadows2012,
            MetadataDictKey.crsWhites2012,
            MetadataDictKey.crsBlacks2012,
            MetadataDictKey.crsSharpness,
            MetadataDictKey.crsClarity2012,
            MetadataDictKey.crsDehaze,
            MetadataDictKey.crsTemperature,
            MetadataDictKey.crsTint,
            MetadataDictKey.crsIncrementalTemperature,
            MetadataDictKey.crsIncrementalTint,
        ]
        for key in numericKeys {
            if let value = parseDoubleValue(dict[key]), abs(value) > 0.0001 {
                return true
            }
        }
        return hasCropEdits(in: dict)
    }

    private func hasCropEdits(in dict: [String: Any]) -> Bool {
        // A crs block marked AlreadyApplied="True" is baked into the pixels, so its
        // crop is history, not a live edit — don't badge it.
        if crsIsAlreadyApplied(in: dict) {
            return false
        }
        // crsHasCrop alone is not enough: opening the crop tool persists it with a
        // full-frame 0,0,1,1 rect. Only a non-identity rect or angle is a real crop.
        let top = parseDoubleValue(dict[MetadataDictKey.crsCropTop]) ?? 0
        let left = parseDoubleValue(dict[MetadataDictKey.crsCropLeft]) ?? 0
        let bottom = parseDoubleValue(dict[MetadataDictKey.crsCropBottom]) ?? 1
        let right = parseDoubleValue(dict[MetadataDictKey.crsCropRight]) ?? 1
        let angle = parseDoubleValue(dict[MetadataDictKey.crsCropAngle]) ?? 0
        let epsilon = 0.0001

        return abs(top) > epsilon
            || abs(left) > epsilon
            || abs(bottom - 1) > epsilon
            || abs(right - 1) > epsilon
            || abs(angle) > epsilon
    }

    private func cropRegion(in dict: [String: Any], exifOrientation: Int = 1) -> ThumbnailCropRegion? {
        guard hasCropEdits(in: dict) else { return nil }
        // crs values are Adobe's un-rotated-frame corner encoding; decode to the
        // app's upright rect before the orientation transform (identity at angle 0).
        let sensorCrop = CameraRawCrop(
            top: parseDoubleValue(dict[MetadataDictKey.crsCropTop]),
            left: parseDoubleValue(dict[MetadataDictKey.crsCropLeft]),
            bottom: parseDoubleValue(dict[MetadataDictKey.crsCropBottom]),
            right: parseDoubleValue(dict[MetadataDictKey.crsCropRight]),
            angle: parseDoubleValue(dict[MetadataDictKey.crsCropAngle]),
            hasCrop: parseBoolValue(dict[MetadataDictKey.crsHasCrop])
        ).decodedFromACR(aspect: metadataDictPixelAspect(dict))
        let displayCrop = sensorCrop.transformedForDisplay(orientation: exifOrientation)
        let top = displayCrop.top ?? 0
        let left = displayCrop.left ?? 0
        let bottom = displayCrop.bottom ?? 1
        let right = displayCrop.right ?? 1
        let angle = displayCrop.angle ?? 0
        let region = ThumbnailCropRegion(top: top, left: left, bottom: bottom, right: right, angle: angle).clamped
        guard region.right > region.left, region.bottom > region.top else { return nil }
        return region
    }

    private func parseBoolValue(_ value: Any?) -> Bool? {
        if let boolValue = value as? Bool { return boolValue }
        if let intValue = value as? Int { return intValue != 0 }
        if let number = value as? NSNumber { return number.intValue != 0 }
        if let stringValue = value as? String {
            let normalized = stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if ["1", "true", "yes"].contains(normalized) { return true }
            if ["0", "false", "no"].contains(normalized) { return false }
        }
        return nil
    }

    // parseDoubleValue / parseIntValue intentionally live in IPTCMetadataParsing.swift
    // (top-level `nonisolated` helpers). They used to be duplicated here, but the local
    // parseIntValue did an unguarded `Int(doubleValue)` that traps on a crafted/corrupt
    // metadata value of inf/nan/overflow — the shared version routes through `safeInt`.
    // Don't reintroduce private copies; reuse the shared, hardened helpers.

    // MARK: - Arrow Key Navigation

    @discardableResult
    private func navigateFullScreenFaceSequence(step: Int) -> Bool {
        guard isFullScreen,
              let navigationItems = fullScreenFaceContext?.navigationItems,
              !navigationItems.isEmpty else {
            return false
        }

        let anchor = selectedImageIDs.first ?? lastClickedImageURL
        guard let anchorURL = anchor,
              let currentIndex = navigationItems.firstIndex(where: { $0.imageURL == anchorURL }) else {
            guard let firstItem = navigationItems.first else { return false }
            selectedImageIDs = [firstItem.imageURL]
            lastClickedImageURL = firstItem.imageURL
            if var faceContext = fullScreenFaceContext {
                faceContext.highlightedFaceID = firstItem.faceID
                fullScreenFaceContext = faceContext
                faceContext.onNavigateToFace?(firstItem.faceID)
            }
            return true
        }

        let targetIndex = max(0, min(currentIndex + step, navigationItems.count - 1))
        let targetItem = navigationItems[targetIndex]
        selectedImageIDs = [targetItem.imageURL]
        lastClickedImageURL = targetItem.imageURL
        if var faceContext = fullScreenFaceContext {
            faceContext.highlightedFaceID = targetItem.faceID
            fullScreenFaceContext = faceContext
            faceContext.onNavigateToFace?(targetItem.faceID)
        }
        return true
    }

    // MARK: - Compute Selection (without mutating @Observable state)

    /// Compute the next selection without mutating state. Returns nil if handled by full-screen face navigation.
    func computeNextSelection(extending: Bool = false) -> (ids: Set<URL>, active: URL?)? {
        if navigateFullScreenFaceSequence(step: 1) { return nil }
        guard !visibleImages.isEmpty else { return nil }
        let anchor = lastClickedImageURL ?? selectedImageIDs.first
        guard let anchorURL = anchor,
              let currentIndex = urlToVisibleIndex[anchorURL] else {
            guard let first = visibleImages.first else { return nil }
            return (ids: [first.url], active: first.url)
        }
        let nextIndex = min(currentIndex + 1, visibleImages.count - 1)
        let nextURL = visibleImages[nextIndex].url
        if extending {
            return (ids: extendedSelection(to: nextIndex, from: currentIndex), active: nextURL)
        } else {
            return (ids: [nextURL], active: nextURL)
        }
    }

    /// Compute the previous selection without mutating state. Returns nil if handled by full-screen face navigation.
    func computePreviousSelection(extending: Bool = false) -> (ids: Set<URL>, active: URL?)? {
        if navigateFullScreenFaceSequence(step: -1) { return nil }
        guard !visibleImages.isEmpty else { return nil }
        let anchor = lastClickedImageURL ?? selectedImageIDs.first
        guard let anchorURL = anchor,
              let currentIndex = urlToVisibleIndex[anchorURL] else {
            guard let first = visibleImages.first else { return nil }
            return (ids: [first.url], active: first.url)
        }
        let prevIndex = max(currentIndex - 1, 0)
        let prevURL = visibleImages[prevIndex].url
        if extending {
            return (ids: extendedSelection(to: prevIndex, from: currentIndex), active: prevURL)
        } else {
            return (ids: [prevURL], active: prevURL)
        }
    }

    /// Compute down selection without mutating state.
    func computeDownSelection(columns: Int, extending: Bool = false) -> (ids: Set<URL>, active: URL?)? {
        guard !visibleImages.isEmpty, columns > 0 else { return nil }
        let anchor = lastClickedImageURL ?? selectedImageIDs.first
        guard let anchorURL = anchor,
              let currentIndex = urlToVisibleIndex[anchorURL] else {
            guard let first = visibleImages.first else { return nil }
            return (ids: [first.url], active: first.url)
        }
        let targetIndex = min(currentIndex + columns, visibleImages.count - 1)
        let targetURL = visibleImages[targetIndex].url
        if extending {
            return (ids: extendedSelection(to: targetIndex, from: currentIndex), active: targetURL)
        } else {
            return (ids: [targetURL], active: targetURL)
        }
    }

    /// Compute up selection without mutating state.
    func computeUpSelection(columns: Int, extending: Bool = false) -> (ids: Set<URL>, active: URL?)? {
        guard !visibleImages.isEmpty, columns > 0 else { return nil }
        let anchor = lastClickedImageURL ?? selectedImageIDs.first
        guard let anchorURL = anchor,
              let currentIndex = urlToVisibleIndex[anchorURL] else {
            guard let first = visibleImages.first else { return nil }
            return (ids: [first.url], active: first.url)
        }
        let targetIndex = max(currentIndex - columns, 0)
        let targetURL = visibleImages[targetIndex].url
        if extending {
            return (ids: extendedSelection(to: targetIndex, from: currentIndex), active: targetURL)
        } else {
            return (ids: [targetURL], active: targetURL)
        }
    }

    /// Compute selection to an explicit visible index (used by variable-width justified rows
    /// where Up/Down moves to the geometrically closest item in the adjacent row).
    func computeSelection(toIndex targetIndex: Int, extending: Bool = false) -> (ids: Set<URL>, active: URL?)? {
        guard visibleImages.indices.contains(targetIndex) else { return nil }
        let targetURL = visibleImages[targetIndex].url
        if extending {
            let anchor = lastClickedImageURL ?? selectedImageIDs.first
            let currentIndex = anchor.flatMap { urlToVisibleIndex[$0] } ?? targetIndex
            return (ids: extendedSelection(to: targetIndex, from: currentIndex), active: targetURL)
        } else {
            return (ids: [targetURL], active: targetURL)
        }
    }

    /// Compute select-all without mutating state.
    func computeSelectAll() -> (ids: Set<URL>, active: URL?)? {
        guard !visibleImages.isEmpty else { return nil }
        let active = lastClickedImageURL ?? visibleImages.first?.url
        return (ids: Set(visibleImages.map(\.url)), active: active)
    }

    /// The fixed end a Shift extension grows from: the stored anchor while it is still a
    /// visible part of the selection, else the active item (e.g. after a programmatic change).
    var shiftSelectionAnchorURL: URL? {
        if let selectionAnchorURL,
           selectedImageIDs.contains(selectionAnchorURL),
           urlToVisibleIndex[selectionAnchorURL] != nil {
            return selectionAnchorURL
        }
        return lastClickedImageURL ?? selectedImageIDs.first
    }

    /// Shift-extension replaces the selection with the anchor…target range, so moving
    /// back toward the anchor shrinks it (Finder/Photo Mechanic).
    private func extendedSelection(to targetIndex: Int, from currentIndex: Int) -> Set<URL> {
        let anchorIndex = shiftSelectionAnchorURL.flatMap { urlToVisibleIndex[$0] } ?? currentIndex
        let range = min(anchorIndex, targetIndex)...max(anchorIndex, targetIndex)
        return Set(visibleImages[range].lazy.map(\.url))
    }

    /// Apply a precomputed selection to @Observable state. Non-extending selections move the
    /// Shift anchor to `active`; extending ones keep it fixed.
    func applySelection(ids: Set<URL>, active: URL?, extending: Bool = false) {
        selectionAnchorURL = extending ? shiftSelectionAnchorURL : active
        selectedImageIDs = ids
        lastClickedImageURL = active
    }

    // MARK: - Selection Navigation (convenience, used by menu notification handlers)

    func selectNext(extending: Bool = false) {
        guard let sel = computeNextSelection(extending: extending) else { return }
        applySelection(ids: sel.ids, active: sel.active, extending: extending)
    }

    func selectPrevious(extending: Bool = false) {
        guard let sel = computePreviousSelection(extending: extending) else { return }
        applySelection(ids: sel.ids, active: sel.active, extending: extending)
    }

    /// Navigate down one row in a grid layout
    func selectDown(columns: Int, extending: Bool = false) {
        guard let sel = computeDownSelection(columns: columns, extending: extending) else { return }
        applySelection(ids: sel.ids, active: sel.active, extending: extending)
    }

    /// Navigate up one row in a grid layout
    func selectUp(columns: Int, extending: Bool = false) {
        guard let sel = computeUpSelection(columns: columns, extending: extending) else { return }
        applySelection(ids: sel.ids, active: sel.active, extending: extending)
    }

    /// Select all images in the current folder
    func selectAll() {
        guard let sel = computeSelectAll() else { return }
        applySelection(ids: sel.ids, active: sel.active)
    }

    enum FullScreenStepOutcome: Equatable {
        case moved
        case atFirst
        case atLast
    }

    /// Full-screen navigation. Opened on a multi-selection, it steps through the selected
    /// photos only (in grid order) and keeps the set for when the viewer closes, like Photo
    /// Mechanic; full-screen ratings already touch only the shown photo. A single selection
    /// steps through every visible photo. Stops at either end instead of wrapping.
    @discardableResult
    func stepFullScreen(by step: Int) -> FullScreenStepOutcome {
        if navigateFullScreenFaceSequence(step: step) { return .moved }
        let boundary: FullScreenStepOutcome = step < 0 ? .atFirst : .atLast
        let current = lastClickedImageURL ?? selectedImageIDs.first
        if selectedImageIDs.count > 1 {
            let selected = selectedImageIDs
            let ordered: [URL] = visibleImages.compactMap { selected.contains($0.url) ? $0.url : nil }
            guard let current, let index = ordered.firstIndex(of: current) else {
                guard let first = ordered.first else { return boundary }
                lastClickedImageURL = first
                return .moved
            }
            let target = index + step
            guard ordered.indices.contains(target) else { return boundary }
            lastClickedImageURL = ordered[target]
            return .moved
        }
        guard let current, let index = urlToVisibleIndex[current] else {
            guard let first = visibleImages.first?.url else { return boundary }
            applySelection(ids: [first], active: first)
            return .moved
        }
        let target = index + step
        guard visibleImages.indices.contains(target) else { return boundary }
        let url = visibleImages[target].url
        applySelection(ids: [url], active: url)
        return .moved
    }

    // MARK: - Rating & Labels

    func setRating(_ rating: StarRating, imagesToMutate: [ImageFile]? = nil) {
        applyBrowserFieldMutation(mutationForImage: { _ in .rating(rating == .none ? nil : rating.rawValue) }, field: "rating",
            imagesToMutate: imagesToMutate,
            updateImage: { $0.starRating = rating },
            affectsSortKey: sortOrder == .rating, affectsFilterKey: minimumStarRating != .none)
    }

    func setLabel(_ label: ColorLabel, imagesToMutate: [ImageFile]? = nil) {
        applyBrowserFieldMutation(mutationForImage: { _ in .label(label.xmpLabelValue) }, field: "label",
            imagesToMutate: imagesToMutate,
            updateImage: { $0.colorLabel = label },
            affectsSortKey: sortOrder == .label, affectsFilterKey: !selectedColorLabels.isEmpty)
    }

    /// Full screen shows one photo, so (like Photo Mechanic) rating it touches only that
    /// photo even when a multi-selection is kept behind the viewer.
    func setRatingOnFullScreenImage(_ rating: StarRating) {
        guard let image = fullScreenImage else { return }
        setRating(rating, imagesToMutate: [image])
    }

    func setLabelOnFullScreenImage(_ label: ColorLabel) {
        guard let image = fullScreenImage else { return }
        setLabel(label, imagesToMutate: [image])
    }

    /// Before a selection command without its own full-screen handling (templates, Paste
    /// IPTC, export, rename…), narrow a kept multi-selection to the photo on screen: users
    /// expect full-screen actions to affect what they see. No-op outside full screen.
    func collapseSelectionToFullScreenImage() {
        guard isFullScreen, selectedImageIDs.count > 1, let url = fullScreenImage?.url else { return }
        applySelection(ids: [url], active: url)
    }

    /// Accepted field intents run in order; a later action never cancels an earlier one.
    /// Each photo captures its own expected and requested value before optimistic updates.
    private func applyBrowserFieldMutation(mutationForImage: (ImageFile) -> MetadataPhysicalFieldMutation, field: String,
        imagesToMutate: [ImageFile]? = nil,
        updateImage: (inout ImageFile) -> Void, affectsSortKey: Bool, affectsFilterKey: Bool) {
        let capturedImages = imagesToMutate ?? selectedImages
        guard !capturedImages.isEmpty else { return }
        let folder = currentFolderURL
        let displayID = fieldMutationDisplayID
        let requests = capturedImages.map { image in
            MetadataFieldMutationWriteRequest(imageURL: image.url,
                folderURL: folder ?? image.url.deletingLastPathComponent(),
                requestedMode: fieldMutationModeResolver(image.hasC2PA, SupportedImageFormats.isRaw(url: image.url)),
                mutation: mutationForImage(image))
        }
        updateMetadataFieldPresentation(urls: capturedImages.map(\.url), updateImage: updateImage,
            affectsSortKey: affectsSortKey, affectsFilterKey: affectsFilterKey)
        guard let folder else {
            switch field {
            case "rating": errorMessage = String(localized: "The current folder is unavailable; the rating could not be saved.")
            case "label": errorMessage = String(localized: "The current folder is unavailable; the label could not be saved.")
            case "orientation": errorMessage = String(localized: "The current folder is unavailable; the orientation could not be saved.")
            default: errorMessage = String(localized: "The current folder is unavailable; the change could not be saved.")
            }
            return
        }
        for (request, original) in zip(requests, capturedImages) {
            if fieldMutationRequestIDs[request.imageURL]?[field] == nil
                || fieldMutationFallbacks[request.imageURL]?[field]?.displayID != displayID {
                fieldMutationFallbacks[request.imageURL, default: [:]][field] = (displayID, original, [])
            }
            tagReadRevisions[request.imageURL] = UUID()
            fieldMutationRequestIDs[request.imageURL, default: [:]][field] = request.id
        }
        let previous = fieldMutationTask
        let writer = injectedFieldMutationWriter
        let engine = writeEngine
        let reader = metadataReadService
        fieldMutationBatchesInFlight += 1
        pendingFieldMutationWriteCount += requests.count
        fieldMutationTask = Task {
            defer { fieldMutationBatchesInFlight -= 1 }
            await previous?.value
            let service = MetadataFieldMutationWriteService(writeEngine: engine, readEmbedded: { url in
                guard let value = try await reader.readBatchFullMetadata(urls: [url])[url] else {
                    throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: url.path])
                }
                return value
            })
            var results: [MetadataFieldMutationWriteResult] = []
            var currentResults: [MetadataFieldMutationWriteResult] = []
            for (request, original) in zip(requests, capturedImages) {
                let result = if let writer { await writer(request) } else { await service.write(request) }
                results.append(result)
                pendingFieldMutationWriteCount -= 1
                let ownsField = fieldMutationRequestIDs[request.imageURL]?[field] == request.id
                let prior = fieldMutationFallbacks[request.imageURL]?[field]
                var fallback = prior?.image ?? original
                var unresolved = prior?.displayID == displayID ? (prior?.unresolved ?? []) : []
                let isConflict = result.failure?.kind == .conflict
                let recordIsCurrent = !isConflict && !result.embeddedWriteMayHaveOccurred && result.committedButUnverifiedSidecarURL == nil
                if !recordIsCurrent {
                    unresolved.append(result)
                }
                // A conflict's installedSidecar is the earlier prepared intent, not current disk.
                // Carry uncertainty across queued successors so a later precommit failure cannot
                // manufacture a rollback over a preceding possibly committed field write.
                if prior?.displayID == displayID {
                    if recordIsCurrent, let record = result.installedSidecar {
                        applyVerifiedFieldResult(result, record: record, request: request, field: field, to: &fallback)
                    }
                    fieldMutationFallbacks[request.imageURL]?[field] = (displayID, fallback, unresolved)
                }
                if ownsField {
                    fieldMutationRequestIDs[request.imageURL]?[field] = nil
                    fieldMutationFallbacks[request.imageURL]?[field] = nil
                }
                guard ownsField, currentFolderURL == folder, fieldMutationDisplayID == displayID,
                      let index = validImageIndex(for: request.imageURL) else { continue }
                tagReadRevisions[request.imageURL] = UUID()
                currentResults.append(contentsOf: unresolved)
                if !unresolved.contains(where: { $0.requestID == result.requestID }) { currentResults.append(result) }
                let wasSuppressed = suppressImagesCascade
                suppressImagesCascade = true
                if field == "orientation" { noteAuthoritativeOrientation(for: request.imageURL) }
                let oldOrientation = images[index].exifOrientation
                let oldRating = images[index].starRating
                let oldLabel = images[index].colorLabel
                if recordIsCurrent, let record = result.installedSidecar {
                    applyVerifiedFieldResult(result, record: record, request: request, field: field, to: &images[index])
                    images[index].hasPendingMetadataChanges = record.pendingChanges || !unresolved.isEmpty || !(fieldMutationRequestIDs[request.imageURL]?.isEmpty ?? true)
                    images[index].pendingFieldNames = extractPendingFieldNames(from: record)
                    if hasActiveOrientationMutation(for: request.imageURL), !images[index].pendingFieldNames.contains("Orientation") {
                        images[index].pendingFieldNames.append("Orientation")
                    }
                } else if !result.completed && unresolved.isEmpty && !result.didWriteEmbedded && !result.didWriteXMP {
                    if field == "rating" { images[index].starRating = fallback.starRating }
                    else if field == "label" { images[index].colorLabel = fallback.colorLabel }
                    else if field == "orientation" {
                        images[index].exifOrientation = fallback.exifOrientation
                        images[index].pendingFieldNames.removeAll { $0 == "Orientation" }
                        if fallback.pendingFieldNames.contains("Orientation") { images[index].pendingFieldNames.append("Orientation") }
                        images[index].hasPendingMetadataChanges = fallback.hasPendingMetadataChanges || !images[index].pendingFieldNames.isEmpty
                    }
                } else if !result.completed {
                    // An uncertain physical/JSON commit cannot be represented as a rollback.
                    images[index].hasPendingMetadataChanges = true
                }
                if images[index].exifOrientation != oldOrientation {
                    let cameraRaw = images[index].cameraRawSettings
                    applySidecarCropState(to: &images[index], cameraRaw: cameraRaw)
                    thumbnailService.invalidateThumbnail(for: request.imageURL)
                    fullScreenImageCache.invalidateImage(for: request.imageURL)
                }
                suppressImagesCascade = wasSuppressed
                publishMetadataFieldCompletion(for: request.imageURL,
                    sortKeyChanged: (sortOrder == .rating && oldRating != images[index].starRating)
                        || (sortOrder == .label && oldLabel != images[index].colorLabel))
                if oldOrientation != images[index].exifOrientation,
                   selectedImageIDs == [request.imageURL] {
                    preCacheSelectedRetinaImage()
                }
            }
            guard currentFolderURL == folder, fieldMutationDisplayID == displayID else { return }
            fieldMutationResults = currentResults.isEmpty ? results : currentResults
            if let failure = MetadataFieldMutationFeedback.failureSummary(currentResults) { errorMessage = failure }
        }
    }

    /// Most completions only replace badges/metadata on one row. Keep the existing order and
    /// update URL-indexed snapshots directly instead of sorting/filtering the whole folder for
    /// every photo in a batch. Reconcile the full list only when order or membership changes.
    private func publishMetadataFieldCompletion(for url: URL, sortKeyChanged: Bool) {
        guard let imageIndex = validImageIndex(for: url) else { return }
        if sortKeyChanged {
            rebuildSortedCache()
            return
        }
        let image = images[imageIndex]
        if let index = urlToSortedIndex[url] { sortedImages[index] = image }
        let wasVisible = urlToVisibleIndex[url] != nil
        let isVisible = imagePassesFilter(image, context: makeImageFilterContext())
        if wasVisible != isVisible {
            rebuildVisibleCache()
            return
        }
        if let index = urlToVisibleIndex[url] { visibleImages[index] = image }
        if let index = urlToSelectedIndex[url] { selectedImagesCache[index] = image }
    }

    /// Develop edits, pastes and their rollbacks change render settings and badges on existing
    /// rows — never the URL inventory or a sort key (name, type, date, rating, label). Mutate
    /// the rows in place and publish only those, instead of letting each `images[i].x = …`
    /// re-sort and re-filter the whole folder (a 1,000-photo paste into a large folder did
    /// that thousands of times).
    func updateImagesInPlace(_ urls: some Sequence<URL>, _ mutate: (inout ImageFile) -> Void) {
        // A metadata load can hold the cascade suppressed across awaits; restore its state.
        let wasSuppressed = suppressImagesCascade
        suppressImagesCascade = true
        var changedURLs: [URL] = []
        for url in urls {
            guard let index = validImageIndex(for: url) else { continue }
            let before = images[index]
            mutate(&images[index])
            if images[index] != before { changedURLs.append(url) }
        }
        suppressImagesCascade = wasSuppressed
        guard !wasSuppressed, !changedURLs.isEmpty else { return }
        publishMetadataBatch(for: changedURLs, sortKeyChanged: false)
    }

    func captureTagReadRevisions(for urls: [URL]) -> [URL: UUID] {
        var revisions: [URL: UUID] = [:]
        for url in urls { revisions[url] = tagReadRevisions[url] }
        return revisions
    }

    /// A metadata read changes properties, not the folder inventory. Refresh only the
    /// affected sorted rows; reconcile filters once per batch. Sorting by filename/type/date
    /// stays untouched, and rating/label order is rebuilt only when its values change.
    func publishMetadataBatch(for urls: [URL], sortKeyChanged: Bool) {
        if sortKeyChanged {
            rebuildSortedCache()
            return
        }
        // Mutate local copies and assign once so `@Observable` fires a single notification
        // per batch instead of one per photo (and avoids N repeated CoW copies when
        // `CollectionViewGridController.lastImages` retains the previous buffer).
        var updatedSorted = sortedImages
        var sortedMutated = false
        var updatedVisible = visibleImages
        var visibleMutated = false
        var updatedSelected = selectedImagesCache
        var selectedMutated = false
        var selectedRenderChanged = false
        for url in urls {
            guard let imageIndex = validImageIndex(for: url) else { continue }
            let image = images[imageIndex]
            if let index = urlToSortedIndex[url], index < updatedSorted.count {
                updatedSorted[index] = image
                sortedMutated = true
            }
            if !isFilteringActive {
                if let index = urlToVisibleIndex[url], index < updatedVisible.count {
                    updatedVisible[index] = image
                    visibleMutated = true
                }
                if let index = urlToSelectedIndex[url], index < updatedSelected.count {
                    let previous = updatedSelected[index]
                    selectedRenderChanged = selectedRenderChanged
                        || previous.exifOrientation != image.exifOrientation
                        || previous.cameraRawSettings != image.cameraRawSettings
                        || previous.cropRegion != image.cropRegion
                        || previous.isNativeHDR != image.isNativeHDR
                    updatedSelected[index] = image
                    selectedMutated = true
                }
            }
        }
        if sortedMutated { sortedImages = updatedSorted }
        if visibleMutated { visibleImages = updatedVisible }
        if selectedMutated { selectedImagesCache = updatedSelected }
        // Metadata-dependent membership can change. Without filters the URL inventory is
        // unchanged, so there is no need to walk the folder or restart selected-image warming.
        if isFilteringActive { rebuildVisibleCache() }
        else if selectedRenderChanged { preCacheSelectedRetinaImage() }
    }

    private func applyVerifiedFieldResult(_ result: MetadataFieldMutationWriteResult, record: MetadataSidecar,
        request: MetadataFieldMutationWriteRequest, field: String, to image: inout ImageFile) {
        if field == "rating" { image.starRating = StarRating(rawValue: record.metadata.rating ?? 0) ?? .none }
        else if field == "label" { image.colorLabel = ColorLabel.fromMetadataLabel(record.metadata.label) }
        else if field == "orientation" {
            image.pendingFieldNames.removeAll { $0 == "Orientation" }
            if let draft = record.orientationDraft {
                image.exifOrientation = draft.targetOrientation
                image.pendingFieldNames.append("Orientation")
            } else if result.completed, case .orientation(_, let target) = request.mutation { image.exifOrientation = target }
            image.hasPendingMetadataChanges = record.pendingChanges
        }
    }

    /// Waits until every queued rating/label/rotation write has finished, including writes
    /// queued while waiting (quit registers this per pane via `BrowserFieldMutationTermination`).
    func waitForPendingFieldMutationWrites() async {
        while let task = fieldMutationTask {
            await task.value
            if fieldMutationTask == task { return }
        }
    }

    func waitForFolderLoad() async { await loadFolderTask?.value }

    /// Move all images currently labeled `.trash` to a sibling `.Rejected/`
    /// subfolder, along with their JSON and XMP sidecars. The blocking bundle moves cross the
    /// browser's serialized filesystem actor before the current folder is reloaded.
    func moveRejectedToFolder() {
        guard prepareMetadataReviewBeforeMutation({ self.moveRejectedToFolder() }) else { return }
        guard let folderURL = currentFolderURL else { return }
        let rejectedURLs = visibleImages.filter { $0.colorLabel == .trash }.map(\.url)
        guard !rejectedURLs.isEmpty else {
            fileOperationNotice = FileOperationNotice(message: String(localized: "No visible photos are labeled Rejected."))
            return
        }

        // Serialize file operations: a new one waits for the running one instead of
        // cancelling it, so a slow move is never silently aborted by a later delete.
        let previousMutation = imageMutationTask
        imageMutationTask = Task {
            await previousMutation?.value
            let result = await fileSystemService.moveRejectedItems(rejectedURLs, in: folderURL)
            let folderName = RejectMoveService.rejectedFolderName

            // Report the outcome even if the user has since opened another folder.
            if !result.failedFiles.isEmpty {
                let shown = result.failedFiles.prefix(20).map { "\($0.0.lastPathComponent): \($0.1)" }
                let remainder = result.failedFiles.count - shown.count
                let failedCount = result.failedFiles.count
                let header = failedCount == 1
                    ? String(localized: "Failed to move 1 rejected file to \(folderName)/.")
                    : String(localized: "Failed to move \(failedCount) rejected files to \(folderName)/.")
                errorMessage = ([header]
                    + shown + (remainder > 0 ? [String(localized: "…and \(remainder) more.")] : []))
                    .joined(separator: "\n")
            }
            if !result.movedFiles.isEmpty {
                // Like rename and Move to Folder: the moved photos' faces leave this folder's
                // face data (a later rename into a freed name must not inherit them), and the
                // import ledger follows them into .Rejected so the card is not re-imported.
                let movedSources = await Self.finishRejectedMove(sources: rejectedURLs, movedFiles: result.movedFiles)
                if !movedSources.isEmpty { onImagesDeleted?(movedSources) }
                let count = result.movedFiles.count
                fileOperationNotice = FileOperationNotice(
                    message: count == 1
                        ? String(localized: "Moved 1 rejected photo to \(folderName)")
                        : String(localized: "Moved \(count) rejected photos to \(folderName)"),
                    revealURL: result.rejectedFolder
                )
            }

            // The user can navigate while a slow volume is moving bundles. Never let completion
            // from the old folder navigate the browser back or overwrite the new folder's state.
            guard currentFolderURL == folderURL else { return }

            // A pre-cancelled operation made no filesystem change and needs no reload. Any moved
            // or failed bundle preserves the previous behavior of reconciling from disk.
            guard !result.movedFiles.isEmpty || !result.failedFiles.isEmpty else { return }
            loadFolder(url: folderURL, revealInSidebar: false)
        }
    }

    /// Off-main follow-up of Move Rejected. The sources no longer present are the moved ones
    /// (each bundle commits or rolls back whole). The move reports destinations in source order,
    /// so when the counts agree and every destination keeps its source's stem (a uniquified
    /// name only adds a suffix) they are paired and the import ledger follows them.
    @concurrent
    nonisolated static func finishRejectedMove(sources: [URL], movedFiles: [URL]) async -> Set<URL> {
        let gone = sources.filter { !FileManager.default.fileExists(atPath: $0.path) }
        let pairs = zip(gone, movedFiles).map { (from: $0, to: $1) }
        if gone.count == movedFiles.count, pairs.allSatisfy({
            $0.to.deletingPathExtension().lastPathComponent
                .hasPrefix($0.from.deletingPathExtension().lastPathComponent)
        }) {
            ImportLedger.recordRelocations(pairs)
        }
        return Set(gone)
    }

    func rotateClockwise() { rotate(selectedImages, clockwise: true) }

    func rotateCounterclockwise() { rotate(selectedImages, clockwise: false) }

    /// Full screen shows one photo, so (like rating) rotating touches only that photo even
    /// when a multi-selection is kept behind the viewer.
    func rotateFullScreenImage(clockwise: Bool) {
        guard let image = fullScreenImage else { return }
        rotate([image], clockwise: clockwise)
    }

    private func rotate(_ captured: [ImageFile], clockwise: Bool) {
        guard !captured.isEmpty else { return }
        // A user rotation decides these rows' orientation (and may create an .xmp the eager
        // pass's scan-time facts don't know about).
        for image in captured { noteAuthoritativeOrientation(for: image.url) }
        let targets = Dictionary(uniqueKeysWithValues: captured.map { image in
            (image.url, clockwise ? ImageFile.orientationAfterClockwiseRotation(image.exifOrientation)
                : ImageFile.orientationAfterCounterclockwiseRotation(image.exifOrientation))
        })
        applyBrowserFieldMutation(mutationForImage: { image in
            .orientation(expected: image.exifOrientation, new: targets[image.url] ?? image.exifOrientation)
        }, field: "orientation", imagesToMutate: captured, updateImage: { image in
            image.exifOrientation = targets[image.url] ?? image.exifOrientation
            image.hasPendingMetadataChanges = true
            if !image.pendingFieldNames.contains("Orientation") { image.pendingFieldNames.append("Orientation") }
            let cameraRaw = image.cameraRawSettings
            self.applySidecarCropState(to: &image, cameraRaw: cameraRaw)
        }, affectsSortKey: false, affectsFilterKey: false)
        for image in captured {
            thumbnailService.rotateThumbnailInCache(for: image.url, clockwise: clockwise,
                editedHasDisplayFrameArtwork: image.cameraRawSettings?.watermarkLayers?.isEmpty == false)
            fullScreenImageCache.invalidateImage(for: image.url)
        }
    }

    var hasPendingOrientationInSelection: Bool {
        selectedImages.contains { $0.pendingFieldNames.contains("Orientation") }
    }

    /// Apply the already displayed rotation using the current metadata write mode, without
    /// introducing another turn. The service validates the saved draft before acknowledging it.
    func applyPendingOrientationToSelection() {
        let pending = selectedImages.filter { $0.pendingFieldNames.contains("Orientation") }
        guard !pending.isEmpty else { return }
        applyBrowserFieldMutation(mutationForImage: { image in
            .orientation(expected: image.exifOrientation, new: image.exifOrientation)
        }, field: "orientation", imagesToMutate: pending,
            updateImage: { _ in }, affectsSortKey: false, affectsFilterKey: false)
    }

    private func updateMetadataFieldPresentation(urls targetURLs: [URL], updateImage: (inout ImageFile) -> Void,
        affectsSortKey: Bool, affectsFilterKey: Bool) {
        // The user's own rating/label change: a photo it filters out hands the selection on.
        requestRevealActive()
        let previousNeighborMove = movesSelectionToNeighborOnRebuild
        movesSelectionToNeighborOnRebuild = true
        defer { movesSelectionToNeighborOnRebuild = previousNeighborMove }
        // Phase 1: In-place mutation — skip the didSet cascade since URLs don't change
        let wasSuppressed = suppressImagesCascade
        suppressImagesCascade = true
        defer { suppressImagesCascade = wasSuppressed }
        for url in targetURLs {
            guard let index = validImageIndex(for: url) else { continue }
            updateImage(&images[index])
        }

        // Phase 2: Propagate changes to sorted/visible caches
        if affectsSortKey {
            rebuildSortedCache()
        } else {
            var updatedSorted = sortedImages
            var sortedMutated = false
            for url in targetURLs {
                guard let imageIdx = validImageIndex(for: url),
                      let sortedIdx = urlToSortedIndex[url],
                      sortedIdx < updatedSorted.count else { continue }
                updatedSorted[sortedIdx] = images[imageIdx]
                sortedMutated = true
            }
            if sortedMutated { sortedImages = updatedSorted }

            if affectsFilterKey || isFilteringActive {
                let filterContext = makeImageFilterContext()
                var updatedVisible = visibleImages
                var visibleMutated = false
                var needsFullRebuild = false
                for url in targetURLs {
                    guard let imageIdx = validImageIndex(for: url) else { continue }
                    let updatedImage = images[imageIdx]
                    let passes = imagePassesFilter(updatedImage, context: filterContext)
                    if let visibleIdx = urlToVisibleIndex[url], visibleIdx < updatedVisible.count {
                        if passes {
                            updatedVisible[visibleIdx] = updatedImage
                            visibleMutated = true
                        } else {
                            needsFullRebuild = true
                            break
                        }
                    } else if passes {
                        needsFullRebuild = true
                        break
                    }
                }
                if needsFullRebuild {
                    rebuildVisibleCache()
                } else {
                    if visibleMutated { visibleImages = updatedVisible }
                    rebuildSelectedCache()
                }
            } else {
                var updatedVisible = visibleImages
                var visibleMutated = false
                for url in targetURLs {
                    guard let imageIdx = validImageIndex(for: url),
                          let visibleIdx = urlToVisibleIndex[url],
                          visibleIdx < updatedVisible.count else { continue }
                    updatedVisible[visibleIdx] = images[imageIdx]
                    visibleMutated = true
                }
                if visibleMutated { visibleImages = updatedVisible }
                rebuildSelectedCache()
            }
        }

    }

    private func applyPendingSidecarOverrides(for url: URL, index: Int, cachedSidecar: MetadataSidecar? = nil) {
        applyPendingSidecarOverrides(to: &images, for: url, index: index, cachedSidecar: cachedSidecar)
    }

    /// `cacheIsAuthoritative` means `cachedSidecar` came from a read that covered this
    /// photo, so nil means "no sidecar" and the synchronous per-file fallback is skipped.
    /// Exception: a row that already shows pending state while the read reported no sidecar
    /// disagrees with it (the draft may have landed after the read's listing), so that rare
    /// row is re-read from disk rather than silently losing its draft.
    private func applyPendingSidecarOverrides(
        to array: inout [ImageFile],
        for url: URL,
        index: Int,
        cachedSidecar: MetadataSidecar? = nil,
        cacheIsAuthoritative: Bool = false
    ) {
        let rowShowsPendingState = array[index].hasPendingMetadataChanges || !array[index].pendingFieldNames.isEmpty
        let sidecar: MetadataSidecar
        if let cached = cachedSidecar {
            sidecar = cached
        } else if !cacheIsAuthoritative || rowShowsPendingState,
                  let folderURL = currentFolderURL,
                  let loaded = sidecarService.loadSidecar(for: url, in: folderURL) {
            sidecar = loaded
        } else {
            return
        }
        guard sidecar.pendingChanges else { return }
        applySidecarCropAndDevelopState(to: &array[index], sidecar: sidecar)

        if let snapshot = sidecar.imageMetadataSnapshot {
            if sidecar.metadata.rating != snapshot.rating {
                let ratingValue = sidecar.metadata.rating ?? 0
                array[index].starRating = StarRating(rawValue: ratingValue) ?? .none
            }
            if sidecar.metadata.label != snapshot.label {
                array[index].colorLabel = ColorLabel.fromMetadataLabel(sidecar.metadata.label)
            }
            if sidecar.metadata.personShown != snapshot.personShown {
                array[index].personShown = sidecar.metadata.personShown
            }
            if sidecar.metadata.keywords != snapshot.keywords {
                array[index].keywords = sidecar.metadata.keywords
            }
            // cameraRaw is sourced from XMP only, not from JSON sidecar
        } else {
            if let ratingValue = sidecar.metadata.rating {
                array[index].starRating = StarRating(rawValue: ratingValue) ?? .none
            }
            array[index].colorLabel = ColorLabel.fromMetadataLabel(sidecar.metadata.label)
            if !sidecar.metadata.personShown.isEmpty {
                array[index].personShown = sidecar.metadata.personShown
            }
            if !sidecar.metadata.keywords.isEmpty {
                array[index].keywords = sidecar.metadata.keywords
            }
        }
    }

    /// Apply cameraRaw and crop state from XMP during initial folder load.
    /// Camera raw is no longer stored in JSON sidecars — this is now a no-op
    /// until metadata is read (which populates cameraRaw from XMP).
    private func hasActiveOrientationMutation(for url: URL) -> Bool {
        fieldMutationRequestIDs[url]?["orientation"] != nil
            && fieldMutationFallbacks[url]?["orientation"]?.displayID == fieldMutationDisplayID
    }

    private func applySidecarCropAndDevelopState(to imageFile: inout ImageFile, sidecar: MetadataSidecar) {
        // Camera Raw is still sourced from physical metadata. Only the typed orientation
        // intent overrides the physical display baseline while the rotation remains pending.
        guard let draft = sidecar.orientationDraft, !hasActiveOrientationMutation(for: imageFile.url) else { return }
        noteAuthoritativeOrientation(for: imageFile.url)
        let previous = imageFile.exifOrientation
        imageFile.exifOrientation = draft.targetOrientation
        imageFile.hasPendingMetadataChanges = true
        if !imageFile.pendingFieldNames.contains("Orientation") { imageFile.pendingFieldNames.append("Orientation") }
        let cameraRaw = imageFile.cameraRawSettings
        applySidecarCropState(to: &imageFile, cameraRaw: cameraRaw)
        if previous != imageFile.exifOrientation {
            thumbnailService.invalidateThumbnail(for: imageFile.url)
            fullScreenImageCache.invalidateImage(for: imageFile.url)
        }
    }

    private func applySidecarCropState(to imageFile: inout ImageFile, cameraRaw: CameraRawSettings?) {
        if let cameraRaw, let crop = cameraRaw.crop, crop.isEffectiveCrop {
            imageFile.hasCropEdits = true
            imageFile.hasDevelopEdits = true
            let displayCrop = crop.transformedForDisplay(orientation: imageFile.exifOrientation)
            let top = displayCrop.top ?? 0
            let left = displayCrop.left ?? 0
            let bottom = displayCrop.bottom ?? 1
            let right = displayCrop.right ?? 1
            let angle = displayCrop.angle ?? 0
            let region = ThumbnailCropRegion(top: top, left: left, bottom: bottom, right: right, angle: angle).clamped
            imageFile.cropRegion = (region.right > region.left && region.bottom > region.top) ? region : nil
        } else {
            imageFile.hasCropEdits = false
            imageFile.cropRegion = nil
            if let cameraRaw, cameraRaw.hasEffectiveEdits {
                imageFile.hasDevelopEdits = true
            }
        }
    }

    // MARK: - Favorite Folders

    var hasLoadedFavorites: Bool { favoritesDidLoad }

    /// Transfers sidebar folder-tree state when the primary browser tab is closed and another
    /// pane takes over as `panes[0]`, keeping favorites, cached subfolders, tree expansion, and
    /// any pending sidebar folder alerts intact.
    func adoptSidebarState(from previousPrimary: BrowserViewModel) {
        favoriteFolders = previousPrimary.favoriteFolders
        favoritesDidLoad = previousPrimary.favoritesDidLoad
        for (url, children) in previousPrimary.subfoldersByOpenFolder where subfoldersByOpenFolder[url] == nil {
            subfoldersByOpenFolder[url] = children
        }
        expandedFavoriteFolders = previousPrimary.expandedFavoriteFolders
        expandedLocationFolders = previousPrimary.expandedLocationFolders
        sidebarRevealRequest = previousPrimary.sidebarRevealRequest
        showTrashSubfolderConfirmation = previousPrimary.showTrashSubfolderConfirmation
        pendingTrashSubfolderURL = previousPrimary.pendingTrashSubfolderURL
        showRenameSubfolderAlert = previousPrimary.showRenameSubfolderAlert
        pendingRenameSubfolderURL = previousPrimary.pendingRenameSubfolderURL
        renameSubfolderNewName = previousPrimary.renameSubfolderNewName
        showNewSubfolderAlert = previousPrimary.showNewSubfolderAlert
        pendingNewSubfolderParentURL = previousPrimary.pendingNewSubfolderParentURL
        newSubfolderName = previousPrimary.newSubfolderName
        if !favoritesDidLoad {
            Task { [weak self] in
                await self?.loadFavorites()
            }
        }
    }

    func loadFavorites() async {
        if favoritesDidLoad { return }
        if let favoriteLoadTask {
            await favoriteLoadTask.value
            return
        }
        guard let data = favoritesDefaults.data(forKey: favoritesKey),
              let decoded = try? JSONDecoder().decode([FavoriteFolder].self, from: data) else {
            favoritesDidLoad = true
            return
        }

        let requestID = UUID()
        favoriteLoadRequestID = requestID
        let service = favoriteBookmarkService
        let task = Task { @MainActor [weak self] in
            let result = await service.resolve(decoded, requestID: requestID)
            guard let self, self.favoriteLoadRequestID == requestID else { return }
            self.favoriteLoadTask = nil
            guard case .loaded(let snapshot) = result,
                  snapshot.requestID == requestID else { return }
            self.favoriteFolders = snapshot.folders
            self.favoritesDidLoad = true
            if snapshot.folders != decoded {
                self.saveFavorites()
            }
        }
        favoriteLoadTask = task
        await task.value
    }

    private func saveFavorites() {
        if let data = try? JSONEncoder().encode(favoriteFolders) {
            favoritesDefaults.set(data, forKey: favoritesKey)
        }
    }

    func loadFavoriteTopLevelSubfolders() {
        enqueueSubfolderLoads(favoriteFolders.map(\.url), prefetchChildren: true)
    }

    private struct SubfolderLoadRequest {
        let id: UUID
        let url: URL
        let prefetchChildren: Bool
        let prioritizeChildren: Bool
    }

    @ObservationIgnored private let subfolderLoader: @Sendable (URL) async throws -> [URL]
    @ObservationIgnored private var pendingSubfolderLoads: [URL: UUID] = [:]
    @ObservationIgnored private var subfolderLoadQueue: [SubfolderLoadRequest] = []
    @ObservationIgnored private var subfolderLoadQueueIndex = 0
    @ObservationIgnored private var subfolderLoadTask: Task<Void, Never>?
    @ObservationIgnored private var subfolderLoadTaskID: UUID?

    /// Resolves `url` to an existing key in `subfoldersByOpenFolder` / sidebar roots when one
    /// represents the same directory with or without a trailing slash (e.g. Open Panel vs
    /// `FileManager.contentsOfDirectory`), avoiding silent cache misses in `FolderTreeRow`.
    private func matchingCachedSubfolderKey(for url: URL) -> URL {
        if subfoldersByOpenFolder[url] != nil { return url }
        let standardized = url.standardizedFileURL
        if subfoldersByOpenFolder[standardized] != nil { return standardized }
        let targetPath = standardized.path
        if let favorite = favoriteFolders.first(where: { $0.url.standardizedFileURL.path == targetPath }) {
            return favorite.url
        }
        if let existing = subfoldersByOpenFolder.keys.first(where: { $0.standardizedFileURL.path == targetPath }) {
            return existing
        }
        return url
    }

    /// Reads cached direct subfolders for `url`, tolerating trailing-slash differences between
    /// Open Panel URLs, `FileManager.contentsOfDirectory`, and sidebar roots.
    func cachedSubfolders(for url: URL) -> [URL]? {
        if let direct = subfoldersByOpenFolder[url] { return direct }
        let targetPath = url.standardizedFileURL.path
        if let existingKey = subfoldersByOpenFolder.keys.first(where: { $0.standardizedFileURL.path == targetPath }) {
            return subfoldersByOpenFolder[existingKey]
        }
        return nil
    }

    /// Writes cached direct subfolders under a single canonical key, pruning any duplicate
    /// trailing-slash alias keys so sidebar rows can never desynchronize.
    private func setCachedSubfolders(_ children: [URL], for url: URL) {
        let key = matchingCachedSubfolderKey(for: url)
        let targetPath = key.standardizedFileURL.path
        let duplicateKeys = subfoldersByOpenFolder.keys.filter {
            $0 != key && $0.standardizedFileURL.path == targetPath
        }
        for duplicate in duplicateKeys {
            subfoldersByOpenFolder.removeValue(forKey: duplicate)
        }
        subfoldersByOpenFolder[key] = children
    }

    /// Propagates subfolders discovered by another browser tab into the sidebar-owning pane.
    func noteDiscoveredSubfolders(_ discovered: [URL], for folderURL: URL) {
        let key = matchingCachedSubfolderKey(for: folderURL)
        if cachedSubfolders(for: key) != discovered {
            setCachedSubfolders(discovered, for: key)
            prefetchGrandchildren(of: key, prioritize: true)
        }
    }

    /// Only one speculative sidebar scan is admitted at a time. A wide directory must not
    /// enqueue hundreds of actor jobs ahead of the next image-folder scan. All sidebar trees
    /// share pending identities so overlapping favorites and repeated expansion reuse work.
    private func enqueueSubfolderLoads(
        _ urls: [URL],
        prefetchChildren: Bool,
        prioritize: Bool = false,
        prioritizeChildren: Bool = false
    ) {
        // User expansion overtakes speculative siblings, including an already queued request.
        // Insert in reverse when prioritizing multiple URLs so they stay in their visual order.
        if prioritize {
            for url in urls.reversed() {
                if let index = subfolderLoadQueue.indices.dropFirst(subfolderLoadQueueIndex).first(where: {
                    subfolderLoadQueue[$0].url == url && pendingSubfolderLoads[url] == subfolderLoadQueue[$0].id
                }) {
                    let request = subfolderLoadQueue.remove(at: index)
                    subfolderLoadQueue.insert(
                        SubfolderLoadRequest(
                            id: request.id,
                            url: url,
                            prefetchChildren: request.prefetchChildren || prefetchChildren,
                            prioritizeChildren: request.prioritizeChildren || prioritizeChildren
                        ),
                        at: subfolderLoadQueueIndex
                    )
                }
            }
        }
        let orderedURLs = prioritize ? Array(urls.reversed()) : urls
        for url in orderedURLs
        where cachedSubfolders(for: url) == nil
            && !pendingSubfolderLoads.keys.contains(where: { $0.standardizedFileURL.path == url.standardizedFileURL.path }) {
            let request = SubfolderLoadRequest(
                id: UUID(),
                url: url,
                prefetchChildren: prefetchChildren,
                prioritizeChildren: prioritizeChildren
            )
            pendingSubfolderLoads[url] = request.id
            if prioritize {
                subfolderLoadQueue.insert(request, at: subfolderLoadQueueIndex)
            } else {
                subfolderLoadQueue.append(request)
            }
        }
        guard subfolderLoadTask == nil, subfolderLoadQueueIndex < subfolderLoadQueue.count else { return }
        let loadTaskID = UUID()
        subfolderLoadTaskID = loadTaskID
        subfolderLoadTask = Task { [weak self] in
            var activeRequest: SubfolderLoadRequest?
            while let self, !Task.isCancelled, self.subfolderLoadQueueIndex < self.subfolderLoadQueue.count {
                let request = self.subfolderLoadQueue[self.subfolderLoadQueueIndex]
                self.subfolderLoadQueueIndex += 1
                guard self.pendingSubfolderLoads[request.url] == request.id else { continue }
                activeRequest = request
                let discovered = try? await self.subfolderLoader(request.url)
                activeRequest = nil
                guard !Task.isCancelled else {
                    if self.pendingSubfolderLoads[request.url] == request.id {
                        self.pendingSubfolderLoads.removeValue(forKey: request.url)
                    }
                    break
                }
                guard self.pendingSubfolderLoads[request.url] == request.id else { continue }
                self.pendingSubfolderLoads.removeValue(forKey: request.url)
                // Failed reads remain retryable; they cannot turn an inaccessible folder into
                // a cached empty folder. An invalidated/removed tree cannot republish old work.
                if let discovered, self.cachedSubfolders(for: request.url) == nil {
                    self.setCachedSubfolders(discovered, for: request.url)
                }
                if request.prefetchChildren
                    || self.isExpanded(request.url, in: .locations)
                    || self.expandedFavoriteFolders.contains(where: {
                        $0.url.standardizedFileURL.path == request.url.standardizedFileURL.path
                    }) {
                    self.prefetchGrandchildren(of: request.url, prioritize: request.prioritizeChildren)
                }
            }
            guard let self, self.subfolderLoadTaskID == loadTaskID else { return }
            if let activeRequest, self.pendingSubfolderLoads[activeRequest.url] == activeRequest.id {
                self.pendingSubfolderLoads.removeValue(forKey: activeRequest.url)
            }
            for remaining in self.subfolderLoadQueue.dropFirst(self.subfolderLoadQueueIndex) {
                if self.pendingSubfolderLoads[remaining.url] == remaining.id {
                    self.pendingSubfolderLoads.removeValue(forKey: remaining.url)
                }
            }
            self.subfolderLoadQueue.removeAll(keepingCapacity: true)
            self.subfolderLoadQueueIndex = 0
            self.subfolderLoadTask = nil
            self.subfolderLoadTaskID = nil
        }
    }

    /// Lazily loads direct subfolders without blocking MainActor. Cached expansions request
    /// only the newly visible descendants; failed scans may be retried by expanding again.
    func ensureSubfoldersLoaded(for url: URL, prioritizeChildren: Bool = false) {
        if cachedSubfolders(for: url) != nil {
            prefetchGrandchildren(of: url, prioritize: prioritizeChildren)
        } else {
            enqueueSubfolderLoads(
                [url],
                prefetchChildren: true,
                prioritize: true,
                prioritizeChildren: prioritizeChildren
            )
        }
    }

    /// Prime disclosure state for direct children only, through the shared bounded queue.
    private func prefetchGrandchildren(of parentURL: URL, prioritize: Bool = false) {
        guard let children = cachedSubfolders(for: parentURL) else { return }
        enqueueSubfolderLoads(children, prefetchChildren: false, prioritize: prioritize)
    }

    func isExpanded(_ url: URL, in tree: SidebarTree) -> Bool {
        switch tree {
        case .favorites(let rootID):
            if expandedFavoriteFolders.contains(FavoriteFolderExpansion(rootID: rootID, url: url)) {
                return true
            }
            let targetPath = url.standardizedFileURL.path
            return expandedFavoriteFolders.contains {
                $0.rootID == rootID && $0.url.standardizedFileURL.path == targetPath
            }
        case .locations:
            if expandedLocationFolders.contains(url) { return true }
            let targetPath = url.standardizedFileURL.path
            return expandedLocationFolders.contains { $0.standardizedFileURL.path == targetPath }
        }
    }

    /// Toggles expansion of a folder in the sidebar, triggering lazy load on first expand.
    func toggleFolderExpansion(_ url: URL, in tree: SidebarTree) {
        let targetPath = url.standardizedFileURL.path
        switch tree {
        case .favorites(let rootID):
            if isExpanded(url, in: tree) {
                expandedFavoriteFolders = Set(expandedFavoriteFolders.filter {
                    !($0.rootID == rootID && $0.url.standardizedFileURL.path == targetPath)
                })
            } else {
                expandedFavoriteFolders.insert(FavoriteFolderExpansion(rootID: rootID, url: url))
                ensureSubfoldersLoaded(for: url, prioritizeChildren: true)
            }
        case .locations:
            if isExpanded(url, in: .locations) {
                expandedLocationFolders = Set(expandedLocationFolders.filter {
                    $0.standardizedFileURL.path != targetPath
                })
            } else {
                expandedLocationFolders.insert(url)
                ensureSubfoldersLoaded(for: url, prioritizeChildren: true)
            }
        }
    }

    /// Expands every rendered occurrence of `url` in Favorites. A folder can be
    /// both a favorite root and a descendant of another favorite, so each
    /// occurrence is keyed by its favorite root rather than by URL alone.
    private func expandFavoriteOccurrences(of url: URL) {
        let path = url.standardizedFileURL.path
        for favorite in favoriteFolders {
            let rootPath = favorite.url.standardizedFileURL.path
            let isMatch = path == rootPath
                || (rootPath == "/" ? path.hasPrefix("/") : path.hasPrefix(rootPath + "/"))
            if isMatch {
                expandedFavoriteFolders.insert(
                    FavoriteFolderExpansion(rootID: favorite.id, url: url)
                )
            }
        }
    }

    private func expandFolderInAllSidebarTrees(_ url: URL) {
        expandFavoriteOccurrences(of: url)
        expandedLocationFolders.insert(url)
    }

    /// After an export writes files into a sub-folder, re-scan that sub-folder's
    /// parent so the sidebar tree reflects the (possibly newly created) sub-folder
    /// without a manual close/reopen, then expand the parent so it's visible.
    /// The cached child list is otherwise only built on first expand and never
    /// refreshed, so a folder created on disk by an export would stay hidden.
    func revealExportedSubfolder(_ outputFolderURL: URL) {
        let parentURL = matchingCachedSubfolderKey(for: outputFolderURL.deletingLastPathComponent())
        let loader = subfolderLoader
        Task { [weak self] in
            let discovered = (try? await loader(parentURL)) ?? []
            guard let self else { return }
            let key = self.matchingCachedSubfolderKey(for: parentURL)
            self.setCachedSubfolders(discovered, for: key)
            self.prefetchGrandchildren(of: key, prioritize: true)
            // Expand the parent so the freshly created sub-folder is on screen.
            self.expandFolderInAllSidebarTrees(key)
        }
    }

    /// Re-scans the given folders' direct subfolders off MainActor and writes the
    /// result back, the shared worker behind both the periodic and manual refresh.
    /// Selection (`currentFolderURL`) and expansion (`expandedFavoriteFolders` /
    /// `expandedLocationFolders`) are keyed independently of the child cache, so
    /// replacing a child array never disturbs what's selected or open.
    ///
    /// A failed scan returns nil (distinct from a genuinely empty folder) and is
    /// skipped, so a transient permission/IO hiccup during a background pass can't
    /// blank out a folder that's really still there. When `force` is false the
    /// cache is only reassigned if the contents actually changed, avoiding needless
    /// view churn on the 10s tick.
    @ObservationIgnored private var subfolderRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var subfolderRefreshTaskID: UUID?

    private func rescanSubfolders(_ urls: Set<URL>, force: Bool) {
        guard !urls.isEmpty else { return }
        // A slow volume can take longer than the timer interval. Avoid accumulating sweeps;
        // an explicit refresh replaces the old pass and propagates cancellation to its read.
        if subfolderRefreshTask != nil {
            guard force else { return }
            subfolderRefreshTask?.cancel()
        }
        let refreshID = UUID()
        subfolderRefreshTaskID = refreshID
        subfolderRefreshTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.subfolderRefreshTaskID == refreshID {
                    self.subfolderRefreshTask = nil
                    self.subfolderRefreshTaskID = nil
                }
            }
            for url in urls {
                guard !Task.isCancelled else { return }
                let subs = try? await self.subfolderLoader(url)
                guard !Task.isCancelled else { return }
                guard let subs else { continue }
                if force || self.cachedSubfolders(for: url) != subs {
                    self.setCachedSubfolders(subs, for: url)
                    self.prefetchGrandchildren(of: url)
                }
            }
        }
    }

    /// Periodic sweep (and app-activation check) that keeps every visible folder's child list
    /// in sync with disk, so subfolders created/renamed/removed externally show up without a
    /// manual reopen. Scans favorite and Locations roots, expanded folders, and any open tab's
    /// active folder (plus its parent) even when it previously had no subfolders.
    func refreshExpandedSubfolders(
        locations: SidebarLocations = .shared,
        activeFolders: [URL] = []
    ) {
        var toScan: Set<URL> = Set(favoriteFolders.map(\.url))
        toScan.formUnion(locations.roots.map(\.url))
        toScan.formUnion(expandedFavoriteFolders.map(\.url))
        toScan.formUnion(expandedLocationFolders)
        for folder in activeFolders {
            let key = matchingCachedSubfolderKey(for: folder)
            toScan.insert(key)
            let parentKey = matchingCachedSubfolderKey(for: folder.deletingLastPathComponent())
            if subfoldersByOpenFolder[parentKey] != nil {
                toScan.insert(parentKey)
            }
        }
        let urls = toScan.filter { url in
            subfoldersByOpenFolder[url] != nil
                || activeFolders.contains(where: { $0.standardizedFileURL.path == url.standardizedFileURL.path })
        }
        rescanSubfolders(Set(urls), force: false)
    }

    /// Manual refresh (right-click → Refresh): force a re-scan of `url` plus any of
    /// its currently-expanded descendants, so a deep refresh updates the whole open
    /// subtree the user is looking at.
    func refreshSubfolders(for url: URL) {
        var toScan: Set<URL> = [url]
        func collectExpanded(_ parent: URL) {
            guard let children = subfoldersByOpenFolder[parent] else { return }
            for child in children
            where expandedFavoriteFolders.contains(where: { $0.url == child })
                || expandedLocationFolders.contains(child) {
                toScan.insert(child)
                collectExpanded(child)
            }
        }
        collectExpanded(url)
        rescanSubfolders(toScan, force: true)
    }

    /// Recursively removes all cached subfolder entries rooted at a URL.
    private func removeSubfolderCacheRecursively(for url: URL) {
        // A suspended refresh must not resurrect a removed/renamed sidebar tree.
        subfolderRefreshTask?.cancel()
        subfolderRefreshTask = nil
        subfolderRefreshTaskID = nil
        let targetPath = url.standardizedFileURL.path
        for pendingKey in pendingSubfolderLoads.keys where pendingKey.standardizedFileURL.path == targetPath {
            pendingSubfolderLoads.removeValue(forKey: pendingKey)
        }
        let cacheKey = matchingCachedSubfolderKey(for: url)
        guard let children = subfoldersByOpenFolder.removeValue(forKey: cacheKey) else { return }
        expandedFavoriteFolders = Set(
            expandedFavoriteFolders.filter { $0.url != url }
        )
        expandedLocationFolders.remove(url)
        for child in children {
            removeSubfolderCacheRecursively(for: child)
        }
    }

    func addCurrentFolderToFavorites() async {
        guard let url = currentFolderURL else { return }
        await addFolderToFavorites(url)
    }

    func addFolderToFavorites(_ url: URL) async {
        await loadFavorites()
        guard !favoriteFolders.contains(where: { $0.url == url }) else { return }
        let requestID = UUID()
        let result = await favoriteBookmarkService.createBookmark(for: url, requestID: requestID)
        guard case .completed(let commit) = result,
              commit.requestID == requestID,
              !favoriteFolders.contains(where: { $0.url == url }) else { return }
        favoriteFolders.append(FavoriteFolder(url: url, bookmarkData: commit.bookmarkData))
        saveFavorites()
        loadFavoriteTopLevelSubfolders()
    }

    func removeFavorite(_ favorite: FavoriteFolder) {
        favoriteFolders.removeAll { $0.id == favorite.id }
        expandedFavoriteFolders = Set(
            expandedFavoriteFolders.filter { $0.rootID != favorite.id }
        )
        saveFavorites()
        // Rejects in-flight discovery for the removed tree; the Locations tree reloads the
        // folder's children if it shows it too.
        removeSubfolderCacheRecursively(for: favorite.url)
    }

    var isCurrentFolderFavorited: Bool {
        guard let url = currentFolderURL else { return false }
        return favoriteFolders.contains { $0.url == url }
    }

    // MARK: - Subfolder Actions

    /// Expands the sidebar tree down to `url`, loading each level's subfolders, then asks
    /// the sidebar to scroll it into view. Hidden or vanished levels stop the walk at the
    /// deepest visible ancestor. Called on the primary pane, which owns the sidebar.
    ///
    /// Automatic reveals on folder load leave `includeFavorites` false so Favorites don't
    /// auto-expand Locations; explicit user actions ("Show in Sidebar") pass `includeFavorites: true`
    /// to expand and scroll within the matching Favorite subtree when one contains `url`.
    func revealFolderInSidebar(
        _ url: URL,
        locations: SidebarLocations = .shared,
        includeFavorites: Bool = false,
        highlight: Bool = false
    ) {
        sidebarRevealTask?.cancel()
        sidebarRevealTask = nil
        if let favorite = mostSpecificFavorite(containing: url) {
            guard includeFavorites else { return }
            let targetTree: SidebarTree = .favorites(rootID: favorite.id)
            sidebarRevealTask = Task { [weak self] in
                guard let self else { return }
                let target = await self.expandSubfolders(
                    from: favorite.url,
                    to: url,
                    expandParent: { parent in
                        self.expandedFavoriteFolders.insert(
                            FavoriteFolderExpansion(rootID: favorite.id, url: parent)
                        )
                    }
                )
                guard let target, !Task.isCancelled else { return }
                self.finishSidebarReveal(tree: targetTree, url: target, highlight: highlight)
            }
            return
        }
        sidebarRevealTask = Task { [weak self] in
            // At launch the first folder can open before the volume list has loaded.
            if locations.roots.isEmpty { await locations.waitForRefresh() }
            guard let self, !Task.isCancelled,
                  let root = locations.root(containing: url) else { return }
            let target = await self.expandSubfolders(
                from: root.url,
                to: url,
                expandParent: { parent in
                    self.expandedLocationFolders.insert(parent)
                }
            )
            guard let target, !Task.isCancelled else { return }
            self.finishSidebarReveal(tree: .locations, url: target, highlight: highlight)
        }
    }

    private func expandSubfolders(
        from rootURL: URL,
        to targetURL: URL,
        expandParent: (URL) -> Void
    ) async -> URL? {
        let rootComponents = rootURL.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let targetComponents = targetURL.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        guard targetComponents.count >= rootComponents.count else { return rootURL }
        var parent = rootURL
        for component in targetComponents.dropFirst(rootComponents.count) {
            if cachedSubfolders(for: parent) == nil {
                guard let listed = try? await subfolderLoader(parent), !Task.isCancelled else { return nil }
                if cachedSubfolders(for: parent) == nil {
                    setCachedSubfolders(listed, for: parent)
                }
            }
            var child = cachedSubfolders(for: parent)?
                .first(where: { $0.lastPathComponent == component })
            if child == nil {
                // Re-list once on cache miss in case the subfolder was created externally
                // since `parent` was last scanned.
                if let refreshed = try? await subfolderLoader(parent), !Task.isCancelled {
                    setCachedSubfolders(refreshed, for: parent)
                    child = refreshed.first(where: { $0.lastPathComponent == component })
                }
            }
            guard let child else { break }
            expandParent(parent)
            prefetchGrandchildren(of: parent)
            parent = child
        }
        return parent
    }

    private func finishSidebarReveal(tree: SidebarTree, url: URL, highlight: Bool) {
        sidebarRevealRequest = SidebarRevealRequest(tree: tree, url: url)
        sidebarRevealTask = nil
        guard highlight else { return }
        let identity = SidebarFolderRowIdentity(tree: tree, url: url)
        highlightedSidebarRow = identity
        sidebarHighlightClearTask?.cancel()
        sidebarHighlightClearTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard let self, !Task.isCancelled else { return }
            if self.highlightedSidebarRow == identity {
                self.highlightedSidebarRow = nil
            }
            self.sidebarHighlightClearTask = nil
        }
    }

    /// Ejects a Locations volume; a failure (usually a busy volume) shows in the banner.
    func ejectLocation(_ location: SidebarLocation, locations: SidebarLocations = .shared) {
        Task { [weak self] in
            guard let message = await locations.eject(location) else { return }
            self?.reportFolderOperationError(message)
        }
    }

    /// Loads the Locations roots' subfolders so their rows know whether to show a chevron.
    func loadLocationRootSubfolders(_ roots: [URL]) {
        enqueueSubfolderLoads(roots, prefetchChildren: false)
    }

    var showTrashSubfolderConfirmation = false
    @ObservationIgnored var pendingTrashSubfolderURL: URL?
    /// Folder trash/rename/create/move run one after another: a new mutation waits for the
    /// running one instead of cancelling it (a multi-folder drop issues several moves at once).
    @ObservationIgnored private var folderMutationTask: Task<Void, Never>?

    func confirmTrashSubfolder(_ url: URL) {
        pendingTrashSubfolderURL = url
        showTrashSubfolderConfirmation = true
    }

    func trashPendingSubfolder() {
        guard let subfolderURL = pendingTrashSubfolderURL else { return }
        pendingTrashSubfolderURL = nil

        let previousMutation = folderMutationTask
        folderMutationTask = Task {
            await previousMutation?.value
            do {
                _ = try await fileSystemService.trashFolder(at: subfolderURL)
            } catch is CancellationError {
                return
            } catch {
                reportFolderOperationError(String(localized: "Failed to trash folder: \(error.localizedDescription)"))
                return
            }

            // Remove from parent's children list only after the service returns immutable commit
            // evidence. A cancellation requested during Foundation's uninterruptible trash call
            // still returns success, keeping this model reconciled with disk.
            let trashedPath = subfolderURL.standardizedFileURL.path
            for (parentURL, subfolders) in subfoldersByOpenFolder {
                if subfolders.contains(where: { $0.standardizedFileURL.path == trashedPath }) {
                    setCachedSubfolders(
                        subfolders.filter { $0.standardizedFileURL.path != trashedPath },
                        for: parentURL
                    )
                    break
                }
            }

            // Recursively clean up all cached descendants
            removeSubfolderCacheRecursively(for: subfolderURL)

            followRelocatedFolder(from: subfolderURL, to: nil)
            onFolderRelocated?(subfolderURL, nil)
        }
    }

    /// Fired after this pane renamed, moved (`newURL`) or trashed (`nil`) a folder, so the
    /// owning scene can keep every other split-view pane on a real path.
    @ObservationIgnored var onFolderRelocated: ((_ oldURL: URL, _ newURL: URL?) -> Void)?

    /// Keeps this pane on a real path after a folder at or above its current folder was
    /// renamed or moved (follow it to `newURL`) or trashed (`nil`: go to the trashed folder's
    /// parent).
    func followRelocatedFolder(from oldURL: URL, to newURL: URL?) {
        guard let current = currentFolderURL, isShowingFolder(atOrBelow: oldURL) else { return }
        let targetURL: URL
        if let newURL {
            let relativeSuffix = current.standardizedFileURL.path
                .dropFirst(oldURL.standardizedFileURL.path.count)
            targetURL = relativeSuffix.isEmpty
                ? newURL
                : URL(fileURLWithPath: newURL.standardizedFileURL.path + relativeSuffix, isDirectory: true)
        } else {
            targetURL = oldURL.deletingLastPathComponent()
        }
        if hasDeferredFolderLoad {
            prepareDeferredRestoredFolder(url: targetURL)
        } else {
            loadFolder(url: targetURL)
        }
    }

    var showRenameSubfolderAlert = false
    var renameSubfolderNewName = ""
    @ObservationIgnored var pendingRenameSubfolderURL: URL?

    func promptRenameSubfolder(_ url: URL) {
        pendingRenameSubfolderURL = url
        renameSubfolderNewName = url.lastPathComponent
        showRenameSubfolderAlert = true
    }

    func renamePendingSubfolder() {
        guard prepareMetadataReviewBeforeMutation({ self.renamePendingSubfolder() }) else { return }
        guard let oldURL = pendingRenameSubfolderURL else { return }
        pendingRenameSubfolderURL = nil
        let trimmed: String
        do {
            trimmed = try SafePathComponent.validate(renameSubfolderNewName)
        } catch {
            reportFolderOperationError(error.localizedDescription)
            return
        }
        guard trimmed != oldURL.lastPathComponent else { return }

        let newURL = oldURL.deletingLastPathComponent().appendingPathComponent(trimmed, isDirectory: true)
        let previousMutation = folderMutationTask
        folderMutationTask = Task { [pathContainmentService] in
            await previousMutation?.value
            let containmentRequestID = UUID()
            let containment = await pathContainmentService.inspect(
                SafePathContainmentRequest(
                    requestID: containmentRequestID,
                    root: oldURL.deletingLastPathComponent(),
                    candidates: [newURL]
                )
            )
            switch containment {
            case .complete(let evidence):
                guard evidence.requestID == containmentRequestID,
                      evidence.requestedCandidateCount == 1,
                      evidence.checkedCandidateCount == 1,
                      evidence.escapingCandidate == nil else {
                    reportFolderOperationError(String(localized: "Folder name resolves outside its current parent."))
                    return
                }
            case .cancelled:
                return
            }

            do {
                _ = try await fileSystemService.renameFolder(at: oldURL, to: newURL)
            } catch is CancellationError {
                return
            } catch FileSystemService.Error.destinationAlreadyExists {
                reportFolderOperationError(String(localized: "A folder named \"\(trimmed)\" already exists."))
                return
            } catch {
                reportFolderOperationError(String(localized: "Failed to rename folder: \(error.localizedDescription)"))
                return
            }

            // Update parent's children list: replace old URL with new
            for (parentURL, subfolders) in subfoldersByOpenFolder {
                if let idx = subfolders.firstIndex(of: oldURL) {
                    var updated = subfolders
                    updated[idx] = newURL
                    subfoldersByOpenFolder[parentURL] = updated
                    break
                }
            }

            let favoriteExpansionRoots = expandedFavoriteFolders.compactMap {
                $0.url == oldURL ? $0.rootID : nil
            }
            let wasExpandedInLocations = expandedLocationFolders.contains(oldURL)

            // Remove all cached descendants of the old path (they have stale URLs)
            removeSubfolderCacheRecursively(for: oldURL)

            // Update expansion state and re-discover children of renamed folder
            for rootID in favoriteExpansionRoots {
                expandedFavoriteFolders.insert(
                    FavoriteFolderExpansion(rootID: rootID, url: newURL)
                )
            }
            if wasExpandedInLocations {
                expandedLocationFolders.insert(newURL)
            }
            let migrated = !favoriteExpansionRoots.isEmpty || wasExpandedInLocations
            if migrated {
                ensureSubfoldersLoaded(for: newURL)
            }

            // If the renamed folder is (or contains) the current folder, follow it to its new path.
            followRelocatedFolder(from: oldURL, to: newURL)
            onFolderRelocated?(oldURL, newURL)
        }
    }

    // MARK: - New Subfolder

    var showNewSubfolderAlert = false
    var newSubfolderName = ""
    @ObservationIgnored var pendingNewSubfolderParentURL: URL?

    func promptNewSubfolder(_ parentURL: URL) {
        pendingNewSubfolderParentURL = parentURL
        newSubfolderName = ""
        showNewSubfolderAlert = true
    }

    func createPendingSubfolder() {
        guard let parentURL = pendingNewSubfolderParentURL else { return }
        pendingNewSubfolderParentURL = nil
        let trimmed: String
        do {
            trimmed = try SafePathComponent.validate(newSubfolderName, label: String(localized: "Subfolder name"))
        } catch {
            reportFolderOperationError(error.localizedDescription)
            return
        }

        let newFolderURL = parentURL.appendingPathComponent(trimmed, isDirectory: true)
        let previousMutation = folderMutationTask
        folderMutationTask = Task {
            await previousMutation?.value
            do {
                _ = try await fileSystemService.createFolder(at: newFolderURL)
            } catch is CancellationError {
                return
            } catch FileSystemService.Error.destinationAlreadyExists {
                reportFolderOperationError(String(localized: "A folder named \"\(trimmed)\" already exists."))
                return
            } catch {
                reportFolderOperationError(String(localized: "Failed to create subfolder: \(error.localizedDescription)"))
                return
            }

            // Update cache: append and re-sort
            if var existing = cachedSubfolders(for: parentURL) {
                let newPath = newFolderURL.standardizedFileURL.path
                if !existing.contains(where: { $0.standardizedFileURL.path == newPath }) {
                    existing.append(newFolderURL)
                    existing.sort { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                    setCachedSubfolders(existing, for: parentURL)
                }
            } else {
                ensureSubfoldersLoaded(for: parentURL)
            }
            expandFolderInAllSidebarTrees(parentURL)
        }
    }

    // MARK: - Move Folder

    /// Moves several dropped folders. The metadata-review gate runs once for the whole drop so a
    /// deferred review cannot drop every folder after the first; the moves then run serially.
    func moveFolders(_ sourceURLs: [URL], into destinationURL: URL) {
        guard prepareMetadataReviewBeforeMutation({ self.moveFolders(sourceURLs, into: destinationURL) }) else { return }
        for sourceURL in sourceURLs {
            moveFolder(sourceURL, into: destinationURL)
        }
    }

    func moveFolder(_ sourceURL: URL, into destinationURL: URL) {
        guard prepareMetadataReviewBeforeMutation({ self.moveFolder(sourceURL, into: destinationURL) }) else { return }
        let sourcePath = sourceURL.path(percentEncoded: false)

        // Compare standardized paths: directory URLs (sidebar rows, Finder drags) carry a
        // trailing slash in `path(percentEncoded:)`, which made `sourcePath + "/"` never match.
        let sourceKey = sourceURL.standardizedFileURL.path
        let destinationKey = destinationURL.standardizedFileURL.path
        // Can't move into itself
        guard sourceKey != destinationKey else { return }
        // Can't move into own descendant
        guard !isFolder(destinationURL, atOrBelow: sourceURL) else {
            reportFolderOperationError(String(localized: "Cannot move a folder into its own subfolder."))
            return
        }
        // Already in that parent — no-op
        guard sourceURL.standardizedFileURL.deletingLastPathComponent().path != destinationKey else { return }

        let newURL = destinationURL.appendingPathComponent(sourceURL.lastPathComponent, isDirectory: true)

        let previousMutation = folderMutationTask
        folderMutationTask = Task {
            await previousMutation?.value
            do {
                _ = try await fileSystemService.moveFolder(from: sourceURL, to: newURL)
            } catch is CancellationError {
                return
            } catch FileSystemService.Error.destinationAlreadyExists {
                reportFolderOperationError(String(localized: "A folder named \"\(sourceURL.lastPathComponent)\" already exists in \"\(destinationURL.lastPathComponent)\"."))
                return
            } catch {
                reportFolderOperationError(String(localized: "Failed to move folder: \(error.localizedDescription)"))
                return
            }

            var favoriteBookmarkData: Data?
            if favoriteFolders.contains(where: { $0.url == sourceURL }) {
                let requestID = UUID()
                let result = await favoriteBookmarkService.createBookmark(
                    for: newURL,
                    requestID: requestID
                )
                if case .completed(let commit) = result,
                   commit.requestID == requestID {
                    favoriteBookmarkData = commit.bookmarkData
                }
            }
            applyFolderMoveSideEffects(
                sourceURL: sourceURL,
                destinationURL: destinationURL,
                newURL: newURL,
                sourcePath: sourcePath,
                favoriteBookmarkData: favoriteBookmarkData
            )
        }
    }

    private func applyFolderMoveSideEffects(
        sourceURL: URL,
        destinationURL: URL,
        newURL: URL,
        sourcePath: String,
        favoriteBookmarkData: Data?
    ) {
        // Remove source from its old parent's cache
        let sourceStandardizedPath = sourceURL.standardizedFileURL.path
        for (parentURL, children) in subfoldersByOpenFolder {
            if children.contains(where: { $0.standardizedFileURL.path == sourceStandardizedPath }) {
                setCachedSubfolders(
                    children.filter { $0.standardizedFileURL.path != sourceStandardizedPath },
                    for: parentURL
                )
                break
            }
        }

        // Add to destination's cache
        if var existing = cachedSubfolders(for: destinationURL) {
            let newPath = newURL.standardizedFileURL.path
            if !existing.contains(where: { $0.standardizedFileURL.path == newPath }) {
                existing.append(newURL)
                existing.sort { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                setCachedSubfolders(existing, for: destinationURL)
            }
        } else {
            ensureSubfoldersLoaded(for: destinationURL)
        }

        // Purge stale descendant caches
        removeSubfolderCacheRecursively(for: sourceURL)
        expandFolderInAllSidebarTrees(destinationURL)

        // Update favorites if the moved folder was a favorite root
        if let favIndex = favoriteFolders.firstIndex(where: { $0.url == sourceURL }) {
            favoriteFolders[favIndex].url = newURL
            favoriteFolders[favIndex].name = newURL.lastPathComponent
            if let favoriteBookmarkData {
                favoriteFolders[favIndex].bookmarkData = favoriteBookmarkData
            }
            saveFavorites()
        }

        // Current folder (or a descendant of it) moved — follow it to the new path.
        followRelocatedFolder(from: sourceURL, to: newURL)
        onFolderRelocated?(sourceURL, newURL)
    }

    // MARK: - Reorder Favorites

    func reorderFavorite(from sourceURL: URL, relativeTo targetURL: URL) {
        guard sourceURL != targetURL else { return }
        guard let sourceIndex = favoriteFolders.firstIndex(where: { $0.url == sourceURL }),
              let targetIndex = favoriteFolders.firstIndex(where: { $0.url == targetURL }) else { return }
        let item = favoriteFolders.remove(at: sourceIndex)
        favoriteFolders.insert(item, at: targetIndex)
        saveFavorites()
    }

    private func isShowingFolder(atOrBelow url: URL) -> Bool {
        guard let currentFolderURL else { return false }
        return isFolder(currentFolderURL, atOrBelow: url)
    }

    private func isFolder(_ candidate: URL, atOrBelow url: URL) -> Bool {
        let ancestorPath = url.resolvingSymlinksInPath().standardizedFileURL.path
        let candidatePath = candidate.resolvingSymlinksInPath().standardizedFileURL.path
        return candidatePath == ancestorPath
            || candidatePath.hasPrefix(ancestorPath.hasSuffix("/") ? ancestorPath : ancestorPath + "/")
    }

    func isAtOrBelowFavorite(_ url: URL) -> Bool {
        mostSpecificFavorite(containing: url) != nil
    }

    /// Returns the deepest Favorite folder whose subtree contains `url`, preferring the most
    /// specific ancestor when multiple favorites overlap.
    func mostSpecificFavorite(containing url: URL) -> FavoriteFolder? {
        favoriteFolders
            .filter { isFolder(url, atOrBelow: $0.url) }
            .max { lhs, rhs in
                lhs.url.resolvingSymlinksInPath().standardizedFileURL.path.count
                    < rhs.url.resolvingSymlinksInPath().standardizedFileURL.path.count
            }
    }


    /// Removes externally trashed photos (e.g., from Expanded Face Management) and ensures
    /// derived browser indices/visible arrays stay consistent even if `suppressImagesCascade` is active.
    func removeDeletedImages(_ trashedURLs: Set<URL>) {
        guard !trashedURLs.isEmpty else { return }
        let standardized = Set(trashedURLs.map(\.standardizedFileURL))
        images.removeAll { standardized.contains($0.url.standardizedFileURL) }
        if !manualOrder.isEmpty {
            manualOrder.removeAll { standardized.contains($0.standardizedFileURL) }
        }
        selectedImageIDs.subtract(trashedURLs)
        selectedImageIDs = selectedImageIDs.filter { !standardized.contains($0.standardizedFileURL) }
        if suppressImagesCascade {
            reindexAfterInventoryChange()
        }
    }

    // MARK: - Pending Status

    private func extractPendingFieldNames(from sidecar: MetadataSidecar?) -> [String] {
        guard let sidecar, sidecar.pendingChanges else { return [] }
        var names = sidecar.orientationDraft == nil ? [] : ["Orientation"]
        guard let original = sidecar.imageMetadataSnapshot else { return names }
        for field in sidecar.metadata.changedFieldNames(from: original, includeOrientation: true) {
            if !names.contains(field) {
                names.append(field)
            }
        }
        return names
    }

    /// Re-reads every JSON sidecar in the folder. Use only when the changed photos are
    /// genuinely unknown; prefer `refreshPendingStatusBatch(for:)`. Requests that arrive
    /// while a refresh is in flight coalesce into a single follow-up pass instead of
    /// stacking one whole-folder read per save.
    func refreshPendingStatus() {
        guard let folderURL = currentFolderURL else { return }
        preparePendingStatusQueue(for: folderURL)
        pendingStatusNeedsFullRefresh = true
        startPendingStatusRefreshIfNeeded()
    }

    /// Re-reads only the given photos' JSON sidecars. Calls that arrive while a refresh is in
    /// flight are accumulated (never dropped) and served by the next pass.
    func refreshPendingStatusBatch(for urls: [URL]) {
        guard let folderURL = currentFolderURL, !urls.isEmpty else { return }
        preparePendingStatusQueue(for: folderURL)
        pendingStatusQueuedURLs.formUnion(urls)
        startPendingStatusRefreshIfNeeded()
    }

    /// Number of whole-folder pending-status reads actually performed (test observability).
    @ObservationIgnored private(set) var pendingStatusFullRefreshCount = 0
    var isPendingStatusRefreshInFlight: Bool { pendingStatusRefreshTask != nil }
    @ObservationIgnored private var pendingStatusQueueFolderURL: URL?
    @ObservationIgnored private var pendingStatusNeedsFullRefresh = false
    @ObservationIgnored private var pendingStatusQueuedURLs: Set<URL> = []

    /// Maps caller-supplied URLs onto the rows' own URL spelling. Callers outside the
    /// browser (face writes, notifications) may build `/var` vs `/private/var` or other
    /// non-identical forms; an exact index hit is O(1), and the path scan runs only on a miss.
    private func rowURLs(matching urls: Set<URL>) -> [URL] {
        var resolved: [URL] = []
        resolved.reserveCapacity(urls.count)
        var byPath: [String: URL]?
        for url in urls {
            if validImageIndex(for: url) != nil {
                resolved.append(url)
                continue
            }
            if byPath == nil {
                var map: [String: URL] = [:]
                map.reserveCapacity(images.count)
                for image in images { map[image.url.standardizedFileURL.path] = image.url }
                byPath = map
            }
            resolved.append(byPath?[url.standardizedFileURL.path] ?? url)
        }
        return resolved
    }

    private func preparePendingStatusQueue(for folderURL: URL) {
        guard pendingStatusQueueFolderURL != folderURL else { return }
        // Requests queued for a folder that is no longer current are moot.
        pendingStatusQueueFolderURL = folderURL
        pendingStatusNeedsFullRefresh = false
        pendingStatusQueuedURLs.removeAll()
    }

    private func startPendingStatusRefreshIfNeeded() {
        guard pendingStatusRefreshTask == nil else { return }
        pendingStatusRefreshTask = Task { @MainActor [weak self] in
            await self?.drainPendingStatusRefreshes()
        }
    }

    private func drainPendingStatusRefreshes() async {
        defer { pendingStatusRefreshTask = nil }
        while !Task.isCancelled,
              let folderURL = pendingStatusQueueFolderURL,
              currentFolderURL == folderURL,
              pendingStatusNeedsFullRefresh || !pendingStatusQueuedURLs.isEmpty {
            if pendingStatusNeedsFullRefresh {
                // A full pass covers every queued photo too.
                pendingStatusNeedsFullRefresh = false
                pendingStatusQueuedURLs.removeAll()
                pendingStatusFullRefreshCount += 1
                let allSidecars = await sidecarService.loadAllSidecars(in: folderURL)
                guard !Task.isCancelled, currentFolderURL == folderURL else { continue }
                applyPendingSidecarStatus(allSidecars, at: images.enumerated().map { ($1.url, $0) })
            } else {
                let urls = rowURLs(matching: pendingStatusQueuedURLs)
                pendingStatusQueuedURLs.removeAll()
                let sidecars = await sidecarService.loadSidecars(for: urls, in: folderURL)
                guard !Task.isCancelled, currentFolderURL == folderURL else { continue }
                let targets = urls.compactMap { url in validImageIndex(for: url).map { (url, $0) } }
                applyPendingSidecarStatus(sidecars, at: targets)
            }
        }
    }

    /// Pending-status refreshes change badges/overrides on existing rows, never the URL
    /// inventory. Mutate in place and publish only the rows that changed, instead of
    /// replacing `images` (which re-indexes, re-sorts, re-filters and re-diffs the grid).
    private func applyPendingSidecarStatus(_ sidecars: [URL: MetadataSidecar], at targets: [(url: URL, index: Int)]) {
        // A metadata load can hold the cascade suppressed across awaits; restore its state.
        let wasSuppressed = suppressImagesCascade
        suppressImagesCascade = true
        var changedURLs: [URL] = []
        var sortKeyChanged = false
        for (url, i) in targets {
            // `urlToImageIndex` is not rebuilt while the cascade is suppressed (for example
            // during a metadata load), so a row may have moved: never update another photo.
            guard images.indices.contains(i), images[i].url == url else { continue }
            let before = images[i]
            if let sidecar = sidecars[url], sidecar.pendingChanges {
                images[i].hasPendingMetadataChanges = true
                images[i].pendingFieldNames = extractPendingFieldNames(from: sidecar)
                applyPendingSidecarOverrides(for: url, index: i, cachedSidecar: sidecar)
            } else {
                images[i].hasPendingMetadataChanges = false
                images[i].pendingFieldNames = []
            }
            guard images[i] != before else { continue }
            changedURLs.append(url)
            sortKeyChanged = sortKeyChanged
                || (sortOrder == .rating && images[i].starRating != before.starRating)
                || (sortOrder == .label && images[i].colorLabel != before.colorLabel)
        }
        suppressImagesCascade = wasSuppressed
        guard !wasSuppressed, !changedURLs.isEmpty else { return }
        publishMetadataBatch(for: changedURLs, sortKeyChanged: sortKeyChanged)
    }

    nonisolated static func metadataReviewKey(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// Cached `metadataReviewKey`; the cache is dropped with the folder's other per-file state.
    func cachedMetadataReviewKey(_ url: URL) -> String {
        if let key = metadataReviewKeyCache[url] { return key }
        let key = Self.metadataReviewKey(url)
        if metadataReviewKeyCache.count > 20_000 { metadataReviewKeyCache.removeAll(keepingCapacity: true) }
        metadataReviewKeyCache[url] = key
        return key
    }

    func metadataReviewEditor(for url: URL) -> MetadataReviewEditorState? {
        metadataReviewEditors[cachedMetadataReviewKey(url)]
    }

    func metadataReviewEditor(forKey key: String) -> MetadataReviewEditorState? {
        metadataReviewEditors[key]
    }

    var metadataReviewSourceGeneration: UUID { fieldMutationDisplayID }

    /// `reloadClean: false` (lazy Review rows reappearing) keeps a clean editor loaded under the
    /// current source generation; explicit callers and metadata changes reload it from disk.
    func prepareMetadataReviewEditor(for url: URL, reloadClean: Bool = true) async {
        let key = cachedMetadataReviewKey(url)
        if let editor = metadataReviewEditors[key] {
            guard editor.latestRequestID == nil, editor.draft == editor.previous,
                  editor.textBuffers.isEmpty else { return }
            // Reuse only while the browser's record still matches the loaded baseline: Caption,
            // templates, face Apply and external writes all change it without a new generation.
            if !reloadClean, editor.sourceGeneration == metadataReviewSourceGeneration,
               let index = metadataReviewImageIndex(for: url), images[index].metadata == editor.previous { return }
            metadataReviewEditors[key] = nil
        }
        guard !metadataReviewLoading.contains(key),
              let folder = currentFolderURL else { return }
        let id = UUID()
        let generation = metadataReviewSourceGeneration
        metadataReviewLoadIDs[key] = id
        metadataReviewLoading.insert(key)
        defer { if metadataReviewLoadIDs[key] == id { metadataReviewLoading.remove(key) } }
        metadataReviewLoadErrors[key] = nil
        let reader = metadataReadService
        do {
            let baseline: MetadataReviewLoadedBaseline
            if let loader = metadataReviewBaselineLoader { baseline = try await loader(url, folder) }
            else {
                let before = try await SourceImageRevision.capture(at: url)
                guard let embedded = try await reader.readBatchFullMetadata(urls: [url])[url] else {
                    throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: url.path])
                }
                let sidecar = try await MetadataReviewDraftCapture.loadBaseline(for: url, in: folder)
                let loaded = try await Task.detached { () throws -> (IPTCMetadata, Data?) in
                    let xmp = XMPSidecarService()
                    let data = try xmp.fieldMutationData(for: url)
                    var merged = embedded
                    if let data {
                        guard let parsed = xmp.loadSidecar(fromData: data, imageAspect: { ImagePixelAspect.aspect(at: url) }) else {
                            throw CocoaError(.fileReadCorruptFile)
                        }
                        merged = parsed.hasDescriptiveContent ? embedded.replacingDescriptiveFields(from: parsed) : embedded.merged(preferring: parsed)
                    }
                    return (sidecar?.metadata ?? merged, data)
                }.value
                let after = try await SourceImageRevision.capture(at: url)
                guard before.relationship(to: after) == .exactRevision else {
                    throw CaptionWorkspaceFlushError.persistenceFailed(String(localized: "The photo changed while loading. Reload its metadata before editing."))
                }
                baseline = MetadataReviewLoadedBaseline(metadata: loaded.0, sidecar: sidecar,
                    creationEvidence: sidecar == nil ? .init(sourceRevision: after, xmpData: loaded.1) : nil)
            }
            guard metadataReviewLoadIDs[key] == id, !Task.isCancelled else { return }
            metadataReviewEditors[key] = MetadataReviewEditorState(id: id, imageURL: url, folderURL: folder,
                previous: baseline.metadata, draft: baseline.metadata, sidecar: baseline.sidecar,
                creationEvidence: baseline.creationEvidence, sourceGeneration: generation)
        } catch {
            if metadataReviewLoadIDs[key] == id { metadataReviewLoadErrors[key] = error.localizedDescription }
        }
    }

    func updateMetadataReviewDraft(_ edited: IPTCMetadata, for url: URL) {
        guard !metadataReviewCoordinator.isTransitioning else { return }
        let key = Self.metadataReviewKey(url)
        guard metadataReviewEditors[key] != nil, !isMetadataReviewFrozen(for: url) else { return }
        metadataReviewEditors[key]?.draft = edited
    }

    func metadataReviewText(for field: MetadataFieldID, imageURL: URL) -> String {
        guard let editor = metadataReviewEditor(for: imageURL) else { return "" }
        return Self.metadataReviewText(for: field, in: editor)
    }

    static func metadataReviewText(for field: MetadataFieldID, in editor: MetadataReviewEditorState) -> String {
        editor.textBuffers[field] ?? field.reviewTextValue(in: editor.draft) ?? ""
    }

    func updateMetadataReviewText(_ text: String, field: MetadataFieldID, for url: URL, editorID: UUID? = nil) {
        let key = Self.metadataReviewKey(url)
        guard var editor = metadataReviewEditors[key], !isMetadataReviewFrozen(for: url),
              editorID == nil || editor.id == editorID else { return }
        editor.textBuffers[field] = text
        field.setReviewTextValue(text, in: &editor.draft)
        metadataReviewEditors[key] = editor
    }

    /// Stage a reviewed suggestion locally until capture and queue admission both succeed.
    /// This synchronous operation cannot replace newer edits while persistence is pending.
    func queueReviewedDescription(_ proposal: DescriptionAssistantProposal, text: String) throws -> Bool {
        guard !metadataReviewCoordinator.isTransitioning else { return false }
        let url = proposal.request.imageURL
        guard var editor = metadataReviewEditor(for: url), !isMetadataReviewFrozen(for: url),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        var metadata = editor.draft
        for (field, value) in editor.textBuffers { field.setReviewTextValue(value, in: &metadata) }
        guard proposal.request.canApply(imageURL: url, editorLoadID: editor.id,
            description: metadataReviewText(for: .description, imageURL: url),
            metadata: DescriptionAssistantMetadata(metadata)) else { return false }
        guard Self.metadataReviewCompositionIsCommitted else {
            throw CaptionWorkspaceFlushError.persistenceFailed(String(localized: "Finish the active text composition before saving or reviewing queued edits."))
        }
        editor.draft = metadata
        editor.draft.description = text
        editor.textBuffers[.description] = text
        try captureMetadataReviewDraft(for: url, stagedEditor: editor)
        return true
    }

    func commitMetadataReviewEditor(for url: URL, editorID: UUID) {
        guard metadataReviewEditor(for: url)?.id == editorID, !isMetadataReviewFrozen(for: url) else { return }
        do { try captureMetadataReviewDrafts(for: url) }
        catch { metadataReviewEditors[Self.metadataReviewKey(url)]?.error = error.localizedDescription }
    }

    func isMetadataReviewFrozen(for url: URL) -> Bool {
        metadataReviewCoordinator.isTransitioning
            || metadataReviewFreezeOwners[cachedMetadataReviewKey(url)] != nil || metadataReviewCoordinator.isReviewing(url)
    }

    /// Freeze synchronously before capturing the final live buffer, with an owner token that
    /// prevents an obsolete view's cleanup from releasing a later review's admission barrier.
    func beginMetadataReviewRecovery(for url: URL) throws -> UUID {
        let key = Self.metadataReviewKey(url)
        guard !isMetadataReviewFrozen(for: url) else { throw CaptionConflictRecoveryError.reviewInProgress }
        let owner = UUID()
        metadataReviewFreezeOwners[key] = owner
        do { try captureMetadataReviewDrafts(for: url) }
        catch { metadataReviewFreezeOwners[key] = nil; throw error }
        return owner
    }

    func endMetadataReviewRecovery(for url: URL, owner: UUID) {
        let key = Self.metadataReviewKey(url)
        if metadataReviewFreezeOwners[key] == owner { metadataReviewFreezeOwners[key] = nil }
    }

    func setMetadataReviewFocus(_ focused: Bool, key: String) {
        if focused { metadataReviewFocusedKey = key }
        else if metadataReviewFocusedKey == key { metadataReviewFocusedKey = nil }
    }

    func clearMetadataReviewFocus() { metadataReviewFocusedKey = nil }

    /// True only when one of this browser's Review fields is focused and composing: an IME
    /// composition in Caption or another window never blocks this Review's captures.
    var metadataReviewHasActiveComposition: Bool {
        metadataReviewFocusedKey != nil && !Self.metadataReviewCompositionIsCommitted
    }

    static var metadataReviewCompositionIsCommitted: Bool {
        guard let editor = NSApp.keyWindow?.firstResponder as? NSTextView else { return true }
        return !editor.hasMarkedText()
    }

    /// Retained row buffers are captured before navigation/quit or review, even after lazy rows unmount.
    func captureMetadataReviewDrafts(for photo: URL? = nil) throws {
        guard !metadataReviewHasActiveComposition else {
            throw CaptionWorkspaceFlushError.persistenceFailed(String(localized: "Finish the active text composition before saving or reviewing queued edits."))
        }
        let key = photo.map(Self.metadataReviewKey)
        for editor in metadataReviewEditors.values.sorted(by: { $0.imageURL.path < $1.imageURL.path })
            where key == nil || Self.metadataReviewKey(editor.imageURL) == key {
            try captureMetadataReviewDraft(for: editor.imageURL)
        }
    }

    func saveMetadataReviewEdit(_ edited: IPTCMetadata, for url: URL) {
        guard !metadataReviewCoordinator.isTransitioning else { return }
        updateMetadataReviewDraft(edited, for: url)
        do { try captureMetadataReviewDrafts(for: url) }
        catch { metadataReviewEditors[Self.metadataReviewKey(url)]?.error = error.localizedDescription }
    }

    private func captureMetadataReviewDraft(for url: URL, stagedEditor: MetadataReviewEditorState? = nil) throws {
        let key = Self.metadataReviewKey(url)
        guard var editor = stagedEditor ?? metadataReviewEditors[key],
              let captured = try MetadataReviewDraftCapture.capture(previous: editor.previous, edited: editor.draft,
                baselineSidecar: editor.sidecar, imageURL: editor.imageURL, folderURL: editor.folderURL,
                creationEvidence: editor.creationEvidence) else { return }
        guard currentFolderURL.map(Self.metadataReviewKey) != Self.metadataReviewKey(editor.folderURL)
            || metadataReviewImageIndex(for: editor.imageURL) != nil else {
            throw CaptionWorkspaceFlushError.persistenceFailed(String(localized: "This photo is no longer in the current folder. Its unsaved Review draft was retained."))
        }
        let editorID = editor.id
        let captureID = UUID()
        let requestID = try metadataReviewCoordinator.enqueueCapturedDraft(captured, onFailure: { [weak self] message in
            guard let self, self.metadataReviewEditors[key]?.id == editorID,
                  self.metadataReviewEditors[key]?.latestCaptureID == captureID else { return }
            // The global queue failure identifies its exact request/photo; row state remains retained.
            self.metadataReviewEditors[key]?.error = message
        }, onSuccess: { [weak self] requestID, installed in
            self?.acceptMetadataReviewReceipt(installed, requestID: requestID, editorID: editorID, key: key)
        })
        editor.previous = captured.sidecar.metadata
        editor.sidecar = captured.sidecar
        editor.latestRequestID = requestID
        editor.latestCaptureID = captureID
        editor.creationEvidence = nil
        editor.textBuffers = [:]
        editor.error = nil
        metadataReviewEditors[key] = editor
        publishMetadataReviewEditor(editor)
    }

    private func acceptMetadataReviewReceipt(_ installed: MetadataSidecar, requestID: UUID, editorID: UUID, key: String) {
        guard var editor = metadataReviewEditors[key], editor.id == editorID, editor.latestRequestID == requestID else { return }
        // Rebase only the still-live field deltas onto the authoritative receipt, preserving
        // unrelated fields a preceding independent writer added while persistence was pending.
        let liveFields = MetadataFieldID.userSelectable.filter {
            $0.historyValue(in: editor.previous) != $0.historyValue(in: editor.draft)
        }
        var draft = installed.metadata
        guard liveFields.allSatisfy({ field in
            guard field.historyValue(in: draft) == field.historyValue(in: editor.previous) else { return false }
            field.setHistoryValue(field.historyValue(in: editor.draft), in: &draft)
            return true
        }) else {
            editor.error = String(localized: "Saved metadata changed while this row was edited. The visible draft was retained.")
            metadataReviewEditors[key] = editor
            return
        }
        editor.previous = installed.metadata
        editor.sidecar = installed
        editor.draft = draft
        editor.error = nil
        editor.latestRequestID = nil
        metadataReviewEditors[key] = editor
        publishMetadataReviewEditor(editor)
    }

    /// Resolves a Review row's photo to its `images` index. An exact URL hit through
    /// `urlToImageIndex` is O(1); the symlink-resolving scan (filesystem calls per row) only
    /// runs when the editor holds a different spelling of the photo's path.
    private func metadataReviewImageIndex(for url: URL) -> Int? {
        if let index = validImageIndex(for: url) { return index }
        let key = Self.metadataReviewKey(url)
        return images.firstIndex(where: { Self.metadataReviewKey($0.url) == key })
    }

    private func publishMetadataReviewEditor(_ editor: MetadataReviewEditorState) {
        guard currentFolderURL.map(Self.metadataReviewKey) == Self.metadataReviewKey(editor.folderURL),
              let index = metadataReviewImageIndex(for: editor.imageURL) else { return }
        // Edit the row in place and publish just that row, rather than replacing the whole
        // array (which re-indexes, re-sorts and re-filters the folder). Review never changes
        // sort keys (rating/label); a metadata-dependent filter is re-evaluated by the publish.
        let wasSuppressed = suppressImagesCascade
        suppressImagesCascade = true
        images[index].metadata = editor.draft
        images[index].keywords = editor.draft.keywords
        images[index].personShown = editor.draft.personShown
        images[index].hasPendingMetadataChanges = editor.sidecar?.pendingChanges == true || editor.draft != editor.previous
        images[index].pendingFieldNames = extractPendingFieldNames(from: editor.sidecar)
        suppressImagesCascade = wasSuppressed
        guard !wasSuppressed else { return }
        publishMetadataBatch(for: [images[index].url], sortKeyChanged: false)
    }

    func finishMetadataReviewDiscard(for photo: URL, editorID: UUID?) async {
        let key = Self.metadataReviewKey(photo)
        guard metadataReviewEditors[key]?.id == editorID else { return }
        metadataReviewEditors[key] = nil
        metadataReviewLoadIDs[key] = nil
        metadataReviewLoadErrors[key] = nil
        if selectedImageIDs.contains(photo) || selectedImageIDs.contains(where: { Self.metadataReviewKey($0) == key }),
           metadataReviewImageIndex(for: photo) != nil {
            await prepareMetadataReviewEditor(for: photo)
            if let editor = metadataReviewEditors[key] { publishMetadataReviewEditor(editor) }
        }
    }

    /// Admit direct commands synchronously, then suspend while retained Review drafts become
    /// durable. The prepared command runs in the same actor turn as the final context check.
    private func prepareMetadataReviewBeforeMutation(_ operation: @escaping @MainActor () -> Void) -> Bool {
        if isApplyingPreparedReviewMutation { return true }
        guard !metadataReviewCoordinator.isTransitioning else { return false }
        guard !metadataReviewEditors.isEmpty || metadataReviewCoordinator.hasPendingPersistence else { return true }
        do {
            try captureMetadataReviewDrafts()
            let token = try metadataReviewCoordinator.reserveTransition()
            let folder = currentFolderURL
            let displayID = fieldMutationDisplayID
            let selection = selectedImageIDs
            let renameURL = pendingRenameSubfolderURL
            let renameName = renameSubfolderNewName
            let removalURLs = removeIPTCSelectedURLs
            metadataReviewMutationPreparationTask = Task {
                let isCurrent = {
                    self.currentFolderURL == folder
                        && self.fieldMutationDisplayID == displayID
                        && self.selectedImageIDs == selection
                        && self.pendingRenameSubfolderURL == renameURL
                        && self.renameSubfolderNewName == renameName
                        && self.removeIPTCSelectedURLs == removalURLs
                }
                do {
                    try await metadataReviewCoordinator.performReservedTransition(token, flush: {
                        try await self.metadataReviewCoordinator.flushQueuedPersistenceAsync()
                        guard isCurrent() else { throw CancellationError() }
                    }, operation: {
                        self.isApplyingPreparedReviewMutation = true
                        defer { self.isApplyingPreparedReviewMutation = false }
                        operation()
                    })
                } catch is CancellationError {
                    // An admitted draft still finishes; obsolete commands never reach the files.
                } catch {
                    guard isCurrent() else { return }
                    errorMessage = String(localized: "Queued Metadata Review edits must be saved or reviewed before changing these files. \(error.localizedDescription)")
                }
            }
        } catch {
            errorMessage = String(localized: "Queued Metadata Review edits must be saved or reviewed before changing these files. \(error.localizedDescription)")
        }
        return false
    }

    func updatePendingStatus(for url: URL, hasPending: Bool) {
        if let index = validImageIndex(for: url) {
            images[index].hasPendingMetadataChanges = hasPending
        }
    }

    // MARK: - Delete

    var showDeleteConfirmation = false
    /// Set while the pending confirmation targets only the photo shown in full screen,
    /// not the (possibly larger) selection kept behind the viewer.
    private(set) var deleteConfirmationFullScreenURL: URL?

    func confirmDeleteSelectedImages() {
        guard !selectedImageIDs.isEmpty else { return }
        deleteConfirmationFullScreenURL = nil
        showDeleteConfirmation = true
    }

    func confirmDeleteFullScreenImage() {
        guard let url = fullScreenImage?.url else { return }
        deleteConfirmationFullScreenURL = url
        showDeleteConfirmation = true
    }

    func cancelDeleteConfirmation() {
        deleteConfirmationFullScreenURL = nil
        showDeleteConfirmation = false
    }

    var deleteConfirmationCount: Int {
        deleteConfirmationFullScreenURL == nil ? selectedImageIDs.count : 1
    }

    /// Runs the delete the confirmation was raised for.
    func deleteConfirmedImages() {
        if let url = deleteConfirmationFullScreenURL {
            deleteConfirmationFullScreenURL = nil
            deleteImages([url])
        } else {
            deleteSelectedImages()
        }
    }

    /// Finds the nearest item to the active image in the pre-deletion filmstrip order. The next
    /// item wins an equal-distance tie, matching the usual “same slot after deletion” behavior.
    nonisolated static func closestSurvivingImageURL(
        in orderedURLs: [URL],
        around anchorURL: URL?,
        deleting deletedURLs: Set<URL>
    ) -> URL? {
        guard !orderedURLs.isEmpty else { return nil }
        guard let anchorURL,
              let anchorIndex = orderedURLs.firstIndex(of: anchorURL) else {
            return orderedURLs.first { !deletedURLs.contains($0) }
        }
        if !deletedURLs.contains(anchorURL) { return anchorURL }

        for distance in 1..<orderedURLs.count {
            let nextIndex = anchorIndex + distance
            if nextIndex < orderedURLs.count {
                let candidate = orderedURLs[nextIndex]
                if !deletedURLs.contains(candidate) { return candidate }
            }

            let previousIndex = anchorIndex - distance
            if previousIndex >= 0 {
                let candidate = orderedURLs[previousIndex]
                if !deletedURLs.contains(candidate) { return candidate }
            }
        }
        return nil
    }

    func deleteSelectedImages() {
        deleteImages(selectedImageIDs)
    }

    private func deleteImages(_ urlsToDelete: Set<URL>) {
        guard prepareMetadataReviewBeforeMutation({ self.deleteImages(urlsToDelete) }) else { return }
        guard !urlsToDelete.isEmpty else { return }
        let orderedURLs = visibleImages.map(\.url)
        let anchorURL = lastClickedImageURL.flatMap { urlsToDelete.contains($0) ? $0 : nil }
            ?? orderedURLs.first(where: urlsToDelete.contains)
        let handler = imageTrashHandler
        let folderURL = currentFolderURL
        pruneFromAutoDevelopQueue(urlsToDelete)

        // Serialize file operations: a new one waits for the running one instead of
        // cancelling it, so a slow move is never silently aborted by a later delete.
        let previousMutation = imageMutationTask
        imageMutationTask = Task {
            await previousMutation?.value
            let result = await fileSystemService.trashItems(Array(urlsToDelete), using: handler)
            let deletedURLs = result.completedSourceURLs
            if !deletedURLs.isEmpty {
                let survivingSelection = selectedImageIDs.subtracting(deletedURLs)
                images.removeAll { deletedURLs.contains($0.url) }
                manualOrder.removeAll { deletedURLs.contains($0) }
                pendingMetadataURLs.subtract(deletedURLs)

                // `loadBasicMetadata` deliberately suppresses the normal images.didSet cascade
                // while it awaits each metadata batch. C2PA assets can make that window longer
                // while their embedded manifests are parsed. A deletion during the window must
                // therefore rebuild identity/sort/visible caches explicitly; otherwise the file
                // is in the Trash but its stale thumbnail remains visible and appears undeletable.
                reindexAfterInventoryChange()

                // Deleting the shown photo of a kept full-screen multi-selection: the rebuild
                // kept the rest of the selection and moved to the nearest selected photo.
                let keptSurvivingSelection = !selectedImageIDs.isEmpty
                    && selectedImageIDs.isSubset(of: survivingSelection)

                // A queued delete can finish after the user navigated away or after an
                // earlier move removed neighbours; only reselect among files still shown.
                if currentFolderURL == folderURL, !keptSurvivingSelection {
                    let closestURL = Self.closestSurvivingImageURL(
                        in: orderedURLs,
                        around: anchorURL,
                        deleting: deletedURLs.union(orderedURLs.filter { validImageIndex(for: $0) == nil })
                    )
                    selectedImageIDs = closestURL.map { Set([$0]) } ?? []
                    lastClickedImageURL = closestURL
                }
                onImagesDeleted?(deletedURLs)

                for url in deletedURLs {
                    thumbnailService.invalidateThumbnail(for: url)
                    fullScreenImageCache.invalidateImage(for: url)
                    Task { await C2PASigningService.invalidateValidationCache(for: url) }
                }
            }

            if let feedback = TrashOperationFeedback(
                completedURLs: deletedURLs,
                failures: result.failures,
                cancelled: result.cancellationStoppedRemainingItems
            ) {
                errorMessage = feedback.message
            }
        }
    }

    /// Test/UI coordination seam that waits for the current batch mutation without exposing its
    /// mutable task or moving any result application away from the main actor.
    func waitForPendingImageMutation() async {
        await metadataReviewMutationPreparationTask?.value
        await imageMutationTask?.value
    }

    /// Test seam: reproduces the window where `loadBasicMetadata` holds the `images`
    /// cascade suppressed across an await.
    func setImagesCascadeSuppressedForTesting(_ suppressed: Bool) {
        suppressImagesCascade = suppressed
    }

    /// Test/UI coordination seam for the serialized folder trash/rename/create/move chain.
    func waitForPendingFolderMutation() async {
        await metadataReviewMutationPreparationTask?.value
        await folderMutationTask?.value
    }

    // MARK: - Move to Subfolder

    func promptAddSelectedImagesToSubfolder() {
        guard let folderURL = currentFolderURL else { return }
        guard !selectedImageIDs.isEmpty else { return }

        let alert = NSAlert()
        alert.messageText = String(localized: "Add to Subfolder")
        alert.informativeText = String(localized: "Enter a name for the subfolder.")

        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        input.placeholderString = String(localized: "Subfolder name")
        alert.accessoryView = input

        alert.addButton(withTitle: String(localized: "Add"))
        alert.addButton(withTitle: String(localized: "Cancel"))

        let response = alert.runModal()
        guard response == .alertFirstButtonReturn else { return }

        let name = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty {
            presentMoveErrorAlert(message: String(localized: "Subfolder name can't be empty."))
            return
        }
        if name.rangeOfCharacter(from: CharacterSet(charactersIn: "/:")) != nil {
            presentMoveErrorAlert(message: String(localized: "Subfolder name can't contain / or : characters."))
            return
        }

        moveSelectedImages(toSubfolderNamed: name, in: folderURL)
    }

    private func moveSelectedImages(toSubfolderNamed name: String, in folderURL: URL) {
        guard prepareMetadataReviewBeforeMutation({ self.moveSelectedImages(toSubfolderNamed: name, in: folderURL) }) else { return }
        let destinationFolder = folderURL.appendingPathComponent(name)
        let urlsToMove = Array(selectedImageIDs)
        guard !urlsToMove.isEmpty else { return }
        pruneFromAutoDevelopQueue(Set(urlsToMove))
        for url in urlsToMove {
            thumbnailService.invalidateThumbnail(for: url)
            fullScreenImageCache.invalidateImage(for: url)
        }
        let xmpService = xmpSidecarService
        let metaService = sidecarService

        // Serialize file operations: a new one waits for the running one instead of
        // cancelling it, so a slow move is never silently aborted by a later delete.
        let previousMutation = imageMutationTask
        imageMutationTask = Task {
            await previousMutation?.value
            let result: FileSystemService.ImageMoveResult
            do {
                result = try await fileSystemService.moveImageItems(
                    urlsToMove,
                    into: destinationFolder,
                    createDestinationIfNeeded: true,
                    xmpSidecarService: xmpService,
                    metadataSidecarService: metaService
                )
            } catch is CancellationError {
                reportMoveCancellation(moved: 0, requested: urlsToMove.count)
                return
            } catch FileSystemService.Error.destinationIsNotDirectory {
                presentMoveErrorAlert(message: String(localized: "A file named \"\(name)\" already exists in this folder."))
                return
            } catch {
                presentMoveErrorAlert(message: String(localized: "Failed to create subfolder: \(error.localizedDescription)"))
                return
            }

            let moved = result.movedSourceURLs
            if !moved.isEmpty {
                let relocationPairs = moved.map { sourceURL in
                    (from: sourceURL, to: destinationFolder.appendingPathComponent(sourceURL.lastPathComponent))
                }
                await Self.recordImportLedgerRelocations(relocationPairs)
                images.removeAll { moved.contains($0.url) }
                manualOrder.removeAll { moved.contains($0) }
                pendingMetadataURLs.subtract(moved)
                reindexAfterInventoryChange()
                selectedImageIDs.subtract(moved)
                if let last = lastClickedImageURL, moved.contains(last) {
                    lastClickedImageURL = nil
                }
                onImagesDeleted?(moved)
            }

            if !result.failures.isEmpty {
                presentMoveIssues(result)
            }
            if result.cancellationStoppedRemainingItems {
                reportMoveCancellation(moved: moved.count, requested: urlsToMove.count)
            }

            if result.destinationWasCreated || !moved.isEmpty {
                var subfolders = subfoldersByOpenFolder[folderURL] ?? []
                if !subfolders.contains(destinationFolder) {
                    subfolders.append(destinationFolder)
                    subfolders.sort { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                    subfoldersByOpenFolder[folderURL] = subfolders
                }
                expandFolderInAllSidebarTrees(folderURL)
            }
        }
    }

    func promptMoveSelectedImagesToFolder() {
        guard let folderURL = currentFolderURL else { return }
        guard !selectedImageIDs.isEmpty else { return }

        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        let moveCount = selectedImageIDs.count
        panel.message = moveCount == 1
            ? String(localized: "Choose a destination folder to move 1 file")
            : String(localized: "Choose a destination folder to move \(moveCount) files")
        panel.prompt = String(localized: "Move Here")

        guard panel.runModal() == .OK, let destinationFolder = panel.url else { return }

        // Don't move to the same folder
        if destinationFolder.standardizedFileURL == folderURL.standardizedFileURL {
            presentMoveErrorAlert(message: String(localized: "Destination is the same as the current folder."))
            return
        }

        moveImages(Array(selectedImageIDs), into: destinationFolder)
    }

    /// Moves image files to a destination folder along with their XMP and metadata sidecars.
    /// Silently skips files already in the destination (drag-drop onto own folder is a no-op).
    func moveImages(_ urls: [URL], into destinationFolder: URL) {
        guard prepareMetadataReviewBeforeMutation({ self.moveImages(urls, into: destinationFolder) }) else { return }
        guard !urls.isEmpty else { return }

        let destStd = destinationFolder.standardizedFileURL
        let urlsToMove = urls.filter {
            $0.deletingLastPathComponent().standardizedFileURL != destStd
        }
        guard !urlsToMove.isEmpty else { return }
        pruneFromAutoDevelopQueue(Set(urlsToMove))

        // Cancel any in-flight thumbnail/prefetch work for these URLs before the
        // move so it doesn't resume against the moved-away path and log a flood
        // of IIOImageSource fileExists==false errors.
        for url in urlsToMove {
            thumbnailService.invalidateThumbnail(for: url)
            fullScreenImageCache.invalidateImage(for: url)
        }

        let xmpService = xmpSidecarService
        let metaService = sidecarService

        // Serialize file operations: a new one waits for the running one instead of
        // cancelling it, so a slow move is never silently aborted by a later delete.
        let previousMutation = imageMutationTask
        imageMutationTask = Task {
            await previousMutation?.value
            do {
                let result = try await fileSystemService.moveImageItems(
                    urlsToMove,
                    into: destinationFolder,
                    createDestinationIfNeeded: false,
                    xmpSidecarService: xmpService,
                    metadataSidecarService: metaService
                )

                if !result.movedSourceURLs.isEmpty {
                    let relocationPairs = result.movedSourceURLs.map { sourceURL in
                        (from: sourceURL, to: destinationFolder.appendingPathComponent(sourceURL.lastPathComponent))
                    }
                    await Self.recordImportLedgerRelocations(relocationPairs)
                    images.removeAll { result.movedSourceURLs.contains($0.url) }
                    manualOrder.removeAll { result.movedSourceURLs.contains($0) }
                    pendingMetadataURLs.subtract(result.movedSourceURLs)
                    reindexAfterInventoryChange()
                    selectedImageIDs.subtract(result.movedSourceURLs)
                    if let last = lastClickedImageURL, result.movedSourceURLs.contains(last) {
                        lastClickedImageURL = nil
                    }
                    onImagesDeleted?(result.movedSourceURLs)
                }

                if !result.failures.isEmpty {
                    presentMoveIssues(result)
                }
                if result.cancellationStoppedRemainingItems {
                    reportMoveCancellation(moved: result.movedSourceURLs.count, requested: urlsToMove.count)
                }
            } catch is CancellationError {
                reportMoveCancellation(moved: 0, requested: urlsToMove.count)
            } catch {
                presentMoveErrorAlert(message: String(localized: "Failed to move items: \(error.localizedDescription)"))
            }
        }
    }

    // MARK: - Metadata helpers

    @concurrent
    nonisolated private static func recordImportLedgerRelocations(_ pairs: [(from: URL, to: URL)]) async {
        guard !pairs.isEmpty else { return }
        ImportLedger.recordRelocations(pairs)
    }

    private func reportMoveCancellation(moved: Int, requested: Int) {
        reportFolderOperationError(requested == 1
            ? String(localized: "Move cancelled: \(moved) of 1 photo moved; the rest stayed in place.")
            : String(localized: "Move cancelled: \(moved) of \(requested) photos moved; the rest stayed in place."))
    }

    private func presentMoveIssues(_ result: FileSystemService.ImageMoveResult) {
        let moved = result.movedSourceURLs.count
        let details = result.failures.prefix(5).map {
            "\($0.sourceURL.lastPathComponent): \($0.message)"
        }.joined(separator: "\n")
        let issueCount = result.failures.count
        let movedText = moved == 1
            ? String(localized: "1 photo moved;")
            : String(localized: "\(moved) photos moved;")
        let issueText = issueCount == 1
            ? String(localized: "1 issue needs attention.")
            : String(localized: "\(issueCount) issues need attention.")
        let summary = movedText + " " + issueText
        presentMoveErrorAlert(
            message: summary + "\n\n" + details,
            title: moved == 0 ? String(localized: "Move Failed") : String(localized: "Move Needs Attention")
        )
    }

    private func presentMoveErrorAlert(message: String, title: String = String(localized: "Move Failed")) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: String(localized: "OK"))
        alert.runModal()
    }

    // MARK: - Rename

    func renameSelected() {
        guard prepareMetadataReviewBeforeMutation({ self.renameSelected() }) else { return }
        guard let folderURL = currentFolderURL, !selectedImageIDs.isEmpty else { return }
        let selectedInVisibleOrder = sortedImages.filter { selectedImageIDs.contains($0.url) }
        guard !selectedInVisibleOrder.isEmpty else { return }

        let items = selectedInVisibleOrder.map { image in
            RenamePlanningItem(
                sourceImageURL: image.url,
                context: BatchRenameContext(
                    originalFilename: image.filename,
                    captureDate: Self.renameDate(from: image.metadata?.captureDate),
                    fileCreationDate: image.dateAdded,
                    fileModificationDate: image.dateModified,
                    metadata: Self.renameMetadata(for: image)
                )
            )
        }
        let requestID = UUID()
        let selectedURLs = Set(items.map(\.sourceImageURL))
        let request = VoiceMemoRenamePlanningRequest(
            requestID: requestID,
            folderURL: folderURL,
            items: items
        )
        renamePlanningTask?.cancel()
        renamePlanningRequestID = requestID
        batchRenameSheetRequest = nil
        isPreparingRename = true
        let planningService = voiceMemoRenamePlanningService
        renamePlanningTask = Task { [weak self] in
            let snapshot = await planningService.plan(request)
            guard let self,
                  !Task.isCancelled,
                  self.renamePlanningRequestID == requestID,
                  snapshot.requestID == requestID,
                  snapshot.folderURL == folderURL else { return }
            self.renamePlanningTask = nil
            self.renamePlanningRequestID = nil
            self.isPreparingRename = false
            guard self.currentFolderURL == folderURL,
                  self.selectedImageIDs == selectedURLs else {
                self.errorMessage = String(localized: "Rename was not opened because the folder or selection changed while it was being prepared. Choose Rename… again.")
                return
            }
            switch snapshot.completion {
            case .complete:
                guard snapshot.items.count == items.count else {
                    self.errorMessage = String(localized: "Rename could not be prepared for every selected photo. Choose Rename… again.")
                    return
                }
                self.batchRenameSheetRequest = BatchRenameSheetRequest(
                    folderURL: folderURL,
                    items: snapshot.items
                )
            case .cancelled:
                return
            case .failed(_, let message):
                self.errorMessage = message
            }
        }
    }

    private func cancelRenamePlanning() {
        renamePlanningTask?.cancel()
        renamePlanningTask = nil
        renamePlanningRequestID = nil
        isPreparingRename = false
    }

    /// Applies only the executor's successful source→destination mapping. Building a complete
    /// replacement array first makes cycles (A↔B) safe and avoids transient duplicate URL keys.
    /// `dismissSheet` is false when app-reference reassociation needs review: the sheet stays
    /// open to show that report and the user closes it.
    func applySuccessfulRename(_ presentation: BatchRenameExecutionPresentation, dismissSheet: Bool = true) {
        guard presentation.status == .succeeded else { return }
        defer { endRenameQuiescence() }
        let mapping = Dictionary(uniqueKeysWithValues: presentation.mappings.map {
            ($0.sourceURL.standardizedFileURL, $0.destinationURL.standardizedFileURL)
        })
        guard !mapping.isEmpty else {
            if dismissSheet { batchRenameSheetRequest = nil }
            return
        }

        let projectedState = BatchRenameBrowserURLState(
            selectedURLs: selectedImageIDs,
            lastClickedURL: lastClickedImageURL,
            manualOrder: manualOrder
        ).applying(presentation.mappings)
        func mappedURL(_ url: URL) -> URL {
            mapping[url.standardizedFileURL] ?? url
        }
        pendingMetadataURLs = Set(pendingMetadataURLs.map(mappedURL))
        lastRefreshModifiedURLs = Set(lastRefreshModifiedURLs.map(mappedURL))
        draggedImageURLs = Set(draggedImageURLs.map(mappedURL))
        pruneFromAutoDevelopQueue(Set(mapping.keys))
        images = images.map { image in
            guard let destination = mapping[image.url.standardizedFileURL],
                  destination != image.url.standardizedFileURL else { return image }
            return ImageFile(url: destination, relocating: image)
        }
        manualOrder = projectedState.manualOrder
        selectedImageIDs = projectedState.selectedURLs
        lastClickedImageURL = projectedState.lastClickedURL
        // While a metadata load suppresses the images cascade the didSet keeps the old URL
        // keys, so the grid would keep showing (and failing to select) the pre-rename names.
        if suppressImagesCascade {
            reindexAfterInventoryChange()
        }

        for pair in presentation.mappings {
            for url in [pair.sourceURL, pair.destinationURL] {
                thumbnailService.invalidateThumbnail(for: url)
                fullScreenImageCache.invalidateImage(for: url)
                Task { await C2PASigningService.invalidateValidationCache(for: url) }
            }
        }
        rebuildNow()
        if dismissSheet { batchRenameSheetRequest = nil }
    }

    /// A failed or cancelled multi-file operation is authoritative only about its residual report.
    /// Invalidate every plausible key and rescan the folder instead of projecting planned paths.
    func recoverAfterRenameFailure(
        _ result: RenameExecutionResult,
        request: BatchRenameSheetRequest
    ) {
        defer { endRenameQuiescence() }
        var affectedURLs = Set(request.items.map { $0.sourceImageURL.standardizedFileURL })
        for bundle in result.bundles {
            if let destination = bundle.destinationImageURL {
                affectedURLs.insert(destination.standardizedFileURL)
            }
        }
        for residual in result.residuals {
            affectedURLs.insert(residual.expectedSourceURL.standardizedFileURL)
            affectedURLs.insert(residual.intendedDestinationURL.standardizedFileURL)
            affectedURLs.insert(residual.temporaryURL.standardizedFileURL)
            if let current = residual.currentURL { affectedURLs.insert(current.standardizedFileURL) }
        }
        for url in affectedURLs {
            thumbnailService.invalidateThumbnail(for: url)
            fullScreenImageCache.invalidateImage(for: url)
            Task { await C2PASigningService.invalidateValidationCache(for: url) }
        }
        guard currentFolderURL?.standardizedFileURL == request.folderURL.standardizedFileURL else { return }
        loadFolder(url: request.folderURL, revealInSidebar: false)
    }

    private static func renameMetadata(for image: ImageFile) -> [BatchRenameMetadataField: String] {
        let metadata = image.metadata
        var values: [BatchRenameMetadataField: String] = [:]
        values[.title] = metadata?.title
        values[.creator] = metadata.flatMap { $0.creators.isEmpty ? nil : $0.creators.joined(separator: ", ") }
        values[.creatorJobTitle] = metadata?.creatorJobTitle
        values[.jobID] = metadata?.jobId
        values[.event] = metadata?.event
        values[.city] = metadata?.city
        values[.country] = metadata?.country
        values[.countryCode] = metadata?.countryCode
        values[.rating] = String(image.starRating.rawValue)
        // File-name data: stable English label names, never the UI language.
        values[.colorLabel] = image.colorLabel == .none ? "None" : image.colorLabel.rawValue
        return values
    }

    private static let renameISO8601Formatter = ISO8601DateFormatter()
    private static let renameDateFormatters: [DateFormatter] = [
        "yyyy:MM:dd HH:mm:ss",
        "yyyy-MM-dd HH:mm:ss",
        "yyyy-MM-dd"
    ].map { format in
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = format
        return formatter
    }

    private static func renameDate(from value: String?) -> Date? {
        guard let value, !value.isEmpty else { return nil }
        if let date = renameISO8601Formatter.date(from: value) { return date }
        for formatter in renameDateFormatters {
            if let date = formatter.date(from: value) { return date }
        }
        return nil
    }

    // MARK: - Duplicate

    func duplicateSelectedImages() {
        guard prepareMetadataReviewBeforeMutation({ self.duplicateSelectedImages() }) else { return }
        guard let folderURL = currentFolderURL, !selectedImageIDs.isEmpty else { return }

        let sorted = sortedImages.filter { selectedImageIDs.contains($0.url) }
        let requests = sorted.map { FileSystemService.DuplicateRequest(source: $0) }
        let metaService = sidecarService

        // Serialize file operations: a new one waits for the running one instead of
        // cancelling it, so a slow move is never silently aborted by a later delete.
        let previousMutation = imageMutationTask
        imageMutationTask = Task {
            await previousMutation?.value
            let result = await fileSystemService.duplicateImages(
                requests,
                in: folderURL,
                metadataSidecarService: metaService
            )
            if let firstFailure = result.failures.first {
                let name = firstFailure.sourceURL.lastPathComponent
                let otherCount = result.failures.count - 1
                if otherCount == 0 {
                    errorMessage = String(localized: "Couldn’t fully duplicate \(name): \(firstFailure.message)")
                } else if otherCount == 1 {
                    errorMessage = String(localized: "Couldn’t fully duplicate \(name) and 1 other operation: \(firstFailure.message)")
                } else {
                    errorMessage = String(localized: "Couldn’t fully duplicate \(name) and \(otherCount) other operations: \(firstFailure.message)")
                }
            }
            // A queued duplicate can finish after the user opened another folder; the
            // copies are on disk there and appear when that folder is shown again.
            guard currentFolderURL == folderURL else { return }
            let completedBySource = Dictionary(uniqueKeysWithValues: result.completed.map {
                ($0.sourceURL, $0.duplicate)
            })
            var newSelectionURLs: Set<URL> = []

            // Build one replacement array so multiple duplicates are inserted deterministically
            // and no stale pre-await indices can target the wrong image.
            // A folder auto-refresh can land while the copies are still being written and
            // already list the first finished copy; inserting it again would put one URL in
            // `images` twice and trap the URL index (`Dictionary(uniqueKeysWithValues:)`).
            let existingURLs = Set(images.map(\.url))
            var updatedImages: [ImageFile] = []
            updatedImages.reserveCapacity(images.count + result.completed.count)
            for image in images {
                updatedImages.append(image)
                if let duplicate = completedBySource[image.url] {
                    newSelectionURLs.insert(duplicate.url)
                    if !existingURLs.contains(duplicate.url) {
                        updatedImages.append(duplicate)
                    }
                }
            }
            images = updatedImages

            // Update manual order — single-pass O(N+M) rebuild instead of O(N*M) repeated scans.
            // An empty manual order means "name order" and must stay empty.
            let duplicateURLBySource = completedBySource.mapValues(\.url)
            if !manualOrder.isEmpty {
                let orderedURLs = Set(manualOrder)
                var newManualOrder: [URL] = []
                newManualOrder.reserveCapacity(manualOrder.count + result.completed.count)
                for url in manualOrder {
                    newManualOrder.append(url)
                    if let duplicateURL = duplicateURLBySource[url],
                       !orderedURLs.contains(duplicateURL) {
                        newManualOrder.append(duplicateURL)
                    }
                }
                let addedURLs = Set(newManualOrder)
                for completion in result.completed where !addedURLs.contains(completion.duplicate.url) {
                    newManualOrder.append(completion.duplicate.url)
                }
                manualOrder = newManualOrder
            }
            reindexAfterInventoryChange()

            selectedImageIDs = newSelectionURLs
            lastClickedImageURL = newSelectionURLs.first
        }
    }

    // MARK: - Background Batch Auto Draft

    private func pruneFromAutoDevelopQueue(_ urls: Set<URL>) {
        guard !urls.isEmpty else { return }
        let standardized = Set(urls.map(\.standardizedFileURL))
        let beforeCount = pendingAutoDevelopQueue.count
        pendingAutoDevelopQueue.removeAll { standardized.contains($0.target.url.standardizedFileURL) }
        queuedAutoDevelopURLs = queuedAutoDevelopURLs.filter { !standardized.contains($0.standardizedFileURL) }
        let removedCount = beforeCount - pendingAutoDevelopQueue.count
        if removedCount > 0 {
            autoDevelopTotalCount = max(autoDevelopCompletedCount, autoDevelopTotalCount - removedCount)
            if isRunningAutoDevelopBatch {
                autoDevelopBatchProgress = AutoDevelopBatchProgress(
                    completed: autoDevelopCompletedCount,
                    total: autoDevelopTotalCount,
                    currentFilename: autoDevelopCurrentFilename,
                    actionName: autoDevelopCurrentActionName
                )
            }
        }
    }

    func cancelAutoDevelopBatch() {
        let wasRunning = isRunningAutoDevelopBatch
        let completed = autoDevelopCompletedCount
        let total = autoDevelopTotalCount
        let handlers = autoDevelopCompletionHandlers
        autoDevelopBatchGeneration &+= 1
        pendingAutoDevelopQueue.removeAll()
        queuedAutoDevelopURLs.removeAll()
        activeAutoDevelopURL = nil
        autoDevelopBatchProgress = nil
        autoDevelopCompletionHandlers.removeAll()
        autoDevelopPhotoUpdatedHandler = nil
        hasMultiFolderAutoDevelopBatch = false
        let taskToCancel = autoDevelopBatchTask
        autoDevelopBatchTask = nil
        taskToCancel?.cancel()

        if wasRunning, !handlers.isEmpty {
            let result = BatchOperationResult(
                title: autoDevelopCurrentActionName,
                outcome: .cancelled,
                successCount: completed,
                totalCount: total,
                failures: [],
                copyFailureFilenames: [],
                overlayFailureFilenames: [],
                sourceFolderURL: currentFolderURL
            )
            for handler in handlers {
                handler(result)
            }
        }
    }

    func runAutoDevelopBatch(
        options: AutoDevelopDraftOptions = .all,
        shouldSkipPhoto: (@MainActor (URL) -> Bool)? = nil,
        onPhotoUpdated: (@MainActor (URL, CameraRawSettings?, AutoDevelopBatchPersistenceResult?) -> Void)? = nil,
        onComplete: (@MainActor (BatchOperationResult) -> Void)? = nil
    ) {
        guard prepareMetadataReviewBeforeMutation({
            self.runAutoDevelopBatch(
                options: options,
                shouldSkipPhoto: shouldSkipPhoto,
                onPhotoUpdated: onPhotoUpdated,
                onComplete: onComplete
            )
        }) else { return }

        let selectedInOrder = visibleImages.filter { selectedImageIDs.contains($0.url) }
        let fallbackSelection = selectedInOrder.isEmpty ? selectedImages : selectedInOrder
        let editableImages = fallbackSelection.filter { $0.isImageFile && !$0.isICloudDownloadPending }

        guard !editableImages.isEmpty else {
            let hasPendingCloud = fallbackSelection.contains(where: \.isICloudDownloadPending)
            fileOperationNotice = FileOperationNotice(
                message: hasPendingCloud
                    ? String(localized: "Wait for iCloud photos to finish downloading before running Auto Draft.")
                    : String(localized: "Select at least one supported photo to run Auto Draft."),
                systemImage: "info.circle"
            )
            return
        }

        let targets = editableImages.map { image in
            AutoDevelopBatchTarget(
                url: image.url,
                exifOrientation: image.exifOrientation,
                existingCameraRaw: image.cameraRawSettings,
                developSettingsLoaded: image.developSettingsLoaded,
                isICloudDownloadPending: image.isICloudDownloadPending
            )
        }
        enqueueAutoDevelopTargets(
            targets,
            options: options,
            sourceFolderURL: currentFolderURL,
            notifyOnAlreadyQueued: true,
            shouldSkipPhoto: shouldSkipPhoto,
            onPhotoUpdated: onPhotoUpdated,
            onComplete: onComplete
        )
    }

    /// Enqueues explicit photo URLs (e.g., newly imported photos) into this pane's background
    /// Auto Draft queue. Returns `true` if items were queued (or attached to an active batch),
    /// or `false` if nothing could be queued so callers know `onComplete` will not fire later.
    @discardableResult
    func enqueueAutoDevelopBatch(
        urls: [URL],
        options: AutoDevelopDraftOptions = .all,
        sourceFolderURL: URL? = nil,
        shouldSkipPhoto: (@MainActor (URL) -> Bool)? = nil,
        onPhotoUpdated: (@MainActor (URL, CameraRawSettings?, AutoDevelopBatchPersistenceResult?) -> Void)? = nil,
        onComplete: (@MainActor (BatchOperationResult) -> Void)? = nil
    ) -> Bool {
        let targets = urls.compactMap { url -> AutoDevelopBatchTarget? in
            guard SupportedImageFormats.isSupported(url: url) else { return nil }
            if let existing = image(at: url) {
                guard !existing.isICloudDownloadPending else { return nil }
                return AutoDevelopBatchTarget(
                    url: url,
                    exifOrientation: existing.exifOrientation,
                    existingCameraRaw: existing.cameraRawSettings,
                    developSettingsLoaded: existing.developSettingsLoaded,
                    isICloudDownloadPending: false
                )
            }
            return AutoDevelopBatchTarget(url: url)
        }
        guard !targets.isEmpty else { return false }
        let distinctFolders = Set(targets.map { $0.url.deletingLastPathComponent().standardizedFileURL })
        if distinctFolders.count > 1 {
            hasMultiFolderAutoDevelopBatch = true
        }
        return enqueueAutoDevelopTargets(
            targets,
            options: options,
            sourceFolderURL: sourceFolderURL ?? currentFolderURL,
            notifyOnAlreadyQueued: false,
            shouldSkipPhoto: shouldSkipPhoto,
            onPhotoUpdated: onPhotoUpdated,
            onComplete: onComplete
        )
    }

    @discardableResult
    private func enqueueAutoDevelopTargets(
        _ targets: [AutoDevelopBatchTarget],
        options: AutoDevelopDraftOptions,
        sourceFolderURL: URL?,
        notifyOnAlreadyQueued: Bool,
        shouldSkipPhoto: (@MainActor (URL) -> Bool)?,
        onPhotoUpdated: (@MainActor (URL, CameraRawSettings?, AutoDevelopBatchPersistenceResult?) -> Void)?,
        onComplete: (@MainActor (BatchOperationResult) -> Void)?
    ) -> Bool {
        // Deduplicate against already queued or currently processing photos.
        var newItems: [AutoDevelopBatchQueueItem] = []
        newItems.reserveCapacity(targets.count)
        for target in targets {
            guard !queuedAutoDevelopURLs.contains(target.url),
                  activeAutoDevelopURL != target.url else { continue }
            queuedAutoDevelopURLs.insert(target.url)
            newItems.append(AutoDevelopBatchQueueItem(target: target, options: options))
        }

        guard !newItems.isEmpty else {
            if notifyOnAlreadyQueued {
                fileOperationNotice = FileOperationNotice(
                    message: String(localized: "Selected photos are already in the Auto Draft queue."),
                    systemImage: "wand.and.stars"
                )
            }
            return false
        }

        if let onPhotoUpdated {
            autoDevelopPhotoUpdatedHandler = onPhotoUpdated
        }
        if let onComplete {
            autoDevelopCompletionHandlers.append(onComplete)
        }

        // If a batch is already running, append smoothly to the live queue!
        if isRunningAutoDevelopBatch {
            pendingAutoDevelopQueue.append(contentsOf: newItems)
            autoDevelopTotalCount += newItems.count
            autoDevelopBatchProgress = AutoDevelopBatchProgress(
                completed: autoDevelopCompletedCount,
                total: autoDevelopTotalCount,
                currentFilename: autoDevelopCurrentFilename,
                actionName: autoDevelopCurrentActionName
            )
            let added = newItems.count
            fileOperationNotice = FileOperationNotice(
                message: added == 1
                    ? String(localized: "Added 1 photo to Auto Draft queue.")
                    : String(localized: "Added \(added) photos to Auto Draft queue."),
                systemImage: "wand.and.stars"
            )
            return true
        }

        autoDevelopBatchGeneration &+= 1
        let generation = autoDevelopBatchGeneration
        pendingAutoDevelopQueue = newItems
        autoDevelopCompletedCount = 0
        autoDevelopTotalCount = newItems.count
        autoDevelopCurrentFilename = newItems[0].target.url.lastPathComponent
        autoDevelopCurrentActionName = options.actionName
        autoDevelopBatchProgress = AutoDevelopBatchProgress(
            completed: 0,
            total: autoDevelopTotalCount,
            currentFilename: autoDevelopCurrentFilename,
            actionName: autoDevelopCurrentActionName
        )

        let vlmBackend = AutoDevelopVLMAdvisor.resolveConfiguredVisionBackend()
        let batchService = AutoDevelopBatchService.live(
            metadataReadService: metadataReadService,
            writeEngine: writeEngine,
            xmpSidecarService: xmpSidecarService,
            allowsCredentialedEmbed: MetadataWritePreset.current == .simple,
            vlmBackend: vlmBackend
        )

        final class WeakOwnerBox: @unchecked Sendable {
            weak var value: BrowserViewModel?
            init(_ value: BrowserViewModel) { self.value = value }
        }
        let ownerBox = WeakOwnerBox(self)

        autoDevelopBatchTask = Task { @MainActor in
            var successCount = 0
            var failures: [BatchOperationResult.Failure] = []
            var sawFast = false
            var sawAdvanced = false

            // Re-check `pendingAutoDevelopQueue` after each `runQueue` drain so items appended
            // across the final suspension boundary are never dropped.
            while !Task.isCancelled {
                _ = await batchService.runQueue(
                    nextItem: {
                        await MainActor.run { () -> AutoDevelopBatchQueueItem? in
                            guard let owner = ownerBox.value,
                                  owner.autoDevelopBatchGeneration == generation else {
                                return nil
                            }
                            while !owner.pendingAutoDevelopQueue.isEmpty {
                                let next = owner.pendingAutoDevelopQueue.removeFirst()
                                owner.queuedAutoDevelopURLs.remove(next.target.url)
                                if shouldSkipPhoto?(next.target.url) == true {
                                    owner.autoDevelopCompletedCount += 1
                                    continue
                                }
                                owner.activeAutoDevelopURL = next.target.url
                                owner.autoDevelopCurrentFilename = next.target.url.lastPathComponent
                                owner.autoDevelopCurrentActionName = next.options.actionName
                                if next.options.mode == .advanced { sawAdvanced = true } else { sawFast = true }
                                owner.autoDevelopBatchProgress = AutoDevelopBatchProgress(
                                    completed: owner.autoDevelopCompletedCount,
                                    total: owner.autoDevelopTotalCount,
                                    currentFilename: owner.autoDevelopCurrentFilename,
                                    actionName: owner.autoDevelopCurrentActionName
                                )
                                return next
                            }
                            owner.activeAutoDevelopURL = nil
                            return nil
                        }
                    },
                    onPhotoCompleted: { _, outcome in
                        await MainActor.run {
                            guard let owner = ownerBox.value,
                                  owner.autoDevelopBatchGeneration == generation else { return }
                            owner.activeAutoDevelopURL = nil
                            owner.autoDevelopCompletedCount += 1
                            if outcome.succeeded {
                                successCount += 1
                                owner.recentAutoDevelopModifiedURLs.insert(outcome.url)
                                owner.updateImagesInPlace([outcome.url]) { image in
                                    image.cameraRawSettings = outcome.inMemorySettings
                                    image.hasDevelopEdits = outcome.inMemorySettings?.hasEffectiveEdits == true
                                    image.hasCropEdits = outcome.inMemorySettings?.crop?.isEffectiveCrop == true
                                    image.developSettingsLoaded = true
                                }
                                owner.thumbnailService.invalidateEditedThumbnail(for: outcome.url)
                                owner.fullScreenImageCache.invalidateEditedImage(for: outcome.url)
                                owner.autoDevelopPhotoUpdatedHandler?(outcome.url, outcome.persistedSettings, outcome.persistenceResult)
                            } else if !outcome.wasCancelled {
                                failures.append(
                                    BatchOperationResult.Failure(
                                        filename: outcome.url.lastPathComponent,
                                        url: outcome.url,
                                        reason: outcome.failureReason
                                    )
                                )
                            }
                            owner.autoDevelopBatchProgress = AutoDevelopBatchProgress(
                                completed: owner.autoDevelopCompletedCount,
                                total: owner.autoDevelopTotalCount,
                                currentFilename: outcome.url.lastPathComponent,
                                actionName: owner.autoDevelopCurrentActionName
                            )
                        }
                    }
                )

                guard let owner = ownerBox.value, owner.autoDevelopBatchGeneration == generation else { return }
                if !Task.isCancelled && !owner.pendingAutoDevelopQueue.isEmpty {
                    continue
                }
                break
            }

            guard let owner = ownerBox.value, owner.autoDevelopBatchGeneration == generation else { return }
            let wasCancelled = Task.isCancelled
            let total = owner.autoDevelopTotalCount
            let handlers = owner.autoDevelopCompletionHandlers
            owner.pendingAutoDevelopQueue.removeAll()
            owner.queuedAutoDevelopURLs.removeAll()
            owner.activeAutoDevelopURL = nil
            owner.autoDevelopBatchProgress = nil
            owner.autoDevelopBatchTask = nil
            owner.autoDevelopCompletionHandlers.removeAll()
            owner.autoDevelopPhotoUpdatedHandler = nil
            owner.hasMultiFolderAutoDevelopBatch = false

            let batchTitle: String = {
                if sawAdvanced && !sawFast { return String(localized: "Auto Draft (Advanced)") }
                return String(localized: "Auto Draft")
            }()
            let outcome: BatchOperationResult.Outcome
            if wasCancelled {
                outcome = .cancelled
            } else if !failures.isEmpty {
                outcome = .partial
            } else {
                outcome = .success
            }
            let result = BatchOperationResult(
                title: batchTitle,
                outcome: outcome,
                successCount: successCount,
                totalCount: total,
                failures: failures,
                copyFailureFilenames: [],
                overlayFailureFilenames: [],
                sourceFolderURL: sourceFolderURL
            )
            for handler in handlers {
                handler(result)
            }
        }
        return true
    }

    // MARK: - Reset All Edits

    var showResetEditsConfirmation = false

    func confirmResetAllEdits() {
        guard selectedImageIDs.contains(where: { url in
            guard let index = validImageIndex(for: url) else { return false }
            return images[index].hasDevelopEdits || images[index].hasCropEdits
        }) else { return }
        showResetEditsConfirmation = true
    }

    func resetAllEditsOnSelected() {
        guard prepareMetadataReviewBeforeMutation({ self.resetAllEditsOnSelected() }) else { return }
        let urls = Array(selectedImageIDs)
        guard !urls.isEmpty else { return }
        let urlSet = Set(urls)
        // Remove the reset targets from any queued Auto Draft batch; only cancel and await an
        // in-flight Auto Draft task if it is actively mutating one of the selected photos.
        pruneFromAutoDevelopQueue(urlSet)
        let activeAutoDraftToWait: Task<Void, Never>?
        if let active = activeAutoDevelopURL, urlSet.contains(active) {
            activeAutoDraftToWait = autoDevelopBatchTask
            cancelAutoDevelopBatch()
        } else {
            activeAutoDraftToWait = nil
        }

        // Immediately update in-memory state for visual feedback, keeping what was there so a
        // photo whose reset can't be written gets its edits back instead of looking reset.
        var previousStates: [URL: ResetEditsPreviousState] = [:]
        updateImagesInPlace(urls) { image in
            previousStates[image.url] = ResetEditsPreviousState(
                cameraRawSettings: image.cameraRawSettings,
                hasDevelopEdits: image.hasDevelopEdits,
                hasCropEdits: image.hasCropEdits,
                cropRegion: image.cropRegion)
            image.cameraRawSettings = nil
            image.hasDevelopEdits = false
            image.hasCropEdits = false
            image.cropRegion = nil
        }
        for url in urls where previousStates[url] != nil {
            thumbnailService.invalidateThumbnail(for: url)
            // Drop the rendered (edited) full-screen entries too — otherwise the
            // full-screen viewer can serve a cached image still carrying the old
            // edits if it's reopened before the async XMP rewrite lands.
            fullScreenImageCache.invalidateEditedImage(for: url)
        }

        let previousReset = resetEditsTask
        resetEditsTask = Task {
            await previousReset?.value
            await activeAutoDraftToWait?.value
            var failures: [URL: Error] = [:]
            var refusalMessage: String?
            // Clear CRS from the XMP sidecar for EVERY file (not just RAW). Develop edits now
            // persist to the sidecar during editing for non-RAW too (the sidecar is authoritative
            // and wins over embedded crs on load), so a reset that only cleared the embedded file
            // crs would leave the sidecar's develop behind and resurface it on next load.
            // The shared URL transaction keeps this reset from erasing a concurrent caption write.
            for url in urls {
                do {
                    try await xmpSidecarService.saveCameraRawOnlySerialized(
                        nil,
                        orientation: nil,
                        for: url
                    )
                } catch {
                    logger.error("Failed to clear CRS from XMP sidecar for \(url.lastPathComponent): \(error.localizedDescription)")
                    failures[url] = error
                }
            }

            // Write cleared CRS fields to XMP in the image files
            var clearFields: [MetadataFieldKey: String] = [:]
            clearFields[.crsVersion] = ""
            clearFields[.crsProcessVersion] = ""
            clearFields[.crsWhiteBalance] = ""
            clearFields[.crsTemperature] = ""
            clearFields[.crsTint] = ""
            clearFields[.crsIncrementalTemperature] = ""
            clearFields[.crsIncrementalTint] = ""
            clearFields[.crsExposure2012] = ""
            clearFields[.crsContrast2012] = ""
            clearFields[.crsHighlights2012] = ""
            clearFields[.crsShadows2012] = ""
            clearFields[.crsWhites2012] = ""
            clearFields[.crsBlacks2012] = ""
            clearFields[.crsSaturation] = ""
            clearFields[.crsVibrance] = ""
            clearFields[.aaphotoGlobalDensity] = ""
            clearFields[.aaphotoHighlightReconstruction] = ""
            clearFields[.aaphotoRAWDecodeProfile] = ""
            clearFields[.crsSharpness] = ""
            clearFields[.crsClarity2012] = ""
            clearFields[.crsDehaze] = ""
            clearFields[.crsHasSettings] = "False"
            clearFields[.crsCropTop] = ""
            clearFields[.crsCropLeft] = ""
            clearFields[.crsCropBottom] = ""
            clearFields[.crsCropRight] = ""
            clearFields[.crsCropAngle] = ""
            clearFields[.crsHasCrop] = ""
            clearFields[.crsCropConstrainToWarp] = ""
            clearFields[.crsCropConstrainToUnitSquare] = ""
            clearFields[.crsHDREditMode] = ""
            clearFields[.crsHDRMaxValue] = ""
            clearFields[.crsSDRBrightness] = ""
            clearFields[.crsSDRContrast] = ""
            clearFields[.crsSDRClarity] = ""
            clearFields[.crsSDRHighlights] = ""
            clearFields[.crsSDRShadows] = ""
            clearFields[.crsSDRWhites] = ""
            clearFields[.crsSDRBlend] = ""

            // Replace the whole crs block: clears masks, tone curves, and any
            // settings ACR wrote that the app doesn't manage — a reset means
            // no develop settings remain, whoever authored them.
            let structuredData = StructuredWriteData(masks: [], watermarkLayers: [], replaceCameraRawBlock: true)

            // RAW files keep their CRS in the XMP sidecar (cleared above) — never embed
            // into the RAW container, which corrupts proprietary maker data (e.g. Sony's
            // SR2Private WB block) and breaks the decode. Only write into non-RAW files.
            // A file whose sidecar couldn't be cleared is skipped: its sidecar would win anyway.
            let fileURLs = urls.filter { !SupportedImageFormats.isRaw(url: $0) && failures[$0] == nil }
            if !fileURLs.isEmpty {
                do {
                    // Camera Raw-only: no descriptive rewrite, refused (not degraded) when the file's
                    // metadata wouldn't fit or, outside Simple, when it carries Content Credentials.
                    let report = try await writeEngine.writeDevelopFields(clearFields, to: fileURLs,
                        structuredData: structuredData,
                        allowsCredentialedEmbed: MetadataWritePreset.current == .simple)
                    refusalMessage = report.message
                    for url in report.refusedForContentCredentials + report.refusedForMetadataSize
                        + report.refusedForRoundTripMismatch {
                        failures[url] = failures[url] ?? DevelopEmbedRefusedError(report: report)
                    }
                } catch {
                    logger.error("Failed to clear camera raw XMP fields: \(error.localizedDescription)")
                    // The engine stops at the first failing file; the earlier ones may be reset,
                    // but reporting all of them as unreset is the safe side (a retry is harmless).
                    for url in fileURLs where failures[url] == nil { failures[url] = error }
                }
            }
            restoreDevelopStateAfterFailedReset(failures: failures, previousStates: previousStates,
                                                refusalMessage: refusalMessage)
        }
    }

    /// What Reset All Edits cleared in memory, restored for photos whose reset wasn't written.
    private struct ResetEditsPreviousState {
        let cameraRawSettings: CameraRawSettings?
        let hasDevelopEdits: Bool
        let hasCropEdits: Bool
        let cropRegion: ThumbnailCropRegion?
    }

    private func restoreDevelopStateAfterFailedReset(
        failures: [URL: Error],
        previousStates: [URL: ResetEditsPreviousState],
        refusalMessage: String?
    ) {
        guard !failures.isEmpty else { return }
        var restoredURLs: [URL] = []
        updateImagesInPlace(failures.keys) { image in
            guard let previous = previousStates[image.url],
                  // Leave a photo alone if it was edited again since the reset.
                  image.cameraRawSettings == nil, !image.hasDevelopEdits,
                  !image.hasCropEdits else { return }
            image.cameraRawSettings = previous.cameraRawSettings
            image.hasDevelopEdits = previous.hasDevelopEdits
            image.hasCropEdits = previous.hasCropEdits
            image.cropRegion = previous.cropRegion
            restoredURLs.append(image.url)
        }
        for url in restoredURLs {
            thumbnailService.invalidateThumbnail(for: url)
            fullScreenImageCache.invalidateEditedImage(for: url)
        }
        // Refusals carry their own explanation; other failures get the photo and the cause.
        let unexplained = failures.filter { !($0.value is DevelopEmbedRefusedError) }
            .sorted { $0.key.lastPathComponent.localizedStandardCompare($1.key.lastPathComponent) == .orderedAscending }
        var parts: [String] = []
        if !unexplained.isEmpty {
            let names = unexplained.map(\.key.lastPathComponent).joined(separator: ", ")
            let cause = UserFacingErrorCause.sentence(for: unexplained[0].value)
            parts.append(String(localized: "Couldn't reset \(names). \(cause) Their edits are kept."))
        }
        if let refusalMessage { parts.append(refusalMessage) }
        let resetDetails = parts.joined(separator: " ")
        errorMessage = String(localized: "Reset All Edits: \(resetDetails)")
    }

    /// Waits for Reset All Edits writes, including resets queued while waiting.
    func waitForResetAllEdits() async {
        while let task = resetEditsTask {
            await task.value
            if resetEditsTask == task { return }
        }
    }

    // MARK: - Remove All IPTC Metadata

    enum RemoveIPTCMode {
        /// No XMP sidecars found — simple confirmation
        case noSidecars
        /// XMP sidecars exist — let user choose what to remove
        case hasSidecars
    }

    var showRemoveIPTCConfirmation = false
    var showRemoveIPTCSidecarChoice = false
    private(set) var removeIPTCSelectedURLs: [URL] = []

    func confirmRemoveAllIPTC() {
        guard !selectedImageIDs.isEmpty else { return }
        let urls = Array(selectedImageIDs)
        removeIPTCSelectedURLs = urls
        let sidecarURLs = urls.map { xmpSidecarService.sidecarURL(for: $0) }
        let requestID = UUID()
        removeIPTCPreflightRequestID = requestID
        removeIPTCPreflightTask?.cancel()
        removeIPTCPreflightTask = Task { [weak self, fileSystemService] in
            let snapshot = await fileSystemService.sidecarPresenceSnapshot(for: sidecarURLs)
            guard let self, self.removeIPTCPreflightRequestID == requestID else { return }
            self.removeIPTCPreflightRequestID = nil
            guard self.selectedImageIDs == Set(urls),
                  self.removeIPTCSelectedURLs == urls,
                  snapshot.completion == .complete
            else { return }
            if snapshot.hasAnySidecar {
                self.showRemoveIPTCSidecarChoice = true
            } else {
                self.showRemoveIPTCConfirmation = true
            }
        }
    }

    func removeIPTCFromImageFiles(onComplete: (() -> Void)? = nil) {
        guard prepareMetadataReviewBeforeMutation({ self.removeIPTCFromImageFiles(onComplete: onComplete) }) else { return }
        guard let folderURL = currentFolderURL else { return }
        let urls = removeIPTCSelectedURLs

        let priorTask = removeIPTCTask
        removeIPTCTask = Task {
            await priorTask?.value
            guard await removeIPTCFromImageFiles(urls, folderURL: folderURL) else { return }
            onComplete?()
        }
    }

    func removeIPTCFromXMPSidecars(onComplete: (() -> Void)? = nil) {
        guard prepareMetadataReviewBeforeMutation({ self.removeIPTCFromXMPSidecars(onComplete: onComplete) }) else { return }
        let urls = removeIPTCSelectedURLs

        let priorTask = removeIPTCTask
        removeIPTCTask = Task {
            await priorTask?.value
            for url in urls {
                do {
                    try await xmpSidecarService.stripIPTCFromSidecarSerialized(for: url)
                } catch {
                    errorMessage = String(localized: "Failed to remove IPTC metadata from \(url.lastPathComponent): \(error.localizedDescription)")
                    return
                }
            }
            onComplete?()
        }
    }

    func removeIPTCFromBoth(onComplete: (() -> Void)? = nil) {
        guard prepareMetadataReviewBeforeMutation({ self.removeIPTCFromBoth(onComplete: onComplete) }) else { return }
        guard let folderURL = currentFolderURL else { return }
        let urls = removeIPTCSelectedURLs

        let priorTask = removeIPTCTask
        removeIPTCTask = Task {
            await priorTask?.value
            for url in urls {
                do {
                    try await xmpSidecarService.stripIPTCFromSidecarSerialized(for: url)
                } catch {
                    errorMessage = String(localized: "Failed to remove IPTC metadata from \(url.lastPathComponent): \(error.localizedDescription)")
                    return
                }
            }
            guard await removeIPTCFromImageFiles(urls, folderURL: folderURL) else { return }
            onComplete?()
        }
    }

    private func removeIPTCFromImageFiles(_ urls: [URL], folderURL: URL) async -> Bool {
        do {
            try await writeEngine.stripIPTCAndXMP(from: urls)
        } catch {
            errorMessage = String(localized: "Failed to remove IPTC metadata: \(error.localizedDescription)")
            return false
        }

        var draftsKept: [URL] = []
        var draftError: Error?
        for url in urls {
            do {
                try await sidecarService.deleteSidecarSerialized(for: url, in: folderURL)
                if let index = validImageIndex(for: url) {
                    images[index].starRating = .none
                    images[index].colorLabel = .none
                    images[index].metadata = nil
                    images[index].personShown = []
                    images[index].keywords = []
                    images[index].hasPendingMetadataChanges = false
                    images[index].pendingFieldNames = []
                }
            } catch {
                if let index = validImageIndex(for: url) {
                    images[index].starRating = .none
                    images[index].colorLabel = .none
                    images[index].metadata = nil
                    images[index].personShown = []
                    images[index].keywords = []
                }
                // The pending draft is still on disk and comes back on reload: keep showing it.
                draftsKept.append(url)
                draftError = draftError ?? error
            }
        }
        if let draftError {
            let names = draftsKept.map(\.lastPathComponent).joined(separator: ", ")
            errorMessage = String(localized: "Removed the metadata from the files, but couldn't discard the unsaved edits for \(names). \(UserFacingErrorCause.sentence(for: draftError))")
        }
        return true
    }

    // MARK: - Similarity Sort

    private static func similarityNameOrder(_ lhs: ImageFile, _ rhs: ImageFile) -> Bool {
        let comparison = lhs.filename.localizedStandardCompare(rhs.filename)
        return comparison == .orderedSame
            ? lhs.url.absoluteString < rhs.url.absoluteString
            : comparison == .orderedAscending
    }

    private func resetSimilaritySort() {
        similaritySortTask?.cancel()
        similaritySortTask = nil
        similarityRequestID = UUID()
        similarityInputs = []
        similarityOrder = []
        similarityReferenceURL = nil
        isSortingBySimilarity = false
        similarityScanProgress = nil
    }

    private func updateSimilaritySortIfNeeded() {
        let inputs = similarityNameOrderedImages().map(ImageSimilarityService.Input.init)
        guard inputs != similarityInputs else { return }
        similaritySortTask?.cancel()
        similarityInputs = inputs
        similarityOrder = []
        similarityScanProgress = nil
        let requestID = UUID()
        similarityRequestID = requestID
        if !inputs.contains(where: { $0.url == similarityReferenceURL && $0.canAnalyze }) {
            similarityReferenceURL = inputs.first(where: \.canAnalyze)?.url
        }
        guard let reference = similarityReferenceURL, !inputs.isEmpty else {
            isSortingBySimilarity = false
            return
        }
        isSortingBySimilarity = true
        similarityScanProgress = .init(completed: 0, total: inputs.filter(\.canAnalyze).count)
        let service = similarityService
        similaritySortTask = Task { @MainActor [weak self] in
            do {
                let order = try await service.order(inputs, reference: reference) { @MainActor [weak self] progress in
                    guard !Task.isCancelled, let self,
                          self.similarityRequestID == requestID, self.sortOrder == .similarity else { return }
                    self.similarityScanProgress = progress
                }
                guard !Task.isCancelled, let self,
                      self.similarityRequestID == requestID, self.sortOrder == .similarity else { return }
                self.similarityOrder = order
                self.isSortingBySimilarity = false
                self.similarityScanProgress = nil
                self.setNeedsSortRebuild(forceSort: true)
            } catch {
                guard !Task.isCancelled, let self, self.similarityRequestID == requestID else { return }
                self.isSortingBySimilarity = false
                self.similarityScanProgress = nil
                self.errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - Content Search

    private struct ContentSearchRequestKey: Equatable {
        let query: String
        let language: String
        let generation: Int
        let folder: URL?
        let inputs: [ContentSearchIndex.Input]

        /// Same search over the same folder: only the listing changed (files added, edited or
        /// removed), so the previous scores stay valid for the photos that remain.
        func sameSearch(as other: ContentSearchRequestKey?) -> Bool {
            guard let other else { return false }
            return query == other.query && language == other.language
                && generation == other.generation && folder == other.folder
        }
    }

    /// Re-runs content search after something outside the browser changed: the model finished
    /// downloading, a translation language was installed, or the query language setting changed.
    func refreshContentSearch() {
        contentSearchGeneration &+= 1
        setNeedsVisibleRebuild()
    }

    /// Asks the system to download the translation language for `language` → English.
    func requestTranslationDownload(for language: Locale.Language) {
        translationDownloadConfiguration = TranslationSession.Configuration(
            source: language,
            target: ContentSearchQueryTranslator.english
        )
    }

    func translationDownloadDidFinish() {
        translationDownloadConfiguration = nil
        refreshContentSearch()
    }

    private func resetContentSearch() {
        contentSearchTask?.cancel()
        contentSearchTask = nil
        contentSearchRequestID = UUID()
        contentSearchRequestKey = nil
        contentSearchScores = nil
        contentSearchMatchCount = nil
        if contentSearchState != .idle { contentSearchState = .idle }
    }

    private func applyContentSearchRanking(to filtered: [ImageFile]) -> [ImageFile] {
        // Until the first scores arrive the grid stays as it was rather than flashing empty.
        guard let scores = contentSearchScores else {
            if contentSearchMatchCount != nil { contentSearchMatchCount = nil }
            return filtered
        }
        let byURL = Dictionary(filtered.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
        let ranked = ContentSearchRanking.rank(
            filtered.map(\.url),
            scores: scores,
            includeAll: contentSearchShowsAllRanked
        )
        let matches = ContentSearchRanking.rank(images.map(\.url), scores: scores, includeAll: false).count
        if contentSearchMatchCount != matches { contentSearchMatchCount = matches }
        return ranked.compactMap { byURL[$0] }
    }

    /// Starts (or restarts) indexing and scoring when content mode is on and the query, the
    /// folder's photos, or the environment changed. Indexing also runs with an empty query so
    /// results are instant once the user types.
    private func updateContentSearchIfNeeded() {
        guard searchMode == .content, hasImages else { return }
        guard contentSearchModelIsInstalled() else {
            if contentSearchRequestKey != nil || contentSearchState != .needsModel {
                resetContentSearch()
                contentSearchState = .needsModel
            }
            return
        }
        let key = ContentSearchRequestKey(
            query: searchText.trimmingCharacters(in: .whitespacesAndNewlines),
            language: ContentSearchQueryLanguage.current.storageValue,
            generation: contentSearchGeneration,
            folder: currentFolderURL,
            inputs: images.map(ContentSearchIndex.Input.init)
        )
        guard key != contentSearchRequestKey else { return }
        // A changed listing keeps the old scores on screen until the new ones land.
        if !key.sameSearch(as: contentSearchRequestKey) { contentSearchScores = nil }
        contentSearchRequestKey = key
        contentSearchTask?.cancel()
        let requestID = UUID()
        contentSearchRequestID = requestID
        // Utility priority: indexing must not compete with visible thumbnail decoding.
        contentSearchTask = Task(priority: .utility) { @MainActor [weak self] in
            await self?.runContentSearch(key, requestID: requestID)
        }
    }

    private func isCurrentContentSearch(_ requestID: UUID) -> Bool {
        !Task.isCancelled && contentSearchRequestID == requestID && searchMode == .content
    }

    private func runContentSearch(_ key: ContentSearchRequestKey, requestID: UUID) async {
        let index = contentSearchIndex
        let inputs = key.inputs
        var prepared: ContentSearchPreparedQuery?
        var queryEmbedding: [Float]?
        if !key.query.isEmpty {
            contentSearchState = .preparingQuery
            do {
                let query = try await contentSearchPrepareQuery(key.query)
                guard isCurrentContentSearch(requestID) else { return }
                prepared = query
                queryEmbedding = try await contentSearchEncodeQuery(query.english)
            } catch let error as ContentSearchTranslationError {
                guard isCurrentContentSearch(requestID) else { return }
                if case .languagePackNeeded(let language) = error {
                    contentSearchState = .languagePackNeeded(language)
                } else {
                    contentSearchState = .failed(error.localizedDescription)
                }
                return
            } catch {
                guard isCurrentContentSearch(requestID) else { return }
                if !(error is CancellationError) { contentSearchState = .failed(error.localizedDescription) }
                return
            }
            guard isCurrentContentSearch(requestID) else { return }
        }

        contentSearchLastPartialRefresh = .now
        do {
            try await index.ensureIndexed(inputs) { @MainActor [weak self] progress in
                guard let self, self.isCurrentContentSearch(requestID) else { return }
                if progress.completed < progress.total {
                    self.contentSearchState = .indexing(progress, query: prepared)
                }
                // Show partial results while a large folder is still being indexed.
                if let queryEmbedding, ContinuousClock.now - self.contentSearchLastPartialRefresh >= .seconds(1) {
                    self.contentSearchLastPartialRefresh = .now
                    self.contentSearchScores = await index.scores(inputs, query: queryEmbedding)
                    self.setNeedsVisibleRebuild()
                }
            }
        } catch {
            guard isCurrentContentSearch(requestID) else { return }
            if !(error is CancellationError) { contentSearchState = .failed(error.localizedDescription) }
            return
        }
        guard isCurrentContentSearch(requestID) else { return }
        if let queryEmbedding {
            let scores = await index.scores(inputs, query: queryEmbedding)
            guard isCurrentContentSearch(requestID) else { return }
            contentSearchScores = scores
        } else {
            contentSearchScores = nil
        }
        contentSearchState = .ready(query: prepared)
        setNeedsVisibleRebuild()
    }

    @concurrent
    nonisolated static func encodeContentSearchQuery(_ text: String) async throws -> [Float] {
        try ContentSearchEncoder.shared.embedding(for: text)
    }

    // MARK: - Manual Sort

    func initializeManualOrder(from currentSorted: [ImageFile]) {
        manualOrder = currentSorted.map(\.url)
    }

    /// Applies an in-grid drag reorder. This is the only drag outcome that switches the
    /// browser to Manual sort — drags to Finder, Mail, or a folder must leave the sort alone.
    /// The new order is seeded from what the user currently sees.
    func reorderManually(_ draggedURLs: Set<URL>, to targetURL: URL, insertBefore: Bool) {
        guard !draggedURLs.isEmpty, !draggedURLs.contains(targetURL) else { return }
        var order = sortedImages.map(\.url)
        let draggedItems = order.filter { draggedURLs.contains($0) }
        guard !draggedItems.isEmpty else { return }
        order.removeAll { draggedURLs.contains($0) }
        guard let targetIndex = order.firstIndex(of: targetURL) else { return }
        order.insert(contentsOf: draggedItems, at: insertBefore ? targetIndex : targetIndex + 1)
        manualOrder = order
        if sortOrder != .manual { sortOrder = .manual }
    }

    /// The sole user-action path for changing browser sort order. Keeping this as an explicit
    /// command avoids toolbar control focus/activation changes being interpreted as selection
    /// writes by SwiftUI on newer macOS releases.
    func selectSortOrder(_ newValue: SortOrder) {
        if newValue == .similarity {
            resetSimilaritySort()
            similarityReferenceURL = sortedImages.first(where: { selectedImageIDs.contains($0.url) && $0.isImageFile && !$0.isICloudDownloadPending })?.url
            if sortOrder == .similarity {
                setNeedsSortRebuild(forceSort: true)
                return
            }
        }
        guard newValue != sortOrder else { return }
        if newValue == .manual {
            initializeManualOrder(from: sortedImages)
        }
        sortOrder = newValue
    }

    enum SortOrder: String, CaseIterable {
        case name = "Name"
        case dateCreated = "Date Created"
        case dateModified = "Date Modified"
        case dateAdded = "Date Added"
        case rating = "Rating"
        case label = "Label"
        case fileType = "File Type"
        case similarity = "Similarity"
        case manual = "Manual"

        func overlayDescription(reversed: Bool) -> String {
            switch self {
            case .name: return reversed ? String(localized: "Name Z → A") : String(localized: "Name A → Z")
            case .dateCreated: return reversed ? String(localized: "Date Created Oldest First") : String(localized: "Date Created Newest First")
            case .dateModified: return reversed ? String(localized: "Date Modified Oldest First") : String(localized: "Date Modified Newest First")
            case .dateAdded: return reversed ? String(localized: "Date Added Oldest First") : String(localized: "Date Added Newest First")
            case .rating: return reversed ? String(localized: "Rating Lowest First") : String(localized: "Rating Highest First")
            case .label: return reversed ? String(localized: "Label Reversed") : String(localized: "Label", comment: "Sort order: by colour label")
            case .fileType: return reversed ? String(localized: "File Type Z → A") : String(localized: "File Type A → Z")
            case .similarity: return reversed ? String(localized: "Least Similar First") : String(localized: "Most Similar First")
            case .manual: return String(localized: "Manual Order")
            }
        }
    }

    enum QuickFilter: String, CaseIterable {
        case all = "All Images"
        case rawOnly = "RAW Only"
        case hasMetadata = "Has Metadata"
        case missingCaption = "Missing Caption"
        case hasC2PA = "Has C2PA Credentials"

        var displayName: String {
            switch self {
            case .all: return String(localized: "All Images")
            case .rawOnly: return String(localized: "RAW Only")
            case .hasMetadata: return String(localized: "Has Metadata")
            case .missingCaption: return String(localized: "Missing Caption")
            case .hasC2PA: return String(localized: "Has C2PA Credentials")
            }
        }
    }

    enum PersonShownFilter: String, CaseIterable {
        case any = "Any"
        case missing = "Missing"
        case present = "Present"

        var displayName: String {
            switch self {
            case .any: return String(localized: "Any", comment: "Filter option: no restriction")
            case .missing: return String(localized: "Missing Person Shown")
            case .present: return String(localized: "Has Person Shown")
            }
        }
    }

    enum EditedFilter: String, CaseIterable {
        case any = "Any"
        case edited = "Edited"
        case unedited = "Unedited"

        var displayName: String {
            switch self {
            case .any: return String(localized: "Any", comment: "Filter option: no restriction")
            case .edited: return String(localized: "Is Edited")
            case .unedited: return String(localized: "Not Edited")
            }
        }
    }

    enum RequiredMetadataFilter: String, CaseIterable {
        case any = "Any"
        case complete = "Complete"
        case incomplete = "Incomplete"

        var displayName: String {
            switch self {
            case .any: return String(localized: "Any", comment: "Filter option: no restriction")
            case .complete: return String(localized: "Has Required Metadata")
            case .incomplete: return String(localized: "Missing Required Metadata")
            }
        }
    }

    struct FolderFilterState {
        var minimumStarRating: StarRating = .none
        var selectedColorLabels: Set<ColorLabel> = []
        var quickFilter: QuickFilter = .all
        var personShownFilter: PersonShownFilter = .any
        var personShownNameFilter: String?
        var editedFilter: EditedFilter = .any
        var requiredMetadataFilter: RequiredMetadataFilter = .any
        var missingFieldFilters: Set<MetadataFieldID> = []
        var searchText: String = ""
    }

    private func saveCurrentFilterState() {
        guard let url = currentFolderURL else { return }
        folderFilterStates[url] = FolderFilterState(
            minimumStarRating: minimumStarRating,
            selectedColorLabels: selectedColorLabels,
            quickFilter: quickFilter,
            personShownFilter: personShownFilter,
            personShownNameFilter: personShownNameFilter,
            editedFilter: editedFilter,
            requiredMetadataFilter: requiredMetadataFilter,
            missingFieldFilters: missingFieldFilters,
            searchText: searchText
        )
    }

    private func restoreFilterState(for url: URL) {
        batchUpdate {
            if let saved = folderFilterStates[url] {
                minimumStarRating = saved.minimumStarRating
                selectedColorLabels = saved.selectedColorLabels
                quickFilter = saved.quickFilter
                personShownFilter = saved.personShownFilter
                personShownNameFilter = saved.personShownNameFilter
                editedFilter = saved.editedFilter
                requiredMetadataFilter = saved.requiredMetadataFilter
                missingFieldFilters = saved.missingFieldFilters
                searchText = saved.searchText
            } else {
                minimumStarRating = .none
                selectedColorLabels = []
                quickFilter = .all
                personShownFilter = .any
                personShownNameFilter = nil
                editedFilter = .any
                requiredMetadataFilter = .any
                missingFieldFilters = []
                searchText = ""
            }
        }
    }
}

/// Shared user-facing partial outcome text for the bounded field mutation callers.
nonisolated enum MetadataFieldMutationFeedback {
    static func failureSummary(_ results: [MetadataFieldMutationWriteResult]) -> String? {
        let failures = results.filter { !$0.completed }
        guard !failures.isEmpty else { return nil }
        let details = failures.map { result in
            let name = result.imageURL.lastPathComponent
            let reason = result.failure?.message ?? (result.wasCancelled
                ? String(localized: "The write was cancelled.")
                : String(localized: "The requested write did not complete."))
            var detail = "\(name): \(reason)"
            var destinations: [String] = []
            if result.didWriteEmbedded { destinations.append(String(localized: "image metadata")) }
            if result.didWriteXMP { destinations.append(String(localized: "XMP sidecar")) }
            if !destinations.isEmpty {
                let written = destinations.joined(separator: ", ")
                detail += " " + String(localized: "Already written: \(written).")
            }
            if result.embeddedWriteMayHaveOccurred {
                detail += " " + String(localized: "Image metadata may already have changed; verify it before retrying.")
            }
            if let url = result.committedButUnverifiedSidecarURL {
                let photoName = url.lastPathComponent.replacingOccurrences(of: ".meta.json", with: "")
                detail += " " + String(localized: "The app's saved edits for \(photoName) couldn't be checked after saving. Reload the folder before editing it again.")
            }
            if result.failure?.kind == .conflict {
                detail += " " + String(localized: "The displayed metadata may be stale. Reload this photo to read its current saved values.")
            } else if result.installedSidecar?.pendingChanges == true {
                detail += " " + String(localized: "Pending edits were retained.")
            }
            return detail
        }
        let completedCount = results.count - failures.count
        let totalCount = results.count
        return String(localized: "\(completedCount) of \(totalCount) photo metadata edits completed.") + "\n" + details.joined(separator: "\n")
    }
}
