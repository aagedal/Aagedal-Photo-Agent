import Foundation
import AppKit
import os

enum FaceGroupSortMode: String, CaseIterable {
    case manual = "Insertion Order"
    case bySize = "Largest First"
}

struct AddToKnownPeopleResult {
    let addedToExisting: Bool
    let embeddingCount: Int
    let name: String
    /// The id of the created/merged Known Person (used by the roster bridge).
    let personID: UUID
}

enum AddToKnownPeopleError: LocalizedError {
    case groupNotFound
    case noFaces
    var errorDescription: String? {
        switch self {
        case .groupNotFound: String(localized: "Face group not found")
        case .noFaces: String(localized: "Face group has no faces")
        }
    }
}

/// Retain encoded bytes with their display image so background preparation never reads a
/// mutable AppKit image. Both representations share the same bounded cache lifetime.
private final class FaceThumbnailCacheEntry: NSObject {
    let image: NSImage
    let data: Data

    init(image: NSImage, data: Data) {
        self.image = image
        self.data = data
    }
}

/// Value returned by the off-main scan worker. The contained model values are immutable at the
/// actor boundary and become the visible folder state only after the worker has finished.
nonisolated private struct FaceScanWorkerResult: @unchecked Sendable {
    let faces: [DetectedFace]
    let groups: [FaceGroup]
    let scannedFiles: [String: FileSignature]
    let numbers: [NumberDetection]
    let processedCount: Int
    let failureCount: Int
    let thumbnailFailureCount: Int
    let cancelledThumbnailCount: Int
    let thumbnailPersistenceError: String?
    let incompleteThumbnailPaths: Set<String>
    let committedThumbnailIDs: [UUID]
    let documentPersistenceResults: [FaceDataPersistenceResult]
}

enum FaceScanQuiescenceError: LocalizedError, Equatable {
    case persistenceFailed(String)
    case replacementScanStarted

    var errorDescription: String? {
        switch self {
        case .persistenceFailed(let detail):
            String(localized: "The face scan finished, but its final data could not be saved: \(detail)")
        case .replacementScanStarted:
            String(localized: "A new face scan started before rename could begin. Wait for it to finish and try again.")
        }
    }
}

/// Immutable outcome of deleting a face group, including the filesystem commit evidence needed
/// by browser state and the reason a post-I/O face-data mutation may not have been applied.
nonisolated struct FaceGroupDeletionResult: Sendable, Equatable {
    enum FaceDataDisposition: Sendable, Equatable {
        case applied
        case groupNotFound
        case cancelledBeforeMutation
        case staleStatePreserved
        case failed(String)
    }

    let trashedPhotoURLs: Set<URL>
    let failures: [FileSystemService.ItemFailure]
    let cancellationStoppedRemainingPhotos: Bool
    let faceDataDisposition: FaceDataDisposition
}

@Observable
final class FaceRecognitionViewModel {
    /// Stable ID for the synthetic "Unmatched Faces" group (singletons with no match)
    static let unmatchedGroupID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    /// What the Scan button looks for.
    var scanFacesEnabled = true
    var scanJerseysEnabled = false
    var faceData: FolderFaceData? {
        didSet {
            previousFaceDataSnapshot = oldValue
            faceDataRevision &+= 1
            invalidateCaches()
        }
    }
    @ObservationIgnored private var previousFaceDataSnapshot: FolderFaceData?
    /// Photos the browser's filters let through (standardized paths), or nil when nothing is
    /// filtered. The review queues only ask about these photos, so a photographer can rate or
    /// label their selects and review just those.
    private(set) var reviewPhotoScope: Set<String>?
    @ObservationIgnored private var reviewScopeVersion = 0
    @ObservationIgnored private var reviewScopeFaceCache: (faceRevision: UInt64, scopeVersion: Int, faceIDs: Set<UUID>)?
    /// The face review queue's jersey numbers by face and photo; see `jerseyClaimIndex()`.
    @ObservationIgnored private var jerseyClaimIndexCache: (faceRevision: UInt64, rosterRevision: UInt64, index: JerseyClaimIndex)?
    /// Per-view-model durable authority; another window's reload cannot authorize our stale edit.
    @ObservationIgnored private var durableFaceSnapshots: [String: FolderFaceData] = [:]
    @ObservationIgnored private var faceDataRevision: UInt64 = 0
    /// Monotonic counter incremented on folder switches and explicit user edits (never by background live-scan waves).
    @ObservationIgnored private var userEditRevision: UInt64 = 0
    @ObservationIgnored private var photoDeletionGenerations: [String: UInt64] = [:]
    @ObservationIgnored private var stalePhotoDeletionFolders: Set<String> = []

    /// Live "minimum sharpness" filter (0...1 face capture-quality). Faces below this are hidden
    /// from the displayed face set without re-scanning. Bound to the slider in the expanded face
    /// view and persisted to `faceMinQuality`.
    var displayQualityThreshold: Float = Float(
        AppDefaults.store.object(forKey: UserDefaultsKeys.faceMinQuality) as? Double
            ?? Double(FaceRecognitionDefaults.minFaceQuality)
    ) {
        didSet {
            guard displayQualityThreshold != oldValue else { return }
            AppDefaults.store.set(Double(displayQualityThreshold), forKey: UserDefaultsKeys.faceMinQuality)
            invalidateCaches()
        }
    }
    var isScanning = false {
        didSet {
            if !isScanning {
                scanningIncludesJerseyNumbers = false
                scanningOnlyJerseyNumbers = false
            }
        }
    }
    private(set) var isCancellingScan = false
    private(set) var scanningIncludesJerseyNumbers = false
    /// True while jersey numbers are being added to photos whose faces are already scanned.
    private(set) var scanningOnlyJerseyNumbers = false
    var scanProgress: String = ""
    private(set) var scanProcessedCount = 0
    private(set) var scanTotalCount = 0
    /// The browser folder represented by `faceData` and the face bar.
    private(set) var displayedFolderURL: URL?
    /// The folder owned by the one background scan. This deliberately survives folder navigation.
    private(set) var scanningFolderURL: URL?
    /// While a browser rename sheet is executing, this reservation prevents any programmatic
    /// scan start from reopening the writer race after the current scan has been drained.
    @ObservationIgnored private var renameQuiescenceFolderURL: URL?
    var scanComplete = false
    /// Explicit tests and packaged-unavailable builds can pin a state. Normal app use resolves
    /// the on-demand component dynamically so a verified install/removal takes effect without
    /// requiring a relaunch.
    @ObservationIgnored private let faceModelAvailabilityOverride: FaceRecognitionModelAvailability?
    var faceModelAvailability: FaceRecognitionModelAvailability {
        faceModelAvailabilityOverride ?? CoreMLFaceEmbedder.shared.availability
    }
    /// The expanded manager can work with partial results from a cancelled or interrupted scan.
    /// Keep scan completion separate so the face bar can still offer to resume scanning.
    var canShowExpandedFaceManagement: Bool {
        scanComplete || faceData?.faces.isEmpty == false
    }
    var errorMessage: String?

    /// "Update Person Shown on N photos?" offer created by a face edit that made a name this app
    /// applied wrong (rename, move, merge, delete, Known People change). Nil when none is pending.
    var pendingPersonShownUpdate: PersonShownUpdateProposal?
    @ObservationIgnored nonisolated(unsafe) private var knownPeopleObserver: (any NSObjectProtocol)?
    /// Face-data updates that arrived while this folder was scanning. The scan publishes its own
    /// snapshot at the end, so these are replayed afterwards instead of being overwritten.
    @ObservationIgnored private var deferredAfterScan: [@MainActor () -> Void] = []
    /// The face data the pending proposal was planned from. A later edit re-plans from this
    /// snapshot (Alice → Alicia → Alicja becomes one Alice → Alicja proposal) instead of
    /// appending a correction that would target a name the photos never received.
    @ObservationIgnored private var pendingProposalBase: FolderFaceData?
    @ObservationIgnored private var pendingProposalExcludedPaths: Set<String> = []
    /// Applied-name changes of Person Shown writes that are queued or running, in order. Planning
    /// overlays them so it starts from the names the photos will carry once they land.
    @ObservationIgnored private var inFlightAppliedNameChanges: [(id: UUID, folder: String, changes: AppliedPersonShownChanges)] = []

    /// Whether Apply All has anything to write: named face groups, or — with the Sports lens
    /// active — confirmed jersey players (sports resolution never names face groups). Partial
    /// data from a cancelled or partly failed scan is still applicable; `scanComplete` only
    /// drives the "resume scanning" affordance.
    var canApplyAllNames: Bool {
        guard faceData != nil else { return false }
        if !namedGroups.isEmpty { return true }
        return activeLens == .sports && !confirmedPlayerCards.isEmpty
    }

    /// How far the face names have reached the photos' Person Shown, for the browser's photos.
    /// Face groups only: confirmed jersey players are written by Write Names too, but nothing
    /// records which of their names already landed, so they cannot be counted as written or pending.
    struct PersonShownWriteStatus: Equatable, Sendable {
        /// Distinct names of named, non-excluded groups with a face in the browser's photos.
        var namedPeopleCount = 0
        /// Photos where every group name Write Names would write is already written.
        var writtenPhotoCount = 0
        /// Photos with at least one group name Write Names would still write.
        var pendingPhotoCount = 0

        var hasNames: Bool { namedPeopleCount > 0 }
        static let empty = PersonShownWriteStatus()
    }

    /// Sports confirmed players Write Names writes. Their writes are not tracked, so they are
    /// never counted as written or pending in `PersonShownWriteStatus`.
    var hasConfirmedPlayersToAppend: Bool {
        activeLens == .sports && !confirmedPlayerCards.isEmpty
    }

    /// True from Write Names until its write finishes, whichever view started it.
    var isAppendingAllNames: Bool { appendAllNamesWriteCount > 0 }
    private var appendAllNamesWriteCount = 0
    @ObservationIgnored private var personShownWriteStatusCache: (faceRevision: UInt64, imagesKey: Int, status: PersonShownWriteStatus)?

    /// The write status of the browser's `images`. Memoized per face-data revision and image
    /// list, so views can read it on every render.
    func personShownWriteStatus(images: [ImageFile]) -> PersonShownWriteStatus {
        guard let data = faceData else { return .empty }  // Observed: views refresh on face edits.
        var hasher = Hasher()
        hasher.combine(images.count)
        for image in images { hasher.combine(image.url) }
        let imagesKey = hasher.finalize()
        if let cache = personShownWriteStatusCache, cache.faceRevision == faceDataRevision, cache.imagesKey == imagesKey {
            return cache.status
        }
        let availablePaths = Set(images.map { StandardizedPath.of($0.url) })
        let status = Self.personShownWriteStatus(for: data, availablePaths: availablePaths)
        personShownWriteStatusCache = (faceDataRevision, imagesKey, status)
        return status
    }

    /// Mirrors the face-group half of `applyAllNamesToMetadata`: a (photo, group) pair is pending
    /// when the photo is in `availablePaths` and the name Append would write for the group is not
    /// the one recorded as written to that photo.
    nonisolated static func personShownWriteStatus(for data: FolderFaceData, availablePaths: Set<String>) -> PersonShownWriteStatus {
        // The name Write Names would write for each group, worked out once rather than per face;
        // the first group with an ID wins, as in a uniquing dictionary.
        var seenGroupIDs: Set<UUID> = []
        var appliedNames: [UUID: (group: FaceGroup, name: String)] = [:]
        for group in data.groups where seenGroupIDs.insert(group.id).inserted {
            guard !group.isExcludedFromPersonShown,
                  let rawName = group.name?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawName.isEmpty,
                  let appliedName = splitPersonNames(rawName).first else { continue }
            appliedNames[group.id] = (group, appliedName)
        }
        guard !appliedNames.isEmpty else { return PersonShownWriteStatus() }

        // Faces share photos: each photo's path is resolved once.
        let folderPath = StandardizedPath.of(data.folderURL)
        var pathByURL: [URL: String] = [:]
        func photoPath(_ url: URL) -> String {
            if let path = pathByURL[url] { return path }
            // As `currentPhotoURL`: a photo outside the folder is looked for in it by name.
            let path = StandardizedPath.of(url.deletingLastPathComponent()) == folderPath
                ? StandardizedPath.of(url)
                : StandardizedPath.of(data.folderURL.appendingPathComponent(url.lastPathComponent))
            pathByURL[url] = path
            return path
        }

        var names: Set<String> = []
        var namedPhotos: Set<String> = []
        var pendingPhotos: Set<String> = []
        for face in data.faces {
            guard let groupID = face.groupID, let entry = appliedNames[groupID] else { continue }
            let (group, appliedName) = entry
            let path = photoPath(face.imageURL)
            guard availablePaths.contains(path) else { continue }
            names.insert(appliedName.lowercased())
            namedPhotos.insert(path)
            let filename = (path as NSString).lastPathComponent
            if group.appliedPersonShownName(forPhoto: filename) != appliedName {
                pendingPhotos.insert(path)
            }
        }
        return PersonShownWriteStatus(namedPeopleCount: names.count,
                                      writtenPhotoCount: namedPhotos.subtracting(pendingPhotos).count,
                                      pendingPhotoCount: pendingPhotos.count)
    }

    // Keep bounded compressed crops for the displayed folder so an evicted decoded image can be
    // recreated quickly when its card scrolls back into view without pinning hundreds of MB on
    // huge event folders; entries evicted past the budget reload from disk on demand.
    @ObservationIgnored nonisolated(unsafe) private let thumbnailDataCache: NSCache<NSUUID, NSData> = {
        let cache = NSCache<NSUUID, NSData>()
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()
    // Thumbnail cache: faceID -> decoded NSImage (evictable, not observed)
    @ObservationIgnored nonisolated(unsafe) private let thumbnailCache: NSCache<NSUUID, FaceThumbnailCacheEntry> = {
        let cache = NSCache<NSUUID, FaceThumbnailCacheEntry>()
        cache.countLimit = 500
        return cache
    }()
    @ObservationIgnored private var cachedThumbnailIDs: Set<UUID> = []
    @ObservationIgnored private var inFlightThumbnailReloadIDs: Set<UUID> = []

    /// Bounded warm cache of recently displayed folders so switching between visible
    /// split panes restores face data and decoded thumbnails immediately without flashing
    /// empty or re-decoding every thumbnail on the main actor.
    private struct WarmFolderFaceEntry {
        let faceData: FolderFaceData?
        let scanComplete: Bool
        let thumbnails: [UUID: FaceThumbnailCacheEntry]
    }
    @ObservationIgnored private var warmFolderCache: [String: WarmFolderFaceEntry] = [:]
    @ObservationIgnored private var warmFolderOrder: [String] = []
    @ObservationIgnored private var warmFolderPressureRegistration: ImageMemoryCoordinator.Registration?
    @ObservationIgnored private var hasCompletedLoadForDisplayedFolder = false
    private static let maxWarmFolders = 8
    private(set) var thumbnailReloadRevision: UInt64 = 0
    @ObservationIgnored private var mergeSuggestionsTask: Task<Void, Never>?
    @ObservationIgnored private var mergeSuggestionsGeneration: UInt64 = 0

    // Merge suggestions for similar groups
    var mergeSuggestions: [MergeSuggestion] = []

    // Known People suggestions (moderate-confidence matches requiring user confirmation)
    var knownPersonSuggestions: [KnownPersonSuggestion] = []

    @ObservationIgnored private var knownPeopleMatchTask: Task<Void, Never>?
    /// Undoable face review decisions, newest last.
    private(set) var faceReviewSteps: [FaceReviewStep] = []

    // Intermediate groups shown during active retained-authority scans
    var scanningGroups: [FaceGroup] = []
    /// True only when the active scan is bound to a retained MCP authority lease (which
    /// requires exclusive folder control and pauses interactive GUI edits until completion).
    @ObservationIgnored private var activeScanUsesRetainedAuthority = false
    /// Live reconciled document for an active interactive scan so users can name, merge,
    /// move, and organize face groups while the remaining photos are still scanning.
    @ObservationIgnored private var liveScanFolderData: FolderFaceData?
    /// In-memory thumbnails produced or inherited during an active interactive scan so
    /// switching away and back to the scanning folder restores thumbnails immediately.
    @ObservationIgnored private var liveScanThumbnailData: [UUID: Data] = [:]
    /// Redirects from merged-away group IDs to surviving target group IDs during a live scan.
    @ObservationIgnored private var liveScanGroupRedirects: [UUID: UUID] = [:]
    /// Group IDs deleted by the user mid-scan so in-flight clustering never resurrects them.
    @ObservationIgnored private var liveScanDeletedGroupIDs: Set<UUID> = []
    /// Face IDs deleted by the user mid-scan.
    @ObservationIgnored private var liveScanDeletedFaceIDs: Set<UUID> = []
    /// Standardized photo paths deleted in the Browser mid-scan so their faces/signatures don't resurrect.
    @ObservationIgnored private var liveScanDeletedPhotoPaths: Set<String> = []
    /// Thumbnails of faces deleted mid-scan, removed when the scan persists.
    @ObservationIgnored private var liveScanPendingThumbnailDeletions: [UUID] = []
    /// Set whenever the user modifies groups during a live scan so the next checkpoint saves it.
    @ObservationIgnored private var liveScanHasPendingUserEdits = false

    /// The order in which a scan found photos with numbers, by path. New photos join the end of
    /// the review queue instead of pushing in front of the card being reviewed.
    @ObservationIgnored private var numberArrivals: [String: Int] = [:]
    @ObservationIgnored private var numberArrivalWave = 1
    @ObservationIgnored private var nextLiveNumberUpdate = ContinuousClock.now

    private func startLiveNumbers(existing: [NumberDetection], folderURL: URL) {
        numberArrivals = Dictionary(existing.map { ($0.imageURL.standardizedFileURL.path, 0) }, uniquingKeysWith: { a, _ in a })
        numberArrivalWave = 1
        nextLiveNumberUpdate = .now
        if matchRoster == nil, displayedFolderURL == folderURL.standardizedFileURL {
            scheduleMatchRosterLoad(for: folderURL, resolveAfterLoad: false)
        }
    }

    private func noteNumbersArrived(in urls: [URL]) {
        for url in urls {
            let path = url.standardizedFileURL.path
            if numberArrivals[path] == nil { numberArrivals[path] = numberArrivalWave }
        }
    }

    /// Names the numbers found so far, so they can be reviewed while the scan continues.
    private func resolveLiveNumbers() {
        guard liveScanFolderData != nil, !activeScanUsesRetainedAuthority,
              isScanning(folderURL: displayedFolderURL) else { return }
        let start = ContinuousClock.now
        runSportsResolution(isAutomatic: true)
        numberArrivalWave += 1
        // Large folders take longer to go through; keep that a small share of the time.
        let now = ContinuousClock.now
        nextLiveNumberUpdate = now + max(.seconds(2), (now - start) * 20)
    }

    /// Every jersey number found in this folder, matched to a player or not.
    var jerseyNumberCount: Int {
        guard let data = faceData else { return 0 }
        let claimed = Set((data.numberDetections ?? []).compactMap(\.associatedFaceID))
        return (data.numberDetections?.count ?? 0)
            + data.faces.count { $0.jerseyNumber != nil && !claimed.contains($0.id) }
    }

    private func resetLiveScanState() {
        activeScanUsesRetainedAuthority = false
        liveScanFolderData = nil
        liveScanThumbnailData = [:]
        liveScanGroupRedirects = [:]
        liveScanDeletedGroupIDs = []
        liveScanDeletedFaceIDs = []
        liveScanDeletedPhotoPaths = []
        liveScanPendingThumbnailDeletions = []
        liveScanHasPendingUserEdits = false
    }

    // Sort mode for face groups
    var sortMode: FaceGroupSortMode = .bySize {
        didSet { invalidateCaches() }
    }

    /// The lens whose grouping the expanded view shows. Persisted per folder. Switching never
    /// re-detects or re-embeds — it only changes which stored grouping is displayed (secondary
    /// lenses re-cluster from stored embeddings when they land).
    var activeLens: FaceLens {
        get {
            let stored = faceData?.currentLens ?? .face
            // Never surface a lens that isn't available (multi-lens off, or Sports without
            // jersey data) — a stale persisted value falls back to Face.
            return availableLenses.contains(stored) ? stored : .face
        }
        set {
            guard var data = faceData, data.currentLens != newValue else { return }
            data.activeLens = newValue
            if commitFaceEdit(data, reportsScanRefusal: false) {
                lensDidChange(to: newValue)
            }
        }
    }

    /// True while the currently displayed folder is actively being scanned with jersey OCR enabled.
    var isScanningCurrentFolderWithJerseys: Bool {
        scanningIncludesJerseyNumbers && isScanning(folderURL: displayedFolderURL)
    }

    /// Default lens to apply when starting or finalizing a folder scan. Enabling jersey OCR
    /// selects Sports mode by default; ordinary face-only scans keep any existing lens choice.
    nonisolated static func defaultLensForScan(
        includeJerseyNumbers: Bool,
        existingLens: FaceLens?,
        sportsLensEnabled: Bool = FaceRecognitionDefaults.sportsLensEnabled
    ) -> FaceLens? {
        if includeJerseyNumbers && sportsLensEnabled {
            return .sports
        }
        return existingLens
    }

    /// Lenses offered in the switcher for this folder. Sports appears when the folder has
    /// jersey data or is actively being scanned with jersey OCR enabled.
    var availableLenses: [FaceLens] {
        let sportsAvailable = FaceRecognitionDefaults.sportsLensEnabled
            && (folderHasJerseyData || isScanningCurrentFolderWithJerseys)
        if !FaceRecognitionDefaults.multiLensEnabled {
            var lenses: [FaceLens] = [.face]
            if sportsAvailable { lenses.append(.sports) }
            return lenses
        }
        return FaceLens.allCases.filter {
            switch $0 {
            case .sports: return sportsAvailable
            default: return true
            }
        }
    }

    var folderHasJerseyData: Bool {
        guard let data = faceData else { return false }
        if data.numberDetections?.isEmpty == false { return true }
        return data.faces.contains { $0.jerseyNumber != nil }
    }

    /// Whether a folder's saved face data comes from a scan that looked for jersey numbers: it
    /// has numbers, or a jersey scan left it in the Sports lens (a scan can find no numbers).
    static func wasScannedForJerseys(_ data: FolderFaceData) -> Bool {
        data.numberDetections?.isEmpty == false
            || data.faces.contains { $0.jerseyNumber != nil }
            || data.activeLens == .sports
    }

    /// Opening a folder that was scanned for jersey numbers turns the jersey button back on,
    /// also after a relaunch, so Scan repeats what was done there. It never turns the button off:
    /// other folders keep whatever was chosen last.
    private func restoreJerseyScanChoice(for data: FolderFaceData) {
        if !scanJerseysEnabled, Self.wasScannedForJerseys(data) {
            scanJerseysEnabled = true
        }
    }

    /// One confirmed player, aggregating every confirmed number claim that resolved to them — the
    /// identity-centric "player card" unit. Keyed on the resolved name, not on body geometry.
    struct SportsPlayerCard: Identifiable {
        var id: String { name.lowercased() }
        let name: String
        let representativeFaceID: UUID?
        let teamSide: TeamSide?
        let imageCount: Int
        let detectionIDs: [UUID]
    }

    /// Confirmed players for the Sports lens, most-photographed first. These are the names that
    /// will be written on Apply.
    var confirmedPlayerCards: [SportsPlayerCard] {
        var grouped: [String: [NumberDetection]] = [:]
        for detection in faceData?.numberDetections ?? [] {
            guard detection.effectiveClaimState == .confirmed,
                  let name = detection.resolvedPlayerName, !name.isEmpty else { continue }
            grouped[name, default: []].append(detection)
        }
        // Count the photos where the player's face was recognised too, not just the numbers.
        var facePhotosByName: [String: Set<URL>] = [:]
        for group in faceData?.groups ?? [] where !group.isExcludedFromPersonShown {
            guard let name = group.name.map({ normalizePersonName($0).lowercased() }), !name.isEmpty else { continue }
            facePhotosByName[name, default: []].formUnion(group.faceIDs.compactMap { faceLookup[$0]?.imageURL })
        }
        return grouped.map { name, dets in
            let facePhotos = facePhotosByName[normalizePersonName(name).lowercased()] ?? []
            return SportsPlayerCard(
                name: name,
                representativeFaceID: dets.first(where: { $0.associatedFaceID != nil })?.associatedFaceID,
                teamSide: dets.compactMap(\.teamSide).first,
                imageCount: facePhotos.union(dets.map(\.imageURL)).count,
                detectionIDs: dets.map(\.id)
            )
        }
        .sorted { ($0.imageCount, $1.name) > ($1.imageCount, $0.name) }
    }

    /// Why a claim is in the review queue rather than auto-confirmed.
    enum SportsReviewReason {
        /// A number with no face in the frame — could be a supporter or a misread.
        case numberOnly
        /// A number over a detected (but not independently identified) face.
        case unconfirmedFace
        /// The number exists on both teams and needs a side.
        case ambiguousSide
        /// Nobody on the team sheets wears this number, so it was probably misread.
        case notOnTeamSheet
    }

    /// One claim awaiting the photographer's decision.
    struct SportsReviewItem: Identifiable {
        var id: UUID { detection.id }
        let detection: NumberDetection
        let reason: SportsReviewReason

        /// Whether there is one name to accept as it stands.
        var canConfirm: Bool { reason == .numberOnly || reason == .unconfirmedFace }
    }

    /// Pending jersey review items grouped by source photo so multiple detections in the same
    /// frame always appear together in the review queue.
    struct SportsReviewPhotoGroup: Identifiable {
        /// A photo can be listed twice: with its matched numbers, and later with the others.
        var id: String { (isOnTeamSheet ? "" : "unlisted:") + StandardizedPath.of(imageURL) }
        let imageURL: URL
        let items: [SportsReviewItem]
        var isOnTeamSheet = true

        /// The order of a queue as it was shown, without the items' contents.
        struct Layout: Equatable {
            let imageURL: URL
            let isOnTeamSheet: Bool
            let itemIDs: [UUID]
        }

        static func layout(of groups: [SportsReviewPhotoGroup]) -> [Layout] {
            groups.map { Layout(imageURL: $0.imageURL, isOnTeamSheet: $0.isOnTeamSheet, itemIDs: $0.items.map(\.id)) }
        }

        /// `live` in the order of `held`: every item stays in the group and place it had, with its
        /// current contents, even if a correction now sorts it elsewhere. Decided items drop out;
        /// items `held` doesn't know go before the held group they now sort ahead of.
        static func arranged(_ live: [SportsReviewPhotoGroup], holding held: [Layout]) -> [SportsReviewPhotoGroup] {
            let liveItems = Dictionary(live.flatMap(\.items).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var placed = Set<UUID>()
            var result: [SportsReviewPhotoGroup] = held.compactMap { group in
                let items = group.itemIDs.compactMap { liveItems[$0] }
                guard !items.isEmpty else { return nil }
                placed.formUnion(items.map(\.id))
                return SportsReviewPhotoGroup(imageURL: group.imageURL, items: items, isOnTeamSheet: group.isOnTeamSheet)
            }
            let resultIndex = Dictionary(result.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
            var insertBefore: [String: [SportsReviewPhotoGroup]] = [:]
            var pending: [SportsReviewPhotoGroup] = []
            for group in live {
                let extra = group.items.filter { !placed.contains($0.id) }
                if let index = resultIndex[group.id] {
                    if !extra.isEmpty {
                        let existing = result[index]
                        result[index] = SportsReviewPhotoGroup(imageURL: existing.imageURL, items: existing.items + extra,
                                                               isOnTeamSheet: existing.isOnTeamSheet)
                    }
                    if !pending.isEmpty {
                        insertBefore[group.id, default: []] += pending
                        pending = []
                    }
                } else if !extra.isEmpty {
                    pending.append(SportsReviewPhotoGroup(imageURL: group.imageURL, items: extra,
                                                          isOnTeamSheet: group.isOnTeamSheet))
                }
            }
            return result.flatMap { (insertBefore[$0.id] ?? []) + [$0] } + pending
        }
    }

    /// One undoable decision about jersey numbers. Dismissing a whole card is a single step.
    struct SportsReviewStep: Identifiable {
        enum Action { case confirmed, rejected, pickedTeam, switchedTeam, corrected }

        struct Change {
            let before: NumberDetection
            let after: NumberDetection
            let faceSide: TeamSide?
            let faceNumber: Int?
            let wasAmbiguous: Bool
        }

        let id = UUID()
        let action: Action
        let changes: [Change]
        /// The face groups before the step, when it changed them (a confirmed number moving its
        /// face to the player).
        var groupsBefore: (groups: [FaceGroup], faces: [DetectedFace])? = nil
        let revisionBefore: UInt64
        var revisionAfter: UInt64
        /// `faceDataRevision` right after the step. Live-scan batches and jersey-pass readings
        /// change face data without bumping `userEditRevision`; restoring `groupsBefore` over
        /// them would silently drop every face found since.
        var faceDataRevisionAfter: UInt64 = 0
        var faceDataRevisionBefore: UInt64 = 0
    }

    /// The latest decision still in effect. Decisions overtaken by something else, such as new
    /// teams or a rescan, no longer count.
    var lastReviewStep: SportsReviewStep? {
        guard !reviewSteps.isEmpty, let detections = faceData?.numberDetections else { return nil }
        let byID = Dictionary(detections.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let step = reviewSteps.last { step in
            step.changes.allSatisfy { change in
                byID[change.after.id].map { Self.isSameClaim($0, change.after) } ?? false
            }
        }
        // Putting groups back after another edit — or after a live scan added faces — would
        // undo that too (the face review queue applies the same rule in `lastFaceReviewStep`).
        if let step, step.groupsBefore != nil {
            guard step.revisionAfter == userEditRevision,
                  step.faceDataRevisionAfter == faceDataRevision,
                  !isScanning(folderURL: faceData?.folderURL) else { return nil }
        }
        return step
    }

    /// Whether ⌘Z may undo the latest decision: only while it is the latest edit of any kind, so
    /// the shortcut never reverts an old number after, say, a group was renamed.
    var canUndoReviewStepWithKeyboard: Bool {
        lastReviewStep.map { $0.revisionAfter == userEditRevision } ?? false
    }

    private static func isSameClaim(_ lhs: NumberDetection, _ rhs: NumberDetection) -> Bool {
        lhs.number == rhs.number && lhs.effectiveClaimState == rhs.effectiveClaimState
            && lhs.resolvedPlayerName == rhs.resolvedPlayerName && lhs.manualTeamSide == rhs.manualTeamSide
    }

    /// Runs number edits and records them as one step. Calls made inside `edits` join that step.
    func recordingReviewStep(_ action: SportsReviewStep.Action, _ detectionIDs: [UUID], edits: () -> Void) {
        guard !isRecordingReviewStep, let before = faceData else { return edits() }
        let ids = Set(detectionIDs)
        let ambiguousIDs = Set(ambiguousNumberDetections.map(\.id))
        let revisionBefore = userEditRevision
        let faceRevisionBefore = faceDataRevision
        isRecordingReviewStep = true
        reviewStepChangedGroups = false
        edits()
        isRecordingReviewStep = false

        let after = Dictionary((faceData?.numberDetections ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let changes = (before.numberDetections ?? []).compactMap { old -> SportsReviewStep.Change? in
            guard ids.contains(old.id), let new = after[old.id], !Self.isSameClaim(old, new) else { return nil }
            let face = old.associatedFaceID.flatMap { id in before.faces.first { $0.id == id } }
            return SportsReviewStep.Change(before: old, after: new, faceSide: face?.teamSide,
                                           faceNumber: face?.jerseyNumber, wasAmbiguous: ambiguousIDs.contains(old.id))
        }
        guard !changes.isEmpty else { return }
        reviewSteps.append(SportsReviewStep(action: action, changes: changes,
                                            groupsBefore: reviewStepChangedGroups ? (before.groups, before.faces) : nil,
                                            revisionBefore: revisionBefore, revisionAfter: userEditRevision,
                                            faceDataRevisionAfter: faceDataRevision,
                                            faceDataRevisionBefore: faceRevisionBefore))
        if reviewSteps.count > 100 { reviewSteps.removeFirst() }
    }

    /// Puts the numbers of the latest decision back as they were. Returns the first of them.
    @discardableResult
    func undoLastReviewStep() -> UUID? {
        guard let step = lastReviewStep, var data = faceData, var detections = data.numberDetections else { return nil }
        if let groupsBefore = step.groupsBefore {
            data.groups = groupsBefore.groups
            data.faces = groupsBefore.faces
        }
        for change in step.changes {
            guard let index = detections.firstIndex(where: { $0.id == change.before.id }) else { continue }
            let old = change.before
            detections[index].associatedFaceID = old.associatedFaceID
            detections[index].number = old.number
            detections[index].numberConfidence = old.numberConfidence
            detections[index].teamSide = old.teamSide
            detections[index].manualTeamSide = old.manualTeamSide
            detections[index].resolvedPlayerName = old.resolvedPlayerName
            detections[index].claimState = old.claimState
            if let faceID = old.associatedFaceID, let face = data.faces.firstIndex(where: { $0.id == faceID }) {
                data.faces[face].teamSide = change.faceSide
                data.faces[face].jerseyNumber = change.faceNumber
            }
        }
        data.numberDetections = detections
        guard commitFaceEdit(data) else { return nil }
        for change in step.changes {
            ambiguousNumberDetections.removeAll { $0.id == change.before.id }
            if change.wasAmbiguous { ambiguousNumberDetections.append(change.before) }
        }
        // Later steps were overtaken, so they go too.
        if let index = reviewSteps.firstIndex(where: { $0.id == step.id }) { reviewSteps.removeSubrange(index...) }
        // The state is again what the previous step left, so ⌘Z can continue with that one.
        if let last = reviewSteps.indices.last, reviewSteps[last].revisionAfter == step.revisionBefore {
            reviewSteps[last].revisionAfter = userEditRevision
            // Only when nothing else (a live-scan batch) changed face data in between.
            if reviewSteps[last].faceDataRevisionAfter == step.faceDataRevisionBefore {
                reviewSteps[last].faceDataRevisionAfter = faceDataRevision
            }
        }
        return step.changes.first?.before.id
    }

    /// Everything to review in the photos the browser's filters let through: numbers that match a
    /// player first, then the ones nobody wears.
    var sportsReviewPhotoGroups: [SportsReviewPhotoGroup] {
        let all = allSportsReviewPhotoGroups
        guard let reviewPhotoScope else { return all }
        return all.filter { reviewPhotoScope.contains(StandardizedPath.of($0.imageURL)) }
    }

    /// The jersey numbers to review in every photo, whatever the browser's filters.
    var allSportsReviewPhotoGroups: [SportsReviewPhotoGroup] {
        matchedReviewPhotoGroups + unlistedReviewPhotoGroups
    }

    /// Numbers with no player on the team sheets, by photo. Often a misread number of someone who
    /// is on them, so they are reviewed too. Skipped when the face already has a name, and before
    /// any team is set up, when no number could match — unless the photographer chose to review
    /// without teams, when these are the numbers still to name.
    private var unlistedReviewPhotoGroups: [SportsReviewPhotoGroup] {
        guard matchRoster?.resolutionRoster != nil else { return [] }
        let ambiguousIDs = Set(ambiguousNumberDetections.map(\.id))
        let items = (faceData?.numberDetections ?? []).compactMap { det -> SportsReviewItem? in
            guard det.effectiveClaimState == .suggested, det.resolvedPlayerName?.isEmpty != false,
                  !ambiguousIDs.contains(det.id) else { return nil }
            if let groupID = det.associatedFaceID.flatMap({ faceLookup[$0]?.groupID }),
               groupLookup[groupID]?.name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
                return nil
            }
            return SportsReviewItem(detection: det, reason: .notOnTeamSheet)
        }
        return Dictionary(grouping: items) { StandardizedPath.of($0.detection.imageURL) }.values
            .map { photoItems in
                SportsReviewPhotoGroup(
                    imageURL: photoItems[0].detection.imageURL,
                    items: photoItems.sorted {
                        ($0.detection.boundingBox.minX, $0.detection.id.uuidString)
                            < ($1.detection.boundingBox.minX, $1.detection.id.uuidString)
                    },
                    isOnTeamSheet: false
                )
            }
            .map { group in
                let path = StandardizedPath.of(group.imageURL)
                return (group: group, path: path, arrival: numberArrivals[path] ?? 0, name: group.imageURL.lastPathComponent)
            }
            .sorted { lhs, rhs in
                if lhs.arrival != rhs.arrival { return lhs.arrival < rhs.arrival }
                let order = lhs.name.localizedStandardCompare(rhs.name)
                return order == .orderedSame ? lhs.path < rhs.path : order == .orderedAscending
            }
            .map(\.group)
    }

    /// How often each number nobody wears was found, for rejecting a repeated misread at once.
    var unlistedNumberCounts: [Int: Int] {
        Dictionary(unlistedReviewPhotoGroups.flatMap(\.items).map { ($0.detection.number, 1) }, uniquingKeysWith: +)
    }

    /// Rejects every unlisted reading of `number`, such as a digit in a sponsor logo, as one step.
    func rejectUnlistedNumbers(_ number: Int) {
        let ids = unlistedReviewPhotoGroups.flatMap(\.items).filter { $0.detection.number == number }.map(\.id)
        recordingReviewStep(.rejected, ids) {
            guard var data = faceData, var detections = data.numberDetections else { return }
            let rejected = Set(ids)
            for index in detections.indices where rejected.contains(detections[index].id) {
                detections[index].claimState = .rejected
            }
            data.numberDetections = detections
            commitFaceEdit(data)
        }
    }

    /// Suggested (and ambiguous) claims grouped by source photo. Photos containing a
    /// number-only claim surface first (highest risk of a wrong name), with ties broken by filename.
    ///
    /// The order must not depend on decisions already made: ranking by what is still pending
    /// demoted a photo as soon as its number-only claim was confirmed, carrying the next focused
    /// claim in that photo far down the queue.
    private var matchedReviewPhotoGroups: [SportsReviewPhotoGroup] {
        let ambiguousIDs = Set(ambiguousNumberDetections.map(\.id))
        let items: [SportsReviewItem] = (faceData?.numberDetections ?? []).compactMap { det in
            guard det.effectiveClaimState == .suggested else { return nil }
            if ambiguousIDs.contains(det.id) {
                return SportsReviewItem(detection: det, reason: .ambiguousSide)
            }
            guard det.resolvedPlayerName?.isEmpty == false else { return nil }
            return SportsReviewItem(
                detection: det,
                reason: det.associatedFaceID == nil ? .numberOnly : .unconfirmedFace
            )
        }
        func rank(_ detection: NumberDetection) -> Int { detection.associatedFaceID == nil ? 0 : 1 }
        var photoRank: [String: Int] = [:]
        for det in faceData?.numberDetections ?? []
        where det.resolvedPlayerName?.isEmpty == false || ambiguousIDs.contains(det.id) {
            let key = StandardizedPath.of(det.imageURL)
            photoRank[key, default: 1] = min(photoRank[key, default: 1], rank(det))
        }
        let grouped = Dictionary(grouping: items) { StandardizedPath.of($0.detection.imageURL) }
        return grouped.compactMap { _, groupItems -> SportsReviewPhotoGroup? in
            guard let firstURL = groupItems.first?.detection.imageURL else { return nil }
            let sortedItems = groupItems.sorted { lhs, rhs in
                let lr = rank(lhs.detection)
                let rr = rank(rhs.detection)
                if lr != rr { return lr < rr }
                if lhs.detection.boundingBox.minX != rhs.detection.boundingBox.minX {
                    return lhs.detection.boundingBox.minX < rhs.detection.boundingBox.minX
                }
                if lhs.detection.number != rhs.detection.number {
                    return lhs.detection.number < rhs.detection.number
                }
                return lhs.detection.id.uuidString < rhs.detection.id.uuidString
            }
            return SportsReviewPhotoGroup(imageURL: firstURL, items: sortedItems)
        }
        // Sort keys worked out once per photo, not once per comparison.
        .map { group in
            let path = StandardizedPath.of(group.imageURL)
            return (group: group, path: path, arrival: numberArrivals[path] ?? 0,
                    priority: photoRank[path] ?? 1, name: group.imageURL.lastPathComponent)
        }
        .sorted { lhs, rhs in
            if lhs.arrival != rhs.arrival { return lhs.arrival < rhs.arrival }
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            let nameOrder = lhs.name.localizedStandardCompare(rhs.name)
            if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
            return lhs.path < rhs.path
        }
        .map(\.group)
    }

    /// Flat review queue in grouped-by-photo order so keyboard navigation steps through all
    /// detections in one photo consecutively before moving to the next photo.
    var sportsReviewItems: [SportsReviewItem] {
        sportsReviewPhotoGroups.flatMap(\.items)
    }

    func lensState(for lens: FaceLens) -> FaceLensState {
        faceData?.lensState(for: lens) ?? FaceLensState()
    }

    func lensGroups(for lens: FaceLens) -> [FaceGroup] {
        faceData?.groups(for: lens) ?? []
    }

    /// Run the switched-to lens's assist over the people groups. Cheap: works entirely from
    /// stored embeddings/detections, never re-detects or re-embeds.
    private func lensDidChange(to lens: FaceLens) {
        switch lens {
        case .face:
            updateMergeSuggestions()
        case .redCarpet:
            updateClothingMergeSuggestions()
        case .sports:
            // Do NOT auto-merge groups by jersey number: that silently asserts the number on a
            // torso identifies the face, exactly the body-association we don't trust. Merging by
            // number stays an explicit, user-initiated action ("Merge by numbers"). Switching to
            // the lens just (re)resolves claims so the cards and review queue are current.
            runSportsResolution()
        case .expression:
            break
        }
    }

    // MARK: - Red Carpet assist

    /// Replace the merge suggestions with clothing-assisted ones (combined face+clothing
    /// distance between existing groups). Runs off-main; suggestions land asynchronously.
    func updateClothingMergeSuggestions() {
        mergeSuggestionsTask?.cancel()
        mergeSuggestionsGeneration &+= 1
        let generation = mergeSuggestionsGeneration
        guard let data = faceData else {
            mergeSuggestions = []
            return
        }
        let groups = data.groups
        let faces = data.faces
        let folderURL = data.folderURL
        let expectedRevision = faceDataRevision
        let service = lensService
        mergeSuggestionsTask = Task(priority: .userInitiated) { [weak self] in
            let suggestions = await service.clothingAssistedMergeSuggestions(groups: groups, faces: faces)
            guard !Task.isCancelled,
                  let self,
                  self.mergeSuggestionsGeneration == generation,
                  self.faceDataRevision == expectedRevision,
                  self.faceData?.folderURL == folderURL,
                  self.activeLens == .redCarpet else { return }
            self.mergeSuggestions = suggestions
        }
    }

    // MARK: - Sports assist

    /// Number of groups merged by the last jersey-number assist run (transient, for UI feedback).
    var lastJerseyMergeCount = 0

    /// How many group merges the jersey-number assist would make right now (0 ⇒ nothing to merge,
    /// so the "Merge by numbers" action is hidden).
    var jerseyMergeCandidateCount: Int {
        guard let data = faceData else { return 0 }
        return Self.jerseyMergePlan(groups: data.groups, faces: data.faces).count
    }

    /// Merge people groups that share the same jersey number with agreeing kit colours.
    /// Conservative: groups with mixed member numbers, differently named groups, or colour
    /// disagreement never merge. Returns the number of merges applied.
    @discardableResult
    func applyJerseyNumberMerges() -> Int {
        guard let data = faceData else { return 0 }
        let plan = Self.jerseyMergePlan(groups: data.groups, faces: data.faces)
        for merge in plan {
            // Carry a name over before the source group is destroyed: mergeGroups keeps the
            // target's name, so move the source's name across when the target is unnamed.
            if let source = group(byID: merge.source), let target = group(byID: merge.target),
               target.name == nil, let sourceName = source.name {
                nameGroup(merge.target, name: sourceName)
            }
            mergeGroups(sourceID: merge.source, into: merge.target)
        }
        return plan.count
    }

    /// Decide which groups to merge based on jersey numbers. A group participates when its
    /// numbered faces agree on exactly one number; two groups merge when they share that
    /// number, are not named as different people, and their sampled kit colours agree
    /// (both-missing colours also block the merge — the same number on the other team must
    /// not collapse two players).
    nonisolated static func jerseyMergePlan(
        groups: [FaceGroup],
        faces: [DetectedFace]
    ) -> [(source: UUID, target: UUID)] {
        let lookup = Dictionary(uniqueKeysWithValues: faces.map { ($0.id, $0) })

        struct Entry {
            let groupID: UUID
            let number: Int
            let name: String?
            let size: Int
            let color: ColorRGB?
        }

        var entries: [Entry] = []
        for group in groups {
            let members = group.faceIDs.compactMap { lookup[$0] }
            let numbers = Set(members.compactMap(\.jerseyNumber))
            guard numbers.count == 1, let number = numbers.first else { continue }
            let colors = members.compactMap(\.jerseyColorRGB)
            let avgColor: ColorRGB? = colors.isEmpty ? nil : ColorRGB(
                r: colors.map(\.r).reduce(0, +) / Double(colors.count),
                g: colors.map(\.g).reduce(0, +) / Double(colors.count),
                b: colors.map(\.b).reduce(0, +) / Double(colors.count)
            )
            entries.append(Entry(groupID: group.id, number: number, name: group.name, size: group.faceIDs.count, color: avgColor))
        }

        func colorsAgree(_ a: ColorRGB?, _ b: ColorRGB?) -> Bool {
            guard let a, let b else { return false }
            let d = (a.r - b.r) * (a.r - b.r) + (a.g - b.g) * (a.g - b.g) + (a.b - b.b) * (a.b - b.b)
            return d.squareRoot() < 0.25
        }

        var merges: [(source: UUID, target: UUID)] = []
        for (_, candidates) in Dictionary(grouping: entries, by: \.number) where candidates.count >= 2 {
            // Target preference: named first, then largest.
            let ranked = candidates.sorted { a, b in
                if (a.name != nil) != (b.name != nil) { return a.name != nil }
                return a.size > b.size
            }
            guard let target = ranked.first else { continue }
            for other in ranked.dropFirst() {
                if let n1 = target.name, let n2 = other.name, n1 != n2 { continue }
                guard colorsAgree(target.color, other.color) else { continue }
                merges.append((source: other.groupID, target: target.groupID))
            }
        }
        return merges
    }

    // MARK: - Secondary Lens Prewarm

    /// Compute Expression/Red Carpet embeddings and clusterings in the background once the
    /// Face scan is complete (or when opening a folder whose stored lens data is missing or
    /// stale). Lens switches never wait on this — they show whatever grouping is stored, with
    /// an in-progress state until this pass lands.
    private func prewarmSecondaryLensesIfNeeded() {
        // No secondary lenses ship in 2.0, so skip the background embedding passes entirely.
        guard FaceRecognitionDefaults.multiLensEnabled else { return }
        guard let data = faceData, data.scanComplete, !data.faces.isEmpty else { return }

        let staleLenses = FaceLens.allCases.filter { lens in
            switch lens {
            case .face, .sports:
                // Face is clustered by the scan; Sports works from jersey detections the
                // scan already stored — neither needs embedding prewarm.
                false
            case .expression:
                needsPrewarm(data.lensState(for: lens), version: FaceRecognitionDefaults.expressionEmbeddingVersion)
            case .redCarpet:
                needsPrewarm(data.lensState(for: lens), version: FaceRecognitionDefaults.redCarpetEmbeddingVersion)
            }
        }
        guard !staleLenses.isEmpty else { return }

        lensPrewarmTask?.cancel()

        // Mark the stale lenses as in-progress (in memory only; persisted state stays as-is
        // so an interrupted prewarm simply re-runs on the next folder open).
        var marked = data
        for lens in staleLenses {
            var state = marked.lensState(for: lens)
            state.status = .embedding
            marked.setLensState(state, for: lens)
        }
        faceData = marked

        let faces = marked.faces
        let folderURL = marked.folderURL
        let persistenceService = folderLoadService
        let service = lensService

        lensPrewarmTask = Task(priority: .utility) { [weak self] in
            let outcome = await service.prewarm(
                faces: faces,
                folderURL: folderURL,
                persistenceService: persistenceService
            )
            guard !Task.isCancelled else { return }
            self?.applyLensPrewarm(outcome)
        }
    }

    /// A lens needs (re)computation unless its stored results are complete on the current
    /// embedding version. `.embedding` from a superseded in-memory run also re-queues.
    private func needsPrewarm(_ state: FaceLensState, version: Int) -> Bool {
        state.status != .complete || (state.embeddingVersion ?? 0) < version
    }

    private func applyLensPrewarm(_ outcome: FaceLensPrewarmOutcome) {
        // The folder may have changed while the prewarm ran; results merge by face ID, so
        // faces deleted in the meantime simply drop out.
        guard var data = faceData, data.folderURL == outcome.folderURL else { return }

        let indexByID = faceIndexMap(from: data)
        for (id, print) in outcome.appearancePrints {
            if let i = indexByID[id] { data.faces[i].appearanceFeaturePrintData = print }
        }
        for (id, item) in outcome.clothingPrints {
            if let i = indexByID[id] {
                data.faces[i].clothingFeaturePrintData = item.data
                data.faces[i].clothingRect = item.rect
            }
        }

        let validIDs = Set(data.faces.map(\.id))
        data.setLensState(FaceLensState(
            groups: Self.sanitizedLensGroups(outcome.expressionGroups, validFaceIDs: validIDs),
            status: .complete,
            embeddingVersion: FaceRecognitionDefaults.expressionEmbeddingVersion,
            lastUpdated: Date()
        ), for: .expression)
        // Red Carpet keeps no groups of its own (it assists the canonical people groups);
        // a complete state just records that the clothing embeddings are ready.
        data.setLensState(FaceLensState(
            groups: [],
            status: .complete,
            embeddingVersion: FaceRecognitionDefaults.redCarpetEmbeddingVersion,
            lastUpdated: Date()
        ), for: .redCarpet)

        faceData = data
        lensPrewarmTask = nil
        scheduleFaceDataPersistence(data)
    }

    /// Drop face IDs that no longer exist (deleted while the prewarm ran) and repair
    /// representatives; empty groups vanish.
    nonisolated private static func sanitizedLensGroups(_ groups: [FaceGroup], validFaceIDs: Set<UUID>) -> [FaceGroup] {
        groups.compactMap { group in
            var sanitized = group
            sanitized.faceIDs = sanitized.faceIDs.filter { validFaceIDs.contains($0) }
            guard !sanitized.faceIDs.isEmpty else { return nil }
            if !sanitized.faceIDs.contains(sanitized.representativeFaceID) {
                sanitized.representativeFaceID = sanitized.faceIDs[0]
            }
            return sanitized
        }
    }

    // Track matches between groups and known people
    // Maps groupID -> (knownPersonID, matchConfidence)
    var knownPersonMatchByGroup: [UUID: (personID: UUID, confidence: Float)] = [:]

    // MARK: - Sports tagging
    /// Per-folder match setup (home/away teams). Drives number→player resolution.
    var matchRoster: MatchRoster? {
        didSet {
            matchRosterRevision &+= 1
            rematchKnownPeopleIfPrioritiesChanged()
        }
    }
    @ObservationIgnored private var matchRosterRevision: UInt64 = 0
    /// Standalone numbers that couldn't be resolved unambiguously (same number on
    /// both teams with unknown side, etc.) — surfaced for manual assignment.
    var ambiguousNumberDetections: [NumberDetection] = []

    /// Recent jersey-number decisions, oldest first, so an accidental one can be undone.
    private var reviewSteps: [SportsReviewStep] = []
    @ObservationIgnored private var isRecordingReviewStep = false
    /// Set while a review step's edits change face groups, so the step keeps them for undo.
    @ObservationIgnored private var reviewStepChangedGroups = false

    @ObservationIgnored private let matchRosterService = MatchRosterService.shared
    @ObservationIgnored private var matchRosterLoadTask: Task<Void, Never>?
    @ObservationIgnored private var matchRosterLoadRequestID = UUID()
    /// Per-folder private mission context (prioritized people, notes) loaded alongside face data.
    var folderMissionContext: FolderMissionContext? {
        didSet { rematchKnownPeopleIfPrioritiesChanged() }
    }
    @ObservationIgnored private var missionContextLoadTask: Task<Void, Never>?
    /// The folder's own guest-list setup (`.face_data/event_setup.json`), if any.
    var folderEventSetup: FolderEventSetup? {
        didSet { rematchKnownPeopleIfPrioritiesChanged() }
    }

    /// The displayed folder's own small choices (hidden rows, "different people" spellings).
    var folderPreferences = FolderPreferences()
    @ObservationIgnored private var spellingMismatchCache: (key: Int, value: [GuestSpellingMismatch])?

    /// Face groups named one letter off a guest, not yet settled. Cached: it compares every
    /// named group with every guest still to find.
    var guestSpellingMismatches: [GuestSpellingMismatch] {
        guard let event = folderEvent, !event.guests.isEmpty else { return [] }
        let groups = sortedGroups.compactMap { group -> (id: UUID, name: String)? in
            guard group.id != Self.unmatchedGroupID,
                  let name = group.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
            return (group.id, name)
        }
        var hasher = Hasher()
        hasher.combine(event.guests.map(\.name))
        hasher.combine(event.guests.map(\.id))
        hasher.combine(groups.map(\.name))
        hasher.combine(groups.map(\.id))
        hasher.combine(folderPreferences.differentPeopleSpellings)
        let key = hasher.finalize()
        if let cache = spellingMismatchCache, cache.key == key { return cache.value }
        let value = GuestSpellingMismatch.find(
            guests: event.guests, groups: groups,
            differentPeople: folderPreferences.differentPeopleSpellingSet
        )
        spellingMismatchCache = (key, value)
        return value
    }

    /// Changes and saves the displayed folder's preferences.
    @discardableResult
    func updateFolderPreferences(_ change: @escaping @Sendable (inout FolderPreferences) -> Void) async -> Bool {
        guard let folderURL = displayedFolderURL?.standardizedFileURL else { return false }
        do {
            let saved = try await FolderPreferencesService.shared.update(for: folderURL, change)
            if displayedFolderURL?.standardizedFileURL == folderURL { folderPreferences = saved }
            return true
        } catch {
            errorMessage = String(localized: "This choice couldn't be saved with the folder. \(UserFacingErrorCause.sentence(for: error))")
            return false
        }
    }

    /// "Different people": the group and the guest keep their spellings and stop being pointed out.
    func markDifferentPeople(_ mismatch: GuestSpellingMismatch) async {
        let key = mismatch.pairKey
        await updateFolderPreferences { preferences in
            var pairs = preferences.differentPeopleSpellings ?? []
            if !pairs.contains(key) { pairs.append(key) }
            preferences.differentPeopleSpellings = pairs
        }
    }

    /// The event whose guest list applies to this folder: its own setup, else the event the
    /// linked mission references. Read live from the Events library.
    var folderEvent: PhotoEvent? {
        FolderEventResolver.event(
            setup: folderEventSetup,
            missionEventID: folderMissionContext?.eventID,
            library: EventStore.shared.allEvents()
        )
    }

    /// Prioritized people for face-group naming in this folder with stable 1-based slots and
    /// roster jersey tags: explicit mission people first, then the event's guest list, then
    /// Match/Event Roster players.
    var prioritizedPeopleSlots: [FolderPrioritizedSlot] {
        let event = folderEvent
        return FolderPrioritizedPeopleMerger.slots(
            missionPeople: folderMissionContext?.prioritizedPeople ?? [],
            matchRoster: matchRoster,
            eventGuests: event?.guests ?? [],
            eventName: event?.displayName
        )
    }

    /// The Events library changed: a guest added to or removed from this folder's event
    /// changes who Known People matching prefers.
    func eventsLibraryDidChange() {
        rematchKnownPeopleIfPrioritiesChanged()
    }

    var prioritizedPeopleSuggestions: [(name: String, badge: String?)] {
        prioritizedPeopleSlots.map { ($0.person.name, $0.slotBadge) }
    }

    /// Normalized names already assigned to *other* face groups in the current folder so
    /// face-naming suggestions surface unidentified mission/roster people first.
    func assignedGroupNamesNormalized(excluding groupID: UUID?) -> Set<String> {
        var assigned = Set<String>()
        for group in sortedGroups where group.id != groupID {
            guard let name = group.name?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty else { continue }
            assigned.insert(ApprovedListService.normalize(name))
        }
        return assigned
    }

    func refreshFolderMissionContext(for folderURL: URL? = nil) {
        missionContextLoadTask?.cancel()
        guard let targetURL = (folderURL ?? displayedFolderURL)?.standardizedFileURL else {
            folderMissionContext = nil
            folderEventSetup = nil
            folderPreferences = FolderPreferences()
            matchRoster = nil
            return
        }
        missionContextLoadTask = Task { [weak self] in
            let loaded = await FolderMissionContextService.shared.loadWithOwnerFolder(for: targetURL)
            let loadedEventSetup = await FolderEventSetupService.shared.loadWithOwnerFolder(for: targetURL)
            let loadedPreferences = await FolderPreferencesService.shared.load(for: targetURL)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self,
                      self.displayedFolderURL?.standardizedFileURL == targetURL else { return }
                self.folderMissionContext = loaded?.context
                self.folderEventSetup = loadedEventSetup
                self.folderPreferences = loadedPreferences
            }
            guard let self else { return }
            _ = await self.loadMatchRoster(for: targetURL)
        }
    }
    @ObservationIgnored private let colorClusterer = TeamColorClusterer()
    @ObservationIgnored private let playerResolver = PlayerResolver()
    /// Minimum colour-cluster confidence to treat the split as trustworthy.
    @ObservationIgnored private let clusterConfidenceFloor: Float = 0.5

    // The currently selected group for thumbnail replacement (only one at a time)
    var selectedThumbnailReplacementGroupID: UUID?
    // The currently selected face within that group for thumbnail replacement
    var selectedThumbnailReplacementFaceID: UUID?

    // Cached sorted groups (invalidated when faceData changes)
    private(set) var sortedGroups: [FaceGroup] = []
    /// Confirmed jersey numbers to show inside a named player's face group (Sports lens only).
    private var confirmedNumbersByGroupID: [UUID: [NumberDetection]] = [:]
    /// Faces whose place in their group is borderline, for the subtle "double-check" marker.
    private(set) var matchDoubts: [UUID: FaceMatchDoubt] = [:]
    /// Sports lens: the shirt number read on each face's jersey, shown as a small badge on the
    /// face tile so it's clear which faces the numbers belong to. Rebuilt with the caches.
    @ObservationIgnored private(set) var shirtNumberByFaceID: [UUID: Int] = [:]
    @ObservationIgnored private(set) var matchDoubtsTask: Task<Void, Never>?
    private(set) var namedGroups: [FaceGroup] = []
    private(set) var unnamedGroups: [FaceGroup] = []

    // Fast face lookup by ID (invalidated when faceData changes)
    // Not observed - always rebuilt alongside sortedGroups
    @ObservationIgnored private var faceLookup: [UUID: DetectedFace] = [:]

    // Fast group lookup by ID (invalidated when faceData changes)
    // Not observed - always rebuilt alongside sortedGroups
    @ObservationIgnored private var groupLookup: [UUID: FaceGroup] = [:]

    // Fast face lookup by image URL (invalidated when faceData changes)
    @ObservationIgnored private var facesByImageURL: [URL: [DetectedFace]] = [:]

    // Detection configuration from settings
    var detectionConfig: FaceDetectionService.DetectionConfig {
        var config = FaceDetectionService.DetectionConfig()

        let confidence = AppDefaults.store.object(forKey: UserDefaultsKeys.faceMinConfidence) as? Double
        config.minConfidence = Float(confidence ?? 0.7)
        let minSize = AppDefaults.store.object(forKey: UserDefaultsKeys.faceMinFaceSize) as? Int
        config.minFaceSize = minSize ?? 50

        // Fast is the default. Thorough adds tiled detection for small/off-angle group-shot faces.
        config.tiledDetection = AppDefaults.store.object(forKey: UserDefaultsKeys.faceTiledDetection) as? Bool ?? false

        // OCR is an explicit scan action, independent of the legacy saved Sports toggle.
        config.sportsModeEnabled = false
        let ocrConf = AppDefaults.store.object(forKey: UserDefaultsKeys.sportsOCRConfidenceThreshold) as? Double
        config.sportsOCRConfidenceThreshold = Float(ocrConf ?? 0.5)
        let minHeight = AppDefaults.store.object(forKey: UserDefaultsKeys.sportsNumberMinHeightFraction) as? Double
        config.sportsNumberMinHeightFraction = CGFloat(minHeight ?? 0.02)

        return config
    }

    @ObservationIgnored private var activeScanTask: Task<FaceScanCompletion, Never>?
    @ObservationIgnored private var activeScanWorkerTask: Task<FaceScanWorkerResult, Never>?
    /// Folders whose UI-bound Known People/Sports finishing pass was deferred because another
    /// folder was displayed when their background scan completed.
    @ObservationIgnored private var deferredPostprocessingFolders: Set<URL> = []
    @ObservationIgnored private var metadataWriteTask: Task<Void, Never>?
    @ObservationIgnored private var currentMetadataWriteTaskID: UUID?
    @ObservationIgnored private var pendingReservedFaceDeletionCount = 0
    /// Person Shown write batches admitted and not yet finished (quit warns about and awaits them).
    @ObservationIgnored private var activeFieldMutationWriteCount = 0
    var hasPendingFieldMutationWrites: Bool { activeFieldMutationWriteCount > 0 }
    @ObservationIgnored private let injectedFieldMutationWriter: (@Sendable (MetadataFieldMutationWriteRequest) async -> MetadataFieldMutationWriteResult)?
    @ObservationIgnored private let fieldMutationModeResolver: @MainActor (Bool, Bool) -> MetadataWriteMode
    private(set) var fieldMutationResults: [MetadataFieldMutationWriteResult] = []
    @ObservationIgnored private var lensPrewarmTask: Task<Void, Never>?
    @ObservationIgnored private var faceDataLoadTask: Task<Void, Never>?
    @ObservationIgnored private var faceDataPersistenceTask: Task<Void, Never>?
    @ObservationIgnored private var faceDataLoadRequestID = UUID()
    private let detectionService = FaceDetectionService()
    private let thumbnailRegenerator: (@Sendable (DetectedFace) async throws -> Data)?
    private let scanDetector: (@Sendable (URL, FaceDetectionService.DetectionConfig) async throws -> FaceDetectionService.DetectionResult)?
    private let jerseyDetector: (@Sendable (URL, [DetectedFace]) async throws -> [JerseyReading])?
    /// Shared across off-main merge-suggestion recomputations so each face's feature print
    /// is unarchived once and reused, rather than allocating a fresh cache per call.
    /// FeaturePrintCache is thread-safe (`@unchecked Sendable`).
    @ObservationIgnored private let mergeFeaturePrintCache = FaceDetectionService.FeaturePrintCache()
    private let lensService = FaceLensService()
    @ObservationIgnored private let folderLoadService: FaceDataFolderLoadService
    @ObservationIgnored private let fileSignatureService: FaceScanFileSignatureService
    private let readService: SwiftExifReadService
    private let writeEngine: any MetadataWriteEngine
    private let sidecarService = MetadataSidecarService()
    private let xmpSidecarService = XMPSidecarService()
    private let logger = Logger(subsystem: "com.aagedal.photo-agent", category: "FaceRecognitionViewModel")
    @ObservationIgnored private let activityHistory: ActivityHistoryStore?
    @ObservationIgnored private let fileSystemService: FileSystemService
    @ObservationIgnored private let imageTrashHandler: any ImageTrashHandling

    init(
        readService: SwiftExifReadService,
        writeEngine: any MetadataWriteEngine,
        activityHistory: ActivityHistoryStore? = nil,
        faceModelAvailability: FaceRecognitionModelAvailability? = nil,
        fileSystemService: FileSystemService = FileSystemService(),
        imageTrashHandler: any ImageTrashHandling = SystemImageTrashHandler(),
        folderLoadService: FaceDataFolderLoadService = .shared,
        fileSignatureService: FaceScanFileSignatureService = .shared,
        scanDetector: (@Sendable (URL, FaceDetectionService.DetectionConfig) async throws -> FaceDetectionService.DetectionResult)? = nil,
        jerseyDetector: (@Sendable (URL, [DetectedFace]) async throws -> [JerseyReading])? = nil,
        thumbnailRegenerator: (@Sendable (DetectedFace) async throws -> Data)? = nil,
        fieldMutationWriter: (@Sendable (MetadataFieldMutationWriteRequest) async -> MetadataFieldMutationWriteResult)? = nil,
        fieldMutationModeResolver: @escaping @MainActor (Bool, Bool) -> MetadataWriteMode = {
            MetadataWriteMode.current(forC2PA: $0, isRaw: $1)
        }
    ) {
        self.readService = readService
        self.writeEngine = writeEngine
        self.injectedFieldMutationWriter = fieldMutationWriter
        self.fieldMutationModeResolver = fieldMutationModeResolver
        self.activityHistory = activityHistory
        self.faceModelAvailabilityOverride = faceModelAvailability
        self.fileSystemService = fileSystemService
        self.imageTrashHandler = imageTrashHandler
        self.folderLoadService = folderLoadService
        self.fileSignatureService = fileSignatureService
        self.scanDetector = scanDetector
        self.jerseyDetector = jerseyDetector
        self.thumbnailRegenerator = thumbnailRegenerator
        knownPeopleObserver = NotificationCenter.default.addObserver(
            forName: .knownPeopleDatabaseDidChange, object: nil, queue: .main
        ) { [weak self] notification in
            guard let change = notification.userInfo?[KnownPeopleIdentityChange.userInfoKey]
                as? KnownPeopleIdentityChange else { return }
            MainActor.assumeIsolated { self?.handleKnownPeopleIdentityChange(change) }
        }
        warmFolderPressureRegistration = ImageMemoryCoordinator.shared.registerPressureEviction(level: .warning) { [weak self] in
            Task { @MainActor [weak self] in
                self?.warmFolderCache.removeAll()
                self?.warmFolderOrder.removeAll()
            }
        }
    }

    deinit {
        if let knownPeopleObserver { NotificationCenter.default.removeObserver(knownPeopleObserver) }
        activeScanTask?.cancel()
        activeScanWorkerTask?.cancel()
        metadataWriteTask?.cancel()
        lensPrewarmTask?.cancel()
        faceDataLoadTask?.cancel()
        matchRosterLoadTask?.cancel()
        missionContextLoadTask?.cancel()
        mergeSuggestionsTask?.cancel()
        knownPeopleMatchTask?.cancel()
    }

    // MARK: - Cache Management

    private func invalidateCaches() {
        // Rebuild sorted groups
        guard let groups = faceData?.groups else {
            knownPersonMatchByGroup.removeAll()
            mergeSuggestions.removeAll()
            knownPersonSuggestions.removeAll()
            sortedGroups = []
            namedGroups = []
            unnamedGroups = []
            canRefine = false
            faceLookup = [:]
            groupLookup = [:]
            facesByImageURL = [:]
            confirmedNumbersByGroupID = [:]
            shirtNumberByFaceID = [:]
            matchDoubtsTask?.cancel()
            if !matchDoubts.isEmpty { matchDoubts = [:] }
            return
        }

        // Clear all suggestion/match state when switching folders; for in-folder edits,
        // prune only stale group IDs so accepting one suggestion or applying auto-matches
        // does not wipe remaining suggestions or tracked match badges.
        if faceData?.folderURL != previousFaceDataSnapshot?.folderURL {
            knownPersonMatchByGroup.removeAll()
            mergeSuggestions.removeAll()
            knownPersonSuggestions.removeAll()
        } else {
            let validGroupIDs = Set(groups.map(\.id))
            let unnamedGroupIDs = Set(groups.filter { ($0.name ?? "").isEmpty }.map(\.id))
            knownPersonMatchByGroup = knownPersonMatchByGroup.filter { validGroupIDs.contains($0.key) }
            let groupsByID = Dictionary(groups.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            knownPersonSuggestions = knownPersonSuggestions.compactMap { suggestion in
                let rejected = groupsByID[suggestion.groupID]?.rejectedKnownPersonIDs ?? []
                guard unnamedGroupIDs.contains(suggestion.groupID), !rejected.contains(suggestion.personID)
                else { return nil }
                var updated = suggestion
                if let target = suggestion.targetGroupID,
                   !(groupsByID[target].map { Self.group($0, carries: suggestion.personID, named: suggestion.personName) } ?? false) {
                    updated.targetGroupID = nil
                }
                updated.alternatives = suggestion.alternatives.compactMap { alternative in
                    guard !rejected.contains(alternative.personID) else { return nil }
                    guard let target = alternative.targetGroupID, !validGroupIDs.contains(target) else {
                        return alternative
                    }
                    var updatedAlternative = alternative
                    updatedAlternative.targetGroupID = nil
                    return updatedAlternative
                }
                return updated
            }
            mergeSuggestions.removeAll {
                guard let a = groupsByID[$0.group1ID], let b = groupsByID[$0.group2ID] else { return true }
                return $0.group1ID == $0.group2ID || a.isMarkedDistinct(from: b)
            }
        }

        // Live sharpness filter: only groups with at least one visible face appear in the display
        // lists. (groupLookup below keeps the FULL groups, so mutations still see every face.)
        let visibleFaceIDs: Set<UUID> = Set((faceData?.faces ?? []).filter(isVisibleByQuality).map(\.id))
        let visibleGroups = groups.filter { group in
            group.faceIDs.contains { visibleFaceIDs.contains($0) }
        }

        // Split into named/unnamed — both sort modes need this partition
        var named: [FaceGroup] = []
        var unnamed: [FaceGroup] = []
        for group in visibleGroups {
            if group.name != nil {
                named.append(group)
            } else {
                unnamed.append(group)
            }
        }
        named.sort {
            ($0.name ?? "").localizedCaseInsensitiveCompare($1.name ?? "") == .orderedAscending
        }

        // Separate auto-generated singletons from multi-face and user-created groups
        var multiface = unnamed.filter { $0.faceIDs.count > 1 || $0.userCreated == true }
        let singletons = unnamed.filter { $0.faceIDs.count == 1 && $0.userCreated != true }

        switch sortMode {
        case .bySize:
            multiface.sort { $0.faceIDs.count > $1.faceIDs.count }
        case .manual:
            break
        }

        // Build synthetic "Unmatched Faces" group from singletons, always placed last
        var unmatchedGroup: [FaceGroup] = []
        if !singletons.isEmpty {
            let allSingletonFaceIDs = singletons.flatMap(\.faceIDs)
            unmatchedGroup = [FaceGroup(
                id: Self.unmatchedGroupID,
                name: nil,
                representativeFaceID: singletons[0].representativeFaceID,
                faceIDs: allSingletonFaceIDs
            )]
        }

        namedGroups = named
        unnamedGroups = multiface + unmatchedGroup
        canRefine = !named.isEmpty && !unnamedGroups.isEmpty
        sortedGroups = named + multiface + unmatchedGroup

        // Rebuild group lookup (includes synthetic unmatched group for card view operations)
        groupLookup = [:]
        for group in groups {
            groupLookup[group.id] = group
        }
        if let syntheticGroup = unmatchedGroup.first {
            groupLookup[syntheticGroup.id] = syntheticGroup
        }

        // Rebuild face lookup and per-image index
        faceLookup = [:]
        facesByImageURL = [:]
        if let faces = faceData?.faces {
            for face in faces {
                faceLookup[face.id] = face
                facesByImageURL[face.imageURL, default: []].append(face)
            }
        }

        confirmedNumbersByGroupID = activeLens == .sports
            ? Self.confirmedNumbersByGroup(
                groups: named,
                visibleFaces: (faceData?.faces ?? []).filter { visibleFaceIDs.contains($0.id) },
                detections: faceData?.numberDetections ?? []
            )
            : [:]
        shirtNumberByFaceID = activeLens == .sports
            ? Self.shirtNumbers(faces: faceData?.faces ?? [], detections: faceData?.numberDetections ?? [])
            : [:]
        updateMatchDoubts()
    }

    /// The number read on each face's shirt: a number reading attached to the face (unless it
    /// was rejected), else the number found in the face's own torso area during the scan.
    nonisolated static func shirtNumbers(faces: [DetectedFace], detections: [NumberDetection]) -> [UUID: Int] {
        var numbers: [UUID: Int] = [:]
        var rejected = Set<UUID>()
        for detection in detections {
            guard let faceID = detection.associatedFaceID else { continue }
            if detection.effectiveClaimState == .rejected {
                rejected.insert(faceID)
            } else if numbers[faceID] == nil || detection.effectiveClaimState == .confirmed {
                numbers[faceID] = detection.number
            }
        }
        for face in faces where numbers[face.id] == nil && !rejected.contains(face.id) {
            if let number = face.jerseyNumber { numbers[face.id] = number }
        }
        return numbers
    }

    /// Recompute the uncertain-match markers off-main. Debounced, because face data changes many
    /// times a second during a live scan.
    private func updateMatchDoubts() {
        matchDoubtsTask?.cancel()
        guard let data = faceData, activeLens == .face || activeLens == .sports else {
            matchDoubtsTask = nil
            if !matchDoubts.isEmpty { matchDoubts = [:] }
            return
        }
        let groups = data.groups
        let faces = data.faces
        let revision = faceDataRevision
        let cache = mergeFeaturePrintCache
        matchDoubtsTask = Task.detached(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let doubts = FaceMatchDoubtEvaluator.evaluate(
                groups: groups, faces: faces, vector: { cache.getFeaturePrint(for: $0) }
            )
            await MainActor.run {
                guard !Task.isCancelled, let self, self.faceDataRevision == revision,
                      self.matchDoubts != doubts else { return }
                self.matchDoubts = doubts
            }
        }
    }

    /// The user looked at these faces and says they belong where they are.
    func confirmMatches(_ faceIDs: Set<UUID>) {
        guard var data = faceData else { return }
        var changed = false
        for index in data.faces.indices where faceIDs.contains(data.faces[index].id) {
            guard let groupID = data.faces[index].groupID,
                  data.faces[index].confirmedGroupID != groupID else { continue }
            data.faces[index].confirmedGroupID = groupID
            changed = true
        }
        guard changed else { return }
        commitFaceEdit(data)
    }

    /// Places confirmed jersey numbers with the face group of the same player, for photos where
    /// that player has no visible face — so a group shows every photo the person is tagged in,
    /// once. Display only: the numbers never become group members, so face matching is unaffected.
    nonisolated static func confirmedNumbersByGroup(
        groups: [FaceGroup],
        visibleFaces: [DetectedFace],
        detections: [NumberDetection]
    ) -> [UUID: [NumberDetection]] {
        func key(_ name: String?) -> String {
            (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        let confirmed = detections.filter { $0.effectiveClaimState == .confirmed && !key($0.resolvedPlayerName).isEmpty }
        guard !confirmed.isEmpty else { return [:] }

        // A player split over several groups gets the numbers once, on the largest of them.
        var targetByName: [String: FaceGroup] = [:]
        var nameByGroupID: [UUID: String] = [:]
        for group in groups where !group.isExcludedFromPersonShown {
            let name = key(group.name)
            guard !name.isEmpty else { continue }
            nameByGroupID[group.id] = name
            if let current = targetByName[name], current.faceIDs.count >= group.faceIDs.count { continue }
            targetByName[name] = group
        }

        var coveredPhotos: [String: Set<String>] = [:]
        for face in visibleFaces {
            guard let groupID = face.groupID, let name = nameByGroupID[groupID] else { continue }
            coveredPhotos[name, default: []].insert(face.imageURL.standardizedFileURL.path)
        }

        var result: [UUID: [NumberDetection]] = [:]
        for detection in confirmed.sorted(by: { $0.numberConfidence > $1.numberConfidence }) {
            let name = key(detection.resolvedPlayerName)
            guard let group = targetByName[name],
                  coveredPhotos[name, default: []].insert(detection.imageURL.standardizedFileURL.path).inserted
            else { continue }
            result[group.id, default: []].append(detection)
        }
        return result.mapValues { numbers in
            numbers.sorted {
                $0.imageURL.lastPathComponent.localizedStandardCompare($1.imageURL.lastPathComponent) == .orderedAscending
            }
        }
    }

    // MARK: - Load Existing Data

    /// The active browser pane has no folder: stop presenting the previous folder's faces.
    /// A background scan keeps running (its folder is tracked by `scanningFolderURL`).
    func clearDisplayedFolder() {
        guard displayedFolderURL != nil || faceData != nil else { return }
        stashCurrentFolderInWarmCache()
        matchRosterLoadTask?.cancel()
        matchRosterLoadRequestID = UUID()
        matchRoster = nil
        missionContextLoadTask?.cancel()
        folderMissionContext = nil
        folderEventSetup = nil
        folderPreferences = FolderPreferences()
        lensPrewarmTask?.cancel()
        faceDataLoadTask?.cancel()
        mergeSuggestionsTask?.cancel()
        mergeSuggestionsGeneration &+= 1
        faceDataLoadRequestID = UUID()
        displayedFolderURL = nil
        hasCompletedLoadForDisplayedFolder = false
        faceData = nil
        scanComplete = false
        clearThumbnailCaches()
    }

    /// Drops warm-cached face state for folders no longer open in any browser pane.
    func pruneWarmFolderCache(keeping folderURLs: Set<URL>) {
        guard !warmFolderCache.isEmpty else { return }
        let keptPaths = Set(folderURLs.map { $0.standardizedFileURL.path })
        warmFolderCache = warmFolderCache.filter { keptPaths.contains($0.key) }
        warmFolderOrder.removeAll { !keptPaths.contains($0) }
    }

    private func clearThumbnailCaches() {
        thumbnailCache.removeAllObjects()
        thumbnailDataCache.removeAllObjects()
        cachedThumbnailIDs.removeAll()
        inFlightThumbnailReloadIDs.removeAll()
    }

    private func stashCurrentFolderInWarmCache() {
        guard hasCompletedLoadForDisplayedFolder,
              let outgoingURL = displayedFolderURL,
              !isScanning(folderURL: outgoingURL) else { return }
        let path = outgoingURL.standardizedFileURL.path
        guard !stalePhotoDeletionFolders.contains(path) else { return }
        var thumbnails: [UUID: FaceThumbnailCacheEntry] = [:]
        thumbnails.reserveCapacity(cachedThumbnailIDs.count)
        for faceID in cachedThumbnailIDs {
            if let entry = thumbnailCache.object(forKey: faceID as NSUUID) {
                thumbnails[faceID] = entry
            }
        }
        warmFolderCache[path] = WarmFolderFaceEntry(
            faceData: faceData,
            scanComplete: scanComplete,
            thumbnails: thumbnails
        )
        warmFolderOrder.removeAll { $0 == path }
        warmFolderOrder.append(path)
        while warmFolderOrder.count > Self.maxWarmFolders {
            let evicted = warmFolderOrder.removeFirst()
            warmFolderCache.removeValue(forKey: evicted)
        }
    }

    private func restoreWarmThumbnails(_ thumbnails: [UUID: FaceThumbnailCacheEntry]) {
        clearThumbnailCaches()
        for (faceID, entry) in thumbnails {
            thumbnailDataCache.setObject(entry.data as NSData, forKey: faceID as NSUUID, cost: entry.data.count)
            thumbnailCache.setObject(entry, forKey: faceID as NSUUID)
            cachedThumbnailIDs.insert(faceID)
        }
    }

    private func hasAllCachedThumbnails(matching thumbnailData: [UUID: Data]) -> Bool {
        guard cachedThumbnailIDs.count == thumbnailData.count else { return false }
        for (faceID, data) in thumbnailData {
            guard let entry = thumbnailCache.object(forKey: faceID as NSUUID),
                  entry.data == data else {
                return false
            }
        }
        return true
    }

    private static func faceDataMatchesForDisplay(_ lhs: FolderFaceData?, _ rhs: FolderFaceData?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return true
        case let (l?, r?):
            guard l.folderURL.standardizedFileURL == r.folderURL.standardizedFileURL,
                  l.lastScanDate == r.lastScanDate,
                  l.scanComplete == r.scanComplete,
                  l.activeLens == r.activeLens,
                  l.faces.count == r.faces.count,
                  l.groups.count == r.groups.count,
                  (l.numberDetections?.count ?? 0) == (r.numberDetections?.count ?? 0) else {
                return false
            }
            for (lg, rg) in zip(l.groups, r.groups) {
                if lg.id != rg.id
                    || lg.name != rg.name
                    || lg.representativeFaceID != rg.representativeFaceID
                    || lg.faceIDs != rg.faceIDs
                    || lg.knownPersonID != rg.knownPersonID
                    || lg.manualNumber != rg.manualNumber
                    || lg.excludedFromPersonShown != rg.excludedFromPersonShown {
                    return false
                }
            }
            return true
        default:
            return false
        }
    }

    func loadFaceData(for folderURL: URL, cleanupPolicy: FaceCleanupPolicy) {
        let standardizedURL = folderURL.standardizedFileURL
        let targetPath = standardizedURL.path
        let isSameFolder = displayedFolderURL == standardizedURL
        if !isSameFolder {
            stashCurrentFolderInWarmCache()
            matchRosterLoadTask?.cancel()
            matchRosterLoadRequestID = UUID()
            matchRoster = nil
            missionContextLoadTask?.cancel()
            folderMissionContext = nil
            folderEventSetup = nil
            folderPreferences = FolderPreferences()
        }
        displayedFolderURL = standardizedURL
        refreshFolderMissionContext(for: standardizedURL)
        lensPrewarmTask?.cancel()
        faceDataLoadTask?.cancel()
        let requestID = UUID()
        faceDataLoadRequestID = requestID

        // If this folder is currently running an interactive live scan, present its live
        // reconciled snapshot directly rather than contending with the scan's folder reservation.
        if isScanning(folderURL: folderURL), !activeScanUsesRetainedAuthority {
            warmFolderCache.removeValue(forKey: targetPath)
            warmFolderOrder.removeAll { $0 == targetPath }
            hasCompletedLoadForDisplayedFolder = false
            if let live = liveScanFolderData,
               live.folderURL.standardizedFileURL == standardizedURL {
                faceData = live
                scanComplete = false
                installThumbnails(liveScanThumbnailData)
                return
            }
            // The scan is still preparing its initial seed while holding the folder reservation.
            // Clear stale previous-folder UI and let scanFolder publish the seed once ready.
            if !isSameFolder {
                userEditRevision &+= 1
                faceData = nil
                scanComplete = false
                mergeSuggestionsTask?.cancel()
                mergeSuggestionsGeneration &+= 1
                clearThumbnailCaches()
            }
            return
        }

        // Restore warm-cached face state synchronously when switching between open split
        // panes, then verify against disk in the background so expiration cleanup and
        // external edits still apply without flashing empty or re-decoding thumbnails.
        if !isSameFolder {
            userEditRevision &+= 1
            mergeSuggestionsTask?.cancel()
            mergeSuggestionsGeneration &+= 1
            if !stalePhotoDeletionFolders.contains(targetPath),
               let warm = warmFolderCache.removeValue(forKey: targetPath) {
                warmFolderOrder.removeAll { $0 == targetPath }
                faceData = warm.faceData
                scanComplete = warm.scanComplete
                restoreWarmThumbnails(warm.thumbnails)
                hasCompletedLoadForDisplayedFolder = true
                if let restored = faceData { restoreJerseyScanChoice(for: restored) }
            } else {
                faceData = nil
                scanComplete = false
                clearThumbnailCaches()
                hasCompletedLoadForDisplayedFolder = false
            }
        }

        let pendingPersistence = faceDataPersistenceTask
        let pendingMetadataWrite = metadataWriteTask
        let folderLoadService = self.folderLoadService
        faceDataLoadTask = Task(priority: .userInitiated) { [weak self] in
            _ = await pendingPersistence?.value
            _ = await pendingMetadataWrite?.value
            let result: FaceDataFolderLoadResult
            do {
                result = try await folderLoadService.loadWithFolderReservation(
                    folderURL: folderURL,
                    cleanupPolicy: cleanupPolicy
                )
            } catch {
                guard let self,
                      !Task.isCancelled,
                      self.faceDataLoadRequestID == requestID,
                      self.displayedFolderURL == standardizedURL else { return }
                self.errorMessage = String(localized: "Failed to load face data: \(error.localizedDescription)")
                return
            }
            guard let self,
                  self.faceDataLoadRequestID == requestID,
                  self.displayedFolderURL == standardizedURL else {
                return
            }

            switch result {
            case .cancelled:
                return
            case .complete(let evidence):
                self.hasCompletedLoadForDisplayedFolder = true
                self.stalePhotoDeletionFolders.remove(targetPath)
                // Reload establishes a new authority and invalidates edits queued from the
                // pre-load presentation. Retire old folders' potentially large embeddings.
                self.photoDeletionGenerations[targetPath, default: 0] &+= 1
                self.durableFaceSnapshots.removeAll()
                self.durableFaceSnapshots[targetPath] = evidence.faceData
                let faceDataUnchanged = Self.faceDataMatchesForDisplay(self.faceData, evidence.faceData)
                if !faceDataUnchanged {
                    self.faceData = evidence.faceData
                }
                if self.scanComplete != evidence.scanCompleteWithThumbnails {
                    self.scanComplete = evidence.scanCompleteWithThumbnails
                }
                if !faceDataUnchanged || !self.hasAllCachedThumbnails(matching: evidence.thumbnailData) {
                    self.installThumbnails(evidence.thumbnailData)
                }

                if case .deletionFailed(let message) = evidence.cleanupDisposition {
                    self.errorMessage = String(localized: "Failed to remove expired face data: \(message)")
                }

                guard let loaded = evidence.faceData else { return }
                if !isSameFolder { self.restoreJerseyScanChoice(for: loaded) }
                self.reofferUnansweredPersonShownUpdate(for: loaded)
                if self.deferredPostprocessingFolders.remove(folderURL.standardizedFileURL) != nil {
                    if self.folderHasJerseyData {
                        self.scheduleMatchRosterLoad(for: folderURL, resolveAfterLoad: true)
                    }
                    self.applyKnownPeopleMatches()
                }
                self.prewarmSecondaryLensesIfNeeded()
            }
        }
    }

    /// Test and command-boundary synchronization without exposing the task itself.
    func waitForCurrentFaceDataLoad() async {
        _ = await faceDataLoadTask?.value
    }

    /// Suspends until the latest queued face-data mutation has crossed the serialized durable
    /// boundary. Mutations remain UI-immediate, while their ordered writes never block MainActor.
    func waitForCurrentFaceDataPersistence() async {
        _ = await faceDataPersistenceTask?.value
    }

    @discardableResult
    private func scheduleFaceDataPersistence(
        _ data: FolderFaceData,
        deletingThumbnailIDs: [UUID] = [],
        failurePrefix: String = String(localized: "Failed to save face data"),
        enclosingMetadataWriteID: UUID? = nil
    ) -> Task<Void, Never> {
        let expectedRevision = faceDataRevision
        let folderIdentity = data.folderURL.standardizedFileURL.path
        if durableFaceSnapshots[folderIdentity] == nil,
           let previous = previousFaceDataSnapshot,
           previous.folderURL.standardizedFileURL.path == folderIdentity {
            durableFaceSnapshots[folderIdentity] = previous
        }
        let expectedDeletionGeneration = photoDeletionGenerations[folderIdentity, default: 0]
        let precedingTask = faceDataPersistenceTask
        let precedingMetadataWrite = (enclosingMetadataWriteID != nil && currentMetadataWriteTaskID == enclosingMetadataWriteID)
            ? nil
            : metadataWriteTask
        let service = folderLoadService
        let task = Task(priority: .utility) { [weak self] in
            _ = await precedingTask?.value
            _ = await precedingMetadataWrite?.value
            guard let self else { return }
            // An edit captured before a pending photo deletion cannot restore its removed
            // faces by replaying an old whole-document snapshot after the transaction.
            guard !self.stalePhotoDeletionFolders.contains(folderIdentity),
                  self.photoDeletionGenerations[folderIdentity, default: 0] == expectedDeletionGeneration else {
                self.stalePhotoDeletionFolders.insert(folderIdentity)
                self.warmFolderCache.removeValue(forKey: folderIdentity)
                self.warmFolderOrder.removeAll { $0 == folderIdentity }
                if self.faceDataRevision == expectedRevision {
                    self.errorMessage = String(localized: "Face data changed before this edit could be saved. This edit was not saved. Reload the folder and reapply the edit.")
                }
                return
            }
            guard let baseline = self.durableFaceSnapshots[folderIdentity] else {
                if self.faceDataRevision == expectedRevision {
                    self.errorMessage = String(localized: "Face data has no saved baseline. Reload the folder and reapply the edit.")
                }
                return
            }
            let result = await service.persistWithFolderReservation(
                data,
                deletingThumbnailIDs: deletingThumbnailIDs,
                expectedSnapshot: baseline
            )
            if case .committed = result {
                self.durableFaceSnapshots[folderIdentity] = data
            }
            guard self.faceDataRevision == expectedRevision,
                  let failure = result.failureMessage else { return }
            self.errorMessage = String(localized: "\(failurePrefix): \(failure)")
        }
        faceDataPersistenceTask = task
        return task
    }

    @discardableResult
    private func scheduleFaceDataDeletion(for folderURL: URL) -> Task<Void, Never> {
        let expectedRevision = faceDataRevision
        let precedingTask = faceDataPersistenceTask
        let precedingMetadataWrite = metadataWriteTask
        let service = folderLoadService
        let task = Task(priority: .utility) { [weak self] in
            _ = await precedingTask?.value
            _ = await precedingMetadataWrite?.value
            let result = await service.deleteAllWithFolderReservation(for: folderURL)
            guard let self, self.faceDataRevision == expectedRevision else { return }
            if let failure = result.failureMessage {
                self.errorMessage = String(localized: "Failed to delete face data: \(failure)")
            } else if case .committed = result {
                let deletedPath = folderURL.standardizedFileURL.path
                self.warmFolderCache.removeValue(forKey: deletedPath)
                self.warmFolderOrder.removeAll { $0 == deletedPath }
                if self.displayedFolderURL == folderURL.standardizedFileURL {
                    self.faceData = nil
                    self.clearThumbnailCaches()
                    self.scanComplete = false
                }
            }
        }
        faceDataPersistenceTask = task
        return task
    }

    private func installThumbnails(_ thumbnailData: [UUID: Data]) {
        clearThumbnailCaches()
        for (faceID, data) in thumbnailData {
            thumbnailDataCache.setObject(data as NSData, forKey: faceID as NSUUID, cost: data.count)
            if let image = NSImage(data: data) {
                thumbnailCache.setObject(FaceThumbnailCacheEntry(image: image, data: data), forKey: faceID as NSUUID)
                cachedThumbnailIDs.insert(faceID)
            }
        }
    }

    private func cachedThumbnailData(for faceID: UUID) -> Data? {
        if let cached = thumbnailDataCache.object(forKey: faceID as NSUUID) {
            return cached as Data
        }
        if let entry = thumbnailCache.object(forKey: faceID as NSUUID) {
            return entry.data
        }
        return nil
    }

    private func loadThumbnailData(for faceID: UUID) async -> Data? {
        if let cached = cachedThumbnailData(for: faceID) {
            return cached
        }
        guard let folderURL = faceData?.folderURL ?? displayedFolderURL else {
            return nil
        }
        let targetPath = folderURL.standardizedFileURL.path
        guard case .complete(let data?) = await folderLoadService.loadThumbnailData(
            faceID: faceID,
            folderURL: folderURL
        ) else {
            return nil
        }
        if (faceData?.folderURL ?? displayedFolderURL)?.standardizedFileURL.path == targetPath {
            thumbnailDataCache.setObject(data as NSData, forKey: faceID as NSUUID, cost: data.count)
        }
        return data
    }

    /// True only when the active background scan belongs to the folder represented by the face bar.
    /// A scan in another folder remains visible in Activity without taking over this folder's UI.
    func isScanning(folderURL: URL?) -> Bool {
        guard isScanning, let folderURL, let scanningFolderURL else { return false }
        // By path: one of the two may have a trailing slash, depending on where it came from.
        return folderURL.standardizedFileURL.path == scanningFolderURL.standardizedFileURL.path
    }

    // MARK: - Scan Folder

    /// Scan folder for faces with incremental support.
    /// - Parameters:
    ///   - imageURLs: All image URLs in the folder
    ///   - folderURL: The folder being scanned
    ///   - forceFullScan: If true, deletes existing data and rescans all images
    ///   - includeJerseyNumbers: Explicitly runs jersey OCR alongside a full face rescan.
    ///     The caller must confirm that existing face groups/names will be reset.
    @discardableResult
    func scanFolder(imageURLs: [URL], folderURL: URL, forceFullScan: Bool = false, includeJerseyNumbers: Bool = false,
                    retainedAuthority: MCPFaceScanAdmissionService.RetainedFolder? = nil,
                    validateNativeAuthority: @escaping @Sendable () throws -> Void = {}) -> FaceFolderScanAdmission {
        let request = FaceFolderScanRequest(imageURLs: imageURLs, folderURL: folderURL,
            forceFullScan: forceFullScan, includeJerseyNumbers: includeJerseyNumbers)
        guard !isScanning else { return .refused(.scanAlreadyRunning) }
        if let retainedAuthority {
            let prepared = retainedAuthority.prepared
            guard request.folderURL == prepared.folderURL.standardizedFileURL,
                  request.imageURLs.map(\.standardizedFileURL) == prepared.imageURLs.map(\.standardizedFileURL),
                  request.forceFullScan == prepared.forceFullScan,
                  request.includeJerseyNumbers == prepared.includeJerseyNumbers else {
                return .refused(.invalidInventory("the retained intent differs from the requested scan"))
            }
            do {
                try validateNativeAuthority()
                try retainedAuthority.validate()
                try validateNativeAuthority()
            }
            catch { return .refused(.reservationFailed(error.localizedDescription)) }
        }
        let effectAuthority: FaceDataFolderLoadService.EffectAuthority?
        if let retained = retainedAuthority {
            effectAuthority = { folder in
                guard folder.standardizedFileURL == retained.prepared.folderURL.standardizedFileURL else {
                    throw MCPFaceScanAdmissionService.Failure.staleSnapshot
                }
                try validateNativeAuthority()
                try retained.validateForEffect(folderURL: folder)
                try validateNativeAuthority()
            }
        } else {
            effectAuthority = nil
        }
        guard faceModelAvailability.isAvailable else {
            errorMessage = faceModelAvailability.detail
            return .refused(.modelUnavailable(faceModelAvailability))
        }
        guard renameQuiescenceFolderURL != request.folderURL else {
            errorMessage = FaceFolderScanRefusal.renameInProgress.message
            return .refused(.renameInProgress)
        }
        let forceFullScan = request.forceFullScan

        // The scan owns its own initial disk snapshot. Prevent an older navigation load from
        // publishing over incremental results once detection has started.
        faceDataLoadTask?.cancel()
        faceDataLoadRequestID = UUID()

        // A scan invalidates the face set the prewarm was working from.
        lensPrewarmTask?.cancel()

        var preparedConfig = detectionConfig
        preparedConfig.sportsModeEnabled = includeJerseyNumbers
        let config = preparedConfig
        let detectionService = self.detectionService
        let scanDetector = self.scanDetector
        let thumbnailRegenerator = self.thumbnailRegenerator
        let folderLoadService = self.folderLoadService
        let fileSignatureService = self.fileSignatureService
        let pendingPersistence = faceDataPersistenceTask

        isScanning = true
        isCancellingScan = false
        scanningIncludesJerseyNumbers = includeJerseyNumbers
        resetLiveScanState()
        activeScanUsesRetainedAuthority = retainedAuthority != nil
        scanningFolderURL = folderURL.standardizedFileURL
        if includeJerseyNumbers, retainedAuthority == nil { startLiveNumbers(existing: [], folderURL: folderURL) }
        scanProcessedCount = 0
        scanTotalCount = imageURLs.count
        scanProgress = "0/\(imageURLs.count)"
        errorMessage = nil
        scanningGroups = []

        activeScanTask = Task(priority: .userInitiated) {
            defer { retainedAuthority?.release() }
            _ = await pendingPersistence?.value
            // Acquire off MainActor before reading or deleting the scan snapshot. The folder
            // lease excludes both helper photo reads and retained GUI writes until the exact
            // final result (including cancelled partial work) has been persisted and reloaded.
            let reservation: MCPProcessReservationLease?
            do {
                if let retainedAuthority {
                    try validateNativeAuthority()
                    try retainedAuthority.validate()
                    try validateNativeAuthority()
                    reservation = nil
                } else {
                    reservation = try await Task.detached(priority: .utility) {
                        try MCPProcessReservation.acquireFolder(folderURL)
                    }.value
                }
            } catch {
                self.errorMessage = error.localizedDescription
                self.isScanning = false
                self.isCancellingScan = false
                self.resetLiveScanState()
                self.scanningFolderURL = nil
                self.scanProgress = ""
                self.scanProcessedCount = 0
                self.scanTotalCount = 0
                self.activeScanTask = nil
                return FaceScanCompletion(
                    folderURL: folderURL.standardizedFileURL,
                    outcome: .refused(.reservationFailed(error.localizedDescription))
                )
            }
            defer { reservation?.release() }

            @MainActor func refuseAuthority(_ error: any Error, reset: FaceDataDeletionResult? = nil) -> FaceScanCompletion {
                self.errorMessage = error.localizedDescription
                self.isScanning = false
                self.isCancellingScan = false
                self.resetLiveScanState()
                self.scanningFolderURL = nil
                self.scanProgress = ""
                self.scanProcessedCount = 0
                self.scanTotalCount = 0
                self.activeScanTask = nil
                return FaceScanCompletion(folderURL: request.folderURL,
                    outcome: .refused(.reservationFailed(error.localizedDescription)),
                    persistenceError: error.localizedDescription, resetPersistence: reset)
            }

            // Validate the caller's whole scope before reset/pruning can discard saved results.
            let inventoryRefusal = await Task.detached(priority: .utility) {
                await fileSignatureService.validateCompleteInventory(request)
            }.value
            if let inventoryRefusal {
                self.errorMessage = inventoryRefusal.message
                self.isScanning = false
                self.isCancellingScan = false
                self.resetLiveScanState()
                self.scanningFolderURL = nil
                self.scanProgress = ""
                self.scanProcessedCount = 0
                self.scanTotalCount = 0
                self.activeScanTask = nil
                return FaceScanCompletion(folderURL: request.folderURL, outcome: .refused(inventoryRefusal))
            }

            do { try effectAuthority?(folderURL) }
            catch { return refuseAuthority(error) }

            let writeCapability: FaceDataWriteCapability?
            do {
                if let effectAuthority {
                    writeCapability = try await folderLoadService.prepareWriteCapability(
                        folderURL: folderURL, effectAuthority: effectAuthority)
                } else {
                    writeCapability = nil
                }
            } catch { return refuseAuthority(error) }

            var resetPersistence: FaceDataDeletionResult?
            let initialSnapshot: FaceDataFolderLoadEvidence?
            if forceFullScan {
                // Retained reset observes cancellation between removals and returns its
                // physical prefix. Legacy native preparation keeps its detached behavior.
                let deletion: FaceDataDeletionResult
                if let writeCapability {
                    // Retained resets sample scan cancellation between physical removals.
                    deletion = await folderLoadService.deleteAll(for: folderURL,
                        effectAuthority: effectAuthority, writeCapability: writeCapability)
                } else {
                    deletion = await Task.detached(priority: .utility) {
                        await folderLoadService.deleteAll(for: folderURL, effectAuthority: effectAuthority)
                    }.value
                }
                resetPersistence = deletion
                guard deletion.deletionCompleted else {
                    // A failed reset must never authorize a fresh scan/save. Keep the snapshot
                    // available for inspection; resetPersistence retains its exact physical effects.
                    if case .anchored(let evidence) = deletion, !evidence.removedRelativePaths.isEmpty {
                        self.errorMessage = String(localized: "Face reset stopped after removing \(evidence.removedRelativePaths.count) saved entries. Review the folder before retrying.")
                    } else {
                        self.errorMessage = deletion.failureMessage.map {
                            String(localized: "Failed to remove previous face data: \($0)")
                        } ?? String(localized: "Face scan stopped before previous face data was removed.")
                    }
                    self.isScanning = false
                    self.isCancellingScan = false
                    self.resetLiveScanState()
                    self.scanningFolderURL = nil
                    self.scanProgress = ""
                    self.scanProcessedCount = 0
                    self.scanTotalCount = 0
                    self.activeScanTask = nil
                    let resetOutcome: FaceScanCompletion.Outcome
                    if case .anchored(let evidence) = deletion, evidence.cancellationRequested,
                       evidence.failureMessage == nil {
                        resetOutcome = .cancelled
                    } else {
                        resetOutcome = .refused(.resetFailed(self.errorMessage ?? String(localized: "Face scan reset failed.")))
                    }
                    return FaceScanCompletion(
                        folderURL: folderURL.standardizedFileURL,
                        outcome: resetOutcome,
                        persistenceError: deletion.failureMessage,
                        resetPersistence: deletion
                    )
                }
                let resetPath = folderURL.standardizedFileURL.path
                self.warmFolderCache.removeValue(forKey: resetPath)
                self.warmFolderOrder.removeAll { $0 == resetPath }
                if self.displayedFolderURL == folderURL.standardizedFileURL {
                    self.faceData = nil
                    self.clearThumbnailCaches()
                    self.scanComplete = false
                    self.mergeSuggestionsTask?.cancel()
                    self.mergeSuggestionsGeneration &+= 1
                    self.mergeSuggestions = []
                }
                initialSnapshot = nil
            } else {
                let preparation = await Task.detached(priority: .utility) {
                    await folderLoadService.load(folderURL: folderURL, cleanupPolicy: .never,
                        readOnlyRecovery: retainedAuthority != nil)
                }.value
                switch preparation {
                case .complete(let evidence):
                    initialSnapshot = evidence
                case .cancelled:
                    initialSnapshot = nil
                }
            }

            // Discard stale data if the embedding predates aligned feature prints.
            let loadedData = initialSnapshot?.faceData
            let existingData: FolderFaceData? = if let loadedData, (loadedData.embeddingVersion ?? 0) >= FaceRecognitionDefaults.embeddingVersion {
                loadedData
            } else {
                nil
            }

            // Freeze the incremental scan plan on the serialized filesystem actor. A partial
            // classification is never installed because it could discard faces whose files
            // were not reached before cancellation.
            let classificationResult = await fileSignatureService.classify(
                imageURLs: imageURLs,
                existingSignatures: existingData?.scannedFiles ?? [:]
            )
            let toScan: [URL]
            let toRemove: Set<String>
            let unchangedFiles: Set<String>
            let refreshedSignatures: [String: FileSignature]
            let classificationWasCancelled: Bool
            switch classificationResult {
            case .complete(let classification):
                toScan = classification.imageURLsToScan
                toRemove = classification.removedOrModifiedPaths
                unchangedFiles = classification.unchangedPaths
                refreshedSignatures = classification.refreshedSignatures
                classificationWasCancelled = false
            case .cancelled:
                // Keep the complete prior snapshot intact. The cancelled worker below will
                // persist it as an incomplete scan without trusting partial filesystem facts.
                toScan = []
                toRemove = []
                unchangedFiles = Set(existingData?.scannedFiles.keys.map { $0 } ?? [])
                refreshedSignatures = [:]
                classificationWasCancelled = true
            }

            // Only repair crops whose source identity is still unchanged. Retain their exact
            // face IDs and groups, even if crop generation or persistence fails again.
            let missingThumbnails = existingData?.faces.filter {
                unchangedFiles.contains($0.imageURL.path)
                    && initialSnapshot?.thumbnailData[$0.id] == nil
            } ?? []
            let missingThumbnailsByPath = Dictionary(grouping: missingThumbnails, by: { $0.imageURL.path })
            let thumbnailRepairPaths = Set(missingThumbnailsByPath.keys)
            let thumbnailRepairURLs = imageURLs.filter { thumbnailRepairPaths.contains($0.path) }

            // Start with existing faces (excluding those from removed/modified files)
            let initialFaces: [DetectedFace] = existingData?.faces.filter { face in
                classificationWasCancelled || unchangedFiles.contains(face.imageURL.path)
            } ?? []

            var initialGroups: [FaceGroup] = existingData?.groups ?? []
            var initialScannedFiles = existingData?.scannedFiles ?? [:]

            // Keep standalone jersey numbers only for unchanged files: re-scanned
            // files regenerate their own, and removed files drop out.
            let initialNumbers: [NumberDetection] = existingData?.numberDetections?.filter { number in
                classificationWasCancelled || unchangedFiles.contains(number.imageURL.path)
            } ?? []
            // Prune groups for every face dropped above, including a previous partial
            // photo whose thumbnail failure prevented it from receiving a signature.
            let removedFaceIDs = Set(existingData?.faces.filter { face in
                !classificationWasCancelled && !unchangedFiles.contains(face.imageURL.path)
            }.map(\.id) ?? [])

            // Clean up groups
            if !removedFaceIDs.isEmpty {
                for i in initialGroups.indices {
                    initialGroups[i].faceIDs.removeAll { removedFaceIDs.contains($0) }
                }
                initialGroups.removeAll { $0.faceIDs.isEmpty }

                // Update representatives
                for i in initialGroups.indices {
                    if removedFaceIDs.contains(initialGroups[i].representativeFaceID) {
                        if let newRep = initialGroups[i].faceIDs.first {
                            initialGroups[i].representativeFaceID = newRep
                        }
                    }
                }
            }

            // Remove old file signatures
            for path in toRemove {
                initialScannedFiles.removeValue(forKey: path)
            }
            // A metadata-only write (Apply, Review, another app) kept the pixels: keep the faces
            // and adopt the new date/size so the next scan does not re-check the content.
            for (path, signature) in refreshedSignatures where unchangedFiles.contains(path) {
                initialScannedFiles[path] = signature
            }

            await MainActor.run {
                self.scanTotalCount = toScan.count + thumbnailRepairURLs.count
                self.scanProgress = "0/\(toScan.count + thumbnailRepairURLs.count)"
                if retainedAuthority == nil {
                    let deletedPaths = self.liveScanDeletedPhotoPaths
                    let filteredFaces = deletedPaths.isEmpty
                        ? initialFaces
                        : initialFaces.filter { !deletedPaths.contains($0.imageURL.standardizedFileURL.path) }
                    let survivingFaceIDs = Set(filteredFaces.map(\.id))
                    let filteredGroups: [FaceGroup] = deletedPaths.isEmpty
                        ? initialGroups
                        : initialGroups.compactMap { group in
                            let kept = group.faceIDs.filter { survivingFaceIDs.contains($0) }
                            guard !kept.isEmpty else { return nil }
                            var copy = group
                            copy.faceIDs = kept
                            if !kept.contains(copy.representativeFaceID), let first = kept.first {
                                copy.representativeFaceID = first
                            }
                            return copy
                        }
                    let filteredScannedFiles = deletedPaths.isEmpty
                        ? initialScannedFiles
                        : initialScannedFiles.filter { !deletedPaths.contains($0.key) }
                    let filteredNumbers = deletedPaths.isEmpty
                        ? initialNumbers
                        : initialNumbers.filter { !deletedPaths.contains($0.imageURL.standardizedFileURL.path) }
                    let targetLens = Self.defaultLensForScan(
                        includeJerseyNumbers: includeJerseyNumbers,
                        existingLens: existingData?.activeLens
                    )
                    let seed = FolderFaceData(
                        folderURL: folderURL,
                        faces: filteredFaces,
                        groups: filteredGroups,
                        lastScanDate: existingData?.lastScanDate ?? Date(),
                        scanComplete: false,
                        scannedFiles: filteredScannedFiles,
                        embeddingVersion: FaceRecognitionDefaults.embeddingVersion,
                        numberDetections: filteredNumbers,
                        activeLens: targetLens,
                        lensStates: existingData?.lensStates
                    )
                    self.liveScanFolderData = seed
                    self.liveScanThumbnailData = initialSnapshot?.thumbnailData ?? [:]
                    if self.displayedFolderURL == folderURL.standardizedFileURL {
                        self.faceData = seed
                        self.scanComplete = false
                        if let inheritedThumbs = initialSnapshot?.thumbnailData, !inheritedThumbs.isEmpty {
                            self.installThumbnails(inheritedThumbs)
                        }
                    }
                }
            }

            do { try effectAuthority?(folderURL) }
            catch { return refuseAuthority(error, reset: resetPersistence) }

            if toScan.isEmpty && thumbnailRepairURLs.isEmpty && toRemove.isEmpty && refreshedSignatures.isEmpty
                && !classificationWasCancelled && existingData?.scanComplete != false {
                // Only a truly unchanged inventory can skip persistence. A removal-only
                // scan must save the pruned faces, groups, numbers and signatures below.
                reservation?.release()
                await MainActor.run {
                    self.isScanning = false
                    self.isCancellingScan = false
                    self.resetLiveScanState()
                    self.scanProgress = ""
                    self.scanProcessedCount = 0
                    self.scanTotalCount = 0
                    self.scanningFolderURL = nil
                    self.activeScanTask = nil
                    if self.displayedFolderURL == folderURL.standardizedFileURL {
                        self.scanComplete = true
                    }
                    if let existingData,
                       self.displayedFolderURL == folderURL.standardizedFileURL {
                        self.photoDeletionGenerations[folderURL.standardizedFileURL.path, default: 0] &+= 1
                        self.durableFaceSnapshots[folderURL.standardizedFileURL.path] = existingData
                        self.faceData = existingData
                        self.installThumbnails(initialSnapshot?.thumbnailData ?? [:])
                        if retainedAuthority == nil { self.updateMergeSuggestions() }
                    }
                }
                return FaceScanCompletion(
                    folderURL: folderURL.standardizedFileURL,
                    outcome: .unchanged,
                    unsignedFileCount: imageURLs.filter { existingData?.scannedFiles[$0.path] == nil }.count
                )
            }

            let scanLogger = Logger(subsystem: "com.aagedal.photo-agent", category: "FaceRecognitionViewModel")
            let isLiveInteractiveScan = retainedAuthority == nil
            let reportSaveError: @MainActor @Sendable (String) -> Void = { [self] message in
                self.errorMessage = message
            }
            let reportGroups: @MainActor @Sendable ([FaceGroup]) -> Void = { [self] groups in
                do { try effectAuthority?(folderURL) } catch { return }
                self.scanningGroups = groups
            }
            let reportProgress: @MainActor @Sendable (Int, String) -> Void = { [self] count, progress in
                self.scanProcessedCount = count
                self.scanProgress = progress
            }
            let reportThumbnail: @MainActor @Sendable (UUID, Data) -> Void = { [self] faceID, data in
                do { try effectAuthority?(folderURL) } catch { return }
                if isLiveInteractiveScan {
                    self.liveScanThumbnailData[faceID] = data
                }
                guard self.displayedFolderURL == folderURL.standardizedFileURL,
                      let image = NSImage(data: data) else { return }
                self.thumbnailDataCache.setObject(data as NSData, forKey: faceID as NSUUID, cost: data.count)
                self.thumbnailCache.setObject(FaceThumbnailCacheEntry(image: image, data: data), forKey: faceID as NSUUID)
                self.cachedThumbnailIDs.insert(faceID)
            }
            let snapshotLiveState: @MainActor @Sendable () -> (faces: [DetectedFace], groups: [FaceGroup]) = { [self] in
                guard let live = self.liveScanFolderData else { return ([], []) }
                return (live.faces, live.groups)
            }
            let applyLiveDelta: @MainActor @Sendable (LiveFaceScanReconciler.BatchDelta) -> Void = { [self] delta in
                guard var live = self.liveScanFolderData else { return }
                LiveFaceScanReconciler.applyDelta(
                    delta,
                    to: &live,
                    groupRedirects: self.liveScanGroupRedirects,
                    deletedGroupIDs: self.liveScanDeletedGroupIDs,
                    deletedFaceIDs: self.liveScanDeletedFaceIDs,
                    deletedPhotoPaths: self.liveScanDeletedPhotoPaths
                )
                self.liveScanFolderData = live
                if self.displayedFolderURL == folderURL.standardizedFileURL {
                    self.faceData = live
                }
                if includeJerseyNumbers {
                    self.noteNumbersArrived(in: delta.newNumbers.map(\.imageURL)
                        + delta.newFaces.filter { $0.jerseyNumber != nil }.map(\.imageURL))
                    if ContinuousClock.now >= self.nextLiveNumberUpdate { self.resolveLiveNumbers() }
                }
            }
            let takeLiveCheckpointPayload: @MainActor @Sendable () -> (data: FolderFaceData?, pendingDeletions: [UUID], hadUserEdits: Bool) = { [self] in
                let hadEdits = self.liveScanHasPendingUserEdits
                self.liveScanHasPendingUserEdits = false
                let deletions = self.liveScanPendingThumbnailDeletions
                self.liveScanPendingThumbnailDeletions = []
                return (self.liveScanFolderData, deletions, hadEdits)
            }
            let reconcileCheckpointPersistence: @MainActor @Sendable (FaceDataPersistenceResult, [UUID], Bool) -> Void = { [self] persistence, attemptedDeletions, hadUserEdits in
                switch persistence {
                case .cancelledBeforeCommit, .failedBeforeCommit:
                    if !attemptedDeletions.isEmpty {
                        self.liveScanPendingThumbnailDeletions.append(contentsOf: attemptedDeletions)
                    }
                    if hadUserEdits {
                        self.liveScanHasPendingUserEdits = true
                    }
                case .committed(let evidence):
                    if !attemptedDeletions.isEmpty {
                        let deletedSet = Set(evidence.deletedThumbnailIDs)
                        let remaining = attemptedDeletions.filter { !deletedSet.contains($0) }
                        if !remaining.isEmpty {
                            self.liveScanPendingThumbnailDeletions.append(contentsOf: remaining)
                        }
                    }
                }
            }
            let hasLiveUserEditsPending: @MainActor @Sendable () -> Bool = { [self] in
                self.liveScanHasPendingUserEdits
            }

            // Keep detection, disk writes, and clustering off the main actor. `Task {}` inherits
            // this view model's MainActor isolation; without this worker the increasingly costly
            // clustering pass competes directly with folder navigation and SwiftUI updates.
            let worker = Task.detached(priority: .utility) {
                await withTaskGroup(
                    of: (URL, FaceDetectionService.DetectionResult, Bool).self
                ) { taskGroup -> FaceScanWorkerResult in
                var allFaces = initialFaces
                var allGroups = initialGroups
                var scannedFiles = initialScannedFiles
                var allNumbers = initialNumbers
                var processed = 0
                var detectionErrors = 0
                var thumbnailFailureCount = 0
                var cancelledThumbnailCount = 0
                var thumbnailPersistenceError: String?
                var committedThumbnailIDs: [UUID] = []
                var documentPersistenceResults: [FaceDataPersistenceResult] = []
                var incompleteThumbnailPaths = thumbnailRepairPaths
                var imagesSinceLastSave = 0
                var imagesSinceLastCluster = 0
                var pendingFaces: [DetectedFace] = []
                var pendingNumbers: [NumberDetection] = []
                var pendingScannedFiles: [String: FileSignature] = [:]
                var faceIndexByID = Dictionary(uniqueKeysWithValues: allFaces.enumerated().map { ($1.id, $0) })
                let saveInterval = 10
                // Each progress save re-encodes and rewrites the whole document (every face so
                // far, ~3.5 KB each), so a fixed 10-image cadence grows quadratically: a
                // 3,000-photo scan wrote GBs of JSON to the photo folder. Past the first images,
                // save every 10% of progress, or after 15 s, whichever comes first.
                let progressSaveMinimumSeconds: TimeInterval = 15
                let userEditCheckpointMinimumSeconds: TimeInterval = 5
                var lastProgressSave = Date()
                // Surface the very first faces after just 2 images so users can begin naming
                // immediately, then cluster in 4-image waves to keep overhead minimal.
                var hasPublishedFirstWave = false
                let firstWaveBatchSize = 2
                let clusteringImageBatchSize = 4

                // Clustering runs incrementally per batch and matches each batch's new
                // faces against every existing group, deserializing those members'
                // feature prints (NSKeyedUnarchiver) on the way. Share one cache across
                // all batches so each face's feature print is unarchived once for the
                // whole scan instead of re-unarchived on every subsequent batch — without
                // this the per-batch work grows with the running face count (≈O(N²) total
                // unarchives over a scan). FeaturePrintCache is thread-safe.
                let visionFeaturePrintCache = FaceDetectionService.FeaturePrintCache()

                func flushPendingClustering() async {
                    let hasBatchWork = !pendingFaces.isEmpty || !pendingNumbers.isEmpty || !pendingScannedFiles.isEmpty
                    guard hasBatchWork else {
                        imagesSinceLastCluster = 0
                        return
                    }

                    if isLiveInteractiveScan {
                        let batchFaces = pendingFaces
                        let batchNumbers = pendingNumbers
                        let batchScanned = pendingScannedFiles
                        pendingFaces.removeAll(keepingCapacity: true)
                        pendingNumbers.removeAll(keepingCapacity: true)
                        pendingScannedFiles.removeAll(keepingCapacity: true)
                        imagesSinceLastCluster = 0

                        if batchFaces.isEmpty {
                            let delta = LiveFaceScanReconciler.BatchDelta(
                                newFaces: [],
                                newGroups: [],
                                newNumbers: batchNumbers,
                                newScannedFiles: batchScanned
                            )
                            await applyLiveDelta(delta)
                            return
                        }

                        // Cluster off MainActor against the latest live groups (including any
                        // names, merges, or splits the user made so far), then reconcile the
                        // delta atomically back onto MainActor without overwriting concurrent edits.
                        let liveSnapshot = await snapshotLiveState()
                        let existingGroupIDs = Set(liveSnapshot.groups.map(\.id))
                        var combinedFaces = liveSnapshot.faces
                        combinedFaces.reserveCapacity(liveSnapshot.faces.count + batchFaces.count)
                        combinedFaces.append(contentsOf: batchFaces)

                        let clusteredGroups = detectionService.clusterFacesWithAlgorithm(
                            batchFaces,
                            allFaces: combinedFaces,
                            existingGroups: liveSnapshot.groups,
                            config: config,
                            cache: visionFeaturePrintCache
                        )
                        let delta = LiveFaceScanReconciler.computeDelta(
                            pendingFaces: batchFaces,
                            existingGroupIDs: existingGroupIDs,
                            clusteredGroups: clusteredGroups,
                            newNumbers: batchNumbers,
                            newScannedFiles: batchScanned
                        )
                        await applyLiveDelta(delta)
                        hasPublishedFirstWave = true
                        return
                    }

                    guard !pendingFaces.isEmpty else {
                        imagesSinceLastCluster = 0
                        return
                    }
                    let pendingIDs = Set(pendingFaces.map(\.id))
                    allGroups = detectionService.clusterFacesWithAlgorithm(
                        pendingFaces,
                        allFaces: allFaces,
                        existingGroups: allGroups,
                        config: config,
                        cache: visionFeaturePrintCache
                    )

                    for group in allGroups {
                        for faceID in group.faceIDs where pendingIDs.contains(faceID) {
                            if let index = faceIndexByID[faceID] {
                                allFaces[index].groupID = group.id
                            }
                        }
                    }
                    pendingFaces.removeAll(keepingCapacity: true)
                    imagesSinceLastCluster = 0
                }

                // Ingest a completed image. Expensive clustering is coalesced separately.
                func processImage(scannedURL: URL, detection: FaceDetectionService.DetectionResult, failed: Bool) async {
                    do { try effectAuthority?(folderURL) }
                    catch {
                        detectionErrors += 1
                        thumbnailPersistenceError = thumbnailPersistenceError ?? error.localizedDescription
                        return
                    }
                    var imageFailed = failed
                    allNumbers.append(contentsOf: detection.standaloneNumbers)
                    if isLiveInteractiveScan {
                        pendingNumbers.append(contentsOf: detection.standaloneNumbers)
                    }

                    for result in detection.faces {
                        let thumbnailPersistence = await folderLoadService.persistThumbnail(
                            result.thumbnail,
                            faceID: result.face.id,
                            folderURL: folderURL,
                            effectAuthority: effectAuthority,
                            writeCapability: writeCapability
                        )
                        switch thumbnailPersistence {
                        case .committed:
                            committedThumbnailIDs.append(result.face.id)
                            // Only retain faces whose thumbnails were durably installed.
                            faceIndexByID[result.face.id] = allFaces.count
                            allFaces.append(result.face)
                            pendingFaces.append(result.face)
                            await reportThumbnail(result.face.id, result.thumbnail)
                        case .committedButUnverified(let faceID, let message, _):
                            committedThumbnailIDs.append(faceID)
                            thumbnailFailureCount += 1
                            thumbnailPersistenceError = thumbnailPersistenceError ?? message
                            imageFailed = true
                        case .cancelledBeforeCommit:
                            cancelledThumbnailCount += 1
                            imageFailed = true
                        case .failed(_, let message):
                            thumbnailFailureCount += 1
                            thumbnailPersistenceError = thumbnailPersistenceError ?? message
                            imageFailed = true
                            scanLogger.warning("Failed to save thumbnail for face \(result.face.id): \(message)")
                        }
                    }

                    if imageFailed { detectionErrors += 1 }

                    // A failed image must remain eligible for the next incremental scan.
                    if !imageFailed {
                        switch await fileSignatureService.signature(for: scannedURL) {
                        case .captured(let imageURL, let signature?):
                            scannedFiles[imageURL.path] = signature
                            if isLiveInteractiveScan {
                                pendingScannedFiles[imageURL.path] = signature
                            }
                        case .captured(_, nil), .cancelled:
                            break
                        }
                    }

                    imagesSinceLastCluster += 1
                    let targetBatchSize = (isLiveInteractiveScan && !hasPublishedFirstWave)
                        ? firstWaveBatchSize
                        : clusteringImageBatchSize
                    if imagesSinceLastCluster >= targetBatchSize {
                        await flushPendingClustering()
                    }

                    processed += 1
                    imagesSinceLastSave += 1

                    let elapsedSinceSave = Date().timeIntervalSince(lastProgressSave)
                    let shouldSaveForProgress = imagesSinceLastSave >= saveInterval
                        && (imagesSinceLastSave >= processed / 10 || elapsedSinceSave >= progressSaveMinimumSeconds)
                    var shouldSaveForUserEdits = false
                    if isLiveInteractiveScan, elapsedSinceSave >= userEditCheckpointMinimumSeconds {
                        shouldSaveForUserEdits = await hasLiveUserEditsPending()
                    }

                    // Periodic save to preserve progress and any live user edits
                    if shouldSaveForProgress || shouldSaveForUserEdits {
                        lastProgressSave = Date()
                        await flushPendingClustering()
                        let progressData: FolderFaceData
                        let deletingThumbnails: [UUID]
                        var checkpointHadUserEdits = false
                        if isLiveInteractiveScan {
                            let checkpoint = await takeLiveCheckpointPayload()
                            checkpointHadUserEdits = checkpoint.hadUserEdits
                            if let live = checkpoint.data {
                                progressData = live
                            } else {
                                progressData = FolderFaceData(
                                    folderURL: folderURL,
                                    faces: allFaces,
                                    groups: allGroups,
                                    lastScanDate: Date(),
                                    scanComplete: false,
                                    scannedFiles: scannedFiles,
                                    embeddingVersion: FaceRecognitionDefaults.embeddingVersion,
                                    numberDetections: allNumbers,
                                    activeLens: Self.defaultLensForScan(
                                        includeJerseyNumbers: includeJerseyNumbers,
                                        existingLens: existingData?.activeLens
                                    ),
                                    lensStates: existingData?.lensStates
                                )
                            }
                            deletingThumbnails = checkpoint.pendingDeletions
                        } else {
                            progressData = FolderFaceData(
                                folderURL: folderURL,
                                faces: allFaces,
                                groups: allGroups,
                                lastScanDate: Date(),
                                scanComplete: false,
                                scannedFiles: scannedFiles,
                                embeddingVersion: FaceRecognitionDefaults.embeddingVersion,
                                numberDetections: allNumbers,
                                activeLens: Self.defaultLensForScan(
                                    includeJerseyNumbers: includeJerseyNumbers,
                                    existingLens: existingData?.activeLens
                                ),
                                lensStates: existingData?.lensStates
                            )
                            deletingThumbnails = []
                        }
                        let persistence = await folderLoadService.persist(
                            progressData,
                            deletingThumbnailIDs: deletingThumbnails,
                            effectAuthority: effectAuthority,
                            writeCapability: writeCapability
                        )
                        documentPersistenceResults.append(persistence)
                        if isLiveInteractiveScan {
                            await reconcileCheckpointPersistence(persistence, deletingThumbnails, checkpointHadUserEdits)
                        }
                        if let failure = persistence.failureMessage {
                            await reportSaveError(String(localized: "Failed to save face data: \(failure)"))
                        }
                        imagesSinceLastSave = 0

                        // Update intermediate UI state for retained-authority scans
                        if !isLiveInteractiveScan {
                            let groupsSnapshot = allGroups
                            await reportGroups(groupsSnapshot)
                        }
                    }

                    let current = processed
                    let total = toScan.count + thumbnailRepairURLs.count
                    let errors = detectionErrors
                    let progress = errors > 0
                        ? String(localized: "\(current)/\(total) (\(errors) failed)", comment: "Face scan progress with failed photo count")
                        : "\(current)/\(total)"
                    await reportProgress(current, progress)
                }

                // Repair inherited crops first. A failed repair leaves the source signature as
                // identity evidence and an incomplete document, so retry preserves manual groups.
                for url in thumbnailRepairURLs {
                    guard !Task.isCancelled else { break }
                    var repairFailed = false
                    for face in missingThumbnailsByPath[url.path] ?? [] {
                        guard !Task.isCancelled else {
                            cancelledThumbnailCount += 1
                            repairFailed = true
                            break
                        }
                        do {
                            try effectAuthority?(folderURL)
                            let bytes: Data
                            if let thumbnailRegenerator {
                                bytes = try await thumbnailRegenerator(face)
                            } else {
                                bytes = try detectionService.regenerateThumbnail(for: face)
                            }
                            switch await folderLoadService.persistThumbnail(bytes, faceID: face.id, folderURL: folderURL,
                                effectAuthority: effectAuthority, writeCapability: writeCapability) {
                            case .committed:
                                committedThumbnailIDs.append(face.id)
                                await reportThumbnail(face.id, bytes)
                            case .committedButUnverified(let faceID, let message, _):
                                committedThumbnailIDs.append(faceID)
                                thumbnailFailureCount += 1
                                thumbnailPersistenceError = thumbnailPersistenceError ?? message
                                repairFailed = true
                            case .cancelledBeforeCommit:
                                cancelledThumbnailCount += 1
                                repairFailed = true
                            case .failed(_, let message):
                                thumbnailFailureCount += 1
                                thumbnailPersistenceError = thumbnailPersistenceError ?? message
                                repairFailed = true
                            }
                        } catch is CancellationError {
                            cancelledThumbnailCount += 1
                            repairFailed = true
                        } catch {
                            thumbnailFailureCount += 1
                            thumbnailPersistenceError = thumbnailPersistenceError ?? error.localizedDescription
                            repairFailed = true
                        }
                    }
                    if !repairFailed && !Task.isCancelled {
                        switch await fileSignatureService.signature(for: url) {
                        case .captured(_, let signature?) where scannedFiles[url.path].map(signature.hasSameFileFacts(as:)) == true:
                            incompleteThumbnailPaths.remove(url.path)
                        default:
                            // Source drift invalidates retained detection authority on the next retry.
                            scannedFiles.removeValue(forKey: url.path)
                            repairFailed = true
                        }
                    }
                    if repairFailed { detectionErrors += 1 }
                    processed += 1
                    await reportProgress(processed, "\(processed)/\(toScan.count + thumbnailRepairURLs.count)")
                }

                // Scale concurrent image workers to available cores (4–8) so Apple Silicon Macs
                // stay well-fed across decode, Vision, and CoreML without excessive peak memory.
                let maxConcurrentDetections = max(4, min(8, ProcessInfo.processInfo.activeProcessorCount))
                var pending = 0

                for url in toScan {
                    do { try effectAuthority?(folderURL) }
                    catch {
                        thumbnailPersistenceError = thumbnailPersistenceError ?? error.localizedDescription
                        detectionErrors += 1
                        taskGroup.cancelAll()
                        break
                    }
                    if Task.isCancelled {
                        taskGroup.cancelAll()
                        break
                    }

                    if pending >= maxConcurrentDetections {
                        if let (scannedURL, detection, failed) = await taskGroup.next() {
                            await processImage(scannedURL: scannedURL, detection: detection, failed: failed)
                        }
                        pending -= 1
                    }

                    taskGroup.addTask(priority: .utility) {
                        do {
                            try effectAuthority?(folderURL)
                            let detection: FaceDetectionService.DetectionResult
                            if let scanDetector {
                                detection = try await scanDetector(url, config)
                            } else {
                                detection = try await detectionService.detectFaces(in: url, config: config)
                            }
                            try effectAuthority?(folderURL)
                            return (url, detection, false)
                        } catch {
                            scanLogger.warning("Face detection failed for \(url.lastPathComponent): \(error.localizedDescription)")
                            return (url, FaceDetectionService.DetectionResult(faces: []), true)
                        }
                    }
                    pending += 1
                }

                // Collect remaining
                for await (scannedURL, detection, failed) in taskGroup {
                    await processImage(scannedURL: scannedURL, detection: detection, failed: failed)
                }

                await flushPendingClustering()
                return FaceScanWorkerResult(
                    faces: allFaces,
                    groups: allGroups,
                    scannedFiles: scannedFiles,
                    numbers: allNumbers,
                    processedCount: processed,
                    failureCount: detectionErrors,
                    thumbnailFailureCount: thumbnailFailureCount,
                    cancelledThumbnailCount: cancelledThumbnailCount,
                    thumbnailPersistenceError: thumbnailPersistenceError,
                    incompleteThumbnailPaths: incompleteThumbnailPaths,
                    committedThumbnailIDs: committedThumbnailIDs,
                    documentPersistenceResults: documentPersistenceResults
                )
                }
            }
            self.activeScanWorkerTask = worker
            // Cancellation can land while incremental file categorisation is still running,
            // before the worker exists. Propagate that already-set parent state immediately.
            if Task.isCancelled {
                worker.cancel()
            }
            let result = await worker.value
            self.activeScanWorkerTask = nil

            let isCancelled = Task.isCancelled
            let unsignedFileCount = imageURLs.filter { result.scannedFiles[$0.path] == nil
                || result.incompleteThumbnailPaths.contains($0.path) }.count
            let scanSucceeded = !isCancelled && result.failureCount == 0 && unsignedFileCount == 0

            // A cancelled scan must still durably preserve its exact partial result. Detaching
            // prevents the persistence service from treating the parent cancellation as a
            // pre-commit cancellation request. For live interactive scans, loop if the user
            // performs additional edits while final persistence is in flight so zero edits are lost.
            var folderData: FolderFaceData
            var finalPersistence: FaceDataPersistenceResult
            var liveFinalizeAttempt = 0
            while true {
                let finalThumbnailDeletions: [UUID]
                if isLiveInteractiveScan, var live = self.liveScanFolderData {
                    live.lastScanDate = Date()
                    live.scanComplete = scanSucceeded
                    live.embeddingVersion = FaceRecognitionDefaults.embeddingVersion
                    live.scannedFiles = result.scannedFiles.filter { !self.liveScanDeletedPhotoPaths.contains($0.key) }
                    folderData = live
                    finalThumbnailDeletions = self.liveScanPendingThumbnailDeletions
                    self.liveScanPendingThumbnailDeletions = []
                    self.liveScanHasPendingUserEdits = false
                } else {
                    folderData = FolderFaceData(
                        folderURL: folderURL,
                        faces: result.faces,
                        groups: result.groups,
                        lastScanDate: Date(),
                        scanComplete: scanSucceeded,
                        scannedFiles: result.scannedFiles,
                        embeddingVersion: FaceRecognitionDefaults.embeddingVersion,
                        numberDetections: result.numbers,
                        activeLens: Self.defaultLensForScan(
                            includeJerseyNumbers: includeJerseyNumbers,
                            existingLens: existingData?.activeLens
                        ),
                        lensStates: existingData?.lensStates
                    )
                    finalThumbnailDeletions = []
                }

                let folderData = folderData
                finalPersistence = await Task.detached(priority: .utility) {
                    if finalThumbnailDeletions.isEmpty {
                        return await folderLoadService.persist(folderData, effectAuthority: effectAuthority, writeCapability: writeCapability)
                    }
                    return await folderLoadService.persist(
                        folderData,
                        deletingThumbnailIDs: finalThumbnailDeletions,
                        effectAuthority: effectAuthority,
                        writeCapability: writeCapability
                    )
                }.value

                liveFinalizeAttempt += 1
                let hasNewLiveEdits = isLiveInteractiveScan
                    && (self.liveScanHasPendingUserEdits || !self.liveScanPendingThumbnailDeletions.isEmpty)
                let failedBeforeCommit: Bool
                if case .failedBeforeCommit = finalPersistence { failedBeforeCommit = true } else { failedBeforeCommit = false }
                if hasNewLiveEdits && !failedBeforeCommit && liveFinalizeAttempt < 6 {
                    continue
                }
                break
            }

            // For retained-authority scans, reload from disk to verify committed thumbnails.
            // Interactive live scans already cached every inherited and newly generated thumbnail
            // incrementally, avoiding a redundant multi-hundred-file disk read at scan completion.
            let thumbnailRefresh: FaceDataFolderLoadResult?
            let refreshedThumbnailData: [UUID: Data]
            if isLiveInteractiveScan {
                thumbnailRefresh = nil
                refreshedThumbnailData = self.liveScanThumbnailData
            } else {
                let loaded = await Task.detached(priority: .utility) {
                    do { try effectAuthority?(folderURL) }
                    catch {
                        return FaceDataFolderLoadResult.cancelled(CancelledFaceDataFolderLoadEvidence(
                            folderURL: folderURL.standardizedFileURL, requestedThumbnailCount: 0, processedThumbnailCount: 0))
                    }
                    let loaded = await folderLoadService.load(folderURL: folderURL, cleanupPolicy: .never,
                        readOnlyRecovery: retainedAuthority != nil)
                    do { try effectAuthority?(folderURL) }
                    catch {
                        return .cancelled(CancelledFaceDataFolderLoadEvidence(
                            folderURL: folderURL.standardizedFileURL, requestedThumbnailCount: 0, processedThumbnailCount: 0))
                    }
                    return loaded
                }.value
                thumbnailRefresh = loaded
                switch loaded {
                case .complete(let evidence):
                    refreshedThumbnailData = evidence.thumbnailData
                case .cancelled:
                    refreshedThumbnailData = [:]
                }
            }

            let presentationAuthorityError: String?
            do { try effectAuthority?(folderURL); presentationAuthorityError = nil }
            catch { presentationAuthorityError = error.localizedDescription }
            let finalPersistenceError = finalPersistence.failureMessage ?? presentationAuthorityError
            let finalDocumentCommitted: Bool
            if case .committed(let evidence) = finalPersistence {
                finalDocumentCommitted = evidence.documentCommitted && presentationAuthorityError == nil
            } else {
                finalDocumentCommitted = false
            }
            let persistenceError = [result.thumbnailPersistenceError, finalPersistenceError]
                .compactMap { $0 }.joined(separator: "; ")
            let completionPersistenceError = persistenceError.isEmpty ? nil : persistenceError
            if let completionPersistenceError {
                self.errorMessage = String(localized: "Failed to save face scan results: \(completionPersistenceError)")
            }

            reservation?.release()
            let scannedPath = folderURL.standardizedFileURL.path
            self.warmFolderCache.removeValue(forKey: scannedPath)
            self.warmFolderOrder.removeAll { $0 == scannedPath }
            self.photoDeletionGenerations[scannedPath, default: 0] &+= 1
            if isLiveInteractiveScan {
                if finalDocumentCommitted {
                    self.durableFaceSnapshots[scannedPath] = folderData
                }
            } else if case .complete(let evidence) = thumbnailRefresh,
                      retainedAuthority == nil || completionPersistenceError == nil {
                self.durableFaceSnapshots[scannedPath] = evidence.faceData
            }
            let isDisplayedFolder = self.displayedFolderURL == folderURL.standardizedFileURL
            if isDisplayedFolder, retainedAuthority == nil || completionPersistenceError == nil {
                self.faceData = folderData
                self.scanComplete = scanSucceeded && finalPersistenceError == nil
                self.hasCompletedLoadForDisplayedFolder = true
                if !refreshedThumbnailData.isEmpty || folderData.faces.isEmpty {
                    self.installThumbnails(refreshedThumbnailData)
                }
                if retainedAuthority == nil { self.updateMergeSuggestions() }

                // Sports mode: resolve detected numbers → player names (or surface
                // the colour-mapping confirmation if not yet confirmed).
                if config.sportsModeEnabled, retainedAuthority == nil {
                    self.scheduleMatchRosterLoad(for: folderURL, resolveAfterLoad: true)
                }
            } else if retainedAuthority == nil {
                self.deferredPostprocessingFolders.insert(folderURL.standardizedFileURL)
            }
            self.isScanning = false
            self.isCancellingScan = false
            self.resetLiveScanState()
            self.scanProgress = ""
            self.scanProcessedCount = 0
            self.scanTotalCount = 0
            self.scanningFolderURL = nil
            self.scanningGroups = []
            self.activeScanTask = nil
            self.replayDeferredFaceUpdates()

            let succeeded = max(0, result.processedCount - result.failureCount)
            self.activityHistory?.record(ActivityEntry(
                kind: .faceScan,
                date: Date(),
                title: folderURL.lastPathComponent,
                successCount: succeeded,
                totalCount: toScan.count + thumbnailRepairURLs.count,
                wasCancelled: isCancelled,
                persistenceError: completionPersistenceError,
                files: []
            ))

            if retainedAuthority == nil, !isCancelled, completionPersistenceError == nil,
               self.displayedFolderURL == folderURL.standardizedFileURL {
                // Known People matching is always automatic now. `applyKnownPeopleMatches`
                // no-ops when the database is empty, so this is safe to always call.
                await self.matchKnownPeopleIntegrated()

                // Face results are live; compute the secondary lenses in the background.
                self.prewarmSecondaryLensesIfNeeded()
            }

            return FaceScanCompletion(
                folderURL: folderURL.standardizedFileURL,
                outcome: isCancelled ? .cancelled : (scanSucceeded ? .completed : .partial),
                processedCount: result.processedCount,
                failureCount: result.failureCount,
                unsignedFileCount: unsignedFileCount,
                thumbnailFailureCount: result.thumbnailFailureCount,
                cancelledThumbnailCount: result.cancelledThumbnailCount,
                persistenceError: completionPersistenceError,
                committedThumbnailIDs: result.committedThumbnailIDs,
                documentPersistenceResults: result.documentPersistenceResults + [finalPersistence],
                resetPersistence: resetPersistence
            )
        }
        return .scheduled(request)
    }

    /// True when this folder's faces are already scanned, so jersey numbers can be added to them.
    func canAddJerseyNumbers(to folderURL: URL?) -> Bool {
        guard let folderURL, let data = faceData else { return false }
        return data.folderURL.standardizedFileURL == folderURL.standardizedFileURL
            && !(data.faces.isEmpty && data.scannedFiles.isEmpty)
    }

    /// Scan for jersey numbers only, keeping face groups, names and earlier number decisions.
    /// New or changed photos get a normal incremental face scan first, so numbers in them have
    /// faces to attach to and are not dropped by the next face scan.
    @discardableResult
    func addJerseyNumbers(imageURLs: [URL], folderURL: URL) -> Task<FaceScanCompletion?, Never> {
        let faces = scheduleFolderScan(imageURLs: imageURLs, folderURL: folderURL)
        return Task {
            guard let completion = await faces.completion() else { return nil }
            guard completion.persistenceError == nil else { return completion }
            switch completion.outcome {
            case .completed, .unchanged, .partial: break
            case .cancelled, .refused: return completion
            }
            guard self.startJerseyPass(imageURLs: imageURLs, folderURL: folderURL.standardizedFileURL) else { return completion }
            return await self.activeScanTask?.value
        }
    }

    private func startJerseyPass(imageURLs: [URL], folderURL: URL) -> Bool {
        guard !isScanning else {
            errorMessage = String(localized: "Jersey numbers were not scanned because another scan started. Try again when it has finished.")
            return false
        }
        guard renameQuiescenceFolderURL != folderURL else {
            errorMessage = FaceFolderScanRefusal.renameInProgress.message
            return false
        }
        faceDataLoadTask?.cancel()
        faceDataLoadRequestID = UUID()
        lensPrewarmTask?.cancel()

        let config = detectionConfig
        let service = detectionService
        let detector: @Sendable (URL, [DetectedFace]) async throws -> [JerseyReading] = jerseyDetector
            ?? { try await service.detectJerseyNumbers(in: $0, faces: $1, config: config) }

        isScanning = true
        isCancellingScan = false
        scanningIncludesJerseyNumbers = true
        scanningOnlyJerseyNumbers = true
        resetLiveScanState()
        scanningFolderURL = folderURL
        scanProcessedCount = 0
        scanTotalCount = imageURLs.count
        scanProgress = "0/\(imageURLs.count)"
        errorMessage = nil
        scanningGroups = []
        activeScanTask = Task(priority: .userInitiated) {
            await self.runJerseyPass(imageURLs: imageURLs, folderURL: folderURL, detector: detector)
        }
        return true
    }

    private func runJerseyPass(
        imageURLs: [URL], folderURL: URL,
        detector: @escaping @Sendable (URL, [DetectedFace]) async throws -> [JerseyReading]
    ) async -> FaceScanCompletion {
        let path = folderURL.path
        func finish() {
            isScanning = false
            isCancellingScan = false
            resetLiveScanState()
            scanProgress = ""
            scanProcessedCount = 0
            scanTotalCount = 0
            scanningFolderURL = nil
            activeScanTask = nil
            replayDeferredFaceUpdates()
        }

        // Start from what is on disk, after any queued edit has reached it.
        await waitForCurrentFaceDataPersistence()
        let loadService = folderLoadService
        let loaded = await Task.detached(priority: .userInitiated) {
            try await loadService.loadWithFolderReservation(folderURL: folderURL, cleanupPolicy: .never)
        }.result
        guard case .success(.complete(let evidence)) = loaded, let original = evidence.faceData else {
            let message: String
            if case .failure(let error) = loaded { message = error.localizedDescription }
            else { message = String(localized: "The folder's face data could not be read.") }
            errorMessage = String(localized: "Jersey numbers were not scanned. \(message)")
            finish()
            return FaceScanCompletion(folderURL: folderURL, outcome: .refused(.reservationFailed(message)))
        }

        // Edits made from here on land in this live copy (as in a face scan), so grouping and
        // naming stay available while the numbers are read.
        var live = original
        live.folderURL = folderURL
        live.activeLens = Self.defaultLensForScan(includeJerseyNumbers: true, existingLens: live.activeLens)
        liveScanFolderData = live
        liveScanThumbnailData = evidence.thumbnailData
        if displayedFolderURL == folderURL { faceData = live }
        startLiveNumbers(existing: original.numberDetections ?? [], folderURL: folderURL)

        let facesByPath = Dictionary(grouping: original.faces) { $0.imageURL.standardizedFileURL.path }
        var pendingReadings: [URL: [JerseyReading]] = [:]
        var processed = 0
        var failures = 0
        var baseline = original
        var persistence: [FaceDataPersistenceResult] = []
        var hasUnsavedNumbers = false
        var lastSave = Date()

        /// Adds the numbers read since the last call to the live data and the review queue.
        func publishReadings() {
            let found = pendingReadings.filter {
                !$0.value.isEmpty && !liveScanDeletedPhotoPaths.contains($0.key.standardizedFileURL.path)
            }
            pendingReadings = [:]
            guard !found.isEmpty else { return }
            var data = liveScanFolderData ?? live
            JerseyReadingMerger.merge(found, into: &data)
            liveScanFolderData = data
            if displayedFolderURL == folderURL { faceData = data }
            hasUnsavedNumbers = true
            noteNumbersArrived(in: Array(found.keys))
            resolveLiveNumbers()
        }

        /// Saves what has been found and edited so far. The save must not inherit a cancellation:
        /// a cancelled scan keeps its numbers.
        func save() async -> FaceDataPersistenceResult {
            let document = liveScanFolderData ?? live
            let deletions = liveScanPendingThumbnailDeletions
            let expected = baseline
            liveScanPendingThumbnailDeletions = []
            liveScanHasPendingUserEdits = false
            hasUnsavedNumbers = false
            let result = await Task.detached(priority: .utility) {
                await loadService.persistWithFolderReservation(
                    document, deletingThumbnailIDs: deletions, expectedSnapshot: expected)
            }.value
            persistence.append(result)
            if case .committed = result {
                baseline = document
            } else {
                liveScanPendingThumbnailDeletions.append(contentsOf: deletions)
                liveScanHasPendingUserEdits = true
            }
            lastSave = Date()
            return result
        }
        let limit = max(4, min(8, ProcessInfo.processInfo.activeProcessorCount))
        await withTaskGroup(of: (URL, [JerseyReading]?).self) { group in
            var remaining = imageURLs.makeIterator()
            func addNext() {
                guard !Task.isCancelled, let url = remaining.next() else { return }
                let faces = facesByPath[url.standardizedFileURL.path] ?? []
                group.addTask(priority: .utility) { @concurrent in
                    guard !Task.isCancelled else { return (url, nil) }
                    return (url, try? await detector(url, faces))
                }
            }
            for _ in 0..<limit { addNext() }
            for await (url, result) in group {
                if let result {
                    pendingReadings[url] = result
                    processed += 1
                } else if !Task.isCancelled {
                    failures += 1
                    processed += 1
                }
                if !isCancellingScan {
                    scanProcessedCount = processed
                    scanProgress = "\(processed)/\(imageURLs.count)"
                }
                addNext()
                guard !Task.isCancelled else { continue }
                if ContinuousClock.now >= nextLiveNumberUpdate { publishReadings() }
                // Decisions made meanwhile are saved soon; numbers alone can wait a little.
                let sinceSave = Date().timeIntervalSince(lastSave)
                // After a failed save, the one at the end tries again and reports it.
                if persistence.last?.failureMessage == nil,
                   (liveScanHasPendingUserEdits && sinceSave >= 5) || (hasUnsavedNumbers && sinceSave >= 15) {
                    _ = await save()
                }
            }
        }
        let wasCancelled = Task.isCancelled

        publishReadings()
        // Repeat if the user edited while the save was running.
        var persistenceError: String?
        for _ in 0..<6 {
            let result = await save()
            persistenceError = result.failureMessage
            guard case .committed = result,
                  liveScanHasPendingUserEdits || !liveScanPendingThumbnailDeletions.isEmpty else { break }
        }
        let final = liveScanFolderData ?? live
        if let persistenceError {
            errorMessage = String(localized: "Failed to save jersey numbers: \(persistenceError)")
        } else if failures > 0 {
            errorMessage = failures == 1
                ? String(localized: "1 photo couldn’t be read for jersey numbers.")
                : String(localized: "\(failures) photos couldn’t be read for jersey numbers.")
        }

        warmFolderCache.removeValue(forKey: path)
        warmFolderOrder.removeAll { $0 == path }
        photoDeletionGenerations[path, default: 0] &+= 1
        durableFaceSnapshots[path] = baseline
        let isDisplayed = displayedFolderURL == folderURL
        if isDisplayed {
            faceData = final
            scanComplete = evidence.scanCompleteWithThumbnails
            hasCompletedLoadForDisplayedFolder = true
        } else {
            deferredPostprocessingFolders.insert(folderURL)
        }
        finish()
        if isDisplayed {
            updateMergeSuggestions()
            scheduleMatchRosterLoad(for: folderURL, resolveAfterLoad: true)
        }
        activityHistory?.record(ActivityEntry(
            kind: .faceScan, date: Date(), title: folderURL.lastPathComponent,
            successCount: processed - failures, totalCount: imageURLs.count,
            wasCancelled: wasCancelled, persistenceError: persistenceError, files: []
        ))
        return FaceScanCompletion(
            folderURL: folderURL,
            outcome: wasCancelled ? .cancelled : (failures == 0 ? .completed : .partial),
            processedCount: processed, failureCount: failures,
            persistenceError: persistenceError, documentPersistenceResults: persistence
        )
    }

    /// Internal native bridge only. The caller must separately establish consent and
    /// operation retention; this capability advertises no helper execution permission.
    func scheduleRetainedFolderScan(intents: MCPFaceScanIntentStore, id: UUID,
                                   validateNativeAuthority: @escaping @Sendable () throws -> Void = {}) throws -> FaceFolderScanSubmission {
        try scheduleRetainedFolderScan(retained: intents.retain(id: id), validateNativeAuthority: validateNativeAuthority)
    }

    /// Takes the exact capability acquired before durable admission. No intent lookup
    /// or recapture can reopen review once the durable record has been admitted.
    func scheduleRetainedFolderScan(retained: MCPFaceScanAdmissionService.RetainedFolder,
                                   validateNativeAuthority: @escaping @Sendable () throws -> Void = {}) -> FaceFolderScanSubmission {
        let prepared = retained.prepared
        let admission = scanFolder(imageURLs: prepared.imageURLs, folderURL: prepared.folderURL,
            forceFullScan: prepared.forceFullScan, includeJerseyNumbers: prepared.includeJerseyNumbers,
            retainedAuthority: retained, validateNativeAuthority: validateNativeAuthority)
        if case .scheduled = admission {
            return FaceFolderScanSubmission(admission: admission, task: activeScanTask)
        }
        retained.release()
        return FaceFolderScanSubmission(admission: admission, task: nil)
    }

    /// Captures scheduling and its exact task without yielding the MainActor. Callers that
    /// need durable completion evidence must retain this handle rather than read the active
    /// slot later; fast refusals and completed scans clear that slot.
    func scheduleFolderScan(imageURLs: [URL], folderURL: URL, forceFullScan: Bool = false,
                            includeJerseyNumbers: Bool = false) -> FaceFolderScanSubmission {
        let admission = scanFolder(imageURLs: imageURLs, folderURL: folderURL,
            forceFullScan: forceFullScan, includeJerseyNumbers: includeJerseyNumbers)
        let task: Task<FaceScanCompletion, Never>?
        if case .scheduled = admission { task = activeScanTask } else { task = nil }
        return FaceFolderScanSubmission(admission: admission, task: task)
    }

    /// Suspends until the scan that was active when this method was called finishes.
    /// Useful to coordinate navigation and deterministic tests without guessing a
    /// wall-clock duration for Vision work under system load.
    @discardableResult
    func waitForCurrentScan() async -> FaceScanCompletion? {
        let task = activeScanTask
        return await task?.value
    }

    /// Cancels only the scan currently writing the requested folder and waits for that exact
    /// task's final persistence before returning. The caller may safely mutate image paths only
    /// after this method succeeds.
    func quiesceScanForRename(in folderURL: URL) async throws {
        let normalizedFolder = folderURL.standardizedFileURL
        renameQuiescenceFolderURL = normalizedFolder
        if isScanning(folderURL: normalizedFolder), let task = activeScanTask {
            cancelScan()
            let completion = await task.value
            if isScanning(folderURL: normalizedFolder) {
                renameQuiescenceFolderURL = nil
                throw FaceScanQuiescenceError.replacementScanStarted
            }
            if completion.folderURL == normalizedFolder,
               let persistenceError = completion.persistenceError {
                renameQuiescenceFolderURL = nil
                throw FaceScanQuiescenceError.persistenceFailed(persistenceError)
            }
        }

        // Secondary-lens prewarming and folder face-data loads can also touch or reserve the
        // folder's `.face_data` document. Drain them before Batch Rename acquires the folder lock.
        if faceData?.folderURL.standardizedFileURL == normalizedFolder {
            let prewarm = lensPrewarmTask
            prewarm?.cancel()
            await prewarm?.value
        }

        let pendingLoad = faceDataLoadTask
        pendingLoad?.cancel()
        await pendingLoad?.value

        // Face-name propagation writes the image and/or its XMP sidecar, and its tail schedules
        // `faceDataPersistenceTask`. Drain both so no delayed `.face_data` writer or folder lock
        // survives the rename barrier.
        while let pendingMetadataWrite = metadataWriteTask {
            await pendingMetadataWrite.value
            if metadataWriteTask == pendingMetadataWrite { break }
        }
        await waitForCurrentFaceDataPersistence()
    }

    func endRenameQuiescence(in folderURL: URL) {
        guard renameQuiescenceFolderURL == folderURL.standardizedFileURL else { return }
        renameQuiescenceFolderURL = nil
    }

    func cancelScan() {
        guard isScanning, !isCancellingScan else { return }
        isCancellingScan = true
        scanProgress = String(localized: "Cancelling…")
        activeScanTask?.cancel()
        activeScanWorkerTask?.cancel()
    }

    // MARK: - Known People Matching

    /// Match unnamed face groups against the Known People database.
    ///
    /// Known People only labels groups: the best confident group for each person is named,
    /// every other match becomes a suggestion in the face review queue. Groups are never merged
    /// here — clustering already judged them to be different people, and a gallery match is
    /// weaker evidence than that.
    private func applyKnownPeopleMatches() {
        knownPeopleMatchTask?.cancel()
        knownPeopleMatchTask = Task { [weak self] in
            await self?.matchKnownPeopleIntegrated()
        }
    }

    /// Runs Known People matching off the main actor, then publishes the result only if the same
    /// folder is still displayed and nothing was edited meanwhile.
    private func matchKnownPeopleIntegrated() async {
        guard let data = faceData else { return }
        let expectedFolder = data.folderURL.standardizedFileURL
        let expectedRevision = userEditRevision
        let inputs = knownPeopleMatchInputs(for: data)
        guard !inputs.isEmpty else {
            knownPersonSuggestions = []
            return
        }
        let matches = await KnownPeopleService.shared.groupMatchesAsync(inputs)
        guard !Task.isCancelled,
              faceData?.folderURL.standardizedFileURL == expectedFolder,
              userEditRevision == expectedRevision else { return }
        applyKnownPeopleMatchResults(matches)
    }

    /// Unnamed groups with their best visible faces, best first.
    private func knownPeopleMatchInputs(for data: FolderFaceData) -> [KnownPeopleGroupMatcher.Group] {
        data.groups.compactMap { group -> KnownPeopleGroupMatcher.Group? in
            guard group.name == nil, !group.isExcludedFromPersonShown else { return nil }
            let faces = group.faceIDs.compactMap { faceLookup[$0] }
            let visible = faces.filter(isVisibleByQuality)
            let ranked = (visible.isEmpty ? faces : visible)
                .sorted { ($0.qualityScore ?? 0) > ($1.qualityScore ?? 0) }
                .prefix(KnownPeopleGroupMatcher.maxSampledFaces)
            let vectors = ranked.compactMap { mergeFeaturePrintCache.getFeaturePrint(for: $0) }
            guard !vectors.isEmpty else { return nil }
            return KnownPeopleGroupMatcher.Group(
                id: group.id, faceVectors: vectors,
                rejectedPersonIDs: Set(group.rejectedKnownPersonIDs ?? [])
            )
        }
    }

    /// Groups in the folder that already stand for a known person, by link or by name.
    private func existingGroupByKnownPerson(in data: FolderFaceData,
                                            people: [UUID: String]) -> [UUID: UUID] {
        var result: [UUID: UUID] = [:]
        for group in data.groups {
            guard let name = group.name, !name.isEmpty else { continue }
            if let personID = group.knownPersonID, result[personID] == nil {
                result[personID] = group.id
            }
        }
        for (personID, personName) in people where result[personID] == nil {
            if let group = data.groups.first(where: { $0.name.map { namesMatch($0, personName) } ?? false }) {
                result[personID] = group.id
            }
        }
        return result
    }

    /// Known People matches put the folder's own people first (see `prioritizedPersonPredicate`),
    /// and the team sheets often load after the matching ran, or change.
    /// The priority people last checked, by Known People link and name, so a change to any
    /// source (mission, guest list, team sheets, or the event itself) re-runs matching once.
    @ObservationIgnored private var lastPriorityFingerprint: [String] = []

    private func rematchKnownPeopleIfPrioritiesChanged() {
        let current = prioritizedPeopleSlots
            .map { "\($0.person.knownPersonID?.uuidString ?? "")|\($0.person.name)" }
        let previous = lastPriorityFingerprint
        lastPriorityFingerprint = current
        // A scan matches when it finishes. All sources cleared means the folder is being switched
        // or closed: the next folder's own team sheets, mission and guest list trigger matching
        // when they load, so don't match the outgoing folder (or a warm-cached one) without its
        // priorities.
        guard faceData != nil, !isScanning,
              matchRoster != nil || folderMissionContext != nil || folderEventSetup != nil,
              previous != current else { return }
        applyKnownPeopleMatches()
    }

    /// The folder's own people, the team sheets' and the mission's, by Known People link and by
    /// name: Known People matches put them first.
    private func prioritizedPersonPredicate() -> (UUID, String) -> Bool {
        let slots = prioritizedPeopleSlots
        let ids = Set(slots.compactMap(\.person.knownPersonID))
        let names = Set(slots.map { ApprovedListService.normalize($0.person.name) })
        return { id, name in ids.contains(id) || names.contains(ApprovedListService.normalize(name)) }
    }

    private func applyKnownPeopleMatchResults(_ rawMatches: [UUID: KnownPeopleGroupMatcher.Match]) {
        guard var data = faceData else { return }
        let isPrioritized = prioritizedPersonPredicate()
        let matches = KnownPeopleGroupMatcher.preferring(rawMatches, isPrioritized: isPrioritized)
        let people = Dictionary(matches.values.map { ($0.personID, $0.personName) },
                                uniquingKeysWith: { first, _ in first })
        let plan = KnownPeopleGroupMatcher.plan(
            matches: matches,
            existingGroupByPerson: existingGroupByKnownPerson(in: data, people: people),
            isPrioritized: isPrioritized
        )

        // Only confident matches count as identifying the group (thumbnail replacement, roster
        // lookups, the face check on "Add to Known People"); weaker ones are just suggestions.
        for match in matches.values where match.isConfident {
            knownPersonMatchByGroup[match.groupID] = (personID: match.personID, confidence: match.confidence)
        }
        knownPersonSuggestions = plan.suggestions

        guard !plan.autoNames.isEmpty else { return }
        let groupIdx = groupIndexMap(from: data)
        for match in plan.autoNames {
            guard let index = groupIdx[match.groupID], data.groups[index].name == nil else { continue }
            data.groups[index].name = match.personName
            data.groups[index].knownPersonID = match.personID
            data.groups[index].autoNamedFromKnownPeople = true
        }
        // Names Known People gives on its own are no decision of the photographer's: ⌘Z in the
        // review queues still takes back their latest answer (as after a team-sheet load).
        let faceStep = lastFaceReviewStep?.id
        let jerseyStep = canUndoReviewStepWithKeyboard ? lastReviewStep?.id : nil
        guard commitFaceEdit(data, reportsScanRefusal: false) else { return }
        if let faceStep, let index = faceReviewSteps.firstIndex(where: { $0.id == faceStep }) {
            faceReviewSteps[index].revisionAfter = userEditRevision
            faceReviewSteps[index].faceDataRevisionAfter = faceDataRevision
        }
        if let jerseyStep, let index = reviewSteps.firstIndex(where: { $0.id == jerseyStep }) {
            reviewSteps[index].revisionAfter = userEditRevision
            reviewSteps[index].faceDataRevisionAfter = faceDataRevision
        }
    }

    func matchKnownPeople() {
        applyKnownPeopleMatches()
    }

    /// "Yes, this group is that person": merges into the group that already carries the person,
    /// or names the group when there is none.
    func acceptKnownPersonSuggestion(_ suggestion: KnownPersonSuggestion) {
        knownPersonSuggestions.removeAll { $0.id == suggestion.id }
        // Merge only into a group that still is this person: the user may have taken the name off
        // it since the suggestion was made.
        if let target = suggestion.targetGroupID, let targetGroup = groupLookup[target],
           target != suggestion.groupID, Self.group(targetGroup, carries: suggestion.personID, named: suggestion.personName) {
            mergeGroups(sourceID: suggestion.groupID, into: target)
            knownPersonSuggestions.removeAll { $0.groupID == suggestion.groupID }
            return
        }
        nameGroup(suggestion.groupID, name: suggestion.personName, knownPersonID: suggestion.personID)
        knownPersonMatchByGroup[suggestion.groupID] = (personID: suggestion.personID, confidence: suggestion.confidence)
        // Other groups suggested for the same person, also as a runner-up, now have somewhere to
        // merge into.
        knownPersonSuggestions = knownPersonSuggestions.map { other in
            var updated = other
            if other.personID == suggestion.personID, other.targetGroupID == nil {
                updated.targetGroupID = suggestion.groupID
            }
            updated.alternatives = other.alternatives.map { alternative in
                guard alternative.personID == suggestion.personID, alternative.targetGroupID == nil else {
                    return alternative
                }
                var pointed = alternative
                pointed.targetGroupID = suggestion.groupID
                return pointed
            }
            return updated
        }
        selectGroupForThumbnailReplacement(suggestion.groupID)
    }

    /// "No, this group is not that person": never suggested again for this group, and the
    /// group's best faces are remembered in Known People as not that person.
    func dismissKnownPersonSuggestion(_ suggestion: KnownPersonSuggestion) {
        knownPersonSuggestions.removeAll { $0.id == suggestion.id }
        if let group = groupLookup[suggestion.groupID] {
            recordNegativeExamples(faceIDs: bestFaceIDsForNegatives(in: group), personID: suggestion.personID)
        }
        rejectKnownPerson(suggestion.personID, forGroup: suggestion.groupID)
    }

    private func rejectKnownPerson(_ personID: UUID, forGroup groupID: UUID) {
        guard var data = faceData, let index = groupIndexMap(from: data)[groupID] else { return }
        var rejected = data.groups[index].rejectedKnownPersonIDs ?? []
        guard !rejected.contains(personID) else { return }
        rejected.append(personID)
        data.groups[index].rejectedKnownPersonIDs = rejected
        commitFaceEdit(data)
    }

    // MARK: - Not this person (Known People negative examples)

    /// The known person a group stands for: its link, else a known person with the group's name.
    func knownPersonID(forGroup groupID: UUID) -> UUID? {
        guard let group = groupLookup[groupID],
              let name = group.name.map(normalizePersonName), !name.isEmpty else { return nil }
        let service = KnownPeopleService.shared
        if let linked = group.knownPersonID, let person = service.person(byID: linked),
           namesMatch(person.name, name) {
            return linked
        }
        return service.person(byName: name)?.id
    }

    /// "Not this person": the faces leave the group and stay out of it, and when the group is a
    /// known person, Known People remembers them as not that person. When every face of a named
    /// group is rejected, the group keeps its faces together and loses its name instead.
    func rejectFaces(_ faceIDs: Set<UUID>, fromGroup groupID: UUID) {
        guard var data = faceData, let groupIndex = groupIndexMap(from: data)[groupID] else { return }
        let members = faceIDs.filter { data.groups[groupIndex].faceIDs.contains($0) }
        guard !members.isEmpty else { return }
        if let personID = knownPersonID(forGroup: groupID) {
            recordNegativeExamples(faceIDs: Array(members), personID: personID)
        }
        if data.groups[groupIndex].faceIDs.count == members.count, data.groups[groupIndex].name != nil {
            // The whole group: take the name (and its known person) off instead.
            if let personID = data.groups[groupIndex].knownPersonID {
                var rejected = data.groups[groupIndex].rejectedKnownPersonIDs ?? []
                if !rejected.contains(personID) { rejected.append(personID) }
                data.groups[groupIndex].rejectedKnownPersonIDs = rejected
            }
            data.groups[groupIndex].name = nil
            data.groups[groupIndex].knownPersonID = nil
            data.groups[groupIndex].autoNamedFromKnownPeople = nil
            knownPersonMatchByGroup[groupID] = nil
            commitFaceEdit(data)
            return
        }
        moveToUnmatched(members)
    }

    /// A group's best faces, the ones stored when the user rejects a person for the whole group.
    private func bestFaceIDsForNegatives(in group: FaceGroup) -> [UUID] {
        let faces = group.faceIDs.compactMap { faceLookup[$0] }
        let visible = faces.filter(isVisibleByQuality)
        return (visible.isEmpty ? faces : visible)
            .sorted { ($0.qualityScore ?? 0) > ($1.qualityScore ?? 0) }
            .prefix(FaceRecognitionDefaults.knownPeopleNegativeExamplesPerGroupRejection)
            .map(\.id)
    }

    /// Negative examples stored during the review step being recorded, for its undo.
    @ObservationIgnored private var negativeExamplesRecordedInStep: [NegativeExampleRef] = []
    /// Negative examples undone before their (asynchronous) write finished.
    @ObservationIgnored private var forgottenNegativeExampleIDs: Set<UUID> = []

    /// Stores faces in Known People as not the given person. The IDs are fixed now, so an undo
    /// that arrives before the write can still find (or prevent) it.
    private func recordNegativeExamples(faceIDs: [UUID], personID: UUID) {
        let faces = faceIDs.compactMap { faceLookup[$0] }.filter { !$0.featurePrintData.isEmpty }
        guard !faces.isEmpty else { return }
        let refs = faces.map { _ in NegativeExampleRef(personID: personID, exampleID: UUID()) }
        negativeExamplesRecordedInStep.append(contentsOf: refs)
        Task { [weak self] in
            guard let self else { return }
            var sources: [UUID: Data] = [:]
            for (face, ref) in zip(faces, refs) {
                if let data = await self.loadThumbnailData(for: face.id) { sources[ref.exampleID] = data }
            }
            let thumbnails = (try? await KnownPeopleAdditionThumbnailService.shared.prepare(
                embeddingSources: sources, representativeSource: nil
            ))?.embeddings ?? [:]
            let examples = zip(faces, refs)
                .filter { !self.forgottenNegativeExampleIDs.contains($0.1.exampleID) }
                .map { face, ref in
                    KnownPersonNegativeExample(
                        id: ref.exampleID, featurePrintData: face.featurePrintData,
                        thumbnailData: thumbnails[ref.exampleID],
                        sourceDescription: face.imageURL.lastPathComponent,
                        provenance: face.embeddingProvenance
                    )
                }
            do {
                try KnownPeopleService.shared.recordNegativeExamples(examples, forPersonID: personID)
            } catch {
                self.logger.error("Could not store a not-this-person face in Known People: \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    /// Undo of a review step: Known People forgets the faces it stored as not a person.
    private func forgetNegativeExamples(_ refs: [NegativeExampleRef]) {
        guard !refs.isEmpty else { return }
        forgottenNegativeExampleIDs.formUnion(refs.map(\.exampleID))
        for (personID, personRefs) in Dictionary(grouping: refs, by: \.personID) {
            do {
                try KnownPeopleService.shared.removeNegativeExamples(
                    Set(personRefs.map(\.exampleID)), fromPersonID: personID)
            } catch {
                logger.error("Could not forget a not-this-person face in Known People: \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    /// The user agrees with a name Known People gave automatically.
    func confirmAutoName(_ groupID: UUID) {
        guard var data = faceData, let index = groupIndexMap(from: data)[groupID],
              data.groups[index].isAutoNamedFromKnownPeople else { return }
        data.groups[index].autoNamedFromKnownPeople = nil
        commitFaceEdit(data)
    }

    /// The user says an automatic Known People name is wrong: the name goes, and that person is
    /// never matched to this group again.
    func rejectAutoName(_ groupID: UUID) {
        guard var data = faceData, let index = groupIndexMap(from: data)[groupID] else { return }
        if let personID = data.groups[index].knownPersonID {
            recordNegativeExamples(faceIDs: bestFaceIDsForNegatives(in: data.groups[index]), personID: personID)
            var rejected = data.groups[index].rejectedKnownPersonIDs ?? []
            if !rejected.contains(personID) { rejected.append(personID) }
            data.groups[index].rejectedKnownPersonIDs = rejected
        }
        data.groups[index].name = nil
        data.groups[index].knownPersonID = nil
        data.groups[index].autoNamedFromKnownPeople = nil
        knownPersonMatchByGroup[groupID] = nil
        commitFaceEdit(data)
    }

    /// Match a specific group against Known People and track the match.
    /// Returns the matched person ID if found.
    @discardableResult
    func matchGroupToKnownPeople(_ groupID: UUID) -> UUID? {
        guard faceData != nil,
              let group = groupLookup[groupID],
              let face = faceLookup[group.representativeFaceID] else {
            return nil
        }

        if let bestMatch = KnownPeopleService.shared.bestAutoMatch(
            featurePrintData: face.featurePrintData
        ) {
            // Record the match for "Replace Thumbnail" feature
            knownPersonMatchByGroup[groupID] = (personID: bestMatch.person.id, confidence: bestMatch.confidence)
            return bestMatch.person.id
        }

        return nil
    }

    private func normalizePersonName(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func namesMatch(_ lhs: String, _ rhs: String) -> Bool {
        normalizePersonName(lhs).caseInsensitiveCompare(normalizePersonName(rhs)) == .orderedSame
    }

    private func nameMatchesKnownPerson(groupID: UUID, name: String) -> Bool {
        guard let match = knownPersonMatchByGroup[groupID],
              let person = KnownPeopleService.shared.person(byID: match.personID) else {
            return false
        }
        return namesMatch(name, person.name)
    }

    func groupNameMatchesKnownPerson(_ groupID: UUID) -> Bool {
        guard let group = group(byID: groupID),
              let groupName = group.name else {
            return false
        }
        return nameMatchesKnownPerson(groupID: groupID, name: groupName)
    }

    func shouldAllowFaceMatchForKnownPeopleAdd(groupID: UUID, name: String) -> Bool {
        return nameMatchesKnownPerson(groupID: groupID, name: name)
    }

    /// Add a face group to the Known People database.
    /// Collects embeddings, extracts a thumbnail, checks for duplicates, and calls addOrMergePerson.
    func addGroupToKnownPeople(groupID: UUID, name: String) async throws -> AddToKnownPeopleResult {
        guard let group = group(byID: groupID) else {
            throw AddToKnownPeopleError.groupNotFound
        }

        let groupFaces = faces(in: group)
        guard !groupFaces.isEmpty else {
            throw AddToKnownPeopleError.noFaces
        }
        let faces = enrollmentFaces(groupFaces, group: group, name: name)

        let embeddings = faces.map { PersonEmbedding(detectedFace: $0) }

        let expectedUserEditRevision = userEditRevision
        let expectedFolder = displayedFolderURL
        var sourceThumbnails: [UUID: Data] = [:]
        sourceThumbnails.reserveCapacity(faces.count)
        for (index, face) in faces.enumerated() {
            if let data = await loadThumbnailData(for: face.id) {
                sourceThumbnails[embeddings[index].id] = data
            }
        }
        let representativeData = await loadThumbnailData(for: group.representativeFaceID)
        let prepared = try await KnownPeopleAdditionThumbnailService.shared.prepare(
            embeddingSources: sourceThumbnails, representativeSource: representativeData
        )
        let upgradeSources: [UUID: Data]
        if AppDefaults.store.bool(forKey: UserDefaultsKeys.knownPeopleRetainUpgradeSources) {
            let cropInputs = zip(faces, embeddings).map { face, embedding in
                KnownPeopleUpgradeCropSource(embeddingID: embedding.id,
                    imageURL: face.imageURL, faceRect: face.faceRect)
            }
            upgradeSources = try await KnownPeopleAdditionThumbnailService.shared
                .prepareUpgradeSources(cropInputs)
        } else {
            upgradeSources = [:]
        }
        try Task.checkCancellation()
        guard userEditRevision == expectedUserEditRevision,
              displayedFolderURL == expectedFolder,
              self.group(byID: groupID) != nil else {
            throw CancellationError()
        }

        let representativeFace = groupFaces.first { $0.id == group.representativeFaceID } ?? faces.first
        let duplicateCheck: KnownPeopleService.DuplicateCheckResult
        if let repFace = representativeFace {
            let allowFaceMatch = shouldAllowFaceMatchForKnownPeopleAdd(groupID: groupID, name: name)
            duplicateCheck = KnownPeopleService.shared.checkForDuplicate(
                name: name,
                representativeFaceData: repFace.featurePrintData,
                allowFaceMatch: allowFaceMatch
            )
        } else {
            duplicateCheck = .noDuplicate
        }

        let person: KnownPerson
        let addedToExisting: Bool
        do {
            (person, addedToExisting) = try await KnownPeopleService.shared.addOrMergePerson(
                name: name,
                embeddings: embeddings,
                thumbnailData: prepared.representative,
                embeddingThumbnails: prepared.embeddings,
                upgradeSources: upgradeSources,
                duplicateCheck: duplicateCheck
            )
        } catch {
            guard !Task.isCancelled,
                  userEditRevision == expectedUserEditRevision,
                  displayedFolderURL == expectedFolder,
                  self.group(byID: groupID) != nil else { throw CancellationError() }
            throw error
        }

        // A completed durable write survives navigation, but its result must not update
        // a different folder or a group that changed via user edit while storage was suspended.
        try Task.checkCancellation()
        guard userEditRevision == expectedUserEditRevision,
              displayedFolderURL == expectedFolder,
              self.group(byID: groupID) != nil else {
            throw CancellationError()
        }

        return AddToKnownPeopleResult(
            addedToExisting: addedToExisting,
            embeddingCount: embeddings.count,
            name: name,
            personID: person.id
        )
    }

    /// The group's faces worth adding to a gallery: no uncertain matches or outliers (unless
    /// vouched for), and at most a dozen, chosen to differ from the gallery and each other.
    private func enrollmentFaces(_ faces: [DetectedFace], group: FaceGroup, name: String) -> [DetectedFace] {
        let existingPerson = KnownPeopleService.shared.person(byName: name)
            ?? knownPersonMatchByGroup[group.id].flatMap { match in
                KnownPeopleService.shared.person(byID: match.personID).flatMap {
                    namesMatch($0.name, name) ? $0 : nil
                }
            }
        let existing = existingPerson.map { KnownPeopleService.comparableVectors(of: $0) } ?? []
        let candidates = faces.compactMap { face -> KnownPeopleGalleryCurator.Candidate? in
            guard let vector = mergeFeaturePrintCache.getFeaturePrint(for: face) else { return nil }
            return KnownPeopleGalleryCurator.Candidate(
                id: face.id, vector: vector, quality: face.qualityScore ?? 0,
                isConfirmed: face.confirmedGroupID == group.id,
                isDoubtful: matchDoubts[face.id] != nil
            )
        }
        let chosen = KnownPeopleGalleryCurator.selectForEnrollment(candidates, existing: existing)
        guard !chosen.isEmpty else { return faces }
        let byID = Dictionary(faces.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return chosen.compactMap { byID[$0] }
    }

    /// Select a group for thumbnail replacement. Only shows in suggestions panel if the group
    /// is named and has a known person match.
    func selectGroupForThumbnailReplacement(_ groupID: UUID?, faceID: UUID? = nil) {
        guard let groupID,
              let group = group(byID: groupID),
              group.name != nil,
              groupNameMatchesKnownPerson(groupID) else {
            selectedThumbnailReplacementGroupID = nil
            selectedThumbnailReplacementFaceID = nil
            return
        }
        selectedThumbnailReplacementGroupID = groupID
        if let faceID, group.faceIDs.contains(faceID) {
            selectedThumbnailReplacementFaceID = faceID
        } else {
            selectedThumbnailReplacementFaceID = group.representativeFaceID
        }
    }

    /// Clear the thumbnail replacement selection (e.g., after replacing or dismissing)
    func clearThumbnailReplacementSelection() {
        selectedThumbnailReplacementGroupID = nil
        selectedThumbnailReplacementFaceID = nil
    }

    // MARK: - Merge Suggestions

    /// Recompute the Face-lens merge suggestions. The all-pairs group comparison is O(groups²
    /// × faces²) cosine work, so it runs off-main (it fires at the end of every scan and on
    /// lens switch); suggestions land asynchronously on the MainActor.
    func updateMergeSuggestions() {
        mergeSuggestionsTask?.cancel()
        mergeSuggestionsGeneration &+= 1
        let generation = mergeSuggestionsGeneration
        guard let data = faceData else {
            mergeSuggestions = []
            return
        }

        let groups = data.groups
        let faces = data.faces
        let folderURL = data.folderURL
        let expectedRevision = faceDataRevision
        let threshold = detectionConfig.clusteringThreshold
        let service = detectionService
        let cache = mergeFeaturePrintCache
        mergeSuggestionsTask = Task.detached(priority: .userInitiated) { [weak self] in
            let suggestions = service.computeMergeSuggestions(
                groups: groups,
                faces: faces,
                threshold: threshold,
                cache: cache
            )
            await MainActor.run {
                // Drop the result if a newer request started, face data mutated, the folder
                // changed, or the user switched away from the Face lens while in flight.
                guard !Task.isCancelled,
                      let self,
                      self.mergeSuggestionsGeneration == generation,
                      self.faceDataRevision == expectedRevision,
                      self.faceData?.folderURL == folderURL,
                      self.activeLens == .face else { return }
                self.mergeSuggestions = suggestions
            }
        }
    }

    /// Run refinement and immediately merge every confident match into its named group,
    /// in a single mutation + save. Returns the number of unnamed groups absorbed.
    /// Refinement suggestions always pair a named group (group1) with an unnamed one
    /// (group2), and each unnamed group appears at most once, so merges never conflict.
    @discardableResult
    func refineAndApplyMatches() async -> Int {
        guard !isRefining, let snapshot = faceData,
              snapshot.groups.contains(where: { $0.name != nil }) else { return 0 }
        isRefining = true
        defer { isRefining = false }

        // Every unnamed face against every named face (Unmatched singletons included): seconds
        // of cosine work on large folders, so it runs off the main actor like
        // `updateMergeSuggestions`.
        let groups = snapshot.groups
        let faces = snapshot.faces
        let folderURL = snapshot.folderURL
        let threshold = detectionConfig.clusteringThreshold
        let service = detectionService
        let suggestions = await Task.detached(priority: .userInitiated) {
            service.computeRefinementSuggestions(groups: groups, faces: faces, threshold: threshold)
        }.value
        guard !suggestions.isEmpty else { return 0 }
        // Apply to the live data: the merge below is ID-based and skips groups that are gone,
        // so edits or scan batches that landed meanwhile are kept.
        guard var data = faceData, data.folderURL == folderURL else { return 0 }

        let faceIdx = faceIndexMap(from: data)
        let groupIdx = groupIndexMap(from: data)
        var removedSourceIDs: Set<UUID> = []
        var redirectPairs: [(UUID, UUID)] = []

        for suggestion in suggestions {
            // group2 (unnamed) folds into group1 (named).
            guard let targetIndex = groupIdx[suggestion.group1ID],
                  let sourceIndex = groupIdx[suggestion.group2ID],
                  suggestion.group1ID != suggestion.group2ID,
                  !removedSourceIDs.contains(suggestion.group2ID) else { continue }

            let sourceFaceIDs = data.groups[sourceIndex].faceIDs
            data.groups[targetIndex].faceIDs.append(contentsOf: sourceFaceIDs)
            data.groups[targetIndex].inheritAppliedName(from: data.groups[sourceIndex])
            for faceID in sourceFaceIDs {
                if let fi = faceIdx[faceID] { data.faces[fi].groupID = suggestion.group1ID }
            }
            removedSourceIDs.insert(suggestion.group2ID)
            redirectPairs.append((suggestion.group2ID, suggestion.group1ID))
        }

        guard !removedSourceIDs.isEmpty else { return 0 }
        data.groups.removeAll { removedSourceIDs.contains($0.id) }

        guard commitFaceEdit(data) else { return 0 }
        if isScanning(folderURL: data.folderURL), !activeScanUsesRetainedAuthority {
            for (sourceID, targetID) in redirectPairs {
                liveScanGroupRedirects[sourceID] = targetID
            }
        }
        mergeSuggestions.removeAll()
        return removedSourceIDs.count
    }

    /// Whether refinement is available (at least one named group and one unnamed group)
    private(set) var canRefine: Bool = false
    /// A Refine is computing its matches in the background.
    private(set) var isRefining = false

    func dismissMergeSuggestion(_ suggestion: MergeSuggestion) {
        mergeSuggestions.removeAll { $0.id == suggestion.id }
    }

    func applyMergeSuggestion(_ suggestion: MergeSuggestion) {
        mergeGroups(sourceID: suggestion.group2ID, into: suggestion.group1ID)
        dismissMergeSuggestion(suggestion)
    }

    // MARK: - Naming & Metadata

    /// Display name for a group, or `nil` when the group is missing or unnamed.
    /// Used by the full-screen overlay to label and pre-fill the rename popover.
    func groupName(_ groupID: UUID) -> String? {
        guard let group = groupLookup[groupID], let name = group.name, !name.isEmpty else { return nil }
        return name
    }

    /// The jersey number for a group (Sports lens only), used to prefix the name tag.
    /// Resolved first from numbers actually read off the group's faces, then — for
    /// players named from the team sheet or Known People without an OCR'd number — from
    /// the roster via the linked person or a name match. `nil` when nothing resolves.
    func groupNumber(_ groupID: UUID) -> Int? {
        guard let group = groupLookup[groupID] else { return nil }
        guard activeLens == .sports else { return nil }

        // 0. A hand-assigned number is an explicit choice — always honored, and it wins
        //    over any detected/roster number (it's how the user corrects a misread).
        if let manual = group.manualNumber { return manual }

        // 1. Majority vote across detected face numbers (most authoritative).
        var votes: [Int: Int] = [:]
        for faceID in group.faceIDs {
            guard let number = faceLookup[faceID]?.jerseyNumber else { continue }
            votes[number, default: 0] += 1
        }
        if let voted = votes.max(by: { ($0.value, $1.key) < ($1.value, $0.key) })?.key {
            return voted
        }

        // 2. Roster fallback: the number is on the team sheet even when no face was OCR'd.
        return rosterNumber(forGroup: groupID, group: group)
    }

    /// The roster jersey number for an already-identified group: by the linked
    /// known-person id, else by matching the group name to a roster player.
    private func rosterNumber(forGroup groupID: UUID, group: FaceGroup) -> Int? {
        guard let match = matchRoster?.resolutionRoster else { return nil }
        let teams = [match.team(for: .home), match.team(for: .away)].compactMap { $0 }
        guard !teams.isEmpty else { return nil }

        if let personID = group.knownPersonID ?? knownPersonMatchByGroup[groupID]?.personID {
            for team in teams {
                if let player = team.roster.first(where: { $0.knownPersonID == personID }) {
                    return player.number
                }
            }
        }
        if let name = group.name {
            for team in teams {
                if let player = team.roster.first(where: {
                    namesMatch($0.playerName, name) || namesMatch(resolvedDisplayName(for: $0), name)
                }) {
                    return player.number
                }
            }
        }
        return nil
    }

    func nameGroup(_ groupID: UUID, name: String, knownPersonID: UUID? = nil) {
        guard var data = faceData else { return }
        let groupIdx = groupIndexMap(from: data)
        guard let index = groupIdx[groupID] else { return }

        let newName: String? = name.isEmpty ? nil : name
        let previousName = data.groups[index].name
        data.groups[index].name = newName
        // A name the user set (typed, picked or accepted) is no longer a guess. Committing the
        // unchanged text field is not a confirmation.
        if newName != previousName || knownPersonID != nil {
            data.groups[index].autoNamedFromKnownPeople = nil
        }
        if let knownPersonID {
            // A Known People pick (suggestion, auto-match, roster link) asserts the identity.
            data.groups[index].knownPersonID = knownPersonID
        } else if newName != previousName {
            // A typed rename is a different identity claim; an unchanged name keeps the link
            // that roster lookups and Known People renames rely on.
            data.groups[index].knownPersonID = nil
        }
        commitFaceEdit(data)
    }

    /// Clears the group's identification while preserving its faces and key art.
    /// Previously written photo metadata and the Known People database are not edited.
    func resetGroupName(_ groupID: UUID) {
        nameGroup(groupID, name: "")
    }

    /// Assign (or clear, with `nil`) a hand-picked jersey number for a group. Display-only —
    /// see `groupNumber(_:)`. Persisted alongside the rest of the face data.
    func setManualNumber(_ number: Int?, forGroup groupID: UUID) {
        guard var data = faceData else { return }
        let groupIdx = groupIndexMap(from: data)
        guard let index = groupIdx[groupID] else { return }

        data.groups[index].manualNumber = number
        commitFaceEdit(data)
    }

    /// Reversibly exclude a referee or other non-player from Person Shown. The group stays in
    /// face data for later correction, while attached Sports claims become sticky rejections.
    func setExcludedFromPersonShown(_ excluded: Bool, forGroup groupID: UUID) {
        guard var data = faceData,
              let index = data.groups.firstIndex(where: { $0.id == groupID }) else { return }
        data.groups[index].excludedFromPersonShown = excluded ? true : nil
        if excluded, var detections = data.numberDetections {
            let faceIDs = Set(data.groups[index].faceIDs)
            for detectionIndex in detections.indices {
                guard let faceID = detections[detectionIndex].associatedFaceID,
                      faceIDs.contains(faceID) else { continue }
                detections[detectionIndex].claimState = .rejected
                let rejectedID = detections[detectionIndex].id
                ambiguousNumberDetections.removeAll { $0.id == rejectedID }
            }
            data.numberDetections = detections
        }
        commitFaceEdit(data, failurePrefix: String(localized: "Failed to save face exclusion"))
    }

    func setRepresentativeFace(_ faceID: UUID, forGroup groupID: UUID) {
        guard var data = faceData else { return }
        let groupIdx = groupIndexMap(from: data)
        guard let index = groupIdx[groupID],
              data.groups[index].faceIDs.contains(faceID) else { return }

        data.groups[index].representativeFaceID = faceID
        commitFaceEdit(data)
    }

    // MARK: - Sports tagging: match setup & resolution

    /// Load the per-folder match roster, if one was saved. A request token prevents a slow read
    /// from an old folder from replacing the roster selected by a newer navigation.
    @discardableResult
    func loadMatchRoster(for folderURL: URL) async -> MatchRoster? {
        let requestID = UUID()
        matchRosterLoadRequestID = requestID
        let standardized = folderURL.standardizedFileURL
        let result = await matchRosterService.load(for: standardized, requestID: requestID)
        guard !Task.isCancelled, matchRosterLoadRequestID == requestID else { return nil }
        if case .loaded(let snapshot) = result, let roster = snapshot.roster {
            matchRoster = roster
            return roster
        }
        // Inherit parent shoot folder's Match Roster when viewing a `RAW`/`JPEG` subfolder.
        let leaf = standardized.lastPathComponent.uppercased()
        if leaf == "RAW" || leaf == "JPEG" {
            let parent = standardized.deletingLastPathComponent().standardizedFileURL
            if parent.path != standardized.path {
                let parentResult = await matchRosterService.load(for: parent, requestID: requestID)
                guard !Task.isCancelled, matchRosterLoadRequestID == requestID else { return nil }
                if case .loaded(let snapshot) = parentResult {
                    matchRoster = snapshot.roster
                    return snapshot.roster
                }
            }
        }
        if case .loaded(let snapshot) = result {
            matchRoster = snapshot.roster
            return snapshot.roster
        }
        return nil
    }

    private func scheduleMatchRosterLoad(for folderURL: URL, resolveAfterLoad: Bool) {
        matchRosterLoadTask?.cancel()
        matchRosterLoadTask = Task { [weak self] in
            guard let self else { return }
            _ = await self.loadMatchRoster(for: folderURL)
            guard !Task.isCancelled,
                  self.displayedFolderURL == folderURL.standardizedFileURL else { return }
            if resolveAfterLoad {
                // Finishing a scan is no edit of the photographer's: ⌘Z still takes back their
                // latest decision.
                let undoable = self.canUndoReviewStepWithKeyboard ? self.lastReviewStep?.id : nil
                self.runSportsResolution()
                if let undoable, let index = self.reviewSteps.firstIndex(where: { $0.id == undoable }) {
                    self.reviewSteps[index].revisionAfter = self.userEditRevision
                }
            }
            self.matchRosterLoadTask = nil
        }
    }

    /// The match setup lives in the photo folder (which can be a read-only card): say when it
    /// wasn't saved, or it silently disappears the next time the folder opens.
    @discardableResult
    private func persistMatchRoster(_ roster: MatchRoster) async -> Bool {
        do {
            _ = try await matchRosterService.save(roster, requestID: UUID())
            NotificationCenter.default.post(name: .folderMissionContextDidChange, object: roster.folderURL)
            return true
        } catch is CancellationError {
            return false
        } catch {
            errorMessage = String(localized: "The match setup for this folder couldn't be saved, so it will be gone when you reopen the folder. \(UserFacingErrorCause.sentence(for: error))")
            return false
        }
    }

    /// Set the two teams for this folder, embedding current library snapshots.
    /// `swapsShirtColors` reverses which shirt colour in the photos belongs to which team.
    @discardableResult
    func setMatchTeams(homeTeamID: UUID?, awayTeamID: UUID?, swapsShirtColors: Bool = false,
                       folderURL: URL) async -> Bool {
        var roster = matchRoster ?? MatchRoster(folderURL: folderURL)
        roster.folderURL = folderURL
        if roster.effectiveMode != .team || roster.homeTeamID != homeTeamID || roster.awayTeamID != awayTeamID {
            clearManualTeamSides()
        }
        roster.mode = .team
        roster.homeTeamID = homeTeamID
        roster.awayTeamID = awayTeamID
        roster.homeTeamSnapshot = homeTeamID.flatMap { RosterStore.shared.team(byID: $0) }
        roster.awayTeamSnapshot = awayTeamID.flatMap { RosterStore.shared.team(byID: $0) }
        roster.clusterMappingConfirmed = swapsShirtColors
        roster.clusterFlipped = swapsShirtColors
        matchRoster = roster
        return await persistMatchRoster(roster)
    }

    /// Removes the folder's match: the teams or start list, and the folder's own number list,
    /// are deleted with `match_roster.json`, and the match row hides again (unless the folder's
    /// photos have shirt numbers). Names already given to face groups stay.
    @discardableResult
    func removeMatch(folderURL: URL) async -> Bool {
        let owner = matchRoster?.folderURL ?? folderURL
        matchRosterLoadTask?.cancel()
        matchRosterLoadRequestID = UUID()
        do {
            try await matchRosterService.remove(for: owner)
        } catch {
            errorMessage = String(localized: "The match couldn't be removed from this folder. \(UserFacingErrorCause.sentence(for: error))")
            return false
        }
        clearManualTeamSides()
        matchRoster = nil
        NotificationCenter.default.post(name: .folderMissionContextDidChange, object: owner)
        return true
    }

    /// Whether the folder has a match to show: teams or a start list, or numbers being reviewed
    /// with the folder's own names.
    var hasMatchSetUp: Bool {
        matchRoster?.isReady == true || matchRoster?.isReviewingWithoutTeams == true
    }

    /// "Continue without match": review the folder's jersey numbers with no teams chosen. Numbers
    /// can still be corrected and rejected, and naming one ("Name player…") adds it to the folder's
    /// own list, so every reading of that number then suggests the name. Choosing teams later
    /// takes over; the folder's names stay saved but are no longer used.
    @discardableResult
    func continueWithoutMatch(folderURL: URL) async -> Bool {
        var roster = matchRoster ?? MatchRoster(folderURL: folderURL)
        roster.folderURL = folderURL
        roster.reviewsWithoutTeams = true
        roster.lastUpdated = Date()
        matchRoster = roster
        let saved = await persistMatchRoster(roster)
        runSportsResolution()
        return saved
    }

    /// The jersey queue asks for the match first: the folder has numbers (or a scan is reading
    /// them), no team is chosen, and the photographer hasn't chosen to go on without one.
    var jerseyQueueNeedsMatch: Bool {
        matchRoster?.isReady != true && !isReviewingJerseysWithoutMatch
            && (folderHasJerseyData || isScanningCurrentFolderWithJerseys)
    }

    /// Whether the jersey queue is reviewing with the folder's own names, with no teams chosen.
    var isReviewingJerseysWithoutMatch: Bool {
        matchRoster?.isReviewingWithoutTeams == true
    }

    /// The folder's own number → name list while reviewing without teams, by number.
    var folderPlayers: [RosterPlayer] {
        (matchRoster?.folderPlayers ?? []).sorted { ($0.number, $0.playerName) < ($1.number, $1.playerName) }
    }

    /// Adds who wears `number` to the folder's own list (reviewing without teams), then
    /// re-resolves: every reading of the number now suggests the name, still for review.
    @discardableResult
    func addFolderPlayer(name: String, number: Int) async -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var roster = matchRoster, roster.isReviewingWithoutTeams else { return false }
        var players = roster.folderPlayers ?? []
        if let wearer = players.first(where: { $0.number == number }) {
            errorMessage = String(localized: "\(wearer.playerName) already wears #\(number) in this folder. If both teams have a #\(number), set up the match so shirt colours can tell them apart.")
            return false
        }
        players.append(RosterPlayer(number: number, playerName: trimmed))
        roster.folderPlayers = players.sorted { $0.number < $1.number }
        roster.lastUpdated = Date()
        matchRoster = roster
        await persistMatchRoster(roster)
        runSportsResolution()
        return true
    }

    /// Set a single startlist for an individual-sport event (bib mode). Bib numbers resolve
    /// directly to athletes — no team colour. The startlist is held
    /// in the home slot; away stays empty.
    @discardableResult
    func setEventStartlist(teamID: UUID?, folderURL: URL) async -> Bool {
        var roster = matchRoster ?? MatchRoster(folderURL: folderURL)
        roster.folderURL = folderURL
        clearManualTeamSides()
        roster.mode = .event
        roster.homeTeamID = teamID
        roster.awayTeamID = nil
        roster.homeTeamSnapshot = teamID.flatMap { RosterStore.shared.team(byID: $0) }
        roster.awayTeamSnapshot = nil
        // No colour clustering in event mode.
        roster.clusterMappingConfirmed = true
        roster.clusterFlipped = false
        matchRoster = roster
        return await persistMatchRoster(roster)
    }

    /// The two shirt colours seen in this folder, mapped to the given teams by their kit colours.
    /// Nil until a scan has read at least two shirts.
    func shirtColorCluster(home: Team, away: Team) -> TeamColorClusterer.ClusterResult? {
        guard let data = faceData else { return nil }
        let colors = data.faces.compactMap(\.jerseyColorRGB)
            + (data.numberDetections ?? []).compactMap(\.jerseyColorRGB)
        return colorClusterer.cluster(colors: colors, homeKits: home.kitColors, awayKits: away.kitColors)
    }

    /// Assign detections to the two teams by shirt colour and resolve their names. Match Setup
    /// shows how well the kit colours fit; every resolved name still waits for review.
    func runSportsResolution(isAutomatic: Bool = false) {
        guard faceData != nil, let match = matchRoster?.resolutionRoster else { return }

        // No colour clustering when there's nothing to tell apart: an individual event (bib →
        // athlete) or a match with only one team configured. Each claim resolves by number alone
        // against the single roster; numbers not on it stay unmatched.
        guard match.effectiveMode == .team, match.hasBothTeams,
              let home = match.homeTeamSnapshot, let away = match.awayTeamSnapshot else {
            applyResolution(cluster: nil, flipped: false, isAutomatic: isAutomatic)
            return
        }
        // No usable colours → resolve by number alone (side unknown).
        applyResolution(cluster: shirtColorCluster(home: home, away: away), flipped: match.swapsShirtColors,
                        isAutomatic: isAutomatic)
    }

    /// Turn detected numbers into resolved player *claims* without ever renaming a
    /// face group from a number. Each number — whether it sat over a face's torso or
    /// stood alone — becomes a `NumberDetection` claim that resolves to a player and
    /// then waits for confirmation, except claims that corroborate an independently
    /// recognised face naming the same player, which auto-confirm. Ambiguous numbers
    /// are bucketed for manual side assignment.
    private func applyResolution(cluster: TeamColorClusterer.ClusterResult?, flipped: Bool, isAutomatic: Bool) {
        guard var data = faceData, let match = matchRoster?.resolutionRoster else { return }

        // Assign team sides from sampled colours (faces keep a side for the overlay).
        for i in data.faces.indices {
            if let c = data.faces[i].jerseyColorRGB, let cluster {
                data.faces[i].teamSide = colorClusterer.side(for: c, in: cluster, flipped: flipped)
            }
        }

        // A hand-picked side outranks the sampled colour for the attached face too.
        for detection in data.numberDetections ?? [] {
            guard let side = detection.manualTeamSide, let faceID = detection.associatedFaceID,
                  let index = data.faces.firstIndex(where: { $0.id == faceID }) else { continue }
            data.faces[index].teamSide = side
        }

        let result = Self.reconcileNumberClaims(
            faces: data.faces,
            groups: data.groups,
            existing: data.numberDetections ?? [],
            resolver: playerResolver,
            match: match,
            sideForColor: { color in
                guard let cluster else { return nil }
                return self.colorClusterer.side(for: color, in: cluster, flipped: flipped)
            },
            displayName: { self.resolvedDisplayName(for: $0) }
        )

        data.numberDetections = result.numbers
        guard commitFaceEdit(data, failurePrefix: String(localized: "Failed to save sports resolution"),
                             reportsScanRefusal: false, isUserEdit: !isAutomatic) else { return }
        ambiguousNumberDetections = result.ambiguous
    }

    /// Pure core of sports resolution: turn detected numbers into resolved, confirmation-gated
    /// player claims. Kept `nonisolated static` (like `jerseyMergePlan`) so it's unit-testable
    /// without the MainActor view model. The two closures inject the colour→side mapping and the
    /// player→display-name choice so this stays free of clustering/Known-People dependencies.
    ///
    /// Guarantees, in order:
    /// 1. Every face-attached number becomes a first-class claim (geometry never names a group).
    /// 2. `.rejected` is sticky; `.confirmed` survives only while the resolved name is unchanged.
    /// 3. A still-suggested claim auto-confirms iff its image holds an independently identified
    ///    face naming the same player (two agreeing signals).
    nonisolated static func reconcileNumberClaims(
        faces: [DetectedFace],
        groups: [FaceGroup],
        existing: [NumberDetection],
        resolver: PlayerResolver,
        match: MatchRoster,
        sideForColor: (ColorRGB) -> TeamSide?,
        displayName: (RosterPlayer) -> String
    ) -> (numbers: [NumberDetection], ambiguous: [NumberDetection]) {
        // 1. Promote face-attached numbers into claims (skip faces already represented).
        var numbers = existing
        let attachedFaceIDs = Set(numbers.compactMap(\.associatedFaceID))
        for face in faces {
            guard let number = face.jerseyNumber, !attachedFaceIDs.contains(face.id) else { continue }
            numbers.append(NumberDetection(
                imageURL: face.imageURL,
                number: number,
                numberConfidence: face.numberConfidence ?? 0,
                boundingBox: face.jerseyNumberBox ?? face.faceRect,
                jerseyColorRGB: face.jerseyColorRGB,
                associatedFaceID: face.id
            ))
        }

        // 2. Side + resolve + reconcile sticky state.
        var ambiguous: [NumberDetection] = []
        let groupNames = Dictionary(groups.compactMap { group in group.name.map { (group.id, $0) } },
                                    uniquingKeysWith: { first, _ in first })
        let nameByFaceID = Dictionary(faces.compactMap { face in
            face.groupID.flatMap { groupNames[$0] }.map { (face.id, $0) }
        }, uniquingKeysWith: { first, _ in first })
        for i in numbers.indices {
            if let manual = numbers[i].manualTeamSide, match.effectiveMode == .team {
                numbers[i].teamSide = manual
            } else if let c = numbers[i].jerseyColorRGB {
                numbers[i].teamSide = sideForColor(c)
            }
            let previousName = numbers[i].resolvedPlayerName
            let previousState = numbers[i].effectiveClaimState

            // Dragged onto a person: the photographer said who it is, whatever the number reads.
            if previousState == .confirmed, let previousName,
               let faceName = numbers[i].associatedFaceID.flatMap({ nameByFaceID[$0] }),
               faceName.trimmingCharacters(in: .whitespacesAndNewlines) == previousName {
                continue
            }

            switch resolver.resolve(number: numbers[i].number, side: numbers[i].teamSide, match: match) {
            case .resolved(let player, _):
                let name = displayName(player)
                numbers[i].resolvedPlayerName = name
                if previousState == .rejected {
                    numbers[i].claimState = .rejected
                } else if name != previousName {
                    numbers[i].claimState = .suggested
                }
            case .ambiguous:
                numbers[i].resolvedPlayerName = nil
                if previousState != .rejected { numbers[i].claimState = .suggested }
                ambiguous.append(numbers[i])
            case .notFound:
                numbers[i].resolvedPlayerName = nil
                if previousState != .rejected { numbers[i].claimState = .suggested }
            }
        }

        // 3. Auto-confirm on agreement with an independently identified face.
        let faceNamesByURL = independentFaceNamesByURL(faces: faces, groups: groups)
        for i in numbers.indices where numbers[i].effectiveClaimState == .suggested {
            guard let name = numbers[i].resolvedPlayerName?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty,
                  faceNamesByURL[numbers[i].imageURL]?.contains(name.lowercased()) == true else { continue }
            numbers[i].claimState = .confirmed
        }

        return (numbers, ambiguous)
    }

    /// Per-image set of lower-cased player names that come from an *independently* identified
    /// face — a face group named by face recognition or the user. Automatic number resolution
    /// never writes group names; a number only names a group when the user confirms it in the
    /// review queue or drags it onto a card, which is the user's own identification. So any group
    /// name here is a genuine second signal for auto-confirmation.
    nonisolated static func independentFaceNamesByURL(faces: [DetectedFace], groups: [FaceGroup]) -> [URL: Set<String>] {
        let groupNameByID: [UUID: String] = Dictionary(
            groups.compactMap { group in
                guard !group.isExcludedFromPersonShown else { return nil }
                guard let name = group.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty
                else { return nil }
                return (group.id, name)
            },
            uniquingKeysWith: { first, _ in first }
        )
        var namesByURL: [URL: Set<String>] = [:]
        for face in faces {
            guard let groupID = face.groupID, let name = groupNameByID[groupID] else { continue }
            namesByURL[face.imageURL, default: []].insert(name.lowercased())
        }
        return namesByURL
    }

    /// The canonical name to tag a resolved player with: prefer the linked Known
    /// Person's name (stable identity, shared across games) over the free-text
    /// roster name, falling back to the roster name when there's no link.
    private func resolvedDisplayName(for player: RosterPlayer) -> String {
        if let personID = player.knownPersonID,
           let known = KnownPeopleService.shared.person(byID: personID),
           !known.name.isEmpty {
            return known.name
        }
        return player.playerName
    }

    /// A roster entry matching a jersey/bib number on the active match roster,
    /// used to quick-assign a face group directly from its `#<number>` badge.
    struct RosterNumberMatch: Identifiable, Equatable, Sendable {
        let number: Int
        let side: TeamSide?
        let teamName: String
        let playerName: String

        var id: String {
            "\(side?.rawValue ?? "event")-\(number)-\(playerName)"
        }
    }

    /// All roster players wearing `number` on the current match roster (0, 1, or 2 in team mode;
    /// 0 or 1 in event mode). Prefers each player's linked Known Person name when present.
    func rosterMatches(forNumber number: Int) -> [RosterNumberMatch] {
        guard let match = matchRoster?.resolutionRoster else { return [] }
        if match.effectiveMode == .event {
            guard let startlist = match.eventStartlist,
                  let player = startlist.player(forNumber: number) else { return [] }
            let trimmedTeam = startlist.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return [RosterNumberMatch(
                number: number,
                side: nil,
                teamName: trimmedTeam.isEmpty ? String(localized: "Startlist", comment: "Fallback name for an event startlist without a name") : trimmedTeam,
                playerName: resolvedDisplayName(for: player)
            )]
        }

        var matches: [RosterNumberMatch] = []
        for side in [TeamSide.home, TeamSide.away] {
            guard let team = match.team(for: side),
                  let player = team.player(forNumber: number) else { continue }
            let trimmedTeam = team.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let fallback = side == .home ? String(localized: "Home", comment: "Fallback team names: home team / away team") : String(localized: "Away", comment: "Fallback team names: home team / away team")
            matches.append(RosterNumberMatch(
                number: number,
                side: side,
                teamName: trimmedTeam.isEmpty ? fallback : trimmedTeam,
                playerName: resolvedDisplayName(for: player)
            ))
        }
        return matches
    }

    /// The player name a (number, side) resolves to in the current match, for previewing the
    /// "Name from team sheet" action. `nil` if there's no match or the number is ambiguous/unknown.
    func rosterName(forNumber number: Int, side: TeamSide?) -> String? {
        guard let match = matchRoster?.resolutionRoster else { return nil }
        let effectiveSide = match.effectiveMode == .event ? .home : side
        guard case .resolved(let player, _) = playerResolver.resolve(number: number, side: effectiveSide, match: match)
        else { return nil }
        return resolvedDisplayName(for: player)
    }

    /// Name a face group from the roster by jersey number + team — the manual counterpart to number
    /// resolution, for players whose number couldn't be read (stylised font) or that the
    /// photographer can't place by name. Records the Known-People link when the roster player has one.
    @discardableResult
    func nameGroup(_ groupID: UUID, fromNumber number: Int, side: TeamSide?) -> Bool {
        guard let match = matchRoster?.resolutionRoster else { return false }
        let effectiveSide = match.effectiveMode == .event ? .home : side
        guard case .resolved(let player, _) = playerResolver.resolve(number: number, side: effectiveSide, match: match)
        else { return false }
        nameGroup(groupID, from: player)
        return true
    }

    /// The current match's team sheets for picking a name, or nil without a match setup.
    func teamSheet() -> TeamSheet? {
        matchRoster?.resolutionRoster.map { TeamSheet(match: $0, displayName: resolvedDisplayName) }
    }

    /// Name a face group as a player picked from the team sheet.
    func nameGroup(_ groupID: UUID, from player: RosterPlayer) {
        if let personID = player.knownPersonID {
            nameGroup(groupID, name: resolvedDisplayName(for: player), knownPersonID: personID)
            knownPersonMatchByGroup[groupID] = (personID: personID, confidence: 1.0)
        } else {
            nameGroup(groupID, name: resolvedDisplayName(for: player))
        }
    }

    /// Manually assign a side to an ambiguous number, then re-resolve it. The claim still
    /// needs confirmation afterwards — picking a side disambiguates the team, it doesn't
    /// assert the player is actually in the frame.
    func assignSide(_ side: TeamSide, toNumberDetection detectionID: UUID) {
        recordingReviewStep(.pickedTeam, [detectionID]) { applySide(side, toNumberDetection: detectionID) }
    }

    private func applySide(_ side: TeamSide, toNumberDetection detectionID: UUID) {
        guard var data = faceData, let match = matchRoster?.resolutionRoster, var detections = data.numberDetections,
              let i = detections.firstIndex(where: { $0.id == detectionID }) else { return }
        detections[i].teamSide = side
        detections[i].manualTeamSide = side
        if let faceID = detections[i].associatedFaceID,
           let faceIndex = data.faces.firstIndex(where: { $0.id == faceID }) {
            data.faces[faceIndex].teamSide = side
        }
        if case .resolved(let player, _) = playerResolver.resolve(number: detections[i].number, side: side, match: match) {
            detections[i].resolvedPlayerName = resolvedDisplayName(for: player)
        }
        data.numberDetections = detections
        guard commitFaceEdit(data) else { return }
        ambiguousNumberDetections.removeAll { $0.id == detectionID }
    }

    /// The player wearing the same number on the *other* team — the alternative when the number was
    /// read correctly but colour matching picked the wrong side. `nil` in event mode, when the
    /// claim's side is still undecided, or when the other team has nobody with that number.
    func otherTeamMatch(for detection: NumberDetection) -> RosterNumberMatch? {
        guard let currentSide = claimSide(for: detection) else { return nil }
        return rosterMatches(forNumber: detection.number).first { $0.side != nil && $0.side != currentSide }
    }

    /// The team a number claim is for, and the other team: shown on the review card so a wrong
    /// team is easy to spot. `nil` in event mode or while the claim's side is undecided.
    func claimTeams(for detection: NumberDetection) -> (current: Team, other: Team?)? {
        guard let side = claimSide(for: detection), let match = matchRoster,
              let current = match.team(for: side) else { return nil }
        return (current, match.team(for: side == .home ? .away : .home))
    }

    /// The claim's side, or the side its number resolves to. `nil` in event mode.
    private func claimSide(for detection: NumberDetection) -> TeamSide? {
        guard let match = matchRoster, match.effectiveMode == .team else { return nil }
        if let side = detection.teamSide { return side }
        if case .resolved(_, let side) = playerResolver.resolve(number: detection.number, side: nil, match: match) {
            return side
        }
        return nil
    }

    /// The team a number nobody wears would be added to: the side it was read for, else home.
    func teamSheetSideForNewPlayer(_ detection: NumberDetection) -> TeamSide {
        claimSide(for: detection) ?? .home
    }

    /// Adds a player the team sheet was missing, wearing `number`, to the team in Teams and to
    /// this match, then re-resolves the numbers: every reading of it now names them, still
    /// waiting for review. Refuses a number someone on that sheet already wears.
    @discardableResult
    func addPlayerToTeamSheet(name: String, number: Int, side: TeamSide) async -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if matchRoster?.isReviewingWithoutTeams == true {
            return await addFolderPlayer(name: trimmed, number: number)
        }
        guard !trimmed.isEmpty, let match = matchRoster,
              let teamID = side == .home ? match.homeTeamID : match.awayTeamID,
              var team = RosterStore.shared.team(byID: teamID) ?? match.team(for: side) else { return false }
        if let wearer = team.roster.first(where: { $0.number == number }) {
            errorMessage = String(localized: "\(wearer.playerName) already wears #\(number) on \(team.name)'s team sheet.")
            return false
        }
        let folder = match.folderURL.standardizedFileURL
        team.roster.append(RosterPlayer(number: number, playerName: trimmed))
        team.roster.sort { $0.number < $1.number }
        do {
            try await RosterStore.shared.upsert(team)
        } catch {
            errorMessage = String(localized: "\(trimmed) couldn't be added to \(team.name)'s team sheet. \(UserFacingErrorCause.sentence(for: error))")
            return false
        }
        // The folder may have changed while the team was saved.
        guard var current = matchRoster, current.folderURL.standardizedFileURL == folder else { return false }
        let updated = RosterStore.shared.team(byID: teamID) ?? team
        if current.homeTeamID == teamID { current.homeTeamSnapshot = updated }
        if current.awayTeamID == teamID { current.awayTeamSnapshot = updated }
        matchRoster = current
        await persistMatchRoster(current)
        runSportsResolution()
        return true
    }

    /// Keep the number but move the claim to the other team's player. The claim stays suggested,
    /// so the new name is still reviewed before anything is written.
    @discardableResult
    func switchTeam(forNumberDetection detectionID: UUID) -> Bool {
        guard let detection = faceData?.numberDetections?.first(where: { $0.id == detectionID }),
              let side = otherTeamMatch(for: detection)?.side else { return false }
        recordingReviewStep(.switchedTeam, [detectionID]) { applySide(side, toNumberDetection: detectionID) }
        return true
    }

    /// Hand-picked sides refer to specific teams; drop them when the match-up changes.
    private func clearManualTeamSides() {
        guard var data = faceData, var detections = data.numberDetections,
              detections.contains(where: { $0.manualTeamSide != nil }) else { return }
        for index in detections.indices { detections[index].manualTeamSide = nil }
        data.numberDetections = detections
        commitFaceEdit(data)
    }

    /// Mutate a single number claim's confirmation state and persist. Confirmed claims (and only
    /// confirmed claims) write their resolved player name to metadata on Apply.
    private func setClaimState(_ state: NumberClaimState, forNumberDetection detectionID: UUID) {
        guard var data = faceData, var detections = data.numberDetections,
              let i = detections.firstIndex(where: { $0.id == detectionID }) else { return }
        detections[i].claimState = state
        // A confirmed name must not change when more photos shift which shirt colour is which team.
        if state == .confirmed, detections[i].manualTeamSide == nil,
           let match = matchRoster, match.effectiveMode == .team,
           case .resolved(let player, let side) = playerResolver.resolve(
            number: detections[i].number, side: detections[i].teamSide, match: match),
           resolvedDisplayName(for: player) == detections[i].resolvedPlayerName {
            detections[i].teamSide = side
            detections[i].manualTeamSide = side
        }
        data.numberDetections = detections
        commitFaceEdit(data)
    }

    /// Accept a number → player claim: its name will be written on Apply. The face it was read on
    /// goes with the player in the face groups too (see `jerseyGroupPlan(for:)`), in the same
    /// undoable step.
    func confirmNumberClaim(_ detectionID: UUID) {
        let detection = faceData?.numberDetections?.first { $0.id == detectionID }
        let plan = detection.flatMap(jerseyGroupPlan(for:))
        let player = detection.flatMap(rosterPlayer(for:))
        recordingReviewStep(.confirmed, [detectionID]) {
            setClaimState(.confirmed, forNumberDetection: detectionID)
            ambiguousNumberDetections.removeAll { $0.id == detectionID }
            if let plan { applyJerseyGroupPlan(plan, player: player) }
        }
    }

    /// What confirming a jersey number does to the face groups.
    enum JerseyGroupPlan: Equatable {
        /// Nothing changes: the face is already in the player's group, or the number has no face
        /// and shows with the player's group.
        case existing(groupID: UUID)
        /// The face joins the player's group.
        case moveFace(faceID: UUID, groupID: UUID)
        /// The face's unnamed group is named after the player.
        case nameGroup(groupID: UUID, name: String)
        /// The face starts a group of its own named after the player: it was unmatched, or in
        /// someone else's group.
        case newGroup(faceID: UUID, name: String)
        /// A number without a face for a player with no group: a new confirmed player only.
        case newPlayer(name: String)

        /// The group the grid marks, when it exists already.
        var targetGroupID: UUID? {
            switch self {
            case .existing(let groupID), .moveFace(_, let groupID), .nameGroup(let groupID, _): groupID
            case .newGroup, .newPlayer: nil
            }
        }
    }

    /// How confirming this number would place it in the face groups, or nil while it has no
    /// player. The player's group is the largest one named after them, as for the number tiles.
    func jerseyGroupPlan(for detection: NumberDetection) -> JerseyGroupPlan? {
        func key(_ name: String?) -> String { (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        guard let name = detection.resolvedPlayerName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty, let data = faceData else { return nil }
        let playerKey = key(name)
        let playerGroup = data.groups
            .filter { !$0.isExcludedFromPersonShown && key($0.name) == playerKey }
            .max { $0.faceIDs.count < $1.faceIDs.count }

        guard let faceID = detection.associatedFaceID, let groupID = faceLookup[faceID]?.groupID,
              let group = data.groups.first(where: { $0.id == groupID }) else {
            return playerGroup.map { .existing(groupID: $0.id) } ?? .newPlayer(name: name)
        }
        if key(group.name) == playerKey { return .existing(groupID: groupID) }
        if let playerGroup { return .moveFace(faceID: faceID, groupID: playerGroup.id) }
        if key(group.name).isEmpty {
            // A face on its own is shown in Unmatched: naming it makes a new group there.
            let isUnmatched = group.faceIDs.count == 1 && group.userCreated != true
            return isUnmatched ? .newGroup(faceID: faceID, name: name) : .nameGroup(groupID: groupID, name: name)
        }
        return .newGroup(faceID: faceID, name: name)
    }

    /// The team-sheet player a claim names, for the Known People link when naming a group.
    private func rosterPlayer(for detection: NumberDetection) -> RosterPlayer? {
        guard let match = matchRoster?.resolutionRoster else { return nil }
        let side = match.effectiveMode == .event ? .home : (detection.manualTeamSide ?? detection.teamSide)
        guard case .resolved(let player, _) = playerResolver.resolve(number: detection.number, side: side, match: match),
              resolvedDisplayName(for: player) == detection.resolvedPlayerName else { return nil }
        return player
    }

    private func applyJerseyGroupPlan(_ plan: JerseyGroupPlan, player: RosterPlayer?) {
        func name(_ groupID: UUID, _ name: String) {
            if let player { nameGroup(groupID, from: player) } else { nameGroup(groupID, name: name) }
        }
        switch plan {
        case .existing, .newPlayer:
            return
        case .moveFace(let faceID, let groupID):
            moveFaces([faceID], toGroup: groupID)
        case .nameGroup(let groupID, let playerName):
            name(groupID, playerName)
        case .newGroup(let faceID, let playerName):
            guard let groupID = faceLookup[faceID]?.groupID, let group = groupLookup[groupID] else { return }
            if group.faceIDs.count == 1, isUnnamedGroup(groupID) {
                name(groupID, playerName)
            } else {
                createNewGroup(withFaces: [faceID])
                if let newGroupID = faceData?.faces.first(where: { $0.id == faceID })?.groupID {
                    name(newGroupID, playerName)
                }
            }
        }
        reviewStepChangedGroups = true
    }

    /// Reject a number → player claim (wrong number, opposing team, a supporter, an OCR misread).
    /// The detection is kept — so re-resolution won't resurrect it — but its name is never written
    /// and it drops off the player's card. This is also "remove this number from the group".
    func rejectNumberClaim(_ detectionID: UUID) {
        recordingReviewStep(.rejected, [detectionID]) {
            setClaimState(.rejected, forNumberDetection: detectionID)
            ambiguousNumberDetections.removeAll { $0.id == detectionID }
        }
    }

    /// Manually bind a number claim to a face group — the photographer dragging a number onto a
    /// person's card. This is an explicit identity assertion, so it confirms the claim: the
    /// number is linked to the group's representative face and named with the group's name (or, if
    /// the group is unnamed, the group takes the number's resolved name). Either way it then
    /// writes on Apply.
    ///
    /// Recorded as a jersey review step, so the queue's ⌘Z takes a dropped number back like any
    /// other answer.
    func bindNumberDetection(_ detectionID: UUID, toGroup groupID: UUID) {
        recordingReviewStep(.confirmed, [detectionID]) {
            applyNumberBinding(detectionID, toGroup: groupID)
        }
    }

    private func applyNumberBinding(_ detectionID: UUID, toGroup groupID: UUID) {
        guard var data = faceData, var detections = data.numberDetections,
              let i = detections.firstIndex(where: { $0.id == detectionID }),
              let group = data.groups.first(where: { $0.id == groupID }) else { return }

        detections[i].associatedFaceID = group.representativeFaceID
        let groupName = group.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let groupName, !groupName.isEmpty {
            detections[i].resolvedPlayerName = groupName
            detections[i].claimState = .confirmed
            data.numberDetections = detections
            commitFaceEdit(data)
        } else if let resolved = detections[i].resolvedPlayerName?.trimmingCharacters(in: .whitespacesAndNewlines), !resolved.isEmpty {
            detections[i].claimState = .confirmed
            data.numberDetections = detections
            commitFaceEdit(data)
            // Name the previously-unnamed group with the number's player (user-asserted identity).
            nameGroup(groupID, name: resolved)
            reviewStepChangedGroups = true
        } else {
            data.numberDetections = detections
            commitFaceEdit(data)
        }
        ambiguousNumberDetections.removeAll { $0.id == detectionID }
    }

    /// Detach a number from the face it was geometrically attached to, returning it to a
    /// standalone (back-turned-style) claim. Use when the number clearly belongs to a different
    /// player than the face it landed on; resolution by colour/side is otherwise unchanged.
    func detachNumberFromFace(_ detectionID: UUID) {
        guard var data = faceData, var detections = data.numberDetections,
              let i = detections.firstIndex(where: { $0.id == detectionID }) else { return }
        let det = detections[i]
        // Clear the matching denormalised hint on the face so the overlay/merge stop showing it.
        if let faceID = det.associatedFaceID, let fi = data.faces.firstIndex(where: { $0.id == faceID }) {
            data.faces[fi].jerseyNumber = nil
            data.faces[fi].numberConfidence = nil
            data.faces[fi].jerseyNumberBox = nil
        }
        detections[i].associatedFaceID = nil
        data.numberDetections = detections
        commitFaceEdit(data)
    }

    /// Correct a misread number (OCR read "1" but the shirt shows "21"). Updates the claim and its
    /// denormalised face hint, re-resolves against the roster with the current side, and resets the
    /// claim to `suggested` so the corrected identity is reviewed before it's written.
    func correctNumber(_ detectionID: UUID, to newNumber: Int) {
        recordingReviewStep(.corrected, [detectionID]) { applyCorrection(newNumber, toNumberDetection: detectionID) }
    }

    private func applyCorrection(_ newNumber: Int, toNumberDetection detectionID: UUID) {
        // No roster guard: the queue lists numbers by their stored names even when the folder's
        // match setup is gone, and a correction must still be kept (it just can't be resolved).
        guard var data = faceData, var detections = data.numberDetections,
              let i = detections.firstIndex(where: { $0.id == detectionID }) else { return }
        guard newNumber != detections[i].number else { return }

        detections[i].number = newNumber
        detections[i].numberConfidence = 1 // read by a person, no longer an OCR guess
        if let faceID = detections[i].associatedFaceID,
           let fi = data.faces.firstIndex(where: { $0.id == faceID }) {
            data.faces[fi].jerseyNumber = newNumber
        }

        let side = detections[i].teamSide
        ambiguousNumberDetections.removeAll { $0.id == detectionID }
        if let match = matchRoster?.resolutionRoster {
            switch playerResolver.resolve(number: newNumber, side: side, match: match) {
            case .resolved(let player, _):
                detections[i].resolvedPlayerName = resolvedDisplayName(for: player)
            case .ambiguous:
                detections[i].resolvedPlayerName = nil
                ambiguousNumberDetections.append(detections[i])
            case .notFound:
                detections[i].resolvedPlayerName = nil
            }
        } else {
            // The old number's player is no longer who this is.
            detections[i].resolvedPlayerName = nil
        }
        detections[i].claimState = .suggested
        data.numberDetections = detections
        commitFaceEdit(data)
    }

    /// If a face group carries a jersey number that maps to a roster player on a
    /// known side, return the data needed to link it to Known People. `nil` when
    /// the group has no resolvable number/side yet.
    func rosterLinkTarget(forGroup groupID: UUID) -> (number: Int, teamID: UUID, playerName: String)? {
        guard let data = faceData,
              let match = matchRoster,
              let group = groupLookup[groupID] else { return nil }

        // A named group can be linked even when OCR missed the shirt entirely. Require a unique
        // name match across the configured sheets; an existing bridge needs no repeat action.
        if let personID = group.knownPersonID ?? knownPersonMatchByGroup[groupID]?.personID {
            let alreadyLinked = [match.homeTeamSnapshot, match.awayTeamSnapshot]
                .compactMap { $0 }
                .flatMap(\.roster)
                .contains { $0.knownPersonID == personID }
            if alreadyLinked { return nil }
        }
        if let name = group.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            let namedCandidates: [(RosterPlayer, TeamSide, UUID?)] = [
                match.homeTeamSnapshot.map { team in team.roster.filter { namesMatch($0.playerName, name) }.map { ($0, TeamSide.home, match.homeTeamID) } } ?? [],
                match.awayTeamSnapshot.map { team in team.roster.filter { namesMatch($0.playerName, name) }.map { ($0, TeamSide.away, match.awayTeamID) } } ?? []
            ].flatMap { $0 }
            if namedCandidates.count == 1,
               let candidate = namedCandidates.first,
               candidate.0.knownPersonID == nil,
               let teamID = candidate.2 {
                return (candidate.0.number, teamID, candidate.0.playerName)
            }
        }

        let facesByID = Dictionary(data.faces.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var votes: [String: (count: Int, conf: Float, number: Int, side: TeamSide?)] = [:]
        if let manual = group.manualNumber {
            votes["manual"] = (Int.max, Float.greatestFiniteMagnitude, manual, nil)
        }
        for faceID in group.faceIDs {
            guard let face = facesByID[faceID], let number = face.jerseyNumber else { continue }
            let key = "\(number)-\(face.teamSide?.rawValue ?? "?")"
            var vote = votes[key] ?? (0, 0, number, face.teamSide)
            vote.count += 1
            vote.conf += face.numberConfidence ?? 0
            votes[key] = vote
        }
        guard let best = votes.values.max(by: { ($0.count, $0.conf) < ($1.count, $1.conf) }) else { return nil }
        guard case .resolved(let player, let side) = playerResolver.resolve(
            number: best.number,
            side: best.side,
            match: match
        ) else { return nil }
        let teamID = side == .home ? match.homeTeamID : match.awayTeamID
        guard player.knownPersonID == nil, let teamID else { return nil }
        return (best.number, teamID, player.playerName)
    }

    /// The bridge: confirm a face group is a roster player, promoting the group's
    /// faces into Known People and stamping the new person's id onto the roster
    /// entry so future games recognise the player by face.
    @discardableResult
    func linkPlayerToKnownPeople(groupID: UUID, playerNumber: Int, teamID: UUID) async -> Bool {
        guard let data = faceData,
              let team = RosterStore.shared.team(byID: teamID),
              let player = team.roster.first(where: { $0.number == playerNumber }) else { return false }
        let folderURL = data.folderURL.standardizedFileURL
        let displayedFolder = displayedFolderURL
        var expectedUserEditRevision = userEditRevision
        var expectedMatchRevision = matchRosterRevision
        func canPublish() -> Bool {
            !Task.isCancelled && userEditRevision == expectedUserEditRevision
                && matchRosterRevision == expectedMatchRevision
                && faceData?.folderURL.standardizedFileURL == folderURL
                && displayedFolderURL == displayedFolder
                && group(byID: groupID) != nil
        }
        do {
            let result = try await addGroupToKnownPeople(groupID: groupID, name: player.playerName)
            // Known People may already be durable. A newer folder/edit only stops subsequent
            // linking and presentation; it does not roll back that completed storage operation.
            guard canPublish() else { return false }
            try await RosterStore.shared.linkKnownPerson(
                result.personID,
                toPlayerNumber: playerNumber,
                teamID: teamID
            )
            guard canPublish() else { return false }
            nameGroup(groupID, name: player.playerName, knownPersonID: result.personID)
            expectedUserEditRevision = userEditRevision
            knownPersonMatchByGroup[groupID] = (personID: result.personID, confidence: 1.0)
            if var match = matchRoster, let updatedTeam = RosterStore.shared.team(byID: teamID) {
                if match.homeTeamID == teamID { match.homeTeamSnapshot = updatedTeam }
                if match.awayTeamID == teamID { match.awayTeamSnapshot = updatedTeam }
                matchRoster = match
                expectedMatchRevision = matchRosterRevision
                _ = try await matchRosterService.save(match, requestID: UUID())
                guard canPublish() else { return false }
            }
            return true
        } catch {
            guard canPublish() else { return false }
            errorMessage = String(localized: "Failed to link player to Known People: \(error.localizedDescription)")
            return false
        }
    }

    func applyNameToMetadata(groupID: UUID) {
        guard let data = faceData,
              let group = groupLookup[groupID], !group.isExcludedFromPersonShown,
              let name = group.name, !name.isEmpty else { return }
        guard !refusePhotoFileMutationDuringScan(data.folderURL) else { return }
        guard !fieldMutationIsPaused(in: data.folderURL) else {
            errorMessage = String(localized: "Face metadata writing is paused while files in this folder are being renamed.")
            return
        }

        let names = splitPersonNames(name)
        guard let appliedName = names.first else { return }

        // Always write into the folder that is open now (a moved or copied folder's stored URLs
        // are rebased on load; this keeps a stale absolute URL from reaching the old folder).
        let uniqueURLs = Array(Set(group.faceIDs.compactMap { faceID in
            faceLookup[faceID].map { Self.currentPhotoURL($0.imageURL, in: data.folderURL) }
        }))

        guard !uniqueURLs.isEmpty else { return }

        let perPhoto = Dictionary(uniqueURLs.map { ($0.lastPathComponent, Optional(appliedName)) },
            uniquingKeysWith: { first, _ in first })
        enqueuePersonMutations(
            mutationsByURL: Dictionary(uniqueKeysWithValues: uniqueURLs.map { ($0, .addPersons(names)) }),
            folderURL: data.folderURL, capturedC2PA: nil,
            appliedNameUpdates: [groupID: perPhoto], onComplete: nil)
    }

    /// A face's photo inside `folderURL`, by filename when the stored URL names another folder.
    nonisolated static func currentPhotoURL(_ url: URL, in folderURL: URL) -> URL {
        url.deletingLastPathComponent().standardizedFileURL.path == folderURL.standardizedFileURL.path
            ? url : folderURL.appendingPathComponent(url.lastPathComponent)
    }

    func applyAllNamesToMetadata(
        images: [ImageFile],
        folderURL: URL?,
        onComplete: (() -> Void)? = nil
    ) {
        guard let data = faceData else {
            onComplete?()
            return
        }
        guard !refusePhotoFileMutationDuringScan(data.folderURL) else {
            onComplete?()
            return
        }
        guard !fieldMutationIsPaused(in: data.folderURL) else {
            errorMessage = String(localized: "Face metadata writing is paused while files in this folder are being renamed.")
            onComplete?()
            return
        }

        // Match faces to the browser's photos by path inside the open folder, never by a stored
        // absolute URL that may still name the folder this one was moved or copied from.
        var availableByPath: [String: URL] = [:]
        for image in images { availableByPath[image.url.standardizedFileURL.path] = image.url }
        var namesByURL: [URL: [String]] = [:]
        var seenNamesByURL: [URL: Set<String>] = [:]
        var appliedNameUpdates: AppliedPersonShownChanges = [:]

        for face in data.faces {
            guard let photoURL = availableByPath[Self.currentPhotoURL(face.imageURL, in: data.folderURL).standardizedFileURL.path],
                  let groupID = face.groupID,
                  let group = groupLookup[groupID], !group.isExcludedFromPersonShown,
                  let rawName = group.name?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawName.isEmpty else { continue }

            let names = splitPersonNames(rawName)
            guard let appliedName = names.first else { continue }
            appliedNameUpdates[groupID, default: [:]][photoURL.lastPathComponent] = .some(appliedName)

            var existing = namesByURL[photoURL] ?? []
            var seen = seenNamesByURL[photoURL] ?? Set(existing.map { $0.lowercased() })
            for name in names {
                let key = name.lowercased()
                if seen.insert(key).inserted {
                    existing.append(name)
                }
            }
            namesByURL[photoURL] = existing
            seenNamesByURL[photoURL] = seen
        }

        // Jersey-number claims (including back-turned players with no face) only write when the
        // photographer has them in front of them: the Sports lens must be active. Switch away to
        // Face and number-derived names stop being applied — the detections stay in the folder's
        // .face_data, but nothing is written from a number alone. Within Sports, only *confirmed*
        // claims write; suggested/rejected/ambiguous ones never reach metadata. Names that overlap
        // a face group dedupe against the per-URL set built above.
        if activeLens == .sports {
            let excludedFaceIDs = Set(data.groups.filter(\.isExcludedFromPersonShown).flatMap(\.faceIDs))
            for det in data.numberDetections ?? [] where det.effectiveClaimState == .confirmed {
                guard let photoURL = availableByPath[Self.currentPhotoURL(det.imageURL, in: data.folderURL).standardizedFileURL.path],
                      det.associatedFaceID.map({ !excludedFaceIDs.contains($0) }) ?? true,
                      let rawName = det.resolvedPlayerName?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !rawName.isEmpty else { continue }
                let names = splitPersonNames(rawName)
                guard !names.isEmpty else { continue }

                var existing = namesByURL[photoURL] ?? []
                var seen = seenNamesByURL[photoURL] ?? Set(existing.map { $0.lowercased() })
                for name in names where seen.insert(name.lowercased()).inserted {
                    existing.append(name)
                }
                namesByURL[photoURL] = existing
                seenNamesByURL[photoURL] = seen
            }
        }

        guard !namesByURL.isEmpty else {
            onComplete?()
            return
        }

        let capturedFolder = folderURL ?? data.folderURL
        guard Self.fieldMutationFolderIdentity(capturedFolder) == Self.fieldMutationFolderIdentity(data.folderURL) else {
            errorMessage = String(localized: "The face folder changed; person names were not written.")
            onComplete?()
            return
        }
        let c2paLookup = Dictionary(images.map { ($0.url, $0.hasC2PA) }, uniquingKeysWith: { first, _ in first })
        appendAllNamesWriteCount += 1
        enqueuePersonMutations(mutationsByURL: namesByURL.mapValues { .addPersons($0) }, folderURL: capturedFolder,
            capturedC2PA: c2paLookup, appliedNameUpdates: appliedNameUpdates) { [weak self] in
            self?.appendAllNamesWriteCount -= 1
            onComplete?()
        }
    }

    /// Directory identity must not depend on whether a decoded URL carries a trailing slash.
    /// Keep this normalization scoped to field-write admission/completion and its rename barrier.
    nonisolated private static func fieldMutationFolderIdentity(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private func fieldMutationIsPaused(in folderURL: URL) -> Bool {
        guard let reservation = renameQuiescenceFolderURL else { return false }
        return Self.fieldMutationFolderIdentity(reservation) == Self.fieldMutationFolderIdentity(folderURL)
    }

    /// The one Person Shown write path for faces (Apply and "Update Person Shown"): every photo
    /// goes through `MetadataFieldMutationWriteService`, which honours the write preset (RAW →
    /// XMP sidecar only), C2PA, the metadata loss guard and preserves Develop settings.
    /// `appliedNameUpdates` records the exact name now in the photos once any write completes.
    private func enqueuePersonMutations(mutationsByURL: [URL: MetadataPhysicalFieldMutation], folderURL: URL,
        capturedC2PA: [URL: Bool]?, appliedNameUpdates: AppliedPersonShownChanges = [:], onComplete: (() -> Void)?) {
        // Capture settings before any asynchronous reads or preceding accepted operations.
        let ordinaryMode = fieldMutationModeResolver(false, false)
        let c2paMode = fieldMutationModeResolver(true, false)
        let rawMode = fieldMutationModeResolver(false, true)
        let urls = mutationsByURL.keys.sorted { $0.path < $1.path }
        let previous = metadataWriteTask
        // Serialize behind any in-flight face-data persistence or folder load (both hold
        // exclusive folder reservations `LOCK_EX` that would otherwise cause `acquirePhoto`'s
        // non-blocking `LOCK_SH` to fail immediately with `.busy` on every photo).
        let precedingPersistence = faceDataPersistenceTask
        let precedingLoad = faceDataLoadTask
        let writer = injectedFieldMutationWriter
        let engine = writeEngine
        let reader = readService
        let signatureService = fileSignatureService
        let inFlightID = UUID()
        if !appliedNameUpdates.isEmpty {
            inFlightAppliedNameChanges.append((inFlightID, Self.fieldMutationFolderIdentity(folderURL), appliedNameUpdates))
        }
        activeFieldMutationWriteCount += 1
        let writeTaskID = UUID()
        currentMetadataWriteTaskID = writeTaskID
        metadataWriteTask = Task {
            // The completion closure releases FaceBar's busy state, including failures. Success
            // is represented by immutable results and change notifications, never this callback.
            defer { onComplete?() }
            defer { activeFieldMutationWriteCount -= 1 }
            await previous?.value
            _ = await precedingPersistence?.value
            _ = await precedingLoad?.value
            // Content-credential status by path (URL spellings of one file may differ). Photos the
            // caller could not describe are read from disk; photos removed from disk outside the
            // app since the last scan are skipped, while an existing unreadable photo is refused.
            var c2pa: [String: Bool] = [:]
            for (url, value) in capturedC2PA ?? [:] { c2pa[url.standardizedFileURL.path] = value }
            let undescribed = urls.filter { c2pa[$0.standardizedFileURL.path] == nil }
            let (existingUndescribed, missingUndescribedPaths) = await Self.partitionExistingURLs(undescribed)
            if !existingUndescribed.isEmpty {
                for (url, value) in await loadC2PALookup(urls: existingUndescribed) { c2pa[url.standardizedFileURL.path] = value }
            }
            let service = MetadataFieldMutationWriteService(writeEngine: engine, readEmbedded: { url in
                guard let value = try await reader.readBatchFullMetadata(urls: [url])[url] else {
                    throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: url.path])
                }
                return value
            })
            var results: [MetadataFieldMutationWriteResult] = []
            var ownWrites: [OwnPersonWrite] = []
            var missingPhotoNames: Set<String> = []
            for url in urls {
                guard let mutation = mutationsByURL[url] else { continue }
                let path = url.standardizedFileURL.path
                if missingUndescribedPaths.contains(path) {
                    missingPhotoNames.insert(url.lastPathComponent)
                    continue
                }
                let hasC2PA = c2pa[path]
                let mode = SupportedImageFormats.isRaw(url: url) ? rawMode : ((hasC2PA ?? false) ? c2paMode : ordinaryMode)
                let request = MetadataFieldMutationWriteRequest(imageURL: url, folderURL: folderURL,
                    requestedMode: mode, mutation: mutation)
                guard hasC2PA != nil else {
                    results.append(.failed(request: request,
                        message: String(localized: "Could not read this photo's metadata and content-credential status. Person names were not written.")))
                    continue
                }
                let factsBefore = await signatureService.fileFacts(for: url)
                let result = if let writer { await writer(request) } else { await service.write(request) }
                if result.didWriteEmbedded, let factsBefore, let factsAfter = await signatureService.fileFacts(for: url) {
                    ownWrites.append(OwnPersonWrite(url: url, before: factsBefore, after: factsAfter))
                }
                results.append(result)
            }
            // Files changed on disk regardless of what the face bar shows now: always announce
            // them so open editors refresh. Results and errors are scoped to the folder that is
            // still displayed — not its face-data revision, which every naming/merge edit made
            // during the write bumps (that hid earlier write failures).
            let changed = results.filter {
                $0.installedSidecar != nil || $0.didWriteEmbedded || $0.didWriteXMP
                    || $0.embeddedWriteMayHaveOccurred || $0.committedButUnverifiedSidecarURL != nil
            }.map(\.imageURL)
            if !changed.isEmpty {
                NotificationCenter.default.post(name: .faceMetadataDidChange, object: nil,
                    userInfo: ["imageURLs": changed])
            }
            inFlightAppliedNameChanges.removeAll { $0.id == inFlightID }
            // Only photos whose write completed now carry the new names; photos already deleted
            // from disk have their stale applied-name record cleared so relaunches don't re-prompt.
            let completedPhotos = Set(results.filter(\.completed).map(\.imageURL.lastPathComponent))
            let effectiveAppliedUpdates: AppliedPersonShownChanges
            let photosToRecord: Set<String>
            if missingPhotoNames.isEmpty {
                effectiveAppliedUpdates = appliedNameUpdates
                photosToRecord = completedPhotos
            } else {
                var merged = appliedNameUpdates
                for (groupID, perPhoto) in appliedNameUpdates {
                    for photo in perPhoto.keys where missingPhotoNames.contains(photo) {
                        merged[groupID, default: [:]][photo] = .some(nil)
                    }
                }
                effectiveAppliedUpdates = merged
                photosToRecord = completedPhotos.union(missingPhotoNames)
            }
            if !effectiveAppliedUpdates.isEmpty, let base = pendingProposalBase,
               Self.fieldMutationFolderIdentity(base.folderURL) == Self.fieldMutationFolderIdentity(folderURL) {
                var updatedBase = base
                PersonShownCorrectionPlanner.applying(effectiveAppliedUpdates, to: &updatedBase, onlyPhotos: photosToRecord)
                pendingProposalBase = updatedBase
            }
            guard faceData.map({ Self.fieldMutationFolderIdentity($0.folderURL) }) == Self.fieldMutationFolderIdentity(folderURL) else { return }
            fieldMutationResults = results
            if let failure = MetadataFieldMutationFeedback.failureSummary(results) { errorMessage = failure }
            updateFaceDataAfterOwnWrites(folderURL: folderURL, appliedNameUpdates: effectiveAppliedUpdates,
                completedPhotos: photosToRecord, ownWrites: ownWrites, enclosingMetadataWriteID: writeTaskID)
        }
    }

    private struct OwnPersonWrite {
        let url: URL
        let before: FileSignature
        let after: FileSignature
    }

    /// After our own verified Person Shown writes: remember the exact applied names, and move each
    /// rewritten photo's scan signature forward (only when it still described the pre-write file)
    /// so the next incremental scan keeps the faces of a photo whose pixels did not change.
    private func updateFaceDataAfterOwnWrites(folderURL: URL, appliedNameUpdates: AppliedPersonShownChanges,
                                              completedPhotos: Set<String>, ownWrites: [OwnPersonWrite],
                                              enclosingMetadataWriteID: UUID? = nil) {
        guard !appliedNameUpdates.isEmpty || !ownWrites.isEmpty else { return }
        if pendingReservedFaceDeletionCount > 0 {
            // A reserved face/photo deletion is queued behind this metadata write and will reload
            // `faceData` from disk after mutating it. Wait for that deletion to finish before
            // applying these write-completion updates so we neither bump `faceDataRevision` under
            // the deletion nor replay a pre-deletion snapshot after it.
            let precedingTask = faceDataPersistenceTask
            let precedingMetadataWrite = (enclosingMetadataWriteID != nil && currentMetadataWriteTaskID == enclosingMetadataWriteID)
                ? nil
                : metadataWriteTask
            let service = folderLoadService
            faceDataPersistenceTask = Task(priority: .utility) { [weak self] in
                _ = await precedingTask?.value
                _ = await precedingMetadataWrite?.value
                guard let self else { return }
                guard var data = self.faceData,
                      Self.fieldMutationFolderIdentity(data.folderURL) == Self.fieldMutationFolderIdentity(folderURL) else { return }
                if self.isScanning(folderURL: data.folderURL) {
                    self.deferredAfterScan.append { [weak self] in
                        self?.updateFaceDataAfterOwnWrites(folderURL: folderURL, appliedNameUpdates: appliedNameUpdates,
                            completedPhotos: completedPhotos, ownWrites: ownWrites)
                    }
                    return
                }
                let before = data
                PersonShownCorrectionPlanner.applying(appliedNameUpdates, to: &data, onlyPhotos: completedPhotos)
                var changed = data.groups.map(\.appliedPersonShownNames) != before.groups.map(\.appliedPersonShownNames)
                for write in ownWrites {
                    let key = write.url.path
                    guard let stored = data.scannedFiles[key], stored.hasSameFileFacts(as: write.before),
                          !stored.hasSameFileFacts(as: write.after) else { continue }
                    data.scannedFiles[key] = FileSignature(modificationDate: write.after.modificationDate,
                        fileSize: write.after.fileSize, contentFingerprint: stored.contentFingerprint)
                    changed = true
                }
                guard changed else { return }
                self.faceData = data
                let folderIdentity = data.folderURL.standardizedFileURL.path
                let expectedRevision = self.faceDataRevision
                guard let baseline = self.durableFaceSnapshots[folderIdentity] else { return }
                let result = await service.persistWithFolderReservation(
                    data,
                    deletingThumbnailIDs: [],
                    expectedSnapshot: baseline
                )
                if case .committed = result {
                    self.durableFaceSnapshots[folderIdentity] = data
                }
                guard self.faceDataRevision == expectedRevision,
                      let failure = result.failureMessage else { return }
                self.errorMessage = String(localized: "Failed to save face data: \(failure)")
            }
            return
        }
        guard var data = faceData,
              Self.fieldMutationFolderIdentity(data.folderURL) == Self.fieldMutationFolderIdentity(folderURL) else { return }
        if isScanning(folderURL: data.folderURL) {
            deferredAfterScan.append { [weak self] in
                self?.updateFaceDataAfterOwnWrites(folderURL: folderURL, appliedNameUpdates: appliedNameUpdates,
                    completedPhotos: completedPhotos, ownWrites: ownWrites)
            }
            return
        }
        let before = data
        // Renames made while this write ran were already planned against these names (the
        // in-flight overlay), so recording them never needs a second prompt.
        PersonShownCorrectionPlanner.applying(appliedNameUpdates, to: &data, onlyPhotos: completedPhotos)
        var changed = data.groups.map(\.appliedPersonShownNames) != before.groups.map(\.appliedPersonShownNames)
        for write in ownWrites {
            let key = write.url.path
            guard let stored = data.scannedFiles[key], stored.hasSameFileFacts(as: write.before),
                  !stored.hasSameFileFacts(as: write.after) else { continue }
            // A Person Shown write never changes pixels or orientation: the fingerprint holds.
            data.scannedFiles[key] = FileSignature(modificationDate: write.after.modificationDate,
                fileSize: write.after.fileSize, contentFingerprint: stored.contentFingerprint)
            changed = true
        }
        guard changed else { return }
        faceData = data
        // Called from the tail of `metadataWriteTask` after every photo reservation has been
        // released; must not wait on the enclosing `metadataWriteTask` itself, but still waits
        // on any newer metadata write queued afterwards.
        scheduleFaceDataPersistence(data, enclosingMetadataWriteID: enclosingMetadataWriteID)
    }

    func waitForPendingFieldMutationWrites() async { await metadataWriteTask?.value }

    /// Quit-time barrier: every admitted Person Shown write (including ones queued meanwhile) and
    /// the face-data record of the names it applied, so a quit cannot leave photos written but
    /// their applied names unrecorded.
    func waitForPendingPersonShownWritesAndRecords() async {
        while let task = metadataWriteTask {
            await task.value
            if metadataWriteTask == task { break }
        }
        await waitForCurrentFaceDataPersistence()
    }

    /// A face group (or confirmed player) is one person: its name is written as a single
    /// Person Shown entry. Splitting on commas broke Photo Mechanic style "Last, First" names.
    private func splitPersonNames(_ rawName: String) -> [String] {
        Self.splitPersonNames(rawName)
    }

    nonisolated private static func splitPersonNames(_ rawName: String) -> [String] {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? [] : [trimmed]
    }

    private func loadC2PALookup(urls: [URL]) async -> [URL: Bool] {
        guard !urls.isEmpty else { return [:] }
        do {
            let results = try await readService.readBatchBasicMetadata(urls: urls)
            var lookup: [URL: Bool] = [:]
            for dict in results {
                guard let sourcePath = dict[MetadataDictKey.sourceFile] as? String else { continue }
                let sourceURL = URL(fileURLWithPath: sourcePath)
                let hasC2PA = TechnicalMetadata.dictHasC2PA(dict)
                lookup[sourceURL] = hasC2PA
            }
            return lookup
        } catch {
            return [:]
        }
    }

    // MARK: - Edit Admission & Person Shown Corrections

    /// User-facing refusal when a face edit arrives during an exclusive (retained-authority) scan.
    static let scanInProgressEditRefusal =
        String(localized: "Faces can't be changed while this folder is being scanned. Wait for the scan to finish, then make the change again.")

    /// User-facing refusal when writing Person Shown to photo files or trashing photos during a scan.
    static let scanInProgressFileWriteRefusal =
        String(localized: "Wait for the face scan to finish before writing names to photos or moving photos to Trash.")

    /// Interactive scans publish live batches and reconcile user edits cleanly once the live seed
    /// is installed, so editing and naming remain enabled while scanning. Retained-authority (MCP)
    /// scans and the brief scan-preparation phase before the live seed is ready pause edits.
    func faceEditingPausedForScan(folderURL: URL? = nil) -> Bool {
        guard isScanning(folderURL: folderURL ?? faceData?.folderURL ?? displayedFolderURL) else { return false }
        return activeScanUsesRetainedAuthority || liveScanFolderData == nil
    }

    private func refuseFaceEditDuringScan(_ folderURL: URL?, reports: Bool = true) -> Bool {
        guard faceEditingPausedForScan(folderURL: folderURL) else { return false }
        if reports { errorMessage = Self.scanInProgressEditRefusal }
        return true
    }

    private func refusePhotoFileMutationDuringScan(_ folderURL: URL?, reports: Bool = true) -> Bool {
        guard isScanning(folderURL: folderURL ?? faceData?.folderURL ?? displayedFolderURL) else { return false }
        if reports { errorMessage = Self.scanInProgressFileWriteRefusal }
        return true
    }

    /// Every interactive face-data edit: live-reconciled during an interactive scan, refused only
    /// during retained-authority scans, otherwise published, persisted, and checked for Person Shown updates.
    @discardableResult
    private func commitFaceEdit(_ data: FolderFaceData, failurePrefix: String = String(localized: "Failed to save face data"),
                                reportsScanRefusal: Bool = true, isUserEdit: Bool = true) -> Bool {
        guard !refuseFaceEditDuringScan(data.folderURL, reports: reportsScanRefusal) else { return false }
        // A running scan naming the numbers it found: not an edit to save early, ask about, or
        // let stand between the photographer and ⌘Z.
        if !isUserEdit, isScanning(folderURL: data.folderURL) {
            liveScanFolderData = data
            faceData = data
            return true
        }
        let before = faceData
        userEditRevision &+= 1
        if isScanning(folderURL: data.folderURL), !activeScanUsesRetainedAuthority {
            liveScanFolderData = data
            liveScanHasPendingUserEdits = true
            if displayedFolderURL?.path == data.folderURL.standardizedFileURL.path
                || (displayedFolderURL == nil && faceData?.folderURL.standardizedFileURL == data.folderURL.standardizedFileURL) {
                faceData = data
            }
            if let before { offerPersonShownUpdate(before: before, after: data) }
            return true
        }
        faceData = data
        scheduleFaceDataPersistence(data, failurePrefix: failurePrefix)
        if let before { offerPersonShownUpdate(before: before, after: data) }
        return true
    }

    private func offerPersonShownUpdate(before: FolderFaceData, after: FolderFaceData,
                                        excluding excludedURLs: Set<URL> = []) {
        let folder = Self.fieldMutationFolderIdentity(after.folderURL)
        guard Self.fieldMutationFolderIdentity(before.folderURL) == folder else { return }
        // A pending proposal is re-planned from its original snapshot so consecutive edits
        // collapse into one correction from what the photos actually carry.
        let reusesPending = pendingPersonShownUpdate != nil
            && pendingProposalBase.map { Self.fieldMutationFolderIdentity($0.folderURL) == folder } == true
        let base = reusesPending ? (pendingProposalBase ?? before) : before
        var excludedPaths = reusesPending ? pendingProposalExcludedPaths : []
        excludedPaths.formUnion(excludedURLs.map { $0.standardizedFileURL.path })
        var planningBase = base
        for entry in inFlightAppliedNameChanges where entry.folder == folder {
            PersonShownCorrectionPlanner.applying(entry.changes, to: &planningBase)
        }
        var proposal = PersonShownCorrectionPlanner.proposal(before: planningBase, after: after)
        if !excludedPaths.isEmpty, var filtered = proposal {
            filtered.replacementsByURL = filtered.replacementsByURL.filter {
                !excludedPaths.contains($0.key.standardizedFileURL.path)
            }
            proposal = filtered.replacementsByURL.isEmpty ? nil : filtered
        }
        guard let proposal else {
            // e.g. renamed back before answering: nothing is wrong any more.
            if reusesPending { clearPendingPersonShownUpdate() }
            return
        }
        pendingProposalBase = base
        pendingProposalExcludedPaths = excludedPaths
        pendingPersonShownUpdate = proposal
    }

    private func clearPendingPersonShownUpdate() {
        pendingPersonShownUpdate = nil
        pendingProposalBase = nil
        pendingProposalExcludedPaths = []
    }

    /// Drops photos that are neither in `knownURLs` nor present on disk (deleted or moved outside
    /// the app since the last face scan) from a Person Shown update proposal.
    func filteredPendingProposal(
        _ proposal: PersonShownUpdateProposal,
        knownURLs: [URL]
    ) -> PersonShownUpdateProposal? {
        let knownPaths = Set(knownURLs.map(\.standardizedFileURL.path))
        var keptReplacements: [URL: [MetadataPersonReplacement]] = [:]
        var keptFilenames: Set<String> = []
        for (url, replacements) in proposal.replacementsByURL {
            if knownPaths.contains(url.standardizedFileURL.path)
                || FileManager.default.fileExists(atPath: url.path) {
                keptReplacements[url] = replacements
                keptFilenames.insert(url.lastPathComponent)
            }
        }
        guard !keptReplacements.isEmpty else { return nil }
        guard keptReplacements.count != proposal.replacementsByURL.count else { return proposal }
        var filtered = proposal
        filtered.replacementsByURL = keptReplacements
        var keptUpdates: AppliedPersonShownChanges = [:]
        for (groupID, perPhoto) in proposal.appliedNameUpdates {
            let remaining = perPhoto.filter { keptFilenames.contains($0.key) }
            if !remaining.isEmpty { keptUpdates[groupID] = remaining }
        }
        filtered.appliedNameUpdates = keptUpdates
        return filtered
    }

    /// Prunes photos that no longer exist on disk from `pendingPersonShownUpdate` so the prompt
    /// count and confirmation only target existing files.
    func pruneMissingPhotosFromPendingProposal(knownURLs: [URL]) {
        guard let proposal = pendingPersonShownUpdate else { return }
        guard let filtered = filteredPendingProposal(proposal, knownURLs: knownURLs) else {
            clearPendingPersonShownUpdate()
            return
        }
        if filtered != proposal {
            pendingPersonShownUpdate = filtered
        }
    }

    /// "Update": replace/remove only the exact app-applied names, through the field-mutation
    /// write path (presets, RAW → sidecar, loss guard), then record the new applied names.
    /// `knownC2PA`: the browser's content-credential status per photo (avoids re-reading files).
    func confirmPersonShownUpdate(knownC2PA: [URL: Bool]? = nil, onComplete: (() -> Void)? = nil) {
        guard let proposal = pendingPersonShownUpdate else { onComplete?(); return }
        let base = pendingProposalBase
        let excluded = pendingProposalExcludedPaths
        clearPendingPersonShownUpdate()
        func keepPending() {
            pendingPersonShownUpdate = proposal
            pendingProposalBase = base
            pendingProposalExcludedPaths = excluded
        }
        guard faceData.map({ Self.fieldMutationFolderIdentity($0.folderURL) })
                == Self.fieldMutationFolderIdentity(proposal.folderURL) else {
            errorMessage = String(localized: "The face folder changed; Person Shown was not updated.")
            onComplete?()
            return
        }
        guard !refusePhotoFileMutationDuringScan(proposal.folderURL) else {
            keepPending()
            onComplete?()
            return
        }
        guard !fieldMutationIsPaused(in: proposal.folderURL) else {
            errorMessage = String(localized: "Face metadata writing is paused while files in this folder are being renamed.")
            keepPending()
            onComplete?()
            return
        }
        enqueuePersonMutations(mutationsByURL: proposal.replacementsByURL.mapValues { .replacePersons($0) },
            folderURL: proposal.folderURL, capturedC2PA: knownC2PA,
            appliedNameUpdates: proposal.appliedNameUpdates, onComplete: onComplete)
    }

    /// "Leave Photos Unchanged": photos keep their names; the applied names stay as they were,
    /// so a later correction still targets exactly what is in the photos.
    /// The decline is persisted per group (`declinedPersonShownName` = the name it shows now),
    /// so an unanswered offer can be re-offered after a relaunch without re-asking this one.
    func declinePersonShownUpdate() {
        let proposal = pendingPersonShownUpdate
        clearPendingPersonShownUpdate()
        guard let proposal, var data = faceData,
              Self.fieldMutationFolderIdentity(data.folderURL) == Self.fieldMutationFolderIdentity(proposal.folderURL)
        else { return }
        var changed = false
        for groupID in proposal.appliedNameUpdates.keys {
            guard let index = data.groups.firstIndex(where: { $0.id == groupID }) else { continue }
            let token = PersonShownCorrectionPlanner.declineToken(for: data.groups[index])
            guard data.groups[index].declinedPersonShownName != token else { continue }
            data.groups[index].declinedPersonShownName = token
            changed = true
        }
        if changed { commitFaceEdit(data, reportsScanRefusal: false) }
    }

    /// Folder load: offer again what a previous session left unanswered (the offer lived only
    /// in memory, and the planner's "already declined" guard would otherwise never re-raise it).
    private func reofferUnansweredPersonShownUpdate(for data: FolderFaceData) {
        guard pendingPersonShownUpdate == nil, !isScanning(folderURL: data.folderURL) else { return }
        let folder = Self.fieldMutationFolderIdentity(data.folderURL)
        // Writes still queued or running land their applied names first.
        var planningData = data
        for entry in inFlightAppliedNameChanges where entry.folder == folder {
            PersonShownCorrectionPlanner.applying(entry.changes, to: &planningData)
        }
        guard let (base, proposal) = PersonShownCorrectionPlanner.unansweredProposal(in: planningData) else { return }
        pendingProposalBase = base
        pendingProposalExcludedPaths = []
        pendingPersonShownUpdate = proposal
    }

    private func replayDeferredFaceUpdates() {
        let deferred = deferredAfterScan
        deferredAfterScan = []
        for update in deferred { update() }
    }

    /// Folder groups linked to a Known Person follow its rename, merge or deletion. Applied
    /// names then produce the usual "Update Person Shown" offer.
    func handleKnownPeopleIdentityChange(_ change: KnownPeopleIdentityChange) {
        guard var data = faceData else { return }
        if isScanning(folderURL: data.folderURL) {
            deferredAfterScan.append { [weak self] in self?.handleKnownPeopleIdentityChange(change) }
            return
        }
        var changed = false
        for index in data.groups.indices {
            guard let linked = data.groups[index].knownPersonID else { continue }
            switch change {
            case .renamed(let personID, let newName) where linked == personID:
                let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty, data.groups[index].name != name {
                    data.groups[index].name = name
                    changed = true
                }
            case .merged(let sourceID, let targetID, let targetName) where linked == sourceID:
                data.groups[index].knownPersonID = targetID
                let name = targetName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty { data.groups[index].name = name }
                changed = true
            case .deleted(let personID) where linked == personID:
                // The folder keeps its name; only the identity link is gone.
                data.groups[index].knownPersonID = nil
                changed = true
            default:
                break
            }
        }
        guard changed else { return }
        commitFaceEdit(data, reportsScanRefusal: false)
    }

    // MARK: - Merge & Ungroup

    /// Merge sourceGroup into targetGroup. All faces move to target; source is deleted.
    /// Whether a group is named for a known person, by link or by name.
    nonisolated static func group(_ group: FaceGroup, carries personID: UUID, named name: String) -> Bool {
        if group.knownPersonID == personID { return true }
        guard let groupName = group.name?.trimmingCharacters(in: .whitespacesAndNewlines), !groupName.isEmpty
        else { return false }
        return groupName.compare(name.trimmingCharacters(in: .whitespacesAndNewlines),
                                 options: [.caseInsensitive]) == .orderedSame
    }

    func mergeGroups(sourceID: UUID, into targetID: UUID) {
        guard var data = faceData else { return }
        let faceIdx = faceIndexMap(from: data)
        let groupIdx = groupIndexMap(from: data)
        guard let sourceIndex = groupIdx[sourceID],
              let targetIndex = groupIdx[targetID],
              sourceIndex != targetIndex else { return }

        let sourceFaceIDs = data.groups[sourceIndex].faceIDs
        data.groups[targetIndex].faceIDs.append(contentsOf: sourceFaceIDs)
        data.groups[targetIndex].inheritAppliedName(from: data.groups[sourceIndex])
        // The user's earlier "no" answers about the source group still hold for the merged group.
        let source = data.groups[sourceIndex]
        if let rejected = source.rejectedKnownPersonIDs, !rejected.isEmpty {
            var merged = data.groups[targetIndex].rejectedKnownPersonIDs ?? []
            for id in rejected where id != data.groups[targetIndex].knownPersonID && !merged.contains(id) {
                merged.append(id)
            }
            data.groups[targetIndex].rejectedKnownPersonIDs = merged
        }
        if let distinct = source.notSamePersonAsGroupIDs, !distinct.isEmpty {
            var merged = data.groups[targetIndex].notSamePersonAsGroupIDs ?? []
            for id in distinct where id != targetID && !merged.contains(id) { merged.append(id) }
            data.groups[targetIndex].notSamePersonAsGroupIDs = merged
        }

        // Update face groupIDs
        for faceID in sourceFaceIDs {
            if let fi = faceIdx[faceID] {
                data.faces[fi].groupID = targetID
            }
        }

        data.groups.remove(at: sourceIndex)
        if isScanning(folderURL: data.folderURL), !activeScanUsesRetainedAuthority {
            liveScanGroupRedirects[sourceID] = targetID
        }
        commitFaceEdit(data)
    }

    /// Remove a single face from its group and place it in a new solo group.
    func ungroupFace(_ faceID: UUID) {
        guard var data = faceData else { return }
        let faceIdx = faceIndexMap(from: data)
        let groupIdx = groupIndexMap(from: data)
        guard let faceIndex = faceIdx[faceID],
              let oldGroupID = data.faces[faceIndex].groupID,
              let groupIndex = groupIdx[oldGroupID] else { return }

        // If already solo, just mark as user-created (pulls it out of the unmatched pool)
        if data.groups[groupIndex].faceIDs.count == 1 {
            guard data.groups[groupIndex].userCreated != true else { return }
            data.groups[groupIndex].userCreated = true
            commitFaceEdit(data)
            return
        }

        // Remove from old group
        data.faces[faceIndex].noteRejected(oldGroupID)
        data.groups[groupIndex].faceIDs.removeAll { $0 == faceID }

        // If the representative was removed, pick a new one
        if data.groups[groupIndex].representativeFaceID == faceID,
           let newRep = data.groups[groupIndex].faceIDs.first {
            data.groups[groupIndex].representativeFaceID = newRep
        }

        // Create new solo group
        let newGroup = FaceGroup(
            id: UUID(),
            name: nil,
            representativeFaceID: faceID,
            faceIDs: [faceID],
            userCreated: true
        )
        data.groups.append(newGroup)
        data.faces[faceIndex].groupID = newGroup.id

        commitFaceEdit(data)
    }

    /// Merge multiple groups into the first group in the set (by sort order).
    func mergeMultipleGroups(_ groupIDs: Set<UUID>) {
        guard groupIDs.count >= 2, var data = faceData else { return }

        // Use sorted order so the "first" group (named or largest) becomes the target
        let sorted = sortedGroups.filter { groupIDs.contains($0.id) }
        guard let target = sorted.first else { return }
        let sources = sorted.dropFirst()

        let faceIdx = faceIndexMap(from: data)
        let groupIdx = groupIndexMap(from: data)
        guard let targetIndex = groupIdx[target.id] else { return }
        var sourceIDs: Set<UUID> = []

        for source in sources {
            guard let sourceIndex = groupIdx[source.id] else { continue }

            let sourceFaceIDs = data.groups[sourceIndex].faceIDs
            data.groups[targetIndex].faceIDs.append(contentsOf: sourceFaceIDs)
            data.groups[targetIndex].inheritAppliedName(from: data.groups[sourceIndex])

            for faceID in sourceFaceIDs {
                if let fi = faceIdx[faceID] {
                    data.faces[fi].groupID = target.id
                }
            }

            sourceIDs.insert(source.id)
        }

        data.groups.removeAll { sourceIDs.contains($0.id) }
        if isScanning(folderURL: data.folderURL), !activeScanUsesRetainedAuthority {
            for sourceID in sourceIDs {
                liveScanGroupRedirects[sourceID] = target.id
            }
        }

        commitFaceEdit(data)
    }

    /// Ungroup all selected groups — split every face into its own solo group.
    func ungroupMultiple(_ groupIDs: Set<UUID>) {
        guard var data = faceData else { return }

        let faceIdx = faceIndexMap(from: data)
        let groupIdx = groupIndexMap(from: data)

        for groupID in groupIDs {
            guard let groupIndex = groupIdx[groupID] else { continue }
            let group = data.groups[groupIndex]
            guard group.faceIDs.count > 1 else { continue }

            // Create solo groups for each face except the first (which stays as representative)
            // All resulting singletons go back to the unmatched pool (userCreated = nil)
            let remaining = Array(group.faceIDs.dropFirst())
            guard let firstFaceID = group.faceIDs.first else { continue }
            data.groups[groupIndex].faceIDs = [firstFaceID]
            data.groups[groupIndex].userCreated = nil
            data.groups[groupIndex].name = nil

            for faceID in remaining {
                let newGroup = FaceGroup(
                    id: UUID(),
                    name: nil,
                    representativeFaceID: faceID,
                    faceIDs: [faceID]
                )
                data.groups.append(newGroup)
                if let fi = faceIdx[faceID] {
                    data.faces[fi].groupID = newGroup.id
                }
            }
        }

        commitFaceEdit(data)
    }

    /// Move faces into the unmatched pool by splitting them into non-user-created singletons.
    func moveToUnmatched(_ faceIDs: Set<UUID>) {
        guard var data = faceData else { return }

        let faceIdx = faceIndexMap(from: data)
        let groupIdx = groupIndexMap(from: data)

        for faceID in faceIDs {
            guard let faceIndex = faceIdx[faceID],
                  let oldGroupID = data.faces[faceIndex].groupID,
                  let groupIndex = groupIdx[oldGroupID] else { continue }

            if data.groups[groupIndex].faceIDs.count == 1 {
                // Already a singleton — just clear userCreated so it joins the unmatched pool
                data.groups[groupIndex].userCreated = nil
            } else {
                // Remove from old group, and remember it doesn't belong there
                data.faces[faceIndex].noteRejected(oldGroupID)
                data.groups[groupIndex].faceIDs.removeAll { $0 == faceID }
                if data.groups[groupIndex].representativeFaceID == faceID,
                   let newRep = data.groups[groupIndex].faceIDs.first {
                    data.groups[groupIndex].representativeFaceID = newRep
                }

                // Create new singleton (not user-created → goes to unmatched)
                let newGroup = FaceGroup(
                    id: UUID(),
                    name: nil,
                    representativeFaceID: faceID,
                    faceIDs: [faceID]
                )
                data.groups.append(newGroup)
                data.faces[faceIndex].groupID = newGroup.id
            }
        }

        commitFaceEdit(data)
    }

    // MARK: - Move Faces Between Groups

    /// Move a single face from its current group to a target group.
    func moveFace(_ faceID: UUID, toGroup targetGroupID: UUID) {
        guard var data = faceData else { return }
        let faceIdx = faceIndexMap(from: data)
        var groupIdx = groupIndexMap(from: data)
        guard let faceIndex = faceIdx[faceID],
              let oldGroupID = data.faces[faceIndex].groupID,
              let oldGroupIndex = groupIdx[oldGroupID],
              groupIdx[targetGroupID] != nil,
              oldGroupID != targetGroupID else { return }

        // Remove from old group
        if data.groups[oldGroupIndex].faceIDs.count > 1 {
            data.faces[faceIndex].noteRejected(oldGroupID)
        }
        data.groups[oldGroupIndex].faceIDs.removeAll { $0 == faceID }

        // Clean up empty group or update representative
        var emptiedOldGroup = false
        if data.groups[oldGroupIndex].faceIDs.isEmpty {
            data.groups.remove(at: oldGroupIndex)
            emptiedOldGroup = true
        } else if data.groups[oldGroupIndex].representativeFaceID == faceID,
                  let newRep = data.groups[oldGroupIndex].faceIDs.first {
            data.groups[oldGroupIndex].representativeFaceID = newRep
        }

        // Rebuild group index after potential removal
        groupIdx = groupIndexMap(from: data)
        guard let newTargetIndex = groupIdx[targetGroupID] else { return }

        // Add to target group
        data.groups[newTargetIndex].faceIDs.append(faceID)
        data.faces[faceIndex].groupID = targetGroupID
        data.faces[faceIndex].confirmedGroupID = targetGroupID
        data.faces[faceIndex].clearRejection(of: targetGroupID)

        if commitFaceEdit(data), emptiedOldGroup,
           isScanning(folderURL: data.folderURL), !activeScanUsesRetainedAuthority {
            liveScanGroupRedirects[oldGroupID] = targetGroupID
        }
    }

    /// Move multiple faces to a target group (single mutation + single save).
    func moveFaces(_ faceIDs: Set<UUID>, toGroup targetGroupID: UUID) {
        guard var data = faceData, !faceIDs.isEmpty else { return }

        // Remove faces from their source groups
        let emptiedSourceIDs = removeFacesFromGroups(faceIDs, in: &data)

        // Add all faces to the target group
        let faceIdx = faceIndexMap(from: data)
        let groupIdx = groupIndexMap(from: data)
        guard let targetIndex = groupIdx[targetGroupID] else { return }
        for faceID in faceIDs {
            data.groups[targetIndex].faceIDs.append(faceID)
            if let fi = faceIdx[faceID] {
                data.faces[fi].groupID = targetGroupID
                data.faces[fi].confirmedGroupID = targetGroupID
                data.faces[fi].clearRejection(of: targetGroupID)
            }
        }

        if commitFaceEdit(data),
           isScanning(folderURL: data.folderURL), !activeScanUsesRetainedAuthority {
            for sourceID in emptiedSourceIDs where sourceID != targetGroupID {
                liveScanGroupRedirects[sourceID] = targetGroupID
            }
        }
    }

    /// Remove faces from their current groups and create a new group with them (single mutation + single save).
    /// The new group is inserted after the source groups to keep it visually close when in manual sort mode.
    /// Returns the new group's ID, or nil when nothing was moved.
    @discardableResult
    func createNewGroup(withFaces faceIDs: Set<UUID>) -> UUID? {
        guard var data = faceData, !faceIDs.isEmpty else { return nil }

        // Find source group IDs before removal (to determine insertion position)
        let preFaceIdx = faceIndexMap(from: data)
        let sourceGroupIDs = Set(faceIDs.compactMap { faceID -> UUID? in
            guard let faceIndex = preFaceIdx[faceID] else { return nil }
            return data.faces[faceIndex].groupID
        })

        // Find the highest index among source groups (for insertion position)
        let preGroupIdx = groupIndexMap(from: data)
        var maxSourceIndex = -1
        for groupID in sourceGroupIDs {
            if let index = preGroupIdx[groupID] {
                maxSourceIndex = max(maxSourceIndex, index)
            }
        }

        // Remove faces from their source groups
        let emptiedSourceIDs = removeFacesFromGroups(faceIDs, in: &data)

        // Create new group
        let faceIDArray = Array(faceIDs)
        guard let representativeID = faceIDArray.first else { return nil }
        let newGroup = FaceGroup(
            id: UUID(),
            name: nil,
            representativeFaceID: representativeID,
            faceIDs: faceIDArray,
            userCreated: true
        )

        // Insert after the last source group (accounting for potential removal of empty groups)
        let postGroupIdx = groupIndexMap(from: data)
        let insertionIndex: Int
        if maxSourceIndex >= 0 {
            // Count how many source groups were removed (became empty)
            var removedCount = 0
            for groupID in sourceGroupIDs {
                if postGroupIdx[groupID] == nil {
                    removedCount += 1
                }
            }
            // Adjust index: after the remaining source groups
            insertionIndex = min(maxSourceIndex - removedCount + 1, data.groups.count)
        } else {
            insertionIndex = data.groups.count
        }

        data.groups.insert(newGroup, at: max(0, insertionIndex))

        let faceIdx = faceIndexMap(from: data)
        for faceID in faceIDs {
            if let fi = faceIdx[faceID] {
                data.faces[fi].groupID = newGroup.id
            }
        }

        if commitFaceEdit(data),
           isScanning(folderURL: data.folderURL), !activeScanUsesRetainedAuthority {
            for sourceID in emptiedSourceIDs {
                liveScanGroupRedirects[sourceID] = newGroup.id
            }
        }
        return newGroup.id
    }

    /// Place each given face into its own brand-new user-created group (one group per face).
    /// Used by "Add to Separate Groups" — pulls faces out of the unmatched pool (or any group)
    /// so each becomes an individual unnamed group rather than landing together.
    func createSeparateGroups(forFaces faceIDs: Set<UUID>) {
        guard var data = faceData, !faceIDs.isEmpty else { return }

        // Detach from current groups, cleaning up empties/representatives.
        let emptiedSourceIDs = removeFacesFromGroups(faceIDs, in: &data)

        // faceIndexMap is stable across group appends, and removeFacesFromGroups
        // doesn't reorder the faces array, so this lookup stays valid below.
        let faceIdx = faceIndexMap(from: data)
        for faceID in faceIDs {
            guard let fi = faceIdx[faceID] else { continue }
            let newGroup = FaceGroup(
                id: UUID(),
                name: nil,
                representativeFaceID: faceID,
                faceIDs: [faceID],
                userCreated: true
            )
            data.groups.append(newGroup)
            data.faces[fi].groupID = newGroup.id
        }

        if commitFaceEdit(data),
           isScanning(folderURL: data.folderURL), !activeScanUsesRetainedAuthority {
            liveScanDeletedGroupIDs.formUnion(emptiedSourceIDs)
        }
    }

    /// Promote every unmatched (auto-generated singleton) face into its own user-created
    /// group, emptying the synthetic "Unmatched Faces" pool. Singletons are already solo
    /// groups, so this just flips `userCreated` so they leave the pool.
    func splitAllUnmatchedIntoGroups() {
        guard var data = faceData else { return }

        var changed = false
        for i in data.groups.indices
        where data.groups[i].name == nil
            && data.groups[i].userCreated != true
            && data.groups[i].faceIDs.count == 1 {
            data.groups[i].userCreated = true
            changed = true
        }
        guard changed else { return }

        commitFaceEdit(data)
    }

    /// Remove faces from whatever groups they belong to, cleaning up empties and representatives.
    /// Mutates `data` in place without assigning to `faceData` or saving — caller is responsible.
    /// Returns the IDs of any source groups that became empty and were removed.
    @discardableResult
    private func removeFacesFromGroups(_ faceIDs: Set<UUID>, in data: inout FolderFaceData) -> [UUID] {
        let faceIdx = faceIndexMap(from: data)
        let groupIdx = groupIndexMap(from: data)

        for faceID in faceIDs {
            guard let faceIndex = faceIdx[faceID],
                  let oldGroupID = data.faces[faceIndex].groupID,
                  let oldGroupIndex = groupIdx[oldGroupID] else { continue }

            // Taking a face out of a group it shared with others says it isn't that person.
            if data.groups[oldGroupIndex].faceIDs.count > 1 {
                data.faces[faceIndex].noteRejected(oldGroupID)
            }
            data.groups[oldGroupIndex].faceIDs.removeAll { $0 == faceID }

            if !data.groups[oldGroupIndex].faceIDs.isEmpty,
               data.groups[oldGroupIndex].representativeFaceID == faceID,
               let newRep = data.groups[oldGroupIndex].faceIDs.first {
                data.groups[oldGroupIndex].representativeFaceID = newRep
            }
        }

        // Remove emptied groups in one pass
        let emptiedGroupIDs = data.groups.filter { $0.faceIDs.isEmpty }.map(\.id)
        data.groups.removeAll { $0.faceIDs.isEmpty }
        return emptiedGroupIDs
    }

    // MARK: - Delete Individual Faces

    /// Delete all faces that belong to the provided image URLs.
    func deleteFaces(forImageURLs imageURLs: Set<URL>) {
        guard !imageURLs.isEmpty else { return }

        guard let targetFolder = imageURLs.first?.deletingLastPathComponent(),
              imageURLs.allSatisfy({
                  $0.deletingLastPathComponent().standardizedFileURL.path == targetFolder.standardizedFileURL.path
              }),
              faceData == nil || faceData?.folderURL.standardizedFileURL.path == targetFolder.standardizedFileURL.path
        else { return }

        if isScanning(folderURL: targetFolder) {
            if !activeScanUsesRetainedAuthority {
                let deletedPaths = Set(imageURLs.map { $0.standardizedFileURL.path })
                liveScanDeletedPhotoPaths.formUnion(deletedPaths)
                if var live = liveScanFolderData {
                    let matchingFaceIDs = Set(live.faces
                        .filter { deletedPaths.contains($0.imageURL.standardizedFileURL.path) }
                        .map(\.id))
                    for path in deletedPaths {
                        live.scannedFiles.removeValue(forKey: path)
                    }
                    if var numbers = live.numberDetections {
                        numbers.removeAll { deletedPaths.contains($0.imageURL.standardizedFileURL.path) }
                        live.numberDetections = numbers
                    }
                    if !matchingFaceIDs.isEmpty {
                        deleteFacesDuringLiveScan(matchingFaceIDs, in: live)
                    } else {
                        commitFaceEdit(live, reportsScanRefusal: false)
                    }
                }
            }
            return
        }

        scheduleReservedFaceDeletion(in: targetFolder, selection: .photos(imageURLs))
    }

    private func scheduleReservedFaceDeletion(in targetFolder: URL, selection: FaceDataDeletionSelection,
                                              offersPersonShownUpdate: Bool = false) {
        let alreadyLoaded = faceData != nil
        let beforeDeletion = offersPersonShownUpdate ? faceData : nil
        if !alreadyLoaded { faceDataLoadTask?.cancel() }
        let requestID = UUID()
        let expectedRevision = faceDataRevision
        faceDataLoadRequestID = requestID
        let service = folderLoadService
        let pendingPersistence = faceDataPersistenceTask
        let pendingMetadataWrite = metadataWriteTask
        pendingReservedFaceDeletionCount += 1
        let task = Task(priority: .utility) { [weak self] in
            defer { self?.pendingReservedFaceDeletionCount -= 1 }
            _ = await pendingPersistence?.value
            _ = await pendingMetadataWrite?.value
            guard let self, !Task.isCancelled else { return }
            if !alreadyLoaded, self.faceDataLoadRequestID != requestID { return }
            let result: (load: FaceDataFolderLoadResult, persistence: FaceDataPersistenceResult?)
            do {
                result = try await service.deleteFacesWithFolderReservation(
                    folderURL: targetFolder, selection: selection
                )
            } catch {
                guard !Task.isCancelled, self.faceDataLoadRequestID == requestID,
                      self.faceDataRevision == expectedRevision else { return }
                self.errorMessage = String(localized: "Failed to delete face data: \(error.localizedDescription)")
                return
            }
            if case .committed = result.persistence {
                self.photoDeletionGenerations[targetFolder.standardizedFileURL.path, default: 0] &+= 1
                if case .complete(let evidence) = result.load {
                    self.durableFaceSnapshots[targetFolder.standardizedFileURL.path] = evidence.faceData
                }
            }
            guard !Task.isCancelled, self.faceDataLoadRequestID == requestID,
                  self.faceDataRevision == expectedRevision,
                  case .complete(let evidence) = result.load else { return }
            self.stalePhotoDeletionFolders.remove(targetFolder.standardizedFileURL.path)
            self.faceData = evidence.faceData
            self.scanComplete = evidence.scanCompleteWithThumbnails
            self.installThumbnails(evidence.thumbnailData)
            if let failure = result.persistence?.failureMessage {
                self.errorMessage = String(localized: "Failed to delete face data: \(failure)")
            }
            if case .committed = result.persistence, let beforeDeletion, let after = evidence.faceData {
                // A deleted false positive must not leave its applied name in the photo.
                self.offerPersonShownUpdate(before: beforeDeletion, after: after)
            }
        }
        faceDataLoadTask = task
        // Subsequent queued writes must also wait for this transaction.
        faceDataPersistenceTask = task
    }

    /// Permanently delete faces from the data set (removes from groups, face list, thumbnail cache, and disk).
    func deleteFaces(_ faceIDs: Set<UUID>) {
        guard let data = faceData, !faceIDs.isEmpty else { return }
        guard !refuseFaceEditDuringScan(data.folderURL) else { return }
        if isScanning(folderURL: data.folderURL), !activeScanUsesRetainedAuthority {
            deleteFacesDuringLiveScan(faceIDs, in: data)
            return
        }
        scheduleReservedFaceDeletion(in: data.folderURL, selection: .faces(faceIDs), offersPersonShownUpdate: true)
    }

    private func deleteFacesDuringLiveScan(_ faceIDs: Set<UUID>, in currentData: FolderFaceData) {
        var updated = currentData
        let removedIDs = Set(updated.faces.filter { faceIDs.contains($0.id) }.map(\.id))
        guard !removedIDs.isEmpty else { return }

        updated.faces.removeAll { removedIDs.contains($0.id) }
        for i in updated.groups.indices {
            updated.groups[i].faceIDs.removeAll { removedIDs.contains($0) }
            if removedIDs.contains(updated.groups[i].representativeFaceID),
               let newRep = updated.groups[i].faceIDs.first {
                updated.groups[i].representativeFaceID = newRep
            }
        }
        let emptiedGroupIDs = updated.groups.filter { $0.faceIDs.isEmpty }.map(\.id)
        updated.groups.removeAll { $0.faceIDs.isEmpty }

        liveScanDeletedFaceIDs.formUnion(removedIDs)
        liveScanDeletedGroupIDs.formUnion(emptiedGroupIDs)
        liveScanPendingThumbnailDeletions.append(contentsOf: removedIDs)
        for faceID in removedIDs {
            liveScanThumbnailData.removeValue(forKey: faceID)
            thumbnailCache.removeObject(forKey: faceID as NSUUID)
            thumbnailDataCache.removeObject(forKey: faceID as NSUUID)
            cachedThumbnailIDs.remove(faceID)
        }
        commitFaceEdit(updated)
    }

    /// Apply the confirmed face selection to the latest disk document while reserving
    /// the folder through photo Trash, document persistence, and thumbnail cleanup.
    @discardableResult
    func deleteGroup(_ groupID: UUID, includePhotos: Bool) async -> FaceGroupDeletionResult {
        guard let data = faceData, let group = groupLookup[groupID] else {
            return FaceGroupDeletionResult(trashedPhotoURLs: [], failures: [],
                cancellationStoppedRemainingPhotos: false, faceDataDisposition: .groupNotFound)
        }
        if includePhotos {
            guard !refusePhotoFileMutationDuringScan(data.folderURL) else {
                return FaceGroupDeletionResult(trashedPhotoURLs: [], failures: [],
                    cancellationStoppedRemainingPhotos: false,
                    faceDataDisposition: .failed(Self.scanInProgressFileWriteRefusal))
            }
        } else {
            guard !refuseFaceEditDuringScan(data.folderURL) else {
                return FaceGroupDeletionResult(trashedPhotoURLs: [], failures: [],
                    cancellationStoppedRemainingPhotos: false,
                    faceDataDisposition: .failed(Self.scanInProgressEditRefusal))
            }
            if isScanning(folderURL: data.folderURL), !activeScanUsesRetainedAuthority {
                deleteFacesDuringLiveScan(Set(group.faceIDs), in: data)
                return FaceGroupDeletionResult(trashedPhotoURLs: [], failures: [],
                    cancellationStoppedRemainingPhotos: false, faceDataDisposition: .applied)
            }
        }
        let faceIDs = Set(group.faceIDs)
        let photosByID = Dictionary(uniqueKeysWithValues: data.faces.filter {
            faceIDs.contains($0.id)
        }.map { ($0.id, $0.imageURL.standardizedFileURL.path) })
        let folder = data.folderURL
        let folderIdentity = folder.standardizedFileURL.path
        let revision = faceDataRevision
        let preceding = faceDataPersistenceTask
        let precedingMetadataWrite = metadataWriteTask
        let operation = Task { [self] in
            _ = await preceding?.value
            _ = await precedingMetadataWrite?.value
            var trash = FileSystemService.BatchMutationResult(completedSourceURLs: [],
                failures: [], cancellationStoppedRemainingItems: false)
            func result(_ disposition: FaceGroupDeletionResult.FaceDataDisposition) -> FaceGroupDeletionResult {
                FaceGroupDeletionResult(trashedPhotoURLs: trash.completedSourceURLs,
                    failures: trash.failures,
                    cancellationStoppedRemainingPhotos: trash.cancellationStoppedRemainingItems,
                    faceDataDisposition: disposition)
            }
            guard !Task.isCancelled else {
                trash = FileSystemService.BatchMutationResult(completedSourceURLs: [], failures: [],
                    cancellationStoppedRemainingItems: true)
                return result(.cancelledBeforeMutation)
            }
            do {
                let reservation = try MCPProcessReservation.acquireFolder(folder)
                defer { reservation.release() }
                guard case .complete(let snapshot) = await folderLoadService.loadDocument(folderURL: folder),
                      let latest = snapshot.faceData,
                      latest.folderURL.standardizedFileURL.path == folderIdentity else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                // Never let a replaced document redirect a confirmed Trash request.
                let selected = latest.faces.filter { faceIDs.contains($0.id) }
                guard selected.allSatisfy({
                    $0.imageURL.deletingLastPathComponent().standardizedFileURL.path == folderIdentity
                        && photosByID[$0.id] == $0.imageURL.standardizedFileURL.path
                }) else { throw CocoaError(.fileReadCorruptFile) }
                if includePhotos {
                    trash = await fileSystemService.trashItems(
                        Array(Set(selected.map(\.imageURL))), using: imageTrashHandler)
                }
                if Task.isCancelled, trash.completedSourceURLs.isEmpty, trash.failures.isEmpty {
                    trash = FileSystemService.BatchMutationResult(completedSourceURLs: [], failures: [],
                    cancellationStoppedRemainingItems: true)
                    return result(.cancelledBeforeMutation)
                }
                let deletion = try await folderLoadService.deleteFaces(
                    folderURL: folder, selection: .faces(faceIDs))
                if case .committed = deletion.persistence {
                    photoDeletionGenerations[folderIdentity, default: 0] &+= 1
                    if case .complete(let evidence) = deletion.load {
                        durableFaceSnapshots[folderIdentity] = evidence.faceData
                    }
                }
                if case .failedBeforeCommit(_, let failure) = deletion.persistence {
                    if faceDataRevision == revision { errorMessage = String(localized: "Failed to delete face data: \(failure)") }
                    return result(.failed(failure))
                }
                if case .cancelledBeforeCommit = deletion.persistence {
                    return result(.failed(String(localized: "Face-data deletion was cancelled. Reload the folder before retrying.")))
                }
                guard case .complete(let evidence) = deletion.load else {
                    return result(.failed(String(localized: "Face-data deletion was cancelled. Reload the folder before retrying.")))
                }
                guard faceDataRevision == revision else { return result(.staleStatePreserved) }
                stalePhotoDeletionFolders.remove(folderIdentity)
                faceData = evidence.faceData
                scanComplete = evidence.scanCompleteWithThumbnails
                installThumbnails(evidence.thumbnailData)
                if let after = evidence.faceData {
                    // Photos that went to the Trash need no correction; the rest lose the
                    // deleted group's applied name unless another face still shows that person.
                    offerPersonShownUpdate(before: data, after: after, excluding: Set(trash.completedSourceURLs))
                }
                if let failure = deletion.persistence?.failureMessage {
                    errorMessage = String(localized: "Failed to delete face data: \(failure)")
                    return result(.failed(failure))
                }
                return result(.applied)
            } catch {
                if faceDataRevision == revision {
                    errorMessage = String(localized: "Failed to delete face data: \(error.localizedDescription)")
                }
                return result(.failed(error.localizedDescription))
            }
        }
        faceDataPersistenceTask = Task { _ = await operation.value }
        return await withTaskCancellationHandler {
            await operation.value
        } onCancel: {
            operation.cancel()
        }
    }

    // MARK: - Delete Face Data

    func deleteFaceData(for folderURL: URL) {
        if isScanning(folderURL: folderURL) {
            errorMessage = Self.scanInProgressEditRefusal
            return
        }
        userEditRevision &+= 1
        lensPrewarmTask?.cancel()
        if displayedFolderURL == folderURL.standardizedFileURL {
            faceDataLoadTask?.cancel()
            faceDataLoadRequestID = UUID()
        }
        scheduleFaceDataDeletion(for: folderURL)
    }

    /// Removes every jersey number and number decision from the folder, keeping faces, groups,
    /// names, hand-typed group numbers and the match setup, so jerseys can be scanned afresh.
    /// Person Shown already written to photos is left alone.
    func deleteJerseyData(for folderURL: URL) {
        guard let data = faceData,
              data.folderURL.standardizedFileURL.path == folderURL.standardizedFileURL.path else { return }
        if isScanning(folderURL: folderURL) {
            errorMessage = Self.scanInProgressEditRefusal
            return
        }
        let wasSports = activeLens == .sports
        guard commitFaceEdit(Self.removingJerseyData(from: data),
                             failurePrefix: String(localized: "Failed to delete jersey data")) else { return }
        ambiguousNumberDetections = []
        reviewSteps = []
        if wasSports { lensDidChange(to: .face) }
    }

    /// `data` without jersey numbers: standalone and face-attached numbers, their claims and
    /// team sides, and the Sports lens choice (which marks a folder as jersey-scanned).
    nonisolated static func removingJerseyData(from data: FolderFaceData) -> FolderFaceData {
        var data = data
        data.numberDetections = nil
        for index in data.faces.indices {
            data.faces[index].jerseyNumber = nil
            data.faces[index].numberConfidence = nil
            data.faces[index].jerseyNumberBox = nil
            data.faces[index].jerseyColorRGB = nil
            data.faces[index].teamSide = nil
        }
        if data.activeLens == .sports { data.activeLens = nil }
        data.lensStates?.removeValue(forKey: FaceLens.sports.rawValue)
        return data
    }

    // MARK: - Index Helpers

    private func faceIndexMap(from data: FolderFaceData) -> [UUID: Int] {
        Dictionary(uniqueKeysWithValues: data.faces.enumerated().map { ($1.id, $0) })
    }

    private func groupIndexMap(from data: FolderFaceData) -> [UUID: Int] {
        Dictionary(uniqueKeysWithValues: data.groups.enumerated().map { ($1.id, $0) })
    }

    // MARK: - Helper

    func faces(in group: FaceGroup) -> [DetectedFace] {
        // Use lookup dictionary for O(1) access per face instead of O(n).
        // Apply the live sharpness filter so blurry faces are hidden everywhere faces are shown.
        return group.faceIDs.compactMap { faceLookup[$0] }.filter(isVisibleByQuality)
    }

    /// Confirmed jersey numbers shown after the faces in `group`; see `confirmedNumbersByGroup`.
    func confirmedNumbers(in group: FaceGroup) -> [NumberDetection] {
        confirmedNumbersByGroupID[group.id] ?? []
    }

    /// The photos arrow keys step through when a face or jersey number is opened in full screen:
    /// its group's photos in the order the group card shows them, once each. Nil for a number
    /// that isn't shown in a group, where the arrow keys follow the folder.
    func fullScreenNavigationItems(
        opening id: UUID,
        in imageURL: URL
    ) -> [BrowserViewModel.FullScreenFaceNavigationItem]? {
        let group: FaceGroup? = if let face = face(byID: id) {
            face.groupID.flatMap { self.group(byID: $0) }
        } else {
            confirmedNumbersByGroupID.first { $0.value.contains { $0.id == id } }
                .flatMap { self.group(byID: $0.key) }
        }
        guard let group else { return nil }

        let tiles = faces(in: group).map { (url: $0.imageURL, id: $0.id) }
            + confirmedNumbers(in: group).map { (url: $0.imageURL, id: $0.id) }
        var items: [BrowserViewModel.FullScreenFaceNavigationItem] = []
        var indexByImageURL: [URL: Int] = [:]
        for tile in tiles {
            if let existing = indexByImageURL[tile.url] {
                if tile.id == id { items[existing] = .init(imageURL: tile.url, faceID: tile.id) }
                continue
            }
            indexByImageURL[tile.url] = items.count
            items.append(.init(imageURL: tile.url, faceID: tile.id))
        }
        if indexByImageURL[imageURL] == nil {
            items.insert(.init(imageURL: imageURL, faceID: id), at: 0)
        }
        return items
    }

    /// Whether a face passes the live "minimum sharpness" filter. Faces with no capture-quality
    /// (scanned before the metric existed) always pass, so older data isn't hidden.
    func isVisibleByQuality(_ face: DetectedFace) -> Bool {
        guard let q = face.captureQuality else { return true }
        return q >= displayQualityThreshold
    }

    func face(byID faceID: UUID) -> DetectedFace? {
        faceLookup[faceID]
    }

    func group(byID groupID: UUID) -> FaceGroup? {
        groupLookup[groupID]
    }

    /// All detected faces in a specific image
    func facesForImage(_ imageURL: URL) -> [DetectedFace] {
        facesByImageURL[imageURL] ?? []
    }

    /// Standalone (back-turned) jersey-number detections for one image. Face-attached
    /// numbers live on the faces themselves (`jerseyNumber`/`jerseyNumberBox`).
    func numberDetectionsForImage(_ imageURL: URL) -> [NumberDetection] {
        faceData?.numberDetections?.filter { $0.imageURL == imageURL } ?? []
    }

    /// Face+group pairs for an image, sorted named-first then by face rect position
    func faceGroupPairs(forImageURL imageURL: URL) -> [(face: DetectedFace, group: FaceGroup?)] {
        let faces = facesForImage(imageURL)
        let pairs = faces.map { face in
            (face: face, group: face.groupID.flatMap { groupLookup[$0] })
        }
        return pairs.sorted { a, b in
            // Named groups first
            switch (a.group?.name, b.group?.name) {
            case (_?, nil): return true
            case (nil, _?): return false
            default: return a.face.faceRect.origin.x < b.face.faceRect.origin.x
            }
        }
    }

    func imageURLs(for group: FaceGroup) -> Set<URL> {
        let faces = faces(in: group)
        return Set(faces.map(\.imageURL))
    }

    func thumbnailImage(for faceID: UUID) -> NSImage? {
        _ = thumbnailReloadRevision
        if let cached = thumbnailCache.object(forKey: faceID as NSUUID) {
            return cached.image
        }
        if let data = cachedThumbnailData(for: faceID), let image = NSImage(data: data) {
            thumbnailCache.setObject(FaceThumbnailCacheEntry(image: image, data: data), forKey: faceID as NSUUID)
            cachedThumbnailIDs.insert(faceID)
            return image
        }
        guard let folderURL = faceData?.folderURL ?? displayedFolderURL,
              faceLookup[faceID] != nil,
              inFlightThumbnailReloadIDs.insert(faceID).inserted else {
            return nil
        }
        let targetPath = folderURL.standardizedFileURL.path
        let loadService = folderLoadService
        Task { @MainActor [weak self] in
            let result = await loadService.loadThumbnailData(faceID: faceID, folderURL: folderURL)
            guard let self else { return }
            self.inFlightThumbnailReloadIDs.remove(faceID)
            guard (self.faceData?.folderURL ?? self.displayedFolderURL)?.standardizedFileURL.path == targetPath,
                  case .complete(let data?) = result,
                  let image = NSImage(data: data) else {
                return
            }
            self.thumbnailDataCache.setObject(data as NSData, forKey: faceID as NSUUID, cost: data.count)
            self.thumbnailCache.setObject(FaceThumbnailCacheEntry(image: image, data: data), forKey: faceID as NSUUID)
            self.cachedThumbnailIDs.insert(faceID)
            self.thumbnailReloadRevision &+= 1
        }
        return nil
    }

    @concurrent
    nonisolated private static func partitionExistingURLs(_ urls: [URL]) async -> (existing: [URL], missingPaths: Set<String>) {
        guard !urls.isEmpty else { return ([], []) }
        var existing: [URL] = []
        var missingPaths: Set<String> = []
        for url in urls {
            if FileManager.default.fileExists(atPath: url.path) {
                existing.append(url)
            } else {
                missingPaths.insert(url.standardizedFileURL.path)
            }
        }
        return (existing, missingPaths)
    }
}

// MARK: - Live Scan Reconciliation

/// Pure reconciliation helpers that merge incremental scan-batch clustering deltas onto the live
/// `FolderFaceData` while preserving concurrent user edits (renames, merges, moves, deletions).
nonisolated enum LiveFaceScanReconciler {
    struct BatchDelta: Sendable {
        let newFaces: [DetectedFace]
        let newGroups: [FaceGroup]
        let newNumbers: [NumberDetection]
        let newScannedFiles: [String: FileSignature]
    }

    static func computeDelta(
        pendingFaces: [DetectedFace],
        existingGroupIDs: Set<UUID>,
        clusteredGroups: [FaceGroup],
        newNumbers: [NumberDetection],
        newScannedFiles: [String: FileSignature]
    ) -> BatchDelta {
        let pendingIDs = Set(pendingFaces.map(\.id))
        var groupIDByFaceID: [UUID: UUID] = [:]
        groupIDByFaceID.reserveCapacity(pendingFaces.count)
        var newGroups: [FaceGroup] = []

        for group in clusteredGroups {
            if !existingGroupIDs.contains(group.id) {
                newGroups.append(group)
            }
            for faceID in group.faceIDs where pendingIDs.contains(faceID) {
                groupIDByFaceID[faceID] = group.id
            }
        }

        let assignedFaces = pendingFaces.map { face -> DetectedFace in
            var copy = face
            copy.groupID = groupIDByFaceID[face.id]
            return copy
        }

        return BatchDelta(
            newFaces: assignedFaces,
            newGroups: newGroups,
            newNumbers: newNumbers,
            newScannedFiles: newScannedFiles
        )
    }

    static func applyDelta(
        _ delta: BatchDelta,
        to liveData: inout FolderFaceData,
        groupRedirects: [UUID: UUID],
        deletedGroupIDs: Set<UUID>,
        deletedFaceIDs: Set<UUID>,
        deletedPhotoPaths: Set<String> = []
    ) {
        var existingFaceIDs = Set(liveData.faces.map(\.id))
        var groupIndexByID = Dictionary(uniqueKeysWithValues: liveData.groups.enumerated().map { ($1.id, $0) })
        let newGroupsByID = Dictionary(uniqueKeysWithValues: delta.newGroups.map { ($0.id, $0) })
        var appendedNewGroupIDs = Set<UUID>()
        var replacementByDeletedID: [UUID: UUID] = [:]

        func resolveGroupID(_ rawID: UUID) -> UUID {
            var current = rawID
            var visited: Set<UUID> = [current]
            while let redirected = groupRedirects[current], visited.insert(redirected).inserted {
                current = redirected
            }
            return current
        }

        for rawFace in delta.newFaces {
            guard !deletedFaceIDs.contains(rawFace.id),
                  !deletedPhotoPaths.contains(rawFace.imageURL.standardizedFileURL.path),
                  existingFaceIDs.insert(rawFace.id).inserted else { continue }

            var face = rawFace
            if let assignedID = face.groupID {
                let resolvedID = resolveGroupID(assignedID)
                if let liveIndex = groupIndexByID[resolvedID] {
                    face.groupID = resolvedID
                    if !liveData.groups[liveIndex].faceIDs.contains(face.id) {
                        liveData.groups[liveIndex].faceIDs.append(face.id)
                    }
                } else if !deletedGroupIDs.contains(resolvedID),
                          let template = newGroupsByID[resolvedID] {
                    face.groupID = resolvedID
                    if appendedNewGroupIDs.insert(resolvedID).inserted {
                        let initialGroup = FaceGroup(
                            id: template.id,
                            name: template.name,
                            representativeFaceID: deletedFaceIDs.contains(template.representativeFaceID)
                                ? face.id
                                : template.representativeFaceID,
                            faceIDs: [face.id],
                            userCreated: template.userCreated
                        )
                        groupIndexByID[resolvedID] = liveData.groups.count
                        liveData.groups.append(initialGroup)
                    } else if let idx = groupIndexByID[resolvedID],
                              !liveData.groups[idx].faceIDs.contains(face.id) {
                        liveData.groups[idx].faceIDs.append(face.id)
                    }
                } else {
                    // Target group was deleted by the user while this batch was clustering —
                    // never resurrect the deleted group; place all batch faces targeting it
                    // into one shared fresh group so one person isn't shattered into singletons.
                    if let sharedID = replacementByDeletedID[resolvedID],
                       let idx = groupIndexByID[sharedID] {
                        face.groupID = sharedID
                        if !liveData.groups[idx].faceIDs.contains(face.id) {
                            liveData.groups[idx].faceIDs.append(face.id)
                        }
                    } else {
                        let freshGroup = FaceGroup(
                            id: UUID(),
                            name: nil,
                            representativeFaceID: face.id,
                            faceIDs: [face.id]
                        )
                        face.groupID = freshGroup.id
                        replacementByDeletedID[resolvedID] = freshGroup.id
                        groupIndexByID[freshGroup.id] = liveData.groups.count
                        liveData.groups.append(freshGroup)
                    }
                }
            }
            liveData.faces.append(face)
        }

        let survivingNumbers = deletedPhotoPaths.isEmpty
            ? delta.newNumbers
            : delta.newNumbers.filter { !deletedPhotoPaths.contains($0.imageURL.standardizedFileURL.path) }
        if !survivingNumbers.isEmpty {
            var numbers = liveData.numberDetections ?? []
            numbers.append(contentsOf: survivingNumbers)
            liveData.numberDetections = numbers
        }

        for (path, signature) in delta.newScannedFiles where !deletedPhotoPaths.contains(path) {
            liveData.scannedFiles[path] = signature
        }

        liveData.lastScanDate = Date()
    }
}

// MARK: - Face review queue

extension FaceRecognitionViewModel {
    /// One question about faces for the photographer, like the jersey number review queue.
    struct FaceReviewItem: Identifiable, Equatable {
        enum Kind: Equatable {
            /// A face whose place in its group is borderline (or an unmatched face that fits
            /// a named person).
            case uncertainFace(faceID: UUID, groupID: UUID, doubt: FaceMatchDoubt)
            /// A group Known People named on its own, not yet confirmed.
            case autoNamed(groupID: UUID, name: String)
            /// A group that may be a known person.
            case knownPerson(KnownPersonSuggestion)
            /// Two groups that may be the same person.
            case possibleMerge(groupID: UUID, otherGroupID: UUID, similarity: Float)
            /// A group nobody has named yet, nothing else to ask about: "who is this?"
            case unnamed(groupID: UUID)
        }

        let kind: Kind

        /// A shirt number in the photo that a team sheet ties to a player, as a hint to who the
        /// face or group may be.
        struct JerseyHint: Equatable {
            enum Source: Int, Comparable {
                /// Under the face itself (for a group, under one or more of its faces).
                case subject
                /// Elsewhere in the photo, under no detected face (a back or a hidden face).
                case photo
                /// Elsewhere in the photo, under another face.
                case otherFace

                static func < (lhs: Source, rhs: Source) -> Bool { lhs.rawValue < rhs.rawValue }
            }

            let number: Int
            let playerName: String
            let source: Source
            /// How many of the subject's faces have the number under them (0 for the photo's
            /// other numbers).
            var faceCount = 0
            /// Where the number was read, to show it: in the photo the card shows when possible.
            var imageURL: URL
            var box: CGRect
        }

        /// Shirt numbers that point to someone other than the person Yes stands for, best first:
        /// numbers under the subject's own faces, then the photo's other numbers.
        var jerseyHints: [JerseyHint] = []
        /// A shirt number that points to the same person Yes stands for.
        var jerseyAgreement: JerseyHint?

        var id: String {
            switch kind {
            case .uncertainFace(let faceID, _, _): "face:\(faceID.uuidString)"
            case .autoNamed(let groupID, _): "named:\(groupID.uuidString)"
            case .knownPerson(let suggestion): "person:\(suggestion.id)"
            case .possibleMerge(let a, let b, _): "merge:\(a.uuidString)-\(b.uuidString)"
            case .unnamed(let groupID): "unnamed:\(groupID.uuidString)"
            }
        }

        /// The group the item is about (for a merge, the group that would be merged away).
        var groupID: UUID {
            switch kind {
            case .uncertainFace(_, let groupID, _), .autoNamed(let groupID, _),
                 .possibleMerge(let groupID, _, _), .unnamed(let groupID): groupID
            case .knownPerson(let suggestion): suggestion.groupID
            }
        }

        /// The face whose crop and photo the queue shows: for a group, its best face that the
        /// sharpness filter lets through, so the crop and the photo always show the same face.
        func focusFaceID(in model: FaceRecognitionViewModel) -> UUID? {
            if case .uncertainFace(let faceID, _, _) = kind { return faceID }
            guard let group = model.group(byID: groupID) else { return nil }
            let visible = model.faces(in: group)
            // A face in one of the photos the browser's filters let through, when there is one.
            let inScope = visible.filter { model.isFaceInReviewScope($0.id) }
            return (inScope.isEmpty ? visible : inScope)
                .max { ($0.qualityScore ?? 0) < ($1.qualityScore ?? 0) }?
                .id ?? group.representativeFaceID
        }

        /// A quick other answer: someone else the face or group may be.
        struct Alternative: Equatable {
            enum Target: Equatable {
                /// Move the face into this named group.
                case group(UUID)
                /// The group is this known person instead.
                case knownPerson(KnownPersonSuggestion.Alternative)
                /// A player whose shirt number is in the photo: the same as typing their name.
                case player
                /// Someone on the folder's guest list no group is named yet: the same as typing
                /// their name.
                case guest

                /// Answering is the same as typing the name.
                var answersByName: Bool { self == .player || self == .guest }
            }

            let name: String
            let target: Target
            /// The shirt number that points to this person too.
            var jersey: JerseyHint? = nil
        }

        /// The other answers the queue offers next to Yes, best first. Players whose number is
        /// under the subject's own face come first. Then the person a face looks more like, an
        /// unmatched face's second candidate, or the runner-ups for a group. Then the players
        /// whose numbers are elsewhere in the photo.
        var alternatives: [Alternative] {
            let found = recognitionAlternatives
            guard !guestAnswers.isEmpty else { return found }
            let key = ApprovedListService.normalize
            let taken = Set(found.map { key($0.name) })
            return found + guestAnswers
                .filter { !taken.contains(key($0)) }
                .map { Alternative(name: $0, target: .guest) }
        }

        /// Guests still to find, offered after the other answers (see `unnamedGuestAnswers`).
        var guestAnswers: [String] = []

        private var recognitionAlternatives: [Alternative] {
            let lookalikes = lookalikeAlternatives
            guard !jerseyHints.isEmpty else { return lookalikes }
            let key = ApprovedListService.normalize
            let hintsByName = Dictionary(jerseyHints.map { (key($0.playerName), $0) }, uniquingKeysWith: { first, _ in first })
            let lookalikeNames = Set(lookalikes.map { key($0.name) })
            // A look-alike whose number is in the photo too keeps its place and shows the number.
            let marked = lookalikes.map { alternative in
                var alternative = alternative
                alternative.jersey = hintsByName[key(alternative.name)]
                return alternative
            }
            let players = jerseyHints.filter { !lookalikeNames.contains(key($0.playerName)) }
            func answer(_ hint: JerseyHint) -> Alternative {
                Alternative(name: hint.playerName, target: .player, jersey: hint)
            }
            return players.filter { $0.source == .subject }.map(answer)
                + marked
                + players.filter { $0.source != .subject }.map(answer)
        }

        /// The other answers face recognition and Known People found.
        private var lookalikeAlternatives: [Alternative] {
            switch kind {
            case .uncertainFace(_, _, .closerTo(let name, let groupID)):
                [Alternative(name: name, target: .group(groupID))]
            case .uncertainFace(_, _, .couldBe(let candidates)):
                candidates.dropFirst().map { Alternative(name: $0.name, target: .group($0.groupID)) }
            case .knownPerson(let suggestion):
                suggestion.alternatives.map { Alternative(name: $0.personName, target: .knownPerson($0)) }
            case .uncertainFace(_, _, .weakResemblance), .autoNamed, .possibleMerge, .unnamed:
                []
            }
        }

        /// The group the question points to: where a Yes puts the face (an unmatched face's best
        /// candidate, else the group it is in), the group a Yes merges into, or the group named.
        var targetGroupID: UUID {
            switch kind {
            case .uncertainFace(_, let groupID, let doubt):
                if case .couldBe(let candidates) = doubt, let first = candidates.first { first.groupID } else { groupID }
            case .autoNamed(let groupID, _): groupID
            case .knownPerson(let suggestion): suggestion.targetGroupID ?? suggestion.groupID
            case .possibleMerge(_, let otherGroupID, _): otherGroupID
            case .unnamed(let groupID): groupID
            }
        }

        /// Whether the question is about one face rather than a whole group.
        var isAboutOneFace: Bool {
            if case .uncertainFace = kind { true } else { false }
        }

        /// A group still to name, listed after the questions.
        var isUnnamedGroup: Bool {
            if case .unnamed = kind { true } else { false }
        }
    }

    /// One undoable queue decision: the face data as it was before.
    struct FaceReviewStep: Identifiable {
        let id = UUID()
        let summary: String
        let before: FolderFaceData
        let suggestionsBefore: [KnownPersonSuggestion]
        let mergeSuggestionsBefore: [MergeSuggestion]
        let knownPersonMatchesBefore: [UUID: (personID: UUID, confidence: Float)]
        var revisionAfter: UInt64
        /// `faceDataRevision` right after the step. Scan results change the face data without
        /// counting as a user edit, and undoing past them would drop them.
        var faceDataRevisionAfter: UInt64
        /// "Not this person" faces the step stored in Known People, which undo forgets again.
        var negativeExamples: [NegativeExampleRef] = []
    }

    /// One "not this person" face stored in Known People.
    struct NegativeExampleRef: Hashable, Sendable {
        let personID: UUID
        let exampleID: UUID
    }

    /// Everything waiting for a decision in the photos the browser's filters let through. A
    /// question about a group counts when one of the group's faces is in such a photo.
    var faceReviewItems: [FaceReviewItem] {
        let all = allFaceReviewItems
        guard reviewPhotoScope != nil else { return all }
        return all.filter(isInReviewScope)
    }

    /// The face queue as the sidebar lists it: the questions, then the groups still to name.
    var faceReviewQueue: [FaceReviewItem] {
        faceReviewItems + unnamedReviewItems
    }

    /// Groups still to name in the photos the browser's filters let through.
    var unnamedReviewItems: [FaceReviewItem] {
        let all = allUnnamedReviewItems
        guard reviewPhotoScope != nil else { return all }
        return all.filter(isInReviewScope)
    }

    /// Every unnamed group the sharpness filter shows, whatever the browser's filters, that no
    /// question already covers: groups with the most faces first, then single faces, sharpest
    /// first. Naming them one by one is quicker than finding each in the grid.
    var allUnnamedReviewItems: [FaceReviewItem] {
        guard let data = faceData, activeLens.isPeopleLens else { return [] }
        // Groups a question already asks about (cheaper than building the questions again): a
        // possible known person, an unmatched face that may be someone, a possible merge.
        var covered = Set(knownPersonSuggestions.map(\.groupID))
        for (faceID, doubt) in matchDoubts {
            if case .couldBe = doubt, let groupID = faceLookup[faceID]?.groupID { covered.insert(groupID) }
        }
        if activeLens == .face {
            for suggestion in mergeSuggestions {
                covered.insert(suggestion.group1ID)
                covered.insert(suggestion.group2ID)
            }
        }
        let candidates: [(group: FaceGroup, faces: Int, quality: Float)] = data.groups.compactMap { group in
            guard !group.isExcludedFromPersonShown, !covered.contains(group.id),
                  group.name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true else { return nil }
            let visible = group.faceIDs.compactMap { faceLookup[$0] }.filter(isVisibleByQuality)
            guard !visible.isEmpty else { return nil }
            return (group, visible.count, visible.map { $0.qualityScore ?? 0 }.max() ?? 0)
        }
        let items = candidates
            .sorted { lhs, rhs in
                if lhs.faces != rhs.faces { return lhs.faces > rhs.faces }
                if lhs.quality != rhs.quality { return lhs.quality > rhs.quality }
                return lhs.group.id.uuidString < rhs.group.id.uuidString
            }
            .map { FaceReviewItem(kind: .unnamed(groupID: $0.group.id)) }
        return attachingJerseyHints(to: attachingGuestAnswers(to: items))
    }

    /// Most guests offered as one-click answers on a group still to name.
    nonisolated static let maxGuestAnswers = 3

    /// The folder's guests no face group is named after yet, offered as answers on the queue's
    /// questions while only a few are left (see `guestAnswers(guests:groupNames:)`).
    func unnamedGuestAnswers() -> [String] {
        guard let guests = folderEvent?.guests, !guests.isEmpty else { return [] }
        let groupNames = sortedGroups.compactMap { group -> String? in
            guard let name = group.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
            return name
        }
        return Self.guestAnswers(guests: guests.map(\.name), groupNames: groupNames,
                                 differentPeople: folderPreferences.differentPeopleSpellingSet)
    }

    /// Guests still to find: not the name of a group, nor one letter off one ("Erika Norwich"
    /// for the guest "Erica Norwich" is most likely that guest, and answering with the list's
    /// spelling would split them into two groups) unless the photographer said they are
    /// different people. Only while at most `maxGuestAnswers` are left:
    /// a longer list would be a guess, so it stays in the name field, which lists the guests first.
    static func guestAnswers(guests: [String], groupNames: [String], differentPeople: Set<String> = []) -> [String] {
        let key = ApprovedListService.normalize
        let named = Set(groupNames.map(key))
        var seen = Set<String>()
        let unnamed = guests.filter { name in
            let normalized = key(name)
            return !normalized.isEmpty && !named.contains(normalized) && seen.insert(normalized).inserted
        }
        // Near spellings are only worth checking for a short list.
        guard unnamed.count <= 4 * maxGuestAnswers else { return [] }
        let remaining = unnamed.filter { guest in
            !groupNames.contains { name in
                EventGuestNameMatching.isPossibleDuplicate(name, guest)
                    && !differentPeople.contains(GuestSpellingMismatch.pairKey(groupName: name, guestName: guest))
            }
        }
        return remaining.count <= maxGuestAnswers ? remaining : []
    }

    /// Adds the guests still to find as answers to every question a typed name can answer
    /// (as shirt numbers are), apart from merges, which are about two groups rather than a name.
    private func attachingGuestAnswers(to items: [FaceReviewItem]) -> [FaceReviewItem] {
        guard !items.isEmpty else { return items }
        let guests = unnamedGuestAnswers()
        guard !guests.isEmpty else { return items }
        let key = ApprovedListService.normalize
        return items.map { item in
            if case .possibleMerge = item.kind { return item }
            guard faceReviewNaming(for: item) != nil else { return item }
            var item = item
            let answer = faceReviewAnswerName(for: item).map(key)
            item.guestAnswers = guests.filter { key($0) != answer }
            return item
        }
    }

    /// Everything waiting for a decision, whatever the browser's filters, most consequential
    /// first: automatic names, then Known People suggestions, then single faces, then possible
    /// merges.
    var allFaceReviewItems: [FaceReviewItem] {
        guard let data = faceData, activeLens.isPeopleLens else { return [] }
        let groupOrder = Dictionary(sortedGroups.enumerated().map { ($1.id, $0) },
                                    uniquingKeysWith: { first, _ in first })
        func order(_ groupID: UUID) -> Int { groupOrder[groupID] ?? Int.max }

        // Only groups the sharpness filter shows: a group whose faces are all hidden has nothing
        // to show in the queue either.
        func isShown(_ group: FaceGroup) -> Bool {
            !group.isExcludedFromPersonShown
                && group.faceIDs.contains { faceLookup[$0].map(isVisibleByQuality) ?? false }
        }

        var items: [FaceReviewItem] = []
        for group in data.groups where group.isAutoNamedFromKnownPeople && isShown(group) {
            guard let name = group.name else { continue }
            items.append(FaceReviewItem(kind: .autoNamed(groupID: group.id, name: name)))
        }
        items.sort { order($0.groupID) < order($1.groupID) }

        items += knownPersonSuggestions
            .filter { groupLookup[$0.groupID].map(isShown) ?? false }
            .map { FaceReviewItem(kind: .knownPerson($0)) }

        let faceItems: [(item: FaceReviewItem, rank: (Int, Int, Float))] = matchDoubts.compactMap { faceID, doubt in
            guard let face = faceLookup[faceID], isVisibleByQuality(face), let groupID = face.groupID,
                  let group = groupLookup[groupID], !group.isExcludedFromPersonShown else { return nil }
            let kindRank: Int = switch doubt {
            case .closerTo: 0
            case .couldBe: 1
            case .weakResemblance: 2
            }
            return (FaceReviewItem(kind: .uncertainFace(faceID: faceID, groupID: groupID, doubt: doubt)),
                    (kindRank, order(groupID), -(face.qualityScore ?? 0)))
        }
        items += faceItems.sorted { $0.rank < $1.rank }.map(\.item)

        if activeLens == .face {
            for suggestion in mergeSuggestions {
                guard let a = groupLookup[suggestion.group1ID], let b = groupLookup[suggestion.group2ID],
                      isShown(a), isShown(b) else { continue }
                // A named group is the one the other would merge into.
                let (target, source) = (a.name == nil && b.name != nil) ? (b, a) : (a, b)
                items.append(FaceReviewItem(kind: .possibleMerge(
                    groupID: source.id, otherGroupID: target.id, similarity: suggestion.similarity
                )))
            }
        }
        return attachingJerseyHints(to: attachingGuestAnswers(to: items))
    }

    // MARK: Jersey hints

    /// The jersey numbers of a folder that a team sheet ties to a player, by the face they are
    /// under and by photo.
    struct JerseyClaimIndex {
        struct Claim {
            let number: Int
            /// Usually one player. A number both teams wear, with no side known, names both.
            let names: [String]
            let faceID: UUID?
            let imageURL: URL
            let box: CGRect
        }

        private(set) var byFace: [UUID: [Claim]] = [:]
        private(set) var byPhoto: [String: [Claim]] = [:]

        var isEmpty: Bool { byPhoto.isEmpty }

        /// `names` gives the players a number stands for, from its side and the name it was
        /// resolved to, if any. Numbers the photographer rejected are left out.
        init(faces: [DetectedFace], numbers: [NumberDetection],
             names: (_ number: Int, _ side: TeamSide?, _ resolvedName: String?) -> [String]) {
            var facesWithClaims = Set<UUID>()
            for detection in numbers {
                if let faceID = detection.associatedFaceID { facesWithClaims.insert(faceID) }
                guard detection.effectiveClaimState != .rejected else { continue }
                add(Claim(number: detection.number,
                          names: names(detection.number, detection.teamSide, detection.resolvedPlayerName),
                          faceID: detection.associatedFaceID, imageURL: detection.imageURL,
                          box: detection.boundingBox))
            }
            // Numbers read under a face that sports resolution hasn't turned into claims yet.
            for face in faces {
                guard let number = face.jerseyNumber, !facesWithClaims.contains(face.id) else { continue }
                add(Claim(number: number, names: names(number, face.teamSide, nil), faceID: face.id,
                          imageURL: face.imageURL, box: face.jerseyNumberBox ?? face.faceRect))
            }
        }

        private mutating func add(_ claim: Claim) {
            guard !claim.names.isEmpty else { return }
            if let faceID = claim.faceID { byFace[faceID, default: []].append(claim) }
            byPhoto[claim.imageURL.standardizedFileURL.path, default: []].append(claim)
        }
    }

    /// The players the shirt numbers point to for a face or a group, best first, each once.
    /// Numbers under the subject's own faces come first, the most often read first. Then the
    /// other numbers in the photo the card shows, left to right: those under no face before
    /// those under another face. `excludingPhotoNames` (normalized) are people already on
    /// another face in that photo, so the photo's numbers don't offer them.
    static func jerseyHints(subjectFaceIDs: [UUID], focusPhotoKey: String?, index: JerseyClaimIndex,
                            excludingPhotoNames excluded: Set<String> = [],
                            limit: Int = 4) -> [FaceReviewItem.JerseyHint] {
        typealias Hint = FaceReviewItem.JerseyHint
        let key = ApprovedListService.normalize
        func isInFocusPhoto(_ url: URL) -> Bool { url.standardizedFileURL.path == focusPhotoKey }

        var subjectHints: [Hint] = []
        var subjectIndexByName: [String: Int] = [:]
        for faceID in subjectFaceIDs {
            var countedForFace = Set<String>()
            for claim in index.byFace[faceID] ?? [] {
                for name in claim.names {
                    let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    let nameKey = key(name)
                    guard !name.isEmpty, countedForFace.insert(nameKey).inserted else { continue }
                    if let i = subjectIndexByName[nameKey] {
                        subjectHints[i].faceCount += 1
                        if !isInFocusPhoto(subjectHints[i].imageURL), isInFocusPhoto(claim.imageURL) {
                            subjectHints[i].imageURL = claim.imageURL
                            subjectHints[i].box = claim.box
                        }
                    } else {
                        subjectIndexByName[nameKey] = subjectHints.count
                        subjectHints.append(Hint(number: claim.number, playerName: name, source: .subject,
                                                 faceCount: 1, imageURL: claim.imageURL, box: claim.box))
                    }
                }
            }
        }
        // Most faces first; the stable sort keeps the subject's own order (focus face first).
        let rankedSubject = subjectHints.enumerated()
            .sorted { ($1.element.faceCount, $0.offset) < ($0.element.faceCount, $1.offset) }
            .map(\.element)

        var photoHints: [Hint] = []
        if let focusPhotoKey {
            let subject = Set(subjectFaceIDs)
            var offered = Set(subjectIndexByName.keys)
            let claims = (index.byPhoto[focusPhotoKey] ?? [])
                .filter { claim in claim.faceID.map { !subject.contains($0) } ?? true }
                .sorted { ($0.faceID == nil ? 0 : 1, $0.box.minX) < ($1.faceID == nil ? 0 : 1, $1.box.minX) }
            for claim in claims {
                for name in claim.names {
                    let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    let nameKey = key(name)
                    guard !name.isEmpty, !excluded.contains(nameKey), offered.insert(nameKey).inserted else { continue }
                    photoHints.append(Hint(number: claim.number, playerName: name,
                                           source: claim.faceID == nil ? .photo : .otherFace,
                                           imageURL: claim.imageURL, box: claim.box))
                }
            }
        }
        return Array((rankedSubject + photoHints).prefix(limit))
    }

    /// The name a Yes stands for: the suggested person, or the group a face stays in.
    func faceReviewAnswerName(for item: FaceReviewItem) -> String? {
        switch item.kind {
        case .autoNamed(_, let name): name
        case .knownPerson(let suggestion): suggestion.personName
        case .uncertainFace(_, _, .couldBe(let candidates)): candidates.first?.name
        case .uncertainFace(_, let groupID, _): groupName(groupID)
        case .possibleMerge, .unnamed: nil
        }
    }

    /// Adds to each question the shirt numbers in its photo that name someone: the faces'
    /// own numbers and the photo's other numbers become answers, and a number that names the
    /// person Yes stands for is noted as agreeing. Merges are about two groups, not a name, so
    /// they get none.
    private func attachingJerseyHints(to items: [FaceReviewItem]) -> [FaceReviewItem] {
        guard !items.isEmpty, let index = jerseyClaimIndex() else { return items }
        let key = ApprovedListService.normalize
        return items.map { item in
            guard faceReviewNaming(for: item) != nil,
                  let focusID = item.focusFaceID(in: self), let focus = faceLookup[focusID] else { return item }
            var subject: [UUID]
            switch item.kind {
            case .uncertainFace(let faceID, _, _):
                subject = [faceID]
            case .autoNamed, .knownPerson, .unnamed:
                // The face the card shows first, so its number is the one shown.
                subject = groupLookup[item.groupID].map { faces(in: $0).map(\.id) } ?? []
                subject.removeAll { $0 == focusID }
                subject.insert(focusID, at: 0)
            case .possibleMerge:
                return item
            }
            let subjectSet = Set(subject)
            // One person per photo: whoever is already named on another face in the photo is
            // someone else.
            let namedInPhoto = Set(facesForImage(focus.imageURL).compactMap { other -> String? in
                guard !subjectSet.contains(other.id), let groupID = other.groupID, groupID != item.groupID,
                      let group = groupLookup[groupID], !group.isExcludedFromPersonShown else { return nil }
                return groupName(groupID).map(key)
            })
            let hints = Self.jerseyHints(subjectFaceIDs: subject, focusPhotoKey: focus.photoKey,
                                         index: index, excludingPhotoNames: namedInPhoto)
            guard !hints.isEmpty else { return item }
            var item = item
            let answer = faceReviewAnswerName(for: item).map(key)
            item.jerseyAgreement = answer.flatMap { answer in hints.first { key($0.playerName) == answer } }
            item.jerseyHints = hints.filter { key($0.playerName) != answer }
            return item
        }
    }

    /// The folder's jersey numbers by face and photo, built once per edit and team change rather
    /// than once per question. Nil when the folder has no numbers that name anyone.
    private func jerseyClaimIndex() -> JerseyClaimIndex? {
        guard let data = faceData else { return nil }
        // Names can come from the team sheets, so the queue follows changes to them.
        _ = matchRoster
        if let cache = jerseyClaimIndexCache, cache.faceRevision == faceDataRevision,
           cache.rosterRevision == matchRosterRevision {
            return cache.index
        }
        let index = folderHasJerseyData
            ? JerseyClaimIndex(faces: data.faces, numbers: data.numberDetections ?? [], names: jerseyPlayerNames)
            : JerseyClaimIndex(faces: [], numbers: [], names: { _, _, _ in [] })
        jerseyClaimIndexCache = (faceDataRevision, matchRosterRevision, index)
        return index.isEmpty ? nil : index
    }

    /// The players a shirt number stands for: the name it was resolved to, or else whoever wears
    /// it on the team sheets (on its side, when the side is known). A number both teams wear
    /// names both players.
    private func jerseyPlayerNames(number: Int, side: TeamSide?, resolvedName: String?) -> [String] {
        if let name = resolvedName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return [name]
        }
        return rosterMatches(forNumber: number)
            .filter { side == nil || $0.side == nil || $0.side == side }
            .map(\.playerName)
    }

    /// "Yes" to an item: the face stays, the name is right, the groups are one person.
    func acceptFaceReviewItem(_ item: FaceReviewItem) {
        switch item.kind {
        case .uncertainFace(let faceID, _, let doubt):
            if case .couldBe(let candidates) = doubt, let first = candidates.first {
                recordingFaceReviewStep(String(localized: "Moved face to \(first.name)")) {
                    moveFaces([faceID], toGroup: first.groupID)
                }
            } else {
                recordingFaceReviewStep(String(localized: "Kept face in its group")) { confirmMatches([faceID]) }
            }
        case .autoNamed(let groupID, let name):
            recordingFaceReviewStep(String(localized: "Confirmed \(name)")) { confirmAutoName(groupID) }
        case .knownPerson(let suggestion):
            recordingFaceReviewStep(String(localized: "Confirmed \(suggestion.personName)")) {
                acceptKnownPersonSuggestion(suggestion)
            }
        case .possibleMerge(let groupID, let otherGroupID, _):
            recordingFaceReviewStep(String(localized: "Merged groups")) {
                mergeGroups(sourceID: groupID, into: otherGroupID)
                mergeSuggestions.removeAll {
                    Set([$0.group1ID, $0.group2ID]) == Set([groupID, otherGroupID])
                }
            }
        case .unnamed:
            // Nothing to say yes to: the answer is a name.
            break
        }
    }

    /// "No" to an item: the face leaves the group, the name goes, the groups stay apart — and
    /// the same question is not asked again.
    func rejectFaceReviewItem(_ item: FaceReviewItem) {
        switch item.kind {
        case .uncertainFace(let faceID, let groupID, let doubt):
            if case .couldBe(let candidates) = doubt {
                recordingFaceReviewStep(String(localized: "Left face unmatched")) {
                    rejectCandidates(candidates.map(\.groupID), forFace: faceID)
                }
            } else {
                recordingFaceReviewStep(String(localized: "Moved face to Unmatched")) { rejectFaces([faceID], fromGroup: groupID) }
            }
        case .autoNamed(let groupID, let name):
            recordingFaceReviewStep(String(localized: "Removed \(name)")) { rejectAutoName(groupID) }
        case .knownPerson(let suggestion):
            recordingFaceReviewStep(String(localized: "Not \(suggestion.personName)", comment: "Undo step: the face is not this person")) { dismissKnownPersonSuggestion(suggestion) }
        case .possibleMerge(let groupID, let otherGroupID, _):
            recordingFaceReviewStep(String(localized: "Kept groups apart")) { markNotSamePerson(groupID, otherGroupID) }
        case .unnamed(let groupID):
            // Not someone to name, such as a referee or a passer-by.
            recordingFaceReviewStep(String(localized: "Left out of Person Shown")) {
                setExcludedFromPersonShown(true, forGroup: groupID)
            }
        }
    }

    /// One of the item's other answers: the face moves to that person, or the group is that
    /// known person instead (named, or merged into the group that already has them). A player
    /// from a shirt number answers as if their name were typed.
    func chooseFaceReviewAlternative(_ alternative: FaceReviewItem.Alternative, for item: FaceReviewItem) {
        switch (item.kind, alternative.target) {
        case (_, .player), (_, .guest):
            nameFaceReviewItem(item, name: alternative.name)
        case (.uncertainFace(let faceID, _, _), .group(let groupID)):
            recordingFaceReviewStep(String(localized: "Moved face to \(alternative.name)")) { moveFaces([faceID], toGroup: groupID) }
        case (.knownPerson(let suggestion), .knownPerson(let other)):
            recordingFaceReviewStep(String(localized: "Confirmed \(other.personName)")) {
                knownPersonSuggestions.removeAll { $0.id == suggestion.id }
                acceptKnownPersonSuggestion(suggestion.suggestion(for: other))
            }
        default:
            break
        }
    }

    /// "Someone else" for a face: it gets a group of its own, to be named later, and is not
    /// offered to the people it was compared with again.
    func newPersonForFaceReviewItem(_ item: FaceReviewItem) {
        guard case .uncertainFace(let faceID, _, let doubt) = item.kind else { return }
        let ruledOut: [UUID] = switch doubt {
        case .couldBe(let candidates): candidates.map(\.groupID)
        case .closerTo(_, let groupID): [groupID]
        case .weakResemblance: []
        }
        recordingFaceReviewStep(String(localized: "Made a new group for the face")) {
            if !ruledOut.isEmpty { rejectCandidates(ruledOut, forFace: faceID) }
            // Taking the face out of a shared group also rules that group out.
            createNewGroup(withFaces: [faceID])
        }
    }

    /// Drag payload of a review card's picture: the face or group it asks about, resolved
    /// against the live queue when it lands (`dropFaceReviewItem`).
    static func faceReviewDragPayload(for item: FaceReviewItem) -> String { "review:\(item.id)" }

    static func faceReviewItemID(fromDragPayload payload: String) -> String? {
        guard payload.hasPrefix("review:") else { return nil }
        let id = String(payload.dropFirst("review:".count))
        return id.isEmpty ? nil : id
    }

    /// The queue item with this id, whatever the browser's filters (a drop can come from a card
    /// the filters have since hidden).
    private func faceReviewQueueItem(id: String) -> FaceReviewItem? {
        allFaceReviewItems.first { $0.id == id } ?? allUnnamedReviewItems.first { $0.id == id }
    }

    /// A review card's picture dropped onto a group: the answer is "this is that group's
    /// person", in one undoable queue step. A face moves into the group (kept, if it is already
    /// there; Unmatched counts as No); a group merges into it. Returns false when the drop
    /// means nothing, so the drag can bounce back.
    @discardableResult
    func dropFaceReviewItem(id: String, onGroup targetGroupID: UUID) -> Bool {
        guard let item = faceReviewQueueItem(id: id) else { return false }
        return dropFaceReviewItem(item, onGroup: targetGroupID)
    }

    @discardableResult
    func dropFaceReviewItem(_ item: FaceReviewItem, onGroup targetGroupID: UUID) -> Bool {
        // Unmatched is a synthetic card over the single faces, not a stored group.
        let isUnmatchedTarget = targetGroupID == Self.unmatchedGroupID
        guard isUnmatchedTarget || groupLookup[targetGroupID] != nil else { return false }
        let trimmedName = groupLookup[targetGroupID]?.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let targetName: String? = trimmedName.isEmpty ? nil : trimmedName

        switch item.kind {
        case .uncertainFace(let faceID, let groupID, _):
            if isUnmatchedTarget {
                rejectFaceReviewItem(item)
            } else if groupID == targetGroupID {
                recordingFaceReviewStep(String(localized: "Kept face in its group")) { confirmMatches([faceID]) }
            } else {
                let summary = targetName.map { String(localized: "Moved face to \($0)") }
                    ?? String(localized: "Moved face to another group")
                recordingFaceReviewStep(summary) { moveFaces([faceID], toGroup: targetGroupID) }
            }
            return true
        case .autoNamed, .knownPerson, .possibleMerge, .unnamed:
            let sourceID = item.groupID
            // A whole group can't be "unmatched", and onto itself is no answer.
            guard !isUnmatchedTarget, sourceID != targetGroupID else { return false }
            let summary = targetName.map { String(localized: "Merged into \($0)") } ?? String(localized: "Merged groups")
            recordingFaceReviewStep(summary) {
                mergeGroups(sourceID: sourceID, into: targetGroupID)
                // Questions about the merged-away group are answered.
                knownPersonSuggestions.removeAll { $0.groupID == sourceID }
                mergeSuggestions.removeAll { $0.group1ID == sourceID || $0.group2ID == sourceID }
            }
            return true
        }
    }

    /// A review card's face dropped on empty space in the group overview: someone else, in a
    /// group of their own (the card's "New person" answer). Groups have nowhere to go there.
    @discardableResult
    func dropFaceReviewItemOnEmptySpace(id: String) -> Bool {
        guard let item = faceReviewQueueItem(id: id) else { return false }
        return dropFaceReviewItemOnEmptySpace(item)
    }

    @discardableResult
    func dropFaceReviewItemOnEmptySpace(_ item: FaceReviewItem) -> Bool {
        guard case .uncertainFace = item.kind else { return false }
        newPersonForFaceReviewItem(item)
        return true
    }

    /// Whether a review card's drag carries a single face (which empty space can take).
    func faceReviewDragIsFace(_ payload: String) -> Bool {
        guard let id = Self.faceReviewItemID(fromDragPayload: payload) else { return false }
        return id.hasPrefix("face:")
    }

    /// What the queue's Name… answer means for an item: "this is <name>".
    enum FaceReviewNaming: Equatable {
        /// The face stays in its unnamed group, and the group gets the name.
        case nameGroup
        /// The two unnamed groups are one person with this name.
        case mergeAndName
        /// The face is this person: it joins the group with the name, or gets one of its own.
        case nameFace
        /// The group is someone other than the name Known People gave or suggested, or the
        /// named group it may belong with.
        case otherName
    }

    /// Whether an item can be answered with a typed name, and what that does.
    func faceReviewNaming(for item: FaceReviewItem) -> FaceReviewNaming? {
        switch item.kind {
        case .uncertainFace(_, let groupID, .weakResemblance):
            isUnnamedGroup(groupID) ? .nameGroup : .nameFace
        case .uncertainFace:
            .nameFace
        case .autoNamed, .knownPerson:
            .otherName
        case .possibleMerge(let groupID, let otherGroupID, _):
            switch (isUnnamedGroup(groupID), isUnnamedGroup(otherGroupID)) {
            case (true, true): .mergeAndName
            case (true, false): .otherName
            case (false, _): nil
            }
        case .unnamed(let groupID):
            isUnnamedGroup(groupID) ? .nameGroup : nil
        }
    }

    private func isUnnamedGroup(_ groupID: UUID) -> Bool {
        groupLookup[groupID]?.name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true
    }

    /// A group in this folder that already has the name.
    func groupNamed(_ name: String) -> FaceGroup? {
        let key = ApprovedListService.normalize(name)
        return faceData?.groups.first { group in
            guard let groupName = group.name?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !groupName.isEmpty else { return false }
            return ApprovedListService.normalize(groupName) == key
        }
    }

    /// Answers an item with a name, in one undoable step. A name another group already has
    /// means that person: the face moves there, or the group merges into it. The name the item
    /// asked about counts as Yes.
    func nameFaceReviewItem(_ item: FaceReviewItem, name rawName: String) {
        let name = rawName.replacingOccurrences(of: "\n", with: "").replacingOccurrences(of: "\r", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let naming = faceReviewNaming(for: item) else { return }
        let key = ApprovedListService.normalize(name)
        func isNamed(_ other: String) -> Bool { ApprovedListService.normalize(other) == key }
        let existing = groupNamed(name)

        switch item.kind {
        case .uncertainFace(let faceID, let groupID, let doubt):
            if let existing, existing.id == groupID {
                recordingFaceReviewStep(String(localized: "Kept face in \(name)")) { confirmMatches([faceID]) }
            } else if let existing, naming == .nameGroup {
                // The card offered to name this face's group: the whole group joins the person.
                recordingFaceReviewStep(String(localized: "Merged into \(name)")) {
                    confirmMatches([faceID])
                    nameOrMerge(groupID, name: name, into: existing)
                }
            } else if let existing {
                recordingFaceReviewStep(String(localized: "Moved face to \(name)")) { moveFaces([faceID], toGroup: existing.id) }
            } else if naming == .nameGroup {
                recordingFaceReviewStep(String(localized: "Named \(name)")) {
                    confirmMatches([faceID])
                    nameGroup(groupID, name: name)
                }
            } else {
                let ruledOut: [UUID] = switch doubt {
                case .couldBe(let candidates): candidates.map(\.groupID)
                case .closerTo(_, let other): [other]
                case .weakResemblance: []
                }
                recordingFaceReviewStep(String(localized: "Named \(name)")) {
                    if !ruledOut.isEmpty { rejectCandidates(ruledOut, forFace: faceID) }
                    createNewGroup(withFaces: [faceID])
                    if let newGroupID = faceData?.faces.first(where: { $0.id == faceID })?.groupID {
                        nameGroup(newGroupID, name: name)
                    }
                }
            }

        case .autoNamed(let groupID, let autoName):
            if isNamed(autoName) { return acceptFaceReviewItem(item) }
            recordingFaceReviewStep(String(localized: "Named \(name)")) {
                rejectAutoName(groupID)
                nameOrMerge(groupID, name: name, into: existing)
            }

        case .knownPerson(let suggestion):
            if isNamed(suggestion.personName) { return acceptFaceReviewItem(item) }
            // A player from a shirt number is answered by the name itself, below.
            if let alternative = item.alternatives.first(where: { isNamed($0.name) && !$0.target.answersByName }) {
                return chooseFaceReviewAlternative(alternative, for: item)
            }
            recordingFaceReviewStep(String(localized: "Named \(name)")) {
                dismissKnownPersonSuggestion(suggestion)
                nameOrMerge(suggestion.groupID, name: name, into: existing)
            }

        case .possibleMerge(let groupID, let otherGroupID, _):
            if naming == .mergeAndName {
                recordingFaceReviewStep(String(localized: "Merged groups as \(name)")) {
                    mergeGroups(sourceID: groupID, into: otherGroupID)
                    mergeSuggestions.removeAll { Set([$0.group1ID, $0.group2ID]) == Set([groupID, otherGroupID]) }
                    nameOrMerge(otherGroupID, name: name, into: existing)
                }
            } else if let otherName = groupLookup[otherGroupID]?.name, isNamed(otherName) {
                acceptFaceReviewItem(item)
            } else {
                recordingFaceReviewStep(String(localized: "Named \(name)")) {
                    markNotSamePerson(groupID, otherGroupID)
                    nameOrMerge(groupID, name: name, into: existing)
                }
            }

        case .unnamed(let groupID):
            let summary = existing.map { $0.id != groupID } == true
                ? String(localized: "Merged into \(name)") : String(localized: "Named \(name)")
            recordingFaceReviewStep(summary) { nameOrMerge(groupID, name: name, into: existing) }
        }
    }

    /// Names the group, or merges it into the group that already has the name.
    private func nameOrMerge(_ groupID: UUID, name: String, into existing: FaceGroup?) {
        if let existing, existing.id != groupID {
            mergeGroups(sourceID: groupID, into: existing.id)
        } else {
            nameGroup(groupID, name: name)
        }
    }

    /// The user says these groups show different people.
    func markNotSamePerson(_ groupID: UUID, _ otherGroupID: UUID) {
        guard var data = faceData else { return }
        let groupIdx = groupIndexMap(from: data)
        guard let a = groupIdx[groupID], let b = groupIdx[otherGroupID], a != b else { return }
        func add(_ id: UUID, to index: Int) {
            var ids = data.groups[index].notSamePersonAsGroupIDs ?? []
            if !ids.contains(id) { ids.append(id) }
            data.groups[index].notSamePersonAsGroupIDs = ids
        }
        add(otherGroupID, to: a)
        add(groupID, to: b)
        mergeSuggestions.removeAll { Set([$0.group1ID, $0.group2ID]) == Set([groupID, otherGroupID]) }
        commitFaceEdit(data)
    }

    // MARK: Review scope

    /// Follows the browser's filters: `urls` are the photos it shows, or nil when it shows them
    /// all.
    func setReviewPhotoScope(_ urls: [URL]?) {
        let scope = urls.map { Set($0.map { $0.standardizedFileURL.path }) }
        guard scope != reviewPhotoScope else { return }
        reviewPhotoScope = scope
        reviewScopeVersion &+= 1
    }

    /// Whether the face is in a photo the browser's filters let through (always, without filters).
    func isFaceInReviewScope(_ faceID: UUID) -> Bool {
        faceIDsInReviewScope()?.contains(faceID) ?? true
    }

    private func isInReviewScope(_ item: FaceReviewItem) -> Bool {
        guard let inScope = faceIDsInReviewScope() else { return true }
        if case .uncertainFace(let faceID, _, _) = item.kind { return inScope.contains(faceID) }
        guard let group = groupLookup[item.groupID] else { return false }
        return group.faceIDs.contains { id in
            inScope.contains(id) && (faceLookup[id].map(isVisibleByQuality) ?? false)
        }
    }

    /// The faces in photos the browser's filters let through, worked out once per edit and
    /// filter change rather than once per question.
    private func faceIDsInReviewScope() -> Set<UUID>? {
        guard let reviewPhotoScope else { return nil }
        if let cache = reviewScopeFaceCache, cache.faceRevision == faceDataRevision,
           cache.scopeVersion == reviewScopeVersion {
            return cache.faceIDs
        }
        let ids = Set((faceData?.faces ?? []).lazy.filter { reviewPhotoScope.contains($0.photoKey) }.map(\.id))
        reviewScopeFaceCache = (faceDataRevision, reviewScopeVersion, ids)
        return ids
    }

    /// An unmatched face is none of these people.
    private func rejectCandidates(_ groupIDs: [UUID], forFace faceID: UUID) {
        guard var data = faceData, let index = faceIndexMap(from: data)[faceID] else { return }
        for groupID in groupIDs {
            data.faces[index].noteRejected(groupID)
            if let personID = knownPersonID(forGroup: groupID) {
                recordNegativeExamples(faceIDs: [faceID], personID: personID)
            }
        }
        commitFaceEdit(data)
    }

    // MARK: Undo

    /// The latest queue decision that ⌘Z may still undo: only while it is the latest edit.
    var lastFaceReviewStep: FaceReviewStep? {
        guard let last = faceReviewSteps.last, last.revisionAfter == userEditRevision,
              last.faceDataRevisionAfter == faceDataRevision,
              !isScanning(folderURL: last.before.folderURL),
              faceData?.folderURL.standardizedFileURL == last.before.folderURL.standardizedFileURL
        else { return nil }
        return last
    }

    func undoLastFaceReviewStep() {
        guard let step = lastFaceReviewStep else { return }
        faceReviewSteps.removeLast()
        guard commitFaceEdit(step.before) else { return }
        forgetNegativeExamples(step.negativeExamples)
        knownPersonSuggestions = step.suggestionsBefore
        mergeSuggestions = step.mergeSuggestionsBefore
        knownPersonMatchByGroup = step.knownPersonMatchesBefore
    }

    private func recordingFaceReviewStep(_ summary: String, _ edits: () -> Void) {
        guard let before = faceData else { return edits() }
        let suggestions = knownPersonSuggestions
        let merges = mergeSuggestions
        let matches = knownPersonMatchByGroup
        let revisionBefore = userEditRevision
        negativeExamplesRecordedInStep = []
        edits()
        let negatives = negativeExamplesRecordedInStep
        negativeExamplesRecordedInStep = []
        guard userEditRevision != revisionBefore else {
            // The edit was refused (for example while an automation scan holds the folder):
            // nothing changed and there is no step to undo, so the "not this person" faces
            // stored for it would linger with no ⌘Z. Drop them too.
            forgetNegativeExamples(negatives)
            return
        }
        faceReviewSteps.append(FaceReviewStep(
            summary: summary, before: before, suggestionsBefore: suggestions,
            mergeSuggestionsBefore: merges, knownPersonMatchesBefore: matches,
            revisionAfter: userEditRevision, faceDataRevisionAfter: faceDataRevision,
            negativeExamples: negatives
        ))
        if faceReviewSteps.count > 50 { faceReviewSteps.removeFirst() }
    }
}
