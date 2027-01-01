import Foundation
import CoreGraphics

/// Shared contract for the complete, immediate image inventory used by folder face scanning.
/// Admission schedules work; only its completion describes filesystem and detection outcomes.
nonisolated struct FaceFolderScanRequest: Sendable, Equatable {
    let imageURLs: [URL]
    let folderURL: URL
    let forceFullScan: Bool
    let includeJerseyNumbers: Bool

    init(imageURLs: [URL], folderURL: URL, forceFullScan: Bool = false, includeJerseyNumbers: Bool = false) {
        self.imageURLs = imageURLs
        self.folderURL = folderURL.standardizedFileURL
        self.forceFullScan = forceFullScan || includeJerseyNumbers
        self.includeJerseyNumbers = includeJerseyNumbers
    }
}

nonisolated enum FaceFolderScanRefusal: Sendable, Equatable {
    case scanAlreadyRunning
    case modelUnavailable(FaceRecognitionModelAvailability)
    case renameInProgress
    case invalidInventory(String)
    case reservationFailed(String)
    case resetFailed(String)

    var message: String {
        switch self {
        case .scanAlreadyRunning: String(localized: "A face scan is already running.")
        case .modelUnavailable(let availability): availability.detail
        case .renameInProgress: String(localized: "Face scanning is paused while files in this folder are being renamed.")
        case .invalidInventory(let detail):
            switch detail {
            case "an image is not downloaded locally":
                String(localized: "Some photos in this folder are still in iCloud. Download them in Finder, then scan again.")
            case "the folder must be local":
                String(localized: "Face scanning works on folders on this Mac or a connected drive.")
            case "symbolic-link images require a separate scan scope":
                String(localized: "Linked photos (aliases) can't be scanned here. Scan the folder they are stored in.")
            case "an item is not a supported immediate folder image", "duplicate image URLs",
                 "the image list differs from the folder contents; refresh and retry":
                String(localized: "Couldn't list every photo in this folder. Reload the folder and try again.")
            default:
                // A folder-listing failure; its detail is Foundation's own explanation.
                String(localized: "Couldn't list the photos in this folder. \(detail)")
            }
        case .reservationFailed(let detail): detail
        case .resetFailed(let detail): detail
        }
    }
}

nonisolated enum FaceFolderScanAdmission: Sendable, Equatable {
    case scheduled(FaceFolderScanRequest)
    case refused(FaceFolderScanRefusal)
}

/// Retains the exact scheduled task even after the scanner clears its active slot.
/// A later scan or refusal cannot replace this submission's completion evidence.
nonisolated struct FaceFolderScanSubmission: Sendable {
    let admission: FaceFolderScanAdmission
    fileprivate let task: Task<FaceScanCompletion, Never>?

    init(admission: FaceFolderScanAdmission, task: Task<FaceScanCompletion, Never>?) {
        self.admission = admission
        self.task = task
    }

    func completion() async -> FaceScanCompletion? { await task?.value }

    /// Cancels only this retained submission, even after the scanner has moved to
    /// another task. Completion must still be drained to retain persistence evidence.
    func cancel() { task?.cancel() }
}

/// Detection outcome and durable save evidence are separate: even a completed worker can fail
/// persistence. Counts refer to incremental work, while unsignedFileCount covers the full request.
nonisolated struct FaceScanCompletion: Sendable, Equatable {
    enum Outcome: Sendable, Equatable {
        case completed
        case unchanged
        case partial
        case cancelled
        case refused(FaceFolderScanRefusal)
    }

    let folderURL: URL
    let outcome: Outcome
    var processedCount: Int = 0
    /// Photos whose detection or required thumbnail persistence did not finish successfully.
    /// Multiple thumbnail failures in one photo count once here.
    var failureCount: Int = 0
    /// Photos lacking a current scan signature or a required inherited thumbnail.
    var unsignedFileCount: Int = 0
    /// Thumbnail generation or persistence failures, including repairs of inherited crops.
    var thumbnailFailureCount: Int = 0
    var cancelledThumbnailCount: Int = 0
    var persistenceError: String? = nil
    /// Exact physical effect results survive post-publication authority refusal.
    var committedThumbnailIDs: [UUID] = []
    var documentPersistenceResults: [FaceDataPersistenceResult] = []
    var resetPersistence: FaceDataDeletionResult? = nil

    var succeeded: Bool {
        guard persistenceError == nil, failureCount == 0, unsignedFileCount == 0,
              thumbnailFailureCount == 0, cancelledThumbnailCount == 0 else { return false }
        switch outcome {
        case .completed, .unchanged: return true
        case .partial, .cancelled, .refused: return false
        }
    }
}

/// A detected face from an image scan.
///
/// **Embedding Architecture:**
/// - `featurePrintData`: Always contains the face-only Vision VNFeaturePrintObservation.
///   This is the ONLY embedding used for Known People matching.
/// - `clothingFeaturePrintData`: Optional clothing/torso features, ONLY used for within-folder
///   clustering in Face+Clothing mode. Never stored in the Known People database.
///
/// This separation ensures the Known People database works across different contexts
/// (same person in different clothing) while Face+Clothing mode still helps with
/// same-event clustering where clothing is consistent.
nonisolated struct DetectedFace: Codable, Identifiable {
    let id: UUID
    var imageURL: URL
    let faceRect: CGRect

    /// Face-only Vision VNFeaturePrintObservation. Always present.
    /// This is the only embedding stored in the Known People database.
    let featurePrintData: Data

    /// Exact model/preprocessing identity captured with freshly generated bytes.
    /// Cached records written before provenance existed decode as nil and stay unknown.
    let embeddingProvenance: FaceEmbeddingProvenance?

    var groupID: UUID?
    /// The group in which the user vouched for this face (moved it there, or marked it as right).
    /// Suppresses the "uncertain match" marker only while the face stays in that group.
    var confirmedGroupID: UUID? = nil
    /// Groups the user took this face out of. Clustering, merge suggestions and the review queue
    /// never put it back into one of them. Nil for older data and for faces never moved.
    var rejectedGroupIDs: [UUID]? = nil
    let detectedAt: Date

    // Quality metrics (optional for backwards compatibility)
    let qualityScore: Float?
    let confidence: Float?
    let faceSize: Int?
    let blurScore: Float?
    /// Apple `VNDetectFaceCaptureQuality` score (0...1): a learned "is this a good capture of a
    /// face" metric (blur, lighting, occlusion, pose). More reliable than `blurScore` for filtering
    /// out unusable faces and for picking a group's representative thumbnail.
    let captureQuality: Float?

    /// Clothing/torso features (optional, only in Face+Clothing mode).
    /// Used ONLY for within-folder clustering, never for Known People matching.
    var clothingFeaturePrintData: Data?
    var clothingRect: CGRect?

    /// Appearance feature print (archived `VNFeaturePrintObservation` of the face crop),
    /// prewarmed after the Face scan for the Expression lens. Deliberately NOT an identity
    /// embedding — used only for within-folder appearance clustering, never for Known People.
    var appearanceFeaturePrintData: Data?

    // The recognition mode used when this face was detected
    var embeddingMode: FaceRecognitionMode?

    // MARK: - Sports tagging (optional, only populated in sports mode)
    /// Jersey number found within this face's estimated torso region, if any.
    var jerseyNumber: Int?
    /// Vision OCR confidence for the jersey number (0...1).
    var numberConfidence: Float?
    /// Normalised bounding box of the detected number (Vision coordinates, origin bottom-left).
    /// Kept so the full-screen debug overlay can draw where OCR found the number.
    var jerseyNumberBox: CGRect?
    /// Dominant jersey colour sampled near the number, used for team clustering.
    var jerseyColorRGB: ColorRGB?
    /// Team side assigned after colour clustering.
    var teamSide: TeamSide?

    init(
        id: UUID,
        imageURL: URL,
        faceRect: CGRect,
        featurePrintData: Data,
        embeddingProvenance: FaceEmbeddingProvenance? = nil,
        groupID: UUID? = nil,
        detectedAt: Date,
        qualityScore: Float? = nil,
        confidence: Float? = nil,
        faceSize: Int? = nil,
        blurScore: Float? = nil,
        captureQuality: Float? = nil,
        clothingFeaturePrintData: Data? = nil,
        clothingRect: CGRect? = nil,
        appearanceFeaturePrintData: Data? = nil,
        embeddingMode: FaceRecognitionMode? = nil,
        jerseyNumber: Int? = nil,
        numberConfidence: Float? = nil,
        jerseyNumberBox: CGRect? = nil,
        jerseyColorRGB: ColorRGB? = nil,
        teamSide: TeamSide? = nil
    ) {
        self.id = id
        self.imageURL = imageURL
        self.faceRect = faceRect
        self.featurePrintData = featurePrintData
        self.embeddingProvenance = embeddingProvenance
        self.groupID = groupID
        self.detectedAt = detectedAt
        self.qualityScore = qualityScore
        self.confidence = confidence
        self.faceSize = faceSize
        self.blurScore = blurScore
        self.captureQuality = captureQuality
        self.clothingFeaturePrintData = clothingFeaturePrintData
        self.clothingRect = clothingRect
        self.appearanceFeaturePrintData = appearanceFeaturePrintData
        self.embeddingMode = embeddingMode
        self.jerseyNumber = jerseyNumber
        self.numberConfidence = numberConfidence
        self.jerseyNumberBox = jerseyNumberBox
        self.jerseyColorRGB = jerseyColorRGB
        self.teamSide = teamSide
    }
}

nonisolated extension DetectedFace {
    /// Whether the user took this face out of `groupID` before.
    func hasRejected(_ groupID: UUID) -> Bool {
        (rejectedGroupIDs ?? []).contains(groupID)
    }

    /// Records that the user took this face out of `groupID`.
    mutating func noteRejected(_ groupID: UUID) {
        var ids = rejectedGroupIDs ?? []
        guard !ids.contains(groupID) else { return }
        ids.append(groupID)
        rejectedGroupIDs = ids
    }

    /// The user put this face (back) into `groupID`, which overrides an earlier rejection.
    mutating func clearRejection(of groupID: UUID) {
        guard var ids = rejectedGroupIDs, let index = ids.firstIndex(of: groupID) else { return }
        ids.remove(at: index)
        rejectedGroupIDs = ids.isEmpty ? nil : ids
    }

    /// Photo identity for the "one person appears once per photo" rule.
    var photoKey: String { StandardizedPath.of(imageURL) }
}

nonisolated struct FaceGroup: Codable, Identifiable {
    let id: UUID
    var name: String?
    var representativeFaceID: UUID
    var faceIDs: [UUID]
    /// Groups explicitly created by the user (split, move-to-new-group) are excluded from the synthetic "Unmatched Faces" group.
    var userCreated: Bool?
    /// A jersey number assigned by hand (sports mode). Display-only — it labels the group
    /// and overrides OCR'd/roster numbers, but is never written into the name or Person Shown.
    var manualNumber: Int?
    /// A stable identity learned from Known People. Optional for backwards compatibility.
    /// Sports uses it to recover the player's roster number in later tournament folders.
    var knownPersonID: UUID? = nil
    /// Reversible "do not write Person Shown" choice for referees, coaches, supporters, etc.
    /// The group and its faces remain available for later correction/re-inclusion.
    var excludedFromPersonShown: Bool? = nil
    /// The exact name this app wrote into Person Shown for this group, per photo (keyed by
    /// filename, so a moved or copied folder keeps it). Recorded only from completed writes
    /// (Apply, or a confirmed "Update Person Shown"). Corrections only ever replace or remove
    /// these exact strings in these photos, so a name typed by hand elsewhere — including in a
    /// photo whose face joined the group later — is never touched. Nil for older data.
    var appliedPersonShownNames: [String: String]? = nil
    /// The shown name (empty string for "no name": cleared or excluded) for which the user
    /// answered "Leave Photos Unchanged". An unanswered offer is re-offered on folder load; a
    /// declined one only again once the group's shown name changes. Nil for older data.
    var declinedPersonShownName: String? = nil
    /// True while the name came from an automatic Known People match the user has not yet
    /// confirmed. Such a name is a guess: it is listed in the face review queue and does not
    /// earn the looser threshold that names typed by the user get. Cleared on confirm or rename.
    var autoNamedFromKnownPeople: Bool? = nil
    /// Known people the user said this group is not. Never matched or suggested again.
    var rejectedKnownPersonIDs: [UUID]? = nil
    /// Groups the user said show someone else. Never suggested as a merge again.
    var notSamePersonAsGroupIDs: [UUID]? = nil

    var isExcludedFromPersonShown: Bool { excludedFromPersonShown ?? false }
    var isAutoNamedFromKnownPeople: Bool { autoNamedFromKnownPeople ?? false }

    /// Whether the user has said this group and `other` are different people.
    func isMarkedDistinct(from other: FaceGroup) -> Bool {
        (notSamePersonAsGroupIDs ?? []).contains(other.id)
            || (other.notSamePersonAsGroupIDs ?? []).contains(id)
    }

    /// The name this app wrote for this group into the photo with `filename`, if any.
    func appliedPersonShownName(forPhoto filename: String) -> String? {
        appliedPersonShownNames?[filename]
    }

    /// Whether this group's name has been written to at least one photo by this app.
    var hasAppliedPersonShownName: Bool { !(appliedPersonShownNames ?? [:]).isEmpty }

    /// Sets (or, with nil, clears) the recorded applied name for one photo.
    mutating func setAppliedPersonShownName(_ name: String?, forPhoto filename: String) {
        var names = appliedPersonShownNames ?? [:]
        names[filename] = name
        appliedPersonShownNames = names.isEmpty ? nil : names
    }

    /// A merge keeps the source's per-photo records whose name the surviving group also shows:
    /// those photos really carry that string from this app, so a later rename of the merged
    /// group can still correct them. Records for any other name are not inherited.
    mutating func inheritAppliedName(from source: FaceGroup) {
        guard let shown = name?.trimmingCharacters(in: .whitespacesAndNewlines), !shown.isEmpty else { return }
        for (photo, applied) in source.appliedPersonShownNames ?? [:]
        where applied == shown && appliedPersonShownName(forPhoto: photo) == nil {
            setAppliedPersonShownName(applied, forPhoto: photo)
        }
    }
}

// MARK: - Lenses

/// A face lens. Detection runs once and embeddings are stored per face; lenses never
/// re-detect or re-embed.
///
/// The **people lenses** (`face`, `redCarpet`, `sports`) all show the same editable
/// people-grouping — the goal is fast Person Shown tagging. They differ only in which extra
/// evidence assists when face data alone is weak: clothing similarity suggests merges
/// (Red Carpet), jersey numbers merge groups toward one player and surface back-turned
/// detections (Sports). `expression` is the odd one out: its own appearance-based grouping
/// for building collections by look, not identity.
nonisolated enum FaceLens: String, Codable, CaseIterable, Sendable {
    /// ArcFace identity clustering — group people by who they are. The default.
    case face
    /// People grouping + clothing assist: combined face+clothing distance suggests merges
    /// face distance alone couldn't make (same event, same outfit).
    case redCarpet
    /// People grouping + jersey-number assist: groups sharing one number merge toward a
    /// player; number-only (back-turned) detections surface as unmatched.
    case sports
    /// Appearance clustering (VNFeaturePrint on the face crop) — group by look and
    /// expression, not identity. Never feeds or matches Known People.
    case expression

    var displayName: String {
        switch self {
        case .face: String(localized: "Face")
        case .redCarpet: String(localized: "Red Carpet")
        case .sports: String(localized: "Sports")
        case .expression: String(localized: "Expression")
        }
    }

    /// One-line explanation of the lens, shown in the lens view.
    var caption: String {
        switch self {
        case .face: String(localized: "Groups people by who they are.")
        case .redCarpet: String(localized: "Same people groups — clothing suggests extra merges when faces are weak.")
        case .sports: String(localized: "Names players from jersey numbers — review each claim before it's written.")
        case .expression: String(localized: "Groups by look and expression, not identity.")
        }
    }

    /// People lenses share the canonical, editable people-grouping (naming, merging,
    /// Known People, Apply). Expression has its own read-mostly grouping.
    var isPeopleLens: Bool { self != .expression }

    /// Whether this lens's groups represent identity and may feed/match Known People.
    var usesIdentity: Bool { self != .expression }
}

nonisolated enum FaceLensStatus: String, Codable, Sendable {
    case notStarted
    case embedding
    case clustering
    case complete
}

/// Per-lens clustering results and progress for one folder. The Face lens keeps its groups
/// in `FolderFaceData.groups` (the legacy location); secondary lenses store theirs here.
nonisolated struct FaceLensState: Codable, Sendable {
    var groups: [FaceGroup] = []
    var status: FaceLensStatus = .notStarted
    /// Embedding version for this lens's vectors, so bumping one lens's model doesn't
    /// invalidate the others.
    var embeddingVersion: Int?
    var lastUpdated: Date?
}

/// Tracks a file's identity for incremental scanning
nonisolated struct FileSignature: Codable, Equatable, Sendable {
    let modificationDate: Date
    let fileSize: Int64
    /// Metadata-independent content identity (see `FaceScanContentFingerprint`). A metadata-only
    /// write changes the date and size but not this value, so faces detected in the unchanged
    /// pixels stay valid. Nil for legacy signatures and formats without a fingerprint.
    var contentFingerprint: String? = nil

    init(modificationDate: Date, fileSize: Int64, contentFingerprint: String? = nil) {
        self.modificationDate = modificationDate
        self.fileSize = fileSize
        self.contentFingerprint = contentFingerprint
    }

    /// Same file-system facts (date and size), ignoring the content fingerprint.
    func hasSameFileFacts(as other: FileSignature) -> Bool {
        modificationDate == other.modificationDate && fileSize == other.fileSize
    }

    /// The one staleness rule shared by incremental face scans and caption face context: the
    /// stored face geometry is current when the file facts are unchanged, or when both sides
    /// carry the same metadata-independent content fingerprint (a metadata-only write).
    static func storedFacesAreCurrent(stored: FileSignature?, current: FileSignature?) -> Bool {
        guard let stored, let current else { return false }
        if stored.hasSameFileFacts(as: current) { return true }
        guard let storedPrint = stored.contentFingerprint,
              let currentPrint = current.contentFingerprint else { return false }
        return storedPrint == currentPrint
    }
}

/// Represents a suggestion to merge two similar face groups
nonisolated struct MergeSuggestion: Identifiable {
    let id = UUID()
    let group1ID: UUID
    let group2ID: UUID
    let similarity: Float  // 0.0-1.0, higher = more similar
}

/// A moderate-confidence match between a face group and a known person,
/// requiring user confirmation (unlike auto-matches which are applied immediately).
nonisolated struct KnownPersonSuggestion: Identifiable, Equatable {
    var id: String { "\(groupID.uuidString)-\(personID.uuidString)" }
    let groupID: UUID
    let personID: UUID
    let personName: String
    let confidence: Float         // 1 - the group's typical distance to the person
    let sampledFaceCount: Int     // how many faces from the group were checked
    let matchedFaceCount: Int     // how many of those matched this person
    /// The group in this folder that already carries this person, if any. Accepting the
    /// suggestion merges into it; otherwise accepting names the suggested group.
    var targetGroupID: UUID? = nil
    /// Other people the group is nearly as close to, best first.
    var alternatives: [Alternative] = []

    /// A runner-up person for the group, with the group that already carries them, if any.
    struct Alternative: Equatable {
        let personID: UUID
        let personName: String
        let confidence: Float
        var targetGroupID: UUID? = nil
    }

    /// The same question about one of the runner-ups.
    func suggestion(for alternative: Alternative) -> KnownPersonSuggestion {
        KnownPersonSuggestion(
            groupID: groupID, personID: alternative.personID, personName: alternative.personName,
            confidence: alternative.confidence, sampledFaceCount: sampledFaceCount,
            matchedFaceCount: 0, targetGroupID: alternative.targetGroupID
        )
    }
}

nonisolated struct FolderFaceData: Codable {
    var folderURL: URL
    var faces: [DetectedFace]
    var groups: [FaceGroup]
    var lastScanDate: Date
    var scanComplete: Bool

    /// File signatures for incremental scanning (URL string -> signature)
    var scannedFiles: [String: FileSignature]

    /// Embedding version for compatibility detection (nil/0 = legacy unaligned, 1 = eye-aligned crops)
    var embeddingVersion: Int?

    /// Standalone jersey-number detections (sports mode) with no associated face —
    /// e.g. back-turned players. Optional so legacy face_data.json keeps decoding.
    var numberDetections: [NumberDetection]?

    /// The lens whose grouping the expanded view shows (nil = Face).
    var activeLens: FaceLens?

    /// Secondary-lens results keyed by `FaceLens.rawValue` — the Face lens lives in `groups`.
    /// Optional so legacy face_data.json keeps decoding.
    var lensStates: [String: FaceLensState]?

    init(
        folderURL: URL,
        faces: [DetectedFace],
        groups: [FaceGroup],
        lastScanDate: Date,
        scanComplete: Bool,
        scannedFiles: [String: FileSignature] = [:],
        embeddingVersion: Int? = nil,
        numberDetections: [NumberDetection]? = nil,
        activeLens: FaceLens? = nil,
        lensStates: [String: FaceLensState]? = nil
    ) {
        self.folderURL = folderURL
        self.faces = faces
        self.groups = groups
        self.lastScanDate = lastScanDate
        self.scanComplete = scanComplete
        self.scannedFiles = scannedFiles
        self.embeddingVersion = embeddingVersion
        self.numberDetections = numberDetections
        self.activeLens = activeLens
        self.lensStates = lensStates
    }

    var currentLens: FaceLens { activeLens ?? .face }

    /// face_data.json travels with copied folders and can be hand-edited; the app indexes faces
    /// and groups with `Dictionary(uniqueKeysWithValues:)`, which traps on a repeated ID. Keep the
    /// first occurrence of each ID. Returns whether anything was dropped.
    @discardableResult
    mutating func removeDuplicateIdentities() -> Bool {
        func firstOfEach<T>(_ items: [T], id: (T) -> UUID) -> [T] {
            var seen = Set<UUID>()
            return items.filter { seen.insert(id($0)).inserted }
        }
        let original = (faces.count, groups.count, numberDetections?.count,
                        lensStates?.values.reduce(0) { $0 + $1.groups.count })
        faces = firstOfEach(faces) { $0.id }
        groups = firstOfEach(groups) { $0.id }
        numberDetections = numberDetections.map { firstOfEach($0) { $0.id } }
        lensStates = lensStates?.mapValues { state in
            var state = state
            state.groups = firstOfEach(state.groups) { $0.id }
            return state
        }
        let deduped = (faces.count, groups.count, numberDetections?.count,
                       lensStates?.values.reduce(0) { $0 + $1.groups.count })
        return original != deduped
    }

    func groups(for lens: FaceLens) -> [FaceGroup] {
        lens == .face ? groups : (lensStates?[lens.rawValue]?.groups ?? [])
    }

    func lensState(for lens: FaceLens) -> FaceLensState {
        if lens == .face {
            return FaceLensState(
                groups: groups,
                status: scanComplete ? .complete : (faces.isEmpty ? .notStarted : .clustering),
                embeddingVersion: embeddingVersion,
                lastUpdated: lastScanDate
            )
        }
        return lensStates?[lens.rawValue] ?? FaceLensState()
    }

    /// Store a secondary lens's results. The Face lens is canonical in `groups`/`scanComplete`
    /// and cannot be set through here.
    mutating func setLensState(_ state: FaceLensState, for lens: FaceLens) {
        guard lens != .face else { return }
        var states = lensStates ?? [:]
        states[lens.rawValue] = state
        lensStates = states
    }

    /// A moved or copied folder carries its `.face_data` with the old absolute URLs. Rebase the
    /// folder, every face/number image URL and every scan signature key onto `folderURL` by
    /// filename so edits, Apply and persistence target the folder actually opened.
    /// Returns whether anything changed.
    @discardableResult
    mutating func rebase(toFolder folderURL: URL) -> Bool {
        let target = folderURL.standardizedFileURL
        // Only a genuinely different folder is rebased; symlink spellings of the same folder
        // keep their stored URLs (the browser looks faces up by exact URL).
        guard self.folderURL.standardizedFileURL.resolvingSymlinksInPath().path
                != target.resolvingSymlinksInPath().path else { return false }
        func rebased(_ url: URL) -> URL { target.appendingPathComponent(url.lastPathComponent) }
        self.folderURL = target
        for index in faces.indices {
            faces[index].imageURL = rebased(faces[index].imageURL)
        }
        if var detections = numberDetections {
            for index in detections.indices {
                detections[index].imageURL = rebased(detections[index].imageURL)
            }
            numberDetections = detections
        }
        var signatures: [String: FileSignature] = [:]
        signatures.reserveCapacity(scannedFiles.count)
        for (path, signature) in scannedFiles {
            signatures[rebased(URL(fileURLWithPath: path)).path] = signature
        }
        scannedFiles = signatures
        return true
    }

    /// Replaces filename-derived image references simultaneously, so swaps and longer rename
    /// cycles cannot collapse through an intermediate path. Face/group identities and embedding
    /// bytes are deliberately left untouched.
    @discardableResult
    mutating func reassociateImageURLs(
        using mappings: [BatchRenameExecutionPresentation.Mapping]
    ) -> Int {
        let destinations = Dictionary(uniqueKeysWithValues: mappings.map {
            (renameReassociationLookupURL($0.sourceURL), $0.destinationURL.standardizedFileURL)
        })
        guard !destinations.isEmpty else { return 0 }

        func destination(for url: URL) -> URL? {
            destinations[renameReassociationLookupURL(url)]
        }

        var changedReferenceCount = 0
        for index in faces.indices {
            guard let renamed = destination(for: faces[index].imageURL) else { continue }
            faces[index].imageURL = renamed
            changedReferenceCount += 1
        }
        if var detections = numberDetections {
            for index in detections.indices {
                guard let renamed = destination(for: detections[index].imageURL) else { continue }
                detections[index].imageURL = renamed
                changedReferenceCount += 1
            }
            numberDetections = detections
        }

        var reassociatedScannedFiles: [String: FileSignature] = [:]
        reassociatedScannedFiles.reserveCapacity(scannedFiles.count)
        for (path, signature) in scannedFiles {
            let source = URL(fileURLWithPath: path).standardizedFileURL
            let reassociated = destinations[renameReassociationLookupURL(source)] ?? source
            reassociatedScannedFiles[reassociated.path] = signature
            if reassociated != source { changedReferenceCount += 1 }
        }
        scannedFiles = reassociatedScannedFiles

        // Per-photo applied Person Shown records follow the renamed files.
        let renamedFilenames = Dictionary(mappings.map {
            ($0.sourceURL.lastPathComponent, $0.destinationURL.lastPathComponent)
        }, uniquingKeysWith: { first, _ in first })
        for index in groups.indices {
            guard let applied = groups[index].appliedPersonShownNames else { continue }
            var renamed: [String: String] = [:]
            for (photo, name) in applied { renamed[renamedFilenames[photo] ?? photo] = name }
            groups[index].appliedPersonShownNames = renamed
        }
        return changedReferenceCount
    }
}

nonisolated extension FolderFaceData {
    /// Names given to this folder's face groups, offered as Person Shown suggestions (typing
    /// in the field, `@` mentions, Caption autocomplete). Groups left out of Person Shown are
    /// skipped; the most-seen person comes first and each name appears once.
    var personShownSuggestionNames: [String] {
        var faceCounts: [String: (name: String, count: Int)] = [:]
        for group in groups where group.excludedFromPersonShown != true {
            guard let name = group.name?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty else { continue }
            let key = InlineMentionService.canonicalKey(name)
            let existing = faceCounts[key]
            faceCounts[key] = (existing?.name ?? name, (existing?.count ?? 0) + group.faceIDs.count)
        }
        return faceCounts.values
            .sorted {
                if $0.count != $1.count { return $0.count > $1.count }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            .map(\.name)
    }
}
