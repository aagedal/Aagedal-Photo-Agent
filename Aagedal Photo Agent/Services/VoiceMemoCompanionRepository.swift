import Foundation
import os
import Darwin

nonisolated private let voiceMemoTrashLog = Logger(subsystem: "com.aagedal.photo-agent", category: "PhotoTrash")

nonisolated struct VoiceMemoRenamePlanningRequest: Sendable {
    let requestID: UUID
    let folderURL: URL
    let items: [RenamePlanningItem]
}

nonisolated enum VoiceMemoRenamePlanningCompletion: Equatable, Sendable {
    case complete
    case cancelled(completedItemCount: Int)
    case failed(completedItemCount: Int, message: String)
}

/// Immutable evidence from one serialized voice-memo relationship scan. A cancelled or failed
/// prefix is diagnostic only; callers publish rename UI exclusively for `.complete` snapshots.
nonisolated struct VoiceMemoRenamePlanningSnapshot: Equatable, Sendable {
    let requestID: UUID
    let folderURL: URL
    let items: [RenamePlanningItem]
    let completion: VoiceMemoRenamePlanningCompletion
}

/// Keeps hidden relationship enumeration and record decoding away from MainActor. Repository
/// operations are synchronous and individually non-preemptible, so cancellation is checked on
/// both sides of every item and the exact completed prefix is returned as immutable evidence.
actor VoiceMemoRenamePlanningService {
    /// Run blocking Foundation calls on a retained Dispatch worker while preserving the
    /// caller's task locals, cancellation, and the actor's transaction ordering.
    nonisolated let filesystemQueue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        filesystemQueue.asUnownedSerialExecutor()
    }

    typealias ArtifactPlanner = @Sendable (URL) throws -> [RenamePlanningAssociatedArtifact]

    static let shared = VoiceMemoRenamePlanningService()

    /// Injected per-image planner (tests); nil uses the repository's batch planner.
    private let artifactPlanner: ArtifactPlanner?
    private let signposter = OSSignposter(
        subsystem: "com.aagedal.photo-agent",
        category: "VoiceMemoRenamePlanning"
    )

    init(
        filesystemQueue: DispatchSerialQueue = DispatchSerialQueue(
            label: "com.aagedal.photo-agent.voice-memo-rename-planning", qos: .utility
        ),
        artifactPlanner: ArtifactPlanner? = nil
    ) {
        self.filesystemQueue = filesystemQueue
        self.artifactPlanner = artifactPlanner
    }

    func plan(_ request: VoiceMemoRenamePlanningRequest) -> VoiceMemoRenamePlanningSnapshot {
        let signpostID = signposter.makeSignpostID()
        let state = signposter.beginInterval("Plan", id: signpostID)
        var completed: [RenamePlanningItem] = []
        completed.reserveCapacity(request.items.count)

        func snapshot(_ completion: VoiceMemoRenamePlanningCompletion) -> VoiceMemoRenamePlanningSnapshot {
            VoiceMemoRenamePlanningSnapshot(
                requestID: request.requestID,
                folderURL: request.folderURL,
                items: completed,
                completion: completion
            )
        }

        guard !Task.isCancelled else {
            signposter.endInterval("Plan", state, "cancelled=preflight")
            return snapshot(.cancelled(completedItemCount: 0))
        }

        // Memo reference counts are read once per folder for the whole request; per-photo
        // recounting re-read every relationship record and made large selections quadratic.
        let repository = VoiceMemoCompanionRepository()
        var referenceCountsByFolder: [URL: [URL: Int]] = [:]
        do {
            for var item in request.items {
                guard !Task.isCancelled else {
                    signposter.endInterval("Plan", state, "cancelled=prefix count=\(completed.count)")
                    return snapshot(.cancelled(completedItemCount: completed.count))
                }
                if let artifactPlanner {
                    item.associatedArtifacts = try artifactPlanner(item.sourceImageURL)
                } else {
                    item.associatedArtifacts = try repository.planningArtifacts(
                        for: item.sourceImageURL,
                        referenceCountsByFolder: &referenceCountsByFolder
                    )
                }
                guard !Task.isCancelled else {
                    signposter.endInterval("Plan", state, "cancelled=postread count=\(completed.count)")
                    return snapshot(.cancelled(completedItemCount: completed.count))
                }
                completed.append(item)
            }
            signposter.endInterval("Plan", state, "result=complete count=\(completed.count)")
            return snapshot(.complete)
        } catch {
            signposter.endInterval("Plan", state, "result=failed count=\(completed.count)")
            return snapshot(.failed(
                completedItemCount: completed.count,
                message: error.localizedDescription
            ))
        }
    }
}

nonisolated protocol VoiceMemoCompanionRecordIO: Sendable {
    func fileExists(at url: URL) -> Bool
    func read(from url: URL) throws -> Data
    func writeAtomically(_ data: Data, to url: URL) throws
    func remove(at url: URL) throws
}

nonisolated struct SystemVoiceMemoCompanionRecordIO: VoiceMemoCompanionRecordIO {
    func fileExists(at url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    func read(from url: URL) throws -> Data {
        try Data(contentsOf: url)
    }

    func writeAtomically(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
    }

    func remove(at url: URL) throws {
        try FileManager.default.removeItem(at: url)
    }
}

nonisolated struct VoiceMemoCompanionContentIdentity: Codable, Equatable, Sendable {
    let byteCount: Int64
    /// Lowercase SHA-256 of the complete file bytes.
    let sha256: String
}

nonisolated enum VoiceMemoCompanionProvenance: String, Codable, Equatable, Sendable {
    case capturedAssociation
    case archiveDerivative
    case exactRecovery
    case exactReassociation
    case explicitReplacement
}

/// Non-authoritative hints that make a moved relationship easier to classify. The content
/// identity remains the only evidence that can authorize reassociation.
nonisolated struct VoiceMemoCompanionDiscoveryHint: Codable, Equatable, Sendable {
    let canonicalPath: String
    let fileResourceIdentifier: SourceImageRevision.FileResourceIdentifier?
}

nonisolated struct VoiceMemoCompanionRecord: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 2

    let schemaVersion: Int
    let profileIdentifier: String
    let imageFilename: String
    let memoFilename: String
    let imageIdentity: VoiceMemoCompanionContentIdentity?
    let memoIdentity: VoiceMemoCompanionContentIdentity?
    let provenance: VoiceMemoCompanionProvenance?
    let imageDiscoveryHint: VoiceMemoCompanionDiscoveryHint?

    init(
        profileIdentifier: String,
        imageFilename: String,
        memoFilename: String,
        imageIdentity: VoiceMemoCompanionContentIdentity? = nil,
        memoIdentity: VoiceMemoCompanionContentIdentity? = nil,
        provenance: VoiceMemoCompanionProvenance? = nil,
        imageDiscoveryHint: VoiceMemoCompanionDiscoveryHint? = nil
    ) {
        self.init(
            schemaVersion: Self.currentSchemaVersion,
            profileIdentifier: profileIdentifier,
            imageFilename: imageFilename,
            memoFilename: memoFilename,
            imageIdentity: imageIdentity,
            memoIdentity: memoIdentity,
            provenance: provenance,
            imageDiscoveryHint: imageDiscoveryHint
        )
    }

    private init(
        schemaVersion: Int,
        profileIdentifier: String,
        imageFilename: String,
        memoFilename: String,
        imageIdentity: VoiceMemoCompanionContentIdentity?,
        memoIdentity: VoiceMemoCompanionContentIdentity?,
        provenance: VoiceMemoCompanionProvenance?,
        imageDiscoveryHint: VoiceMemoCompanionDiscoveryHint?
    ) {
        self.schemaVersion = schemaVersion
        self.profileIdentifier = profileIdentifier
        self.imageFilename = imageFilename
        self.memoFilename = memoFilename
        self.imageIdentity = imageIdentity
        self.memoIdentity = memoIdentity
        self.provenance = provenance
        self.imageDiscoveryHint = imageDiscoveryHint
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion, profileIdentifier, imageFilename, memoFilename
        case imageIdentity, memoIdentity, provenance, imageDiscoveryHint
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(Int.self, forKey: .schemaVersion)
        guard version == 1 || version == Self.currentSchemaVersion else {
            throw VoiceMemoCompanionRepository.RepositoryError.unsupportedSchema(version)
        }
        schemaVersion = version
        profileIdentifier = try container.decode(String.self, forKey: .profileIdentifier)
        imageFilename = try container.decode(String.self, forKey: .imageFilename)
        memoFilename = try container.decode(String.self, forKey: .memoFilename)
        imageIdentity = try container.decodeIfPresent(
            VoiceMemoCompanionContentIdentity.self, forKey: .imageIdentity
        )
        memoIdentity = try container.decodeIfPresent(
            VoiceMemoCompanionContentIdentity.self, forKey: .memoIdentity
        )
        provenance = try container.decodeIfPresent(
            VoiceMemoCompanionProvenance.self, forKey: .provenance
        )
        imageDiscoveryHint = try container.decodeIfPresent(
            VoiceMemoCompanionDiscoveryHint.self, forKey: .imageDiscoveryHint
        )
    }

    func withFilenames(image: String, memo: String) -> Self {
        Self(
            schemaVersion: schemaVersion,
            profileIdentifier: profileIdentifier,
            imageFilename: image,
            memoFilename: memo,
            imageIdentity: imageIdentity,
            memoIdentity: memoIdentity,
            provenance: provenance,
            imageDiscoveryHint: imageDiscoveryHint
        )
    }
}

/// Copy preparation stays in a private sibling directory. Only completed files are installed,
/// with no replacement, so rollback never removes a pre-existing destination or a source memo.
nonisolated struct VoiceMemoCompanionCopyIO: Sendable {
    var copy: @Sendable (URL, URL) throws -> Void
    var install: @Sendable (URL, URL) throws -> Void
    var remove: @Sendable (URL) throws -> Void

    static let system = Self(
        copy: { try FileManager.default.copyItem(at: $0, to: $1) },
        install: { try FileManager.default.moveItem(at: $0, to: $1) },
        remove: { try FileManager.default.removeItem(at: $0) }
    )
}

nonisolated struct VoiceMemoCompanionRepository: Sendable {
    private let recordIO: any VoiceMemoCompanionRecordIO
    private let copyIO: VoiceMemoCompanionCopyIO
    /// Source revisions go through the shared capture service so its digest cache (file ID,
    /// size, mtime and ctime) answers repeated revalidation of unchanged photos and memos.
    private let revisionCapture: SourceImageRevisionCaptureService

    init(
        recordIO: any VoiceMemoCompanionRecordIO = SystemVoiceMemoCompanionRecordIO(),
        copyIO: VoiceMemoCompanionCopyIO = .system,
        revisionCapture: SourceImageRevisionCaptureService = .shared
    ) {
        self.recordIO = recordIO
        self.copyIO = copyIO
        self.revisionCapture = revisionCapture
    }

    enum RepositoryError: Error, LocalizedError, Equatable, Sendable {
        case unsafeFilename(String)
        case mismatchedFolder
        case invalidRecord
        case unsupportedSchema(Int)
        case memoMissing(String)
        case ambiguousImportedDestination(String)
        case sharedMemoRequiresGroupAction(String)
        case importPersistenceRollbackFailed
        case copyDestinationExists(String)
        case copyRollbackFailed([String])
        case copySourceChanged
        case moveRollbackFailed([String])
        case unsafeMemoFile(String)
        case unsafeTrashCarrier(String)
        case trashRollbackFailed([String])
        case trashOutcomeUncertain(String)
        case recoveryNotNeeded
        case recoveryRequiresReplacementConfirmation
        case reassociationDestinationAlreadyOwned

        var errorDescription: String? {
            switch self {
            case .unsafeFilename(let filename):
                return String(localized: "The voice memo link names a file that can't be used safely: \(filename)")
            case .mismatchedFolder:
                return String(localized: "A voice memo must be in the same folder as its photo.")
            case .invalidRecord:
                return String(localized: "The saved voice memo link is damaged. It was left as it is.")
            case .unsupportedSchema(let version):
                return String(localized: "This voice memo link was saved by a newer version of Photo Agent (format \(version)). Update Photo Agent to use it.")
            case .memoMissing(let filename):
                return String(localized: "The saved voice memo \(filename) is missing. Restore it before copying, moving, renaming, or trashing the photo.")
            case .ambiguousImportedDestination(let filename):
                return String(localized: "More than one imported voice memo could belong to \(filename), so none was linked.")
            case .sharedMemoRequiresGroupAction(let filename):
                return String(localized: "The voice memo \(filename) is linked to more than one photo, so these photos can't be renamed yet.")
            case .importPersistenceRollbackFailed:
                return String(localized: "The voice memo link couldn't be saved, and the partial change couldn't be fully undone.")
            case .copyDestinationExists(let filename):
                return String(localized: "The destination already contains \(filename).")
            case .copyRollbackFailed(let filenames):
                return String(localized: "The photo and voice memo couldn't be copied. Remove the incomplete copies before trying again: \(filenames.joined(separator: ", ")).")
            case .copySourceChanged:
                return String(localized: "The photo or its voice memo changed while it was being copied or moved. Try again.")
            case .moveRollbackFailed(let paths):
                return String(localized: "The photo and voice memo couldn't be moved, and the partial move couldn't be fully undone. Recover these files before trying again: \(paths.joined(separator: ", ")).")
            case .unsafeTrashCarrier(let path):
                return String(localized: "Nothing was moved to the Trash because a file that belongs with this photo is damaged or isn't a normal file: \(path)")
            case .trashRollbackFailed(let paths):
                return String(localized: "Moving to the Trash failed and some files couldn't be put back. Recover these files before trying again: \(paths.joined(separator: ", ")).")
            case .trashOutcomeUncertain(let path):
                return String(localized: "Trash reported an error after the recovery bundle disappeared. Check Finder Trash for \(URL(fileURLWithPath: path).lastPathComponent) before retrying; the original files may already be there. Original recovery path: \(path)")
            case .unsafeMemoFile(let filename):
                return String(localized: "The voice memo \(filename) must be a normal WAV file in the photo's folder, not an alias or link.")
            case .recoveryNotNeeded:
                return String(localized: "This photo already has an available voice memo. Refresh Caption before trying recovery again.")
            case .recoveryRequiresReplacementConfirmation:
                return String(localized: "Photo Agent can't confirm the selected WAV is the same recording. Select the WAV again and choose Use Replacement to link it anyway.")
            case .reassociationDestinationAlreadyOwned:
                return String(localized: "This photo already has a linked voice memo. Refresh the voice memo instead of searching another folder.")
            }
        }
    }

    enum Lookup: Equatable, Sendable {
        case none
        case available(VoiceMemoAssociation)
        case missing(VoiceMemoCompanionRecord)
    }

    enum RecoveryKind: Equatable, Sendable {
        case exactRecovery
        case explicitReplacement(previousIdentityAvailable: Bool)
    }

    struct RecoveryAssessment: Equatable, Sendable {
        let candidateURL: URL
        let destinationURL: URL
        let kind: RecoveryKind
        let invalidatesTranscript: Bool
    }

    struct RecoveryReceipt: Equatable, Sendable {
        let association: VoiceMemoAssociation
        let kind: RecoveryKind
        let invalidatedTranscript: Bool
    }

    struct ReassociationCandidate: Equatable, Sendable {
        let relationshipURL: URL
        let memoURL: URL
        let profileIdentifier: String
        fileprivate let relationshipBytes: Data
        fileprivate let imageIdentity: VoiceMemoCompanionContentIdentity
        fileprivate let memoIdentity: VoiceMemoCompanionContentIdentity
    }

    enum ReassociationDiscovery: Equatable, Sendable {
        case exact(ReassociationCandidate)
        /// More than one relationship and/or WAV contains the same proven identities.
        case ambiguous([ReassociationCandidate])
        /// A path, resource identifier, or explicit single-record selection points at a
        /// relationship whose recorded photo bytes differ from the current photo.
        case sourceChanged([URL])
        /// No complete relationship and matching WAV were found in the selected locations.
        case notFound
    }

    struct ReassociationReceipt: Equatable, Sendable {
        let association: VoiceMemoAssociation
        let sourceRelationshipURL: URL
        let sourceMemoURL: URL
    }

    /// Immutable source evidence retained while a derivative RAW archive is rendered and signed.
    /// The image revision prevents a long conversion from being committed against different source
    /// bytes. A relationship is either absent, or is bound to the exact record and regular adjacent
    /// memo bytes captured here; adjacent WAV files without a record are deliberately ignored.
    struct ArchiveSourceSnapshot: Sendable {
        fileprivate let sourceImageURL: URL
        fileprivate let imageRevision: CopyRevision
        fileprivate let recordBytes: Data?
        fileprivate let association: VoiceMemoAssociation?
        fileprivate let memoRevision: CopyRevision?

        var memoPathExtension: String? { association?.memoURL.pathExtension }
        var hasAssociation: Bool { association != nil }
    }

    struct StagedArchiveCompanion: Sendable {
        let stagedMemoURL: URL?
        let destinationMemoURL: URL?
        let stagedRecordURL: URL?
        let destinationRecordURL: URL
    }

    static let recordSuffix = ".voice-memo.json"

    func captureArchiveSource(for imageURL: URL) throws -> ArchiveSourceSnapshot {
        let source = imageURL.standardizedFileURL
        let imageRevision = try copyRevision(at: source)
        let recordBytes = try copyRecordBytes(for: source)
        let association = try copyAssociation(for: source)
        let memoRevision: CopyRevision?
        if let association {
            try requireOwnedRegularMemo(association, sourceImageURL: source)
            memoRevision = try copyRevision(at: association.memoURL)
        } else {
            memoRevision = nil
        }
        let snapshot = ArchiveSourceSnapshot(
            sourceImageURL: source,
            imageRevision: imageRevision,
            recordBytes: recordBytes,
            association: association,
            memoRevision: memoRevision
        )
        try revalidateArchiveSource(snapshot)
        return snapshot
    }

    func revalidateArchiveSource(_ snapshot: ArchiveSourceSnapshot) throws {
        guard snapshot.imageRevision.matches(try copyRevision(at: snapshot.sourceImageURL)),
              snapshot.recordBytes == (try copyRecordBytes(for: snapshot.sourceImageURL)),
              snapshot.association == (try copyAssociation(for: snapshot.sourceImageURL)) else {
            throw RepositoryError.copySourceChanged
        }
        if let association = snapshot.association, let memoRevision = snapshot.memoRevision {
            try requireOwnedRegularMemo(association, sourceImageURL: snapshot.sourceImageURL)
            guard memoRevision.matches(try copyRevision(at: association.memoURL)) else {
                throw RepositoryError.copySourceChanged
            }
        }
    }

    /// Prepares only the derivative archive's independent memo and rewritten relationship.
    /// The rendered image and XMP remain owned by the archive transaction. No destination is
    /// installed here, which lets signing and final source revalidation finish before commit.
    func stageArchiveCompanion(
        from snapshot: ArchiveSourceSnapshot,
        for destinationImageURL: URL,
        imageIdentity: VoiceMemoCompanionContentIdentity,
        in stagingDirectory: URL
    ) throws -> StagedArchiveCompanion {
        try revalidateArchiveSource(snapshot)
        let destinationRecord = recordURL(for: destinationImageURL)
        guard let association = snapshot.association, let memoRevision = snapshot.memoRevision else {
            return StagedArchiveCompanion(
                stagedMemoURL: nil,
                destinationMemoURL: nil,
                stagedRecordURL: nil,
                destinationRecordURL: destinationRecord
            )
        }

        let destinationMemo = destinationImageURL.deletingPathExtension()
            .appendingPathExtension(association.memoURL.pathExtension)
        let stagedMemo = stagingDirectory.appendingPathComponent("archive-memo")
            .appendingPathExtension(association.memoURL.pathExtension)
        let stagedRecord = stagingDirectory.appendingPathComponent("archive-relationship.json")
        try copyIO.copy(association.memoURL, stagedMemo)
        guard memoRevision.digest == (try SourceImageRevisionCaptureIO.system.hash(stagedMemo)) else {
            throw RepositoryError.copySourceChanged
        }
        let record = VoiceMemoCompanionRecord(
            profileIdentifier: association.profileIdentifier,
            imageFilename: destinationImageURL.lastPathComponent,
            memoFilename: destinationMemo.lastPathComponent,
            imageIdentity: imageIdentity,
            memoIdentity: contentIdentity(for: memoRevision),
            provenance: .archiveDerivative
        )
        try encoded(record).write(to: stagedRecord, options: .atomic)
        try revalidateArchiveSource(snapshot)
        return StagedArchiveCompanion(
            stagedMemoURL: stagedMemo,
            destinationMemoURL: destinationMemo,
            stagedRecordURL: stagedRecord,
            destinationRecordURL: destinationRecord
        )
    }

    func lookup(for imageURL: URL) throws -> Lookup {
        let recordURL = recordURL(for: imageURL)
        guard FileManager.default.fileExists(atPath: recordURL.path) else { return .none }
        let record = try loadRecord(at: recordURL, expectedImageFilename: nil)
        let memoFilename = effectiveMemoFilename(
            for: record,
            currentImageFilename: imageURL.lastPathComponent
        )
        let memoURL = imageURL.deletingLastPathComponent().appendingPathComponent(memoFilename)
        guard FileManager.default.fileExists(atPath: memoURL.path) else {
            return .missing(record.withFilenames(
                image: imageURL.lastPathComponent,
                memo: memoFilename
            ))
        }
        return .available(VoiceMemoAssociation(
            profileIdentifier: record.profileIdentifier,
            imageURL: VoiceMemoAssociationService.canonicalURL(imageURL),
            memoURL: VoiceMemoAssociationService.canonicalURL(memoURL)
        ))
    }

    func save(_ association: VoiceMemoAssociation) throws {
        let imageURL = association.imageURL.standardizedFileURL
        let memoURL = association.memoURL.standardizedFileURL
        guard imageURL.deletingLastPathComponent() == memoURL.deletingLastPathComponent() else {
            throw RepositoryError.mismatchedFolder
        }
        try Self.validateFilename(imageURL.lastPathComponent)
        try Self.validateFilename(memoURL.lastPathComponent)
        guard FileManager.default.fileExists(atPath: imageURL.path),
              FileManager.default.fileExists(atPath: memoURL.path) else {
            throw RepositoryError.memoMissing(memoURL.lastPathComponent)
        }

        let record = try identityRecord(
            profileIdentifier: association.profileIdentifier,
            imageURL: imageURL,
            memoURL: memoURL,
            provenance: .capturedAssociation
        )
        try write(record, to: recordURL(for: imageURL))
    }

    /// Creates an initial, explicitly reviewed link without replacing any existing relationship.
    /// The caller retains its folder reservation and revalidates the complete discovery evidence.
    func saveNewReviewedAssociation(
        _ association: VoiceMemoAssociation,
        revalidate: () throws -> Void
    ) throws {
        let image = association.imageURL.standardizedFileURL
        let memo = association.memoURL.standardizedFileURL
        guard image.deletingLastPathComponent() == memo.deletingLastPathComponent() else {
            throw RepositoryError.mismatchedFolder
        }
        try Self.validateFilename(image.lastPathComponent)
        try Self.validateFilename(memo.lastPathComponent)
        try VoiceMemoTranscriptionService.requireRegularInput(image)
        try VoiceMemoTranscriptionService.requireRegularInput(memo)
        try revalidate()
        let destination = recordURL(for: image)
        let record = try identityRecord(profileIdentifier: association.profileIdentifier,
            imageURL: image, memoURL: memo, provenance: .capturedAssociation)
        let bytes = try encoded(record)
        // Pin the destination directory. Installation and cleanup cannot follow a swapped
        // ancestor into another folder, and cleanup never recursively removes a pathname.
        let parent = Darwin.open(image.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw RepositoryError.copySourceChanged }
        defer { Darwin.close(parent) }
        let stagingName = ".voice-memo-association-\(UUID().uuidString)"
        guard Darwin.mkdirat(parent, stagingName, 0o700) == 0 else { throw RepositoryError.copySourceChanged }
        let staging = Darwin.openat(parent, stagingName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard staging >= 0 else {
            _ = Darwin.unlinkat(parent, stagingName, AT_REMOVEDIR)
            throw RepositoryError.copySourceChanged
        }
        defer {
            _ = Darwin.unlinkat(staging, "relationship.json", 0)
            Darwin.close(staging)
            _ = Darwin.unlinkat(parent, stagingName, AT_REMOVEDIR)
        }
        let output = Darwin.openat(staging, "relationship.json", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw RepositoryError.copySourceChanged }
        let handle = FileHandle(fileDescriptor: output, closeOnDealloc: true)
        try handle.write(contentsOf: bytes)
        try handle.synchronize()
        var witness = stat()
        guard Darwin.fstat(output, &witness) == 0 else { throw RepositoryError.copySourceChanged }
        try handle.close()
        try Task.checkCancellation()
        try revalidate()
        guard Darwin.renameatx_np(staging, "relationship.json", parent, destination.lastPathComponent,
                                 UInt32(RENAME_EXCL)) == 0 else {
            throw RepositoryError.copyDestinationExists(destination.lastPathComponent)
        }
        do {
            try revalidate()
            guard try Data(contentsOf: destination) == bytes,
                  try lookup(for: image) == .available(association) else {
                throw RepositoryError.copySourceChanged
            }
        } catch {
            // Quarantine before inspecting, so a replacement cannot race a check-and-unlink.
            // An unrelated replacement is restored without overwriting any new destination.
            let quarantine = ".voice-memo-association-rollback-\(UUID().uuidString)"
            if Darwin.renameatx_np(parent, destination.lastPathComponent, parent, quarantine, UInt32(RENAME_EXCL)) == 0 {
                let candidate = Darwin.openat(parent, quarantine, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
                var current = stat()
                var owned = false
                if candidate >= 0 {
                    let reader = FileHandle(fileDescriptor: candidate, closeOnDealloc: true)
                    owned = Darwin.fstat(candidate, &current) == 0
                        && current.st_dev == witness.st_dev && current.st_ino == witness.st_ino
                        && (try? reader.readToEnd()) == bytes
                    try? reader.close()
                }
                if owned {
                    guard Darwin.unlinkat(parent, quarantine, 0) == 0 else {
                        throw RepositoryError.copyRollbackFailed([destination.deletingLastPathComponent().appendingPathComponent(quarantine).path])
                    }
                } else if Darwin.renameatx_np(parent, quarantine, parent, destination.lastPathComponent, UInt32(RENAME_EXCL)) != 0 {
                    throw RepositoryError.copyRollbackFailed([destination.deletingLastPathComponent().appendingPathComponent(quarantine).path])
                }
            }
            throw error
        }
    }

    /// Classifies a user-selected WAV against identity captured when the relationship was made.
    /// Schema-1 records deliberately require replacement confirmation: hashing today's candidate
    /// cannot manufacture historical proof that the bytes are the original memo.
    func assessRecoveryCandidate(
        _ candidateURL: URL,
        for imageURL: URL
    ) throws -> RecoveryAssessment {
        let context = try recoveryContext(candidateURL: candidateURL, imageURL: imageURL)
        return RecoveryAssessment(
            candidateURL: context.candidateURL,
            destinationURL: context.destinationURL,
            kind: context.kind,
            invalidatesTranscript: context.invalidatesTranscript
        )
    }

    /// Restores a missing adjacent memo from an explicit user-selected file. The selected file is
    /// copied, never moved. The relationship is replaced only after a verified, exclusive install;
    /// a record-write failure removes the operation-owned copy and leaves prior bytes untouched.
    @discardableResult
    func recoverMissingMemo(
        for imageURL: URL,
        from candidateURL: URL,
        confirmingReplacement: Bool
    ) throws -> RecoveryReceipt {
        let context = try recoveryContext(candidateURL: candidateURL, imageURL: imageURL)
        if case .explicitReplacement = context.kind, !confirmingReplacement {
            throw RepositoryError.recoveryRequiresReplacementConfirmation
        }

        let fm = FileManager.default
        guard !fm.fileExists(atPath: context.destinationURL.path) else {
            throw RepositoryError.copyDestinationExists(context.destinationURL.lastPathComponent)
        }
        let staging = imageURL.deletingLastPathComponent()
            .appendingPathComponent(".voice-memo-recovery-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        let stagedMemo = staging.appendingPathComponent(context.destinationURL.lastPathComponent)
        try copyIO.copy(context.candidateURL, stagedMemo)
        guard context.candidateRevision.matches(try copyRevision(at: context.candidateURL)),
              context.candidateRevision.digest == (try SourceImageRevisionCaptureIO.system.hash(stagedMemo)),
              context.imageRevision.matches(try copyRevision(at: context.imageURL)),
              context.recordBytes == (try copyRecordBytes(for: context.imageURL)) else {
            throw RepositoryError.copySourceChanged
        }
        guard !fm.fileExists(atPath: context.destinationURL.path) else {
            throw RepositoryError.copyDestinationExists(context.destinationURL.lastPathComponent)
        }

        let exact = context.kind == .exactRecovery
        let updated = VoiceMemoCompanionRecord(
            profileIdentifier: context.record.profileIdentifier,
            imageFilename: context.imageURL.lastPathComponent,
            memoFilename: context.destinationURL.lastPathComponent,
            imageIdentity: contentIdentity(for: context.imageRevision),
            memoIdentity: context.candidateIdentity,
            provenance: exact ? .exactRecovery : .explicitReplacement,
            imageDiscoveryHint: discoveryHint(
                for: context.imageURL,
                revision: context.imageRevision
            )
        )
        let updatedBytes = try mergedRecoveryRecordBytes(
            original: context.recordBytes,
            updated: updated
        )

        let recordURL = recordURL(for: context.imageURL)
        let association = VoiceMemoAssociation(
            profileIdentifier: updated.profileIdentifier,
            imageURL: VoiceMemoAssociationService.canonicalURL(context.imageURL),
            memoURL: VoiceMemoAssociationService.canonicalURL(context.destinationURL)
        )
        var installed = false
        var recordWriteAttempted = false
        do {
            try copyIO.install(stagedMemo, context.destinationURL)
            installed = true
            guard context.recordBytes == (try copyRecordBytes(for: context.imageURL)),
                  context.imageRevision.matches(try copyRevision(at: context.imageURL)) else {
                throw RepositoryError.copySourceChanged
            }
            recordWriteAttempted = true
            try recordIO.writeAtomically(updatedBytes, to: recordURL)
            guard try recordIO.read(from: recordURL) == updatedBytes,
                  try lookup(for: context.imageURL) == .available(association) else {
                throw RepositoryError.copySourceChanged
            }
        } catch {
            var residuals: [String] = []
            if recordWriteAttempted {
                do { try recordIO.writeAtomically(context.recordBytes, to: recordURL) }
                catch { residuals.append(recordURL.path) }
            }
            if installed {
                do { try copyIO.remove(context.destinationURL) }
                catch { residuals.append(context.destinationURL.path) }
            }
            if !residuals.isEmpty { throw RepositoryError.copyRollbackFailed(residuals) }
            throw error
        }

        return RecoveryReceipt(
            association: association,
            kind: context.kind,
            invalidatedTranscript: context.invalidatesTranscript
        )
    }

    /// Searches only caller-authorized files or folders for a relationship whose persisted
    /// image and WAV identities match the current photo. Filenames and location hints can
    /// classify a changed source, but can never produce an exact candidate.
    func discoverReassociation(
        for imageURL: URL,
        in candidateLocations: [URL]
    ) throws -> ReassociationDiscovery {
        try Task.checkCancellation()
        let image = imageURL.standardizedFileURL
        let imageRevision = try copyRevision(at: image)
        let imageIdentity = contentIdentity(for: imageRevision)
        let files = try reassociationFiles(in: candidateLocations)
        let relationshipURLs = files.filter {
            $0.lastPathComponent.hasPrefix(".")
                && $0.lastPathComponent.hasSuffix(Self.recordSuffix)
        }
        let wavURLs = files.filter { $0.pathExtension.lowercased() == "wav" }
        var exact: [ReassociationCandidate] = []
        var changed: [URL] = []
        var memoRevisions: [URL: CopyRevision] = [:]

        for relationshipURL in relationshipURLs {
            try Task.checkCancellation()
            guard let relationshipBytes = try? Data(contentsOf: relationshipURL),
                  let record = try? decodedRecord(
                    relationshipBytes,
                    expectedImageFilename: nil
                  ) else {
                continue
            }

            guard record.imageIdentity == imageIdentity else {
                if relationshipURLs.count == 1
                    || record.imageFilename == image.lastPathComponent
                    || record.imageDiscoveryHint?.canonicalPath == image.path
                    || (record.imageDiscoveryHint?.fileResourceIdentifier != nil
                        && record.imageDiscoveryHint?.fileResourceIdentifier
                            == imageRevision.snapshot.fileResourceIdentifier) {
                    changed.append(relationshipURL)
                }
                continue
            }
            guard let memoIdentity = record.memoIdentity else {
                changed.append(relationshipURL)
                continue
            }

            let preferredMemo = relationshipURL.deletingLastPathComponent()
                .appendingPathComponent(record.memoFilename)
                .standardizedFileURL
            let candidates = wavURLs.filter {
                (try? $0.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]))
                    .map { $0.isRegularFile == true && Int64($0.fileSize ?? -1) == memoIdentity.byteCount }
                    ?? false
            }.sorted {
                let leftPriority = $0.standardizedFileURL == preferredMemo ? 0
                    : ($0.lastPathComponent == record.memoFilename ? 1 : 2)
                let rightPriority = $1.standardizedFileURL == preferredMemo ? 0
                    : ($1.lastPathComponent == record.memoFilename ? 1 : 2)
                if leftPriority != rightPriority { return leftPriority < rightPriority }
                return $0.path.localizedStandardCompare($1.path) == .orderedAscending
            }

            for memoURL in candidates {
                try Task.checkCancellation()
                let canonicalMemo = memoURL.standardizedFileURL.resolvingSymlinksInPath()
                let revision: CopyRevision
                if let cached = memoRevisions[canonicalMemo] {
                    revision = cached
                } else {
                    guard let captured = try? copyRevision(at: canonicalMemo) else { continue }
                    memoRevisions[canonicalMemo] = captured
                    revision = captured
                }
                guard contentIdentity(for: revision) == memoIdentity else { continue }
                exact.append(ReassociationCandidate(
                    relationshipURL: relationshipURL.standardizedFileURL,
                    memoURL: canonicalMemo,
                    profileIdentifier: record.profileIdentifier,
                    relationshipBytes: relationshipBytes,
                    imageIdentity: imageIdentity,
                    memoIdentity: memoIdentity
                ))
            }
        }

        exact.sort {
            if $0.relationshipURL.path != $1.relationshipURL.path {
                return $0.relationshipURL.path.localizedStandardCompare($1.relationshipURL.path)
                    == .orderedAscending
            }
            return $0.memoURL.path.localizedStandardCompare($1.memoURL.path) == .orderedAscending
        }
        if exact.count == 1, let candidate = exact.first { return .exact(candidate) }
        if exact.count > 1 { return .ambiguous(exact) }
        if !changed.isEmpty {
            return .sourceChanged(Array(Set(changed)).sorted {
                $0.path.localizedStandardCompare($1.path) == .orderedAscending
            })
        }
        return .notFound
    }

    /// Copies a proven memo beside the current photo and installs a rewritten relationship
    /// exclusively. The selected relationship and WAV remain untouched. Every source is
    /// revalidated before commit and rollback removes only operation-owned destinations.
    @discardableResult
    func commitReassociation(
        _ candidate: ReassociationCandidate,
        to imageURL: URL
    ) throws -> ReassociationReceipt {
        try Task.checkCancellation()
        let image = imageURL.standardizedFileURL
        switch try lookup(for: image) {
        case .none: break
        case .available, .missing: throw RepositoryError.reassociationDestinationAlreadyOwned
        }

        let relationshipBytes = try Data(contentsOf: candidate.relationshipURL)
        guard relationshipBytes == candidate.relationshipBytes else {
            throw RepositoryError.copySourceChanged
        }
        let record = try decodedRecord(relationshipBytes, expectedImageFilename: nil)
        guard record.profileIdentifier == candidate.profileIdentifier,
              record.imageIdentity == candidate.imageIdentity,
              record.memoIdentity == candidate.memoIdentity else {
            throw RepositoryError.copySourceChanged
        }
        let imageRevision = try copyRevision(at: image)
        let memoRevision = try copyRevision(at: candidate.memoURL)
        guard contentIdentity(for: imageRevision) == candidate.imageIdentity,
              contentIdentity(for: memoRevision) == candidate.memoIdentity else {
            throw RepositoryError.copySourceChanged
        }

        let destinationMemo = image.deletingPathExtension()
            .appendingPathExtension(candidate.memoURL.pathExtension)
        let destinationRecord = recordURL(for: image)
        let sourceMemo = candidate.memoURL.standardizedFileURL.resolvingSymlinksInPath()
        let memoAlreadyAdjacent = sourceMemo == destinationMemo.standardizedFileURL.resolvingSymlinksInPath()
        let fm = FileManager.default
        guard !fm.fileExists(atPath: destinationRecord.path),
              memoAlreadyAdjacent || !fm.fileExists(atPath: destinationMemo.path) else {
            let occupied = fm.fileExists(atPath: destinationRecord.path)
                ? destinationRecord : destinationMemo
            throw RepositoryError.copyDestinationExists(occupied.lastPathComponent)
        }

        let staging = image.deletingLastPathComponent()
            .appendingPathComponent(".voice-memo-reassociation-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        let stagedMemo = staging.appendingPathComponent(destinationMemo.lastPathComponent)
        if !memoAlreadyAdjacent {
            try copyIO.copy(sourceMemo, stagedMemo)
            guard candidate.memoIdentity.sha256
                == (try SourceImageRevisionCaptureIO.system.hash(stagedMemo)).lowercaseHexString else {
                throw RepositoryError.copySourceChanged
            }
        }

        let updated = VoiceMemoCompanionRecord(
            profileIdentifier: record.profileIdentifier,
            imageFilename: image.lastPathComponent,
            memoFilename: destinationMemo.lastPathComponent,
            imageIdentity: candidate.imageIdentity,
            memoIdentity: candidate.memoIdentity,
            provenance: .exactReassociation,
            imageDiscoveryHint: discoveryHint(for: image, revision: imageRevision)
        )
        let updatedBytes = try mergedRecoveryRecordBytes(original: relationshipBytes, updated: updated)
        let stagedRecord = staging.appendingPathComponent(destinationRecord.lastPathComponent)
        try updatedBytes.write(to: stagedRecord, options: .atomic)

        try Task.checkCancellation()
        guard try Data(contentsOf: candidate.relationshipURL) == relationshipBytes,
              contentIdentity(for: try copyRevision(at: image)) == candidate.imageIdentity,
              contentIdentity(for: try copyRevision(at: sourceMemo)) == candidate.memoIdentity,
              !fm.fileExists(atPath: destinationRecord.path),
              memoAlreadyAdjacent || !fm.fileExists(atPath: destinationMemo.path) else {
            throw RepositoryError.copySourceChanged
        }

        var installed: [URL] = []
        let association = VoiceMemoAssociation(
            profileIdentifier: record.profileIdentifier,
            imageURL: VoiceMemoAssociationService.canonicalURL(image),
            memoURL: VoiceMemoAssociationService.canonicalURL(destinationMemo)
        )
        do {
            if !memoAlreadyAdjacent {
                try copyIO.install(stagedMemo, destinationMemo)
                installed.append(destinationMemo)
            }
            try copyIO.install(stagedRecord, destinationRecord)
            installed.append(destinationRecord)
            guard try Data(contentsOf: destinationRecord) == updatedBytes,
                  contentIdentity(for: try copyRevision(at: destinationMemo)) == candidate.memoIdentity,
                  try lookup(for: image) == .available(association) else {
                throw RepositoryError.copySourceChanged
            }
        } catch {
            var residuals: [String] = []
            for destination in installed.reversed() {
                do { try copyIO.remove(destination) }
                catch { residuals.append(destination.path) }
            }
            if !residuals.isEmpty { throw RepositoryError.copyRollbackFailed(residuals) }
            throw error
        }

        return ReassociationReceipt(
            association: association,
            sourceRelationshipURL: candidate.relationshipURL,
            sourceMemoURL: candidate.memoURL
        )
    }

    /// Writes durable relationships only after both copy jobs completed successfully on the same
    /// destination leg. All deterministic validation completes before the first record is written,
    /// and an I/O failure rolls earlier records back to their exact prior bytes.
    @discardableResult
    func saveImportedAssociations(
        _ associations: [VoiceMemoAssociation],
        results: [ImportCopyService.CopyResult]
    ) throws -> Int {
        let successful = results.flatMap { result in
            successfulDestinations(for: result).map {
                (VoiceMemoAssociationService.canonicalURL(result.source), $0.standardizedFileURL)
            }
        }
        let destinationsBySource = Dictionary(grouping: successful, by: \.0).mapValues { $0.map(\.1) }
        var prepared: [(record: VoiceMemoCompanionRecord, url: URL)] = []

        for association in associations {
            let imageSource = VoiceMemoAssociationService.canonicalURL(association.imageURL)
            guard let imageDestinations = destinationsBySource[imageSource] else { continue }
            let memoSource = VoiceMemoAssociationService.canonicalURL(association.memoURL)
            let memoDestinations = destinationsBySource[memoSource] ?? []

            for imageDestination in imageDestinations {
                let imageStem = imageDestination.deletingPathExtension().lastPathComponent
                let candidates = memoDestinations.filter {
                    $0.deletingLastPathComponent() == imageDestination.deletingLastPathComponent()
                        && $0.deletingPathExtension().lastPathComponent == imageStem
                }
                guard candidates.count == 1, let memoDestination = candidates.first else {
                    throw RepositoryError.ambiguousImportedDestination(imageDestination.lastPathComponent)
                }
                try Self.validateFilename(imageDestination.lastPathComponent)
                try Self.validateFilename(memoDestination.lastPathComponent)
                guard FileManager.default.fileExists(atPath: imageDestination.path),
                      FileManager.default.fileExists(atPath: memoDestination.path) else {
                    throw RepositoryError.memoMissing(memoDestination.lastPathComponent)
                }
                prepared.append((
                    try identityRecord(
                        profileIdentifier: association.profileIdentifier,
                        imageURL: imageDestination,
                        memoURL: memoDestination,
                        provenance: .capturedAssociation
                    ),
                    recordURL(for: imageDestination)
                ))
            }
        }

        let grouped = Dictionary(grouping: prepared, by: { $0.url.standardizedFileURL })
        let unique = try grouped.keys.sorted(by: { $0.path < $1.path }).map { url in
            let records = grouped[url] ?? []
            guard let first = records.first, records.allSatisfy({ $0.record == first.record }) else {
                throw RepositoryError.ambiguousImportedDestination(url.lastPathComponent)
            }
            return first
        }
        try writeBatchWithRollback(unique)
        for entry in unique {
            let imageURL = entry.url.deletingLastPathComponent().appendingPathComponent(entry.record.imageFilename)
            NotificationCenter.default.post(name: MetadataSidecarService.voiceMemoTranscriptDidChange, object: imageURL.standardizedFileURL)
        }
        return unique.count
    }

    func planningArtifacts(for imageURL: URL) throws -> [RenamePlanningAssociatedArtifact] {
        var referenceCountsByFolder: [URL: [URL: Int]] = [:]
        return try planningArtifacts(for: imageURL, referenceCountsByFolder: &referenceCountsByFolder)
    }

    /// Batch form: memo reference counts are computed once per folder and reused for every
    /// photo in the request instead of re-reading every relationship record per photo.
    func planningArtifacts(
        for imageURL: URL,
        referenceCountsByFolder: inout [URL: [URL: Int]]
    ) throws -> [RenamePlanningAssociatedArtifact] {
        switch try lookup(for: imageURL) {
        case .none:
            return []
        case .missing(let record):
            throw RepositoryError.memoMissing(record.memoFilename)
        case .available(let association):
            let folderURL = imageURL.deletingLastPathComponent().standardizedFileURL
            let counts: [URL: Int]
            if let cached = referenceCountsByFolder[folderURL] {
                counts = cached
            } else {
                counts = try memoReferenceCounts(in: folderURL)
                referenceCountsByFolder[folderURL] = counts
            }
            let referenceCount = counts[VoiceMemoAssociationService.canonicalURL(association.memoURL)] ?? 0
            guard referenceCount == 1 else {
                throw RepositoryError.sharedMemoRequiresGroupAction(
                    association.memoURL.lastPathComponent
                )
            }
            return [association.renameArtifact, recordRenameArtifact(for: imageURL)]
        }
    }

    /// Includes an absent relationship destination too: adopting an orphan record would silently
    /// link a new duplicate to unrelated audio. WAV names are reserved only for proven memos.
    func copyDestinationURLs(for sourceImageURL: URL, to destinationImageURL: URL) throws -> [URL] {
        var destinations = [destinationImageURL, recordURL(for: destinationImageURL)]
        if let association = try copyAssociation(for: sourceImageURL) {
            destinations.append(copyMemoDestination(for: association, imageURL: destinationImageURL))
        }
        return destinations
    }

    /// Copies a photo plus its proven voice memo as a synchronous transaction. Shared source
    /// memos become independent copies; no source record or audio is moved or rewritten.
    /// Callers serialize this operation. Cancellation can abandon private staging, while the
    /// installation/rollback phase is synchronous and non-cancellable once it begins.
    func copyImagePreservingCompanion(from sourceImageURL: URL, to destinationImageURL: URL) throws {
        let imageRevision = try copyRevision(at: sourceImageURL)
        let originalRecord = try copyRecordBytes(for: sourceImageURL)
        let association = try copyAssociation(for: sourceImageURL)
        let memoRevision = try association.map { try copyRevision(at: $0.memoURL) }
        let recordDestination = recordURL(for: destinationImageURL)
        let memoDestination = association.map { copyMemoDestination(for: $0, imageURL: destinationImageURL) }
        let destinations = [destinationImageURL, recordDestination] + [memoDestination].compactMap { $0 }
        let fm = FileManager.default
        for destination in destinations where fm.fileExists(atPath: destination.path) {
            throw RepositoryError.copyDestinationExists(destination.lastPathComponent)
        }
        guard Set(destinations.map(\.standardizedFileURL)).count == destinations.count else {
            throw RepositoryError.invalidRecord
        }

        let staging = destinationImageURL.deletingLastPathComponent()
            .appendingPathComponent(".voice-memo-copy-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        let stagedImage = staging.appendingPathComponent(destinationImageURL.lastPathComponent)
        try copyIO.copy(sourceImageURL, stagedImage)
        var prepared = [(stagedImage, destinationImageURL)]
        if let association, let memoDestination {
            let stagedMemo = staging.appendingPathComponent(memoDestination.lastPathComponent)
            try copyIO.copy(association.memoURL, stagedMemo)
            let record = VoiceMemoCompanionRecord(
                profileIdentifier: association.profileIdentifier,
                imageFilename: destinationImageURL.lastPathComponent,
                memoFilename: memoDestination.lastPathComponent,
                imageIdentity: contentIdentity(for: imageRevision),
                memoIdentity: memoRevision.map { contentIdentity(for: $0) },
                provenance: .capturedAssociation
            )
            let stagedRecord = staging.appendingPathComponent(recordDestination.lastPathComponent)
            try encoded(record).write(to: stagedRecord, options: .atomic)
            prepared.append((stagedMemo, memoDestination))
            prepared.append((stagedRecord, recordDestination))
        }

        // Neither path nor modification time alone proves which bytes were copied. Reuse the
        // revision service's streaming hash and stat checks, and verify the staged bytes too.
        // A changed record is rejected even if it happens to resolve to equivalent filenames.
        guard try imageRevision.matches(copyRevision(at: sourceImageURL)),
              imageRevision.digest == (try SourceImageRevisionCaptureIO.system.hash(stagedImage)),
              originalRecord == (try copyRecordBytes(for: sourceImageURL)),
              association == (try copyAssociation(for: sourceImageURL)) else {
            throw RepositoryError.copySourceChanged
        }
        if let association, let memoRevision, let memoDestination {
            let stagedMemo = staging.appendingPathComponent(memoDestination.lastPathComponent)
            guard try memoRevision.matches(copyRevision(at: association.memoURL)),
                  memoRevision.digest == (try SourceImageRevisionCaptureIO.system.hash(stagedMemo)) else {
                throw RepositoryError.copySourceChanged
            }
        }
        // Sample again after the last hash so edits during verification are also rejected.
        guard try imageRevision.snapshot.matches(copyFileSnapshot(at: sourceImageURL)),
              originalRecord == (try copyRecordBytes(for: sourceImageURL)),
              association == (try copyAssociation(for: sourceImageURL)) else {
            throw RepositoryError.copySourceChanged
        }
        if let association, let memoRevision {
            guard try memoRevision.snapshot.matches(copyFileSnapshot(at: association.memoURL)) else {
                throw RepositoryError.copySourceChanged
            }
        }
        for destination in destinations where fm.fileExists(atPath: destination.path) {
            throw RepositoryError.copyDestinationExists(destination.lastPathComponent)
        }

        var installed: [URL] = []
        do {
            for (source, destination) in prepared {
                try copyIO.install(source, destination)
                installed.append(destination)
            }
            // An unassociated copy has no record to install exclusively. Reject a late orphan
            // instead of letting lookup silently adopt it; rollback never deletes that record.
            if association == nil, fm.fileExists(atPath: recordDestination.path) {
                throw RepositoryError.copyDestinationExists(recordDestination.lastPathComponent)
            }
        } catch {
            var residuals: [String] = []
            for destination in installed.reversed() {
                do { try copyIO.remove(destination) }
                catch { residuals.append(destination.path) }
            }
            if !residuals.isEmpty { throw RepositoryError.copyRollbackFailed(residuals) }
            throw error
        }
    }

    fileprivate struct CopyRevision: Sendable {
        let snapshot: SourceImageRevisionFileSnapshot
        let digest: Data

        func matches(_ other: Self) -> Bool {
            snapshot.matches(other.snapshot) && digest == other.digest
        }
    }

    private struct RecoveryContext {
        let imageURL: URL
        let candidateURL: URL
        let destinationURL: URL
        let record: VoiceMemoCompanionRecord
        let recordBytes: Data
        let imageRevision: CopyRevision
        let candidateRevision: CopyRevision
        let candidateIdentity: VoiceMemoCompanionContentIdentity
        let kind: RecoveryKind
        let invalidatesTranscript: Bool
    }

    private func recoveryContext(candidateURL: URL, imageURL: URL) throws -> RecoveryContext {
        let image = imageURL.standardizedFileURL
        let candidate = candidateURL.standardizedFileURL
        guard candidate.pathExtension.lowercased() == "wav" else {
            throw RepositoryError.unsafeMemoFile(candidate.lastPathComponent)
        }
        let values = try URL(fileURLWithPath: candidate.path).resourceValues(forKeys: [
            .isRegularFileKey, .isSymbolicLinkKey,
        ])
        guard values.isRegularFile == true, values.isSymbolicLink != true else {
            throw RepositoryError.unsafeMemoFile(candidate.lastPathComponent)
        }
        let record: VoiceMemoCompanionRecord
        switch try lookup(for: image) {
        case .missing(let missing): record = missing
        case .available: throw RepositoryError.recoveryNotNeeded
        case .none: throw RepositoryError.invalidRecord
        }
        let recordBytes = try recordIO.read(from: recordURL(for: image))
        let imageRevision = try copyRevision(at: image)
        let candidateRevision = try copyRevision(at: candidate)
        let identity = contentIdentity(for: candidateRevision)
        let capturedImageIdentity = contentIdentity(for: imageRevision)
        let hasCompleteHistoricalIdentity = record.imageIdentity != nil && record.memoIdentity != nil
        let kind: RecoveryKind = record.imageIdentity == capturedImageIdentity
            && record.memoIdentity == identity
            ? .exactRecovery
            : .explicitReplacement(previousIdentityAvailable: hasCompleteHistoricalIdentity)
        let destination = image.deletingLastPathComponent()
            .appendingPathComponent(record.memoFilename)
        return RecoveryContext(
            imageURL: image,
            candidateURL: candidate,
            destinationURL: destination,
            record: record,
            recordBytes: recordBytes,
            imageRevision: imageRevision,
            candidateRevision: candidateRevision,
            candidateIdentity: identity,
            kind: kind,
            invalidatesTranscript: kind != .exactRecovery
        )
    }

    private func copyFileSnapshot(at url: URL) throws -> SourceImageRevisionFileSnapshot {
        // Construct a fresh URL to avoid reusing Foundation's cached resource values.
        try SourceImageRevisionCaptureIO.system.snapshot(URL(fileURLWithPath: url.path))
    }

    private func copyRevision(at url: URL) throws -> CopyRevision {
        // Same stat-hash-stat transaction as before, on this exact (non-canonicalized) path so a
        // symbolic-link leaf is still refused. An unchanged, settled stat identity answers from
        // the digest cache; any change in file ID, size, mtime or ctime re-reads the bytes.
        let verified: SourceImageRevisionVerifiedDigest
        do {
            verified = try revisionCapture.verifiedDigestSynchronously(
                at: URL(fileURLWithPath: url.path), canonicalize: false)
        } catch SourceImageRevisionError.sourceChangedDuringHash {
            throw RepositoryError.copySourceChanged
        }
        return CopyRevision(snapshot: verified.snapshot, digest: verified.digest)
    }

    private func contentIdentity(for revision: CopyRevision) -> VoiceMemoCompanionContentIdentity {
        VoiceMemoCompanionContentIdentity(
            byteCount: revision.snapshot.byteCount,
            sha256: revision.digest.lowercaseHexString
        )
    }

    private func identityRecord(
        profileIdentifier: String,
        imageURL: URL,
        memoURL: URL,
        provenance: VoiceMemoCompanionProvenance
    ) throws -> VoiceMemoCompanionRecord {
        let imageRevision = try copyRevision(at: imageURL)
        return VoiceMemoCompanionRecord(
            profileIdentifier: profileIdentifier,
            imageFilename: imageURL.lastPathComponent,
            memoFilename: memoURL.lastPathComponent,
            imageIdentity: contentIdentity(for: imageRevision),
            memoIdentity: contentIdentity(for: try copyRevision(at: memoURL)),
            provenance: provenance,
            imageDiscoveryHint: discoveryHint(for: imageURL, revision: imageRevision)
        )
    }

    private func mergedRecoveryRecordBytes(
        original: Data,
        updated: VoiceMemoCompanionRecord
    ) throws -> Data {
        guard var object = try JSONSerialization.jsonObject(with: original) as? [String: Any],
              let known = try JSONSerialization.jsonObject(with: encoded(updated)) as? [String: Any] else {
            throw RepositoryError.invalidRecord
        }
        for (key, value) in known { object[key] = value }
        // Remove the obsolete approval marker when rewriting a legacy relationship.
        object.removeValue(forKey: "approvedTranscriptMemoSHA256")
        return try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    }

    private func copyRecordBytes(for imageURL: URL) throws -> Data? {
        let record = recordURL(for: imageURL)
        guard FileManager.default.fileExists(atPath: record.path) else { return nil }
        return try Data(contentsOf: record)
    }

    private func copyAssociation(for imageURL: URL) throws -> VoiceMemoAssociation? {
        switch try lookup(for: imageURL) {
        case .none: return nil
        case .available(let association): return association
        case .missing(let record): throw RepositoryError.memoMissing(record.memoFilename)
        }
    }

    private func requireOwnedRegularMemo(
        _ association: VoiceMemoAssociation,
        sourceImageURL: URL
    ) throws {
        let record = try loadRecord(at: recordURL(for: sourceImageURL), expectedImageFilename: nil)
        let memoFilename = effectiveMemoFilename(
            for: record,
            currentImageFilename: sourceImageURL.lastPathComponent
        )
        let memoEntry = sourceImageURL.deletingLastPathComponent().appendingPathComponent(memoFilename)
        let uncachedMemoEntry = URL(fileURLWithPath: memoEntry.path)
        let values = try uncachedMemoEntry.resourceValues(forKeys: [
            .isRegularFileKey,
            .isSymbolicLinkKey
        ])
        guard values.isRegularFile == true,
              values.isSymbolicLink != true,
              association.memoURL.deletingLastPathComponent()
                == VoiceMemoAssociationService.canonicalURL(sourceImageURL.deletingLastPathComponent()) else {
            throw RepositoryError.unsafeMemoFile(memoFilename)
        }
    }

    /// Shared source memos receive an image-specific name at the destination. This lets a
    /// sequential RAW+JPEG move preserve independent copies without the first consuming the
    /// second photo's WAV name. Existing destination audio is never reused by filename alone.
    func moveDestinationURLs(for sourceImageURL: URL, to destinationImageURL: URL) throws -> [URL] {
        let companion = try moveCompanion(for: sourceImageURL, to: destinationImageURL)
        return [destinationImageURL, recordURL(for: destinationImageURL)]
            + [companion?.destinationMemo].compactMap { $0 }
    }

    struct MoveReceipt: Sendable {
        /// Committed moves remain successes. These private original-byte backups need cleanup
        /// after a failed post-commit deletion; callers must report the exact paths separately.
        let cleanupResidualURLs: [URL]
    }

    /// Moves the photo, its proven memo, and its rewritten relationship as one transaction.
    /// Shared source WAVs are copied; exclusive WAVs move. The optional tail lets a caller
    /// transact additional artifacts, provided it rolls back its own partial changes if it
    /// throws. Cancellation may discard preparation; installation and rollback do not suspend.
    @discardableResult
    func moveImagePreservingCompanion(
        from sourceImageURL: URL,
        to destinationImageURL: URL,
        additionalChanges: () throws -> Void = {}
    ) throws -> MoveReceipt {
        let fm = FileManager.default
        let sourceRecord = recordURL(for: sourceImageURL)
        let destinationRecord = recordURL(for: destinationImageURL)
        let originalRecord = try copyRecordBytes(for: sourceImageURL)
        let imageRevision = try copyRevision(at: sourceImageURL)
        let companion = try moveCompanion(for: sourceImageURL, to: destinationImageURL)
        let memoRevision = try companion.map { try copyRevision(at: $0.association.memoURL) }
        let destinations = [destinationImageURL, destinationRecord]
            + [companion?.destinationMemo].compactMap { $0 }
        try requireAvailableMoveDestinations(destinations)

        let staging = destinationImageURL.deletingLastPathComponent()
            .appendingPathComponent(".voice-memo-move-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        let stagedRecord = staging.appendingPathComponent("relationship.json")
        let stagedImage = staging.appendingPathComponent("image")
        let stagedMemo = staging.appendingPathComponent("memo.wav")
        try copyIO.copy(sourceImageURL, stagedImage)
        if let companion {
            try copyIO.copy(companion.association.memoURL, stagedMemo)
            guard try memoRevision?.digest == SourceImageRevisionCaptureIO.system.hash(stagedMemo) else {
                throw RepositoryError.copySourceChanged
            }
            let record = VoiceMemoCompanionRecord(
                profileIdentifier: companion.association.profileIdentifier,
                imageFilename: destinationImageURL.lastPathComponent,
                memoFilename: companion.destinationMemo.lastPathComponent,
                imageIdentity: contentIdentity(for: imageRevision),
                memoIdentity: memoRevision.map { contentIdentity(for: $0) },
                provenance: .capturedAssociation
            )
            try encoded(record).write(to: stagedRecord, options: .atomic)
        }

        guard try imageRevision.matches(copyRevision(at: sourceImageURL)),
              imageRevision.digest == (try SourceImageRevisionCaptureIO.system.hash(stagedImage)),
              originalRecord == (try copyRecordBytes(for: sourceImageURL)),
              companion == (try moveCompanion(for: sourceImageURL, to: destinationImageURL)) else {
            throw RepositoryError.copySourceChanged
        }
        if let companion, let memoRevision {
            guard try memoRevision.matches(copyRevision(at: companion.association.memoURL)) else {
                throw RepositoryError.copySourceChanged
            }
        }
        guard try imageRevision.snapshot.matches(copyFileSnapshot(at: sourceImageURL)),
              originalRecord == (try copyRecordBytes(for: sourceImageURL)),
              companion == (try moveCompanion(for: sourceImageURL, to: destinationImageURL)) else {
            throw RepositoryError.copySourceChanged
        }
        try requireAvailableMoveDestinations(destinations)
        try Task.checkCancellation()

        // Foundation moveItem copies then removes across volumes, and can throw after creating a
        // destination. Avoid that ambiguous state entirely: stage verified destination copies,
        // retire sources with same-directory renames, then install only same-volume staged files.
        // Keep retirement backups if recovery fails; their names are never mistaken for records.
        let recordBackup = sourceImageURL.deletingLastPathComponent()
            .appendingPathComponent(".voice-memo-move-backup-\(UUID().uuidString)")
        let imageBackup = sourceImageURL.deletingLastPathComponent()
            .appendingPathComponent(".voice-memo-move-backup-\(UUID().uuidString)")
        let memoBackup = sourceImageURL.deletingLastPathComponent()
            .appendingPathComponent(".voice-memo-move-backup-\(UUID().uuidString)")
        var recordRetired = false
        var imageRetired = false
        var memoRetired = false
        var imageInstalled = false
        var memoInstalled = false
        var recordInstalled = false
        do {
            if companion != nil {
                try copyIO.install(sourceRecord, recordBackup)
                recordRetired = true
                guard try Data(contentsOf: recordBackup) == originalRecord else {
                    throw RepositoryError.copySourceChanged
                }
            }
            try copyIO.install(sourceImageURL, imageBackup)
            imageRetired = true
            if let companion, !companion.isShared {
                try copyIO.install(companion.association.memoURL, memoBackup)
                memoRetired = true
            }
            // Retiring closes the source-name race: validate the actual original bytes now held
            // in our backups before committing or deleting them. An external write immediately
            // before a retirement rename must be restored, never discarded for an older copy.
            guard try imageRevision.matches(copyRevision(at: imageBackup)) else {
                throw RepositoryError.copySourceChanged
            }
            if let companion, let memoRevision {
                guard try memoRevision.matches(copyRevision(
                    at: memoRetired ? memoBackup : companion.association.memoURL
                )) else {
                    throw RepositoryError.copySourceChanged
                }
            }
            try copyIO.install(stagedImage, destinationImageURL)
            imageInstalled = true
            if let companion {
                try copyIO.install(stagedMemo, companion.destinationMemo)
                memoInstalled = true
                try copyIO.install(stagedRecord, destinationRecord)
                recordInstalled = true
            } else if fm.fileExists(atPath: destinationRecord.path)
                || fm.fileExists(atPath: sourceRecord.path) {
                throw RepositoryError.copySourceChanged
            }
            try additionalChanges()
        } catch {
            var recovery: [String] = []
            if recordInstalled {
                do { try copyIO.remove(destinationRecord) }
                catch { recovery.append(destinationRecord.path) }
            }
            if memoInstalled, let companion {
                do { try copyIO.remove(companion.destinationMemo) }
                catch { recovery.append(companion.destinationMemo.path) }
            }
            if imageInstalled {
                do { try copyIO.remove(destinationImageURL) }
                catch { recovery.append(destinationImageURL.path) }
            }
            if memoRetired, let companion {
                do { try copyIO.install(memoBackup, companion.association.memoURL) }
                catch { recovery.append(memoBackup.path) }
            }
            if imageRetired {
                do { try copyIO.install(imageBackup, sourceImageURL) }
                catch { recovery.append(imageBackup.path) }
            }
            if recordRetired {
                do { try copyIO.install(recordBackup, sourceRecord) }
                catch { recovery.append(recordBackup.path) }
            }
            if !recovery.isEmpty { throw RepositoryError.moveRollbackFailed(recovery) }
            throw error
        }
        // The installed bundle is authoritative. Report retained original bytes separately;
        // throwing here would incorrectly label a fully committed photo as still unmoved.
        var cleanupResiduals: [URL] = []
        var retiredBackups = [imageBackup]
        if recordRetired { retiredBackups.append(recordBackup) }
        if memoRetired { retiredBackups.append(memoBackup) }
        for backup in retiredBackups {
            do { try copyIO.remove(backup) }
            catch { cleanupResiduals.append(backup) }
        }
        return MoveReceipt(cleanupResidualURLs: cleanupResiduals)
    }

    /// A proven memo is trashed with its photo in one visible recoverable folder. Shared
    /// audio and shared XMP are copied, so deleting one RAW/JPEG never consumes the
    /// remaining variant's companions. Restore the whole folder from Finder Trash, then open
    /// that folder in Photo Agent; filenames and the hidden metadata hierarchy remain intact.
    /// This is a synchronous rollback transaction, not a process-crash-atomic multi-file move.
    func trashImagePreservingCompanion(
        at imageURL: URL,
        using handler: any ImageTrashHandling
    ) throws {
        let fm = FileManager.default
        let recordURL = recordURL(for: imageURL)
        if try trashCarrierExists(at: recordURL),
           try fm.attributesOfItem(atPath: recordURL.path)[.type] as? FileAttributeType != .typeRegular {
            throw RepositoryError.unsafeTrashCarrier(recordURL.path)
        }
        // Keep the old direct path for photos without a persisted relationship, including
        // callers with virtual URLs. Malformed or unavailable saved relationships fail closed.
        guard let companion = try moveCompanion(for: imageURL, to: imageURL) else {
            // Sidecars left behind would silently attach to a later photo with the same name,
            // so trash the ones this photo owns exclusively alongside it. Decide ownership
            // before the photo leaves the folder.
            let ownedSidecars = Self.exclusivelyOwnedSidecars(of: imageURL)
            try handler.trashItem(at: imageURL)
            for sidecar in ownedSidecars {
                do {
                    try handler.trashItem(at: sidecar)
                } catch {
                    // The photo is already in the Trash; a stranded sidecar is not a reason
                    // to report the photo itself as not deleted.
                    voiceMemoTrashLog.error("Could not trash sidecar \(sidecar.lastPathComponent, privacy: .private): \(error.localizedDescription, privacy: .private)")
                }
            }
            return
        }
        let folder = imageURL.deletingLastPathComponent()
        let bundle = folder.appendingPathComponent(
            "\(String(imageURL.lastPathComponent.prefix(60))) Photo Agent Trash \(UUID().uuidString)",
            isDirectory: true
        )
        let originalReferenceCount = try memoReferenceCount(to: companion.association.memoURL, in: folder)
        guard companion.isShared == (originalReferenceCount > 1) else { throw RepositoryError.copySourceChanged }
        let originalSiblings = try trashSiblingImages(for: imageURL)
        struct Carrier {
            let source: URL
            let destination: URL
            let shared: Bool
            let revision: CopyRevision
        }
        var carriers: [Carrier] = []
        func append(_ source: URL, relativePath: String, shared: Bool) throws {
            let attributes = try fm.attributesOfItem(atPath: source.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  source.resolvingSymlinksInPath().deletingLastPathComponent().path
                    == source.deletingLastPathComponent().resolvingSymlinksInPath().path else {
                throw RepositoryError.unsafeTrashCarrier(source.path)
            }
            carriers.append(Carrier(source: source, destination: bundle.appendingPathComponent(relativePath),
                                    shared: shared, revision: try copyRevision(at: source)))
        }
        try append(imageURL, relativePath: imageURL.lastPathComponent, shared: false)
        try append(recordURL, relativePath: recordURL.lastPathComponent, shared: false)
        try append(companion.association.memoURL,
                   relativePath: companion.association.memoURL.lastPathComponent, shared: companion.isShared)
        let xmp = imageURL.deletingPathExtension().appendingPathExtension("xmp")
        if try trashCarrierExists(at: xmp) {
            guard try fm.attributesOfItem(atPath: xmp.path)[.type] as? FileAttributeType == .typeRegular else {
                throw RepositoryError.unsafeTrashCarrier(xmp.path)
            }
            // Trash preserves opaque XMP bytes without interpreting or rewriting them.
            // Even unreadable metadata must remain recoverable with the original photo.
            try append(xmp, relativePath: xmp.lastPathComponent, shared: !originalSiblings.isEmpty)
        }
        let metadataFolder = folder.appendingPathComponent(MetadataSidecarService.sidecarDirectoryName)
        if try trashCarrierExists(at: metadataFolder) {
            guard try fm.attributesOfItem(atPath: metadataFolder.path)[.type] as? FileAttributeType == .typeDirectory else {
                throw RepositoryError.unsafeTrashCarrier(metadataFolder.path)
            }
            for source in MetadataSidecarService().relocationDestinationURLs(for: imageURL, in: folder) {
                guard try trashCarrierExists(at: source) else { continue }
                guard try fm.attributesOfItem(atPath: source.path)[.type] as? FileAttributeType == .typeRegular else {
                    throw RepositoryError.unsafeTrashCarrier(source.path)
                }
                // Preserve all fields, including newer opaque extensions; only reject malformed
                // carriers rather than silently dropping them or traversing linked directories.
                guard let json = (try? JSONSerialization.jsonObject(with: Data(contentsOf: source))) as? [String: Any],
                      let declaredOwner = json["sourceFile"] as? String,
                      !declaredOwner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      declaredOwner != ".", declaredOwner != "..",
                      !declaredOwner.contains("/"), !declaredOwner.contains("\\") else {
                    throw RepositoryError.unsafeTrashCarrier(source.path)
                }
                let isCurrent = source.lastPathComponent == "\(imageURL.lastPathComponent).meta.json"
                guard declaredOwner == imageURL.lastPathComponent else {
                    if isCurrent { throw RepositoryError.unsafeTrashCarrier(source.path) }
                    // A basename fallback can belong to another variant. Its owner, not
                    // the shared stem, controls which photo may consume or adopt it.
                    continue
                }
                try append(source, relativePath: "\(MetadataSidecarService.sidecarDirectoryName)/\(source.lastPathComponent)",
                           shared: false)
            }
        }
        guard Set(carriers.map { $0.source.standardizedFileURL }).count == carriers.count,
              Set(carriers.map { $0.destination.standardizedFileURL }).count == carriers.count else {
            throw RepositoryError.invalidRecord
        }
        try Task.checkCancellation()
        try fm.createDirectory(at: bundle, withIntermediateDirectories: false)
        var retired: [Carrier] = []
        var trashEntered = false
        do {
            for carrier in carriers {
                try fm.createDirectory(at: carrier.destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                if carrier.shared {
                    try copyIO.copy(carrier.source, carrier.destination)
                    guard try carrier.revision.digest == SourceImageRevisionCaptureIO.system.hash(carrier.destination) else {
                        throw RepositoryError.copySourceChanged
                    }
                }
            }
            guard try originalSiblings == trashSiblingImages(for: imageURL),
                  originalReferenceCount == (try memoReferenceCount(to: companion.association.memoURL, in: folder)) else {
                throw RepositoryError.copySourceChanged
            }
            for carrier in carriers {
                guard try carrier.revision.matches(copyRevision(at: carrier.source)) else {
                    throw RepositoryError.copySourceChanged
                }
            }
            try Task.checkCancellation()
            for carrier in carriers where !carrier.shared {
                do {
                    try copyIO.install(carrier.source, carrier.destination)
                    retired.append(carrier)
                } catch {
                    // Same-volume rename may have committed before a wrapper reports failure.
                    if !fm.fileExists(atPath: carrier.source.path), fm.fileExists(atPath: carrier.destination.path) {
                        retired.append(carrier)
                    }
                    throw error
                }
                guard try carrier.revision.matches(copyRevision(at: carrier.destination)) else {
                    throw RepositoryError.copySourceChanged
                }
            }
            // Our relationship and photo are now inside the private bundle, so the expected
            // source reference count falls by one. Catch a new shared owner before Trash.
            guard try originalSiblings == trashSiblingImages(for: imageURL),
                  originalReferenceCount - 1 == (try memoReferenceCount(to: companion.association.memoURL, in: folder)) else {
                throw RepositoryError.copySourceChanged
            }
            for carrier in carriers {
                guard try carrier.revision.matches(copyRevision(at: carrier.shared ? carrier.source : carrier.destination)) else {
                    throw RepositoryError.copySourceChanged
                }
            }
            try Task.checkCancellation()
            trashEntered = true
            try handler.trashItem(at: bundle)
        } catch {
            // Never delete or recreate contents after an ambiguous Trash result. Finder may
            // already hold the only original-byte bundle; its identity is the recovery evidence.
            if trashEntered && !fm.fileExists(atPath: bundle.path) {
                throw RepositoryError.trashOutcomeUncertain(bundle.path)
            }
            var recovery: [String] = []
            for carrier in retired.reversed() {
                do { try copyIO.install(carrier.destination, carrier.source) }
                catch { recovery.append(carrier.destination.path) }
            }
            if recovery.isEmpty {
                do { try copyIO.remove(bundle) }
                catch { recovery.append(bundle.path) }
            }
            if !recovery.isEmpty { throw RepositoryError.trashRollbackFailed(recovery) }
            throw error
        }
    }

    /// The `.xmp` and editorial JSON sidecars that belong only to `imageURL`. The stem-named
    /// `.xmp` (IMG_1.xmp) is shared by a RAW+JPEG pair, so it is kept while any same-stem
    /// photo remains. A JSON record is included only when it declares this photo as its owner.
    /// Anything ambiguous, linked, or unreadable is left in place.
    static func exclusivelyOwnedSidecars(of imageURL: URL) -> [URL] {
        let fm = FileManager.default
        let folder = imageURL.deletingLastPathComponent()
        func isRegularFile(_ url: URL) -> Bool {
            (try? fm.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeRegular
        }
        var owned: [URL] = []
        let xmp = XMPSidecarService().sidecarURL(for: imageURL)
        if xmp.standardizedFileURL != imageURL.standardizedFileURL,
           isRegularFile(xmp),
           (try? PhotoSidecarOwnership.hasSurvivingStemSibling(of: imageURL, in: folder)) == false {
            owned.append(xmp)
        }
        for record in MetadataSidecarService().relocationDestinationURLs(for: imageURL, in: folder)
        where isRegularFile(record) {
            guard let data = try? Data(contentsOf: record),
                  let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  json["sourceFile"] as? String == imageURL.lastPathComponent else { continue }
            owned.append(record)
        }
        return owned
    }

    private func trashCarrierExists(at url: URL) throws -> Bool {
        do {
            _ = try FileManager.default.attributesOfItem(atPath: url.path)
            return true
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError) {
            return false
        }
    }

    private func trashSiblingImages(for imageURL: URL) throws -> Set<URL> {
        let source = imageURL.standardizedFileURL
        let stem = imageURL.deletingPathExtension().lastPathComponent.lowercased()
        return Set(try FileManager.default.contentsOfDirectory(
            at: imageURL.deletingLastPathComponent(), includingPropertiesForKeys: nil
        ).filter {
            $0.standardizedFileURL != source && SupportedImageFormats.isSupported(url: $0)
                && $0.deletingPathExtension().lastPathComponent.lowercased() == stem
        }.map(\.standardizedFileURL))
    }

    private struct MoveCompanion: Equatable {
        let association: VoiceMemoAssociation
        let destinationMemo: URL
        let isShared: Bool
    }

    private func moveCompanion(for source: URL, to destination: URL) throws -> MoveCompanion? {
        guard let association = try copyAssociation(for: source) else { return nil }
        // Lookup resolves canonical URLs for identity. Moving that canonical target would consume
        // an external file if the saved folder entry were a symlink, leaving the link dangling.
        // Moves require ownership of a regular adjacent entry, not merely readable linked bytes.
        let record = try loadRecord(at: recordURL(for: source), expectedImageFilename: nil)
        let memoFilename = effectiveMemoFilename(for: record, currentImageFilename: source.lastPathComponent)
        let memoEntry = source.deletingLastPathComponent().appendingPathComponent(memoFilename)
        let attributes = try FileManager.default.attributesOfItem(atPath: memoEntry.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              association.memoURL.deletingLastPathComponent()
                == VoiceMemoAssociationService.canonicalURL(source.deletingLastPathComponent()) else {
            throw RepositoryError.unsafeMemoFile(memoFilename)
        }
        let count = try memoReferenceCount(to: association.memoURL, in: source.deletingLastPathComponent())
        guard count > 0 else { throw RepositoryError.invalidRecord }
        let isShared = count > 1
        let memoDestination = isShared
            ? destination.appendingPathExtension(association.memoURL.pathExtension)
            : copyMemoDestination(for: association, imageURL: destination)
        return MoveCompanion(association: association, destinationMemo: memoDestination, isShared: isShared)
    }

    private func requireAvailableMoveDestinations(_ destinations: [URL]) throws {
        guard Set(destinations.map(\.standardizedFileURL)).count == destinations.count else {
            throw RepositoryError.invalidRecord
        }
        for destination in destinations where FileManager.default.fileExists(atPath: destination.path) {
            throw RepositoryError.copyDestinationExists(destination.lastPathComponent)
        }
    }

    private func copyMemoDestination(for association: VoiceMemoAssociation, imageURL: URL) -> URL {
        imageURL.deletingPathExtension().appendingPathExtension(association.memoURL.pathExtension)
    }

    /// Validates records after the rename executor moved the image, memo, and relationship sidecar.
    /// Lookup derives the current image/memo names from the sidecar's new name when its stored names
    /// describe an earlier rename, so correctness never depends on a fallible post-transaction write.
    @discardableResult
    func reassociateRenamedRecords(
        using mappings: [BatchRenameExecutionPresentation.Mapping]
    ) throws -> Int {
        var count = 0
        for mapping in mappings {
            let destinationRecordURL = recordURL(for: mapping.destinationURL)
            guard FileManager.default.fileExists(atPath: destinationRecordURL.path) else { continue }
            switch try lookup(for: mapping.destinationURL) {
            case .available:
                count += 1
            case .missing(let record):
                throw RepositoryError.memoMissing(record.memoFilename)
            case .none:
                break
            }
        }
        return count
    }

    func recordURL(for imageURL: URL) -> URL {
        imageURL.deletingLastPathComponent()
            .appendingPathComponent(".\(imageURL.lastPathComponent)\(Self.recordSuffix)")
    }

    private func recordRenameArtifact(for imageURL: URL) -> RenamePlanningAssociatedArtifact {
        RenamePlanningAssociatedArtifact(
            identifier: "voice-memo-relationship",
            displayName: "Voice memo relationship",
            sourceURL: recordURL(for: imageURL),
            filenamePattern: RenameArtifactFilenamePattern(
                basis: .fullFilename,
                prefix: ".",
                suffix: Self.recordSuffix
            )
        )
    }

    private func loadRecord(
        at url: URL,
        expectedImageFilename: String?
    ) throws -> VoiceMemoCompanionRecord {
        try decodedRecord(Data(contentsOf: url), expectedImageFilename: expectedImageFilename)
    }

    private func decodedRecord(
        _ data: Data,
        expectedImageFilename: String?
    ) throws -> VoiceMemoCompanionRecord {
        let record: VoiceMemoCompanionRecord
        do {
            record = try JSONDecoder().decode(VoiceMemoCompanionRecord.self, from: data)
        } catch let error as RepositoryError {
            throw error
        } catch {
            throw RepositoryError.invalidRecord
        }
        try Self.validateFilename(record.imageFilename)
        try Self.validateFilename(record.memoFilename)
        guard !record.profileIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              [record.imageIdentity, record.memoIdentity].compactMap({ $0 }).allSatisfy(Self.isValidIdentity),
              expectedImageFilename.map({ $0 == record.imageFilename }) ?? true else {
            throw RepositoryError.invalidRecord
        }
        return record
    }

    private func discoveryHint(
        for url: URL,
        revision: CopyRevision
    ) -> VoiceMemoCompanionDiscoveryHint {
        VoiceMemoCompanionDiscoveryHint(
            canonicalPath: VoiceMemoAssociationService.canonicalURL(url).path,
            fileResourceIdentifier: revision.snapshot.fileResourceIdentifier
        )
    }

    private func reassociationFiles(in locations: [URL]) throws -> [URL] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        var result: [URL] = []
        var seen = Set<URL>()

        func appendRegular(_ url: URL) {
            let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
            guard seen.insert(canonical).inserted,
                  let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true,
                  values.isSymbolicLink != true else { return }
            result.append(canonical)
        }

        for location in locations where location.isFileURL {
            try Task.checkCancellation()
            let values = try location.resourceValues(forKeys: Set(keys))
            if values.isRegularFile == true {
                appendRegular(location)
                continue
            }
            guard values.isDirectory == true, values.isSymbolicLink != true else { continue }
            guard let enumerator = fm.enumerator(
                at: location,
                includingPropertiesForKeys: keys,
                options: [.skipsPackageDescendants],
                errorHandler: { _, _ in true }
            ) else { continue }
            for case let fileURL as URL in enumerator {
                try Task.checkCancellation()
                appendRegular(fileURL)
            }
        }
        return result.sorted {
            $0.path.localizedStandardCompare($1.path) == .orderedAscending
        }
    }

    private func write(_ record: VoiceMemoCompanionRecord, to url: URL) throws {
        let data = try encoded(record)
        try data.write(to: url, options: .atomic)
    }

    private func encoded(_ record: VoiceMemoCompanionRecord) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(record)
    }

    private func writeBatchWithRollback(
        _ prepared: [(record: VoiceMemoCompanionRecord, url: URL)]
    ) throws {
        struct PriorContents {
            let url: URL
            let data: Data?
        }

        let writes = try prepared.map { (try encoded($0.record), $0.url) }
        let prior = try writes.map { _, url in
            PriorContents(
                url: url,
                data: recordIO.fileExists(at: url)
                    ? try recordIO.read(from: url)
                    : nil
            )
        }

        do {
            for (data, url) in writes {
                try recordIO.writeAtomically(data, to: url)
            }
        } catch {
            var rollbackFailed = false
            for item in prior.reversed() {
                do {
                    if let data = item.data {
                        try recordIO.writeAtomically(data, to: item.url)
                    } else if recordIO.fileExists(at: item.url) {
                        try recordIO.remove(at: item.url)
                    }
                } catch {
                    rollbackFailed = true
                }
            }
            if rollbackFailed { throw RepositoryError.importPersistenceRollbackFailed }
            throw error
        }
    }

    private func successfulDestinations(
        for result: ImportCopyService.CopyResult
    ) -> [URL] {
        var destinations: [URL] = []
        if let primary = result.primaryURL {
            destinations.append(primary)
        }
        if case let .copied(url, _, _, _) = result.backup,
           let verification = result.backupVerification,
           verification == .verified || verification == .skipped {
            destinations.append(url)
        }
        return destinations
    }

    private func effectiveMemoFilename(
        for record: VoiceMemoCompanionRecord,
        currentImageFilename: String
    ) -> String {
        guard record.imageFilename != currentImageFilename else { return record.memoFilename }
        let memoExtension = (record.memoFilename as NSString).pathExtension
        let currentStem = (currentImageFilename as NSString).deletingPathExtension
        return memoExtension.isEmpty ? currentStem : "\(currentStem).\(memoExtension)"
    }

    private func memoReferenceCount(to memoURL: URL, in folderURL: URL) throws -> Int {
        try memoReferenceCounts(in: folderURL)[VoiceMemoAssociationService.canonicalURL(memoURL)] ?? 0
    }

    /// Relationship-record count per canonical memo URL for every record in `folderURL`.
    private func memoReferenceCounts(in folderURL: URL) throws -> [URL: Int] {
        let recordURLs = try FileManager.default.contentsOfDirectory(
            at: folderURL,
            includingPropertiesForKeys: nil,
            options: []
        ).filter {
            let name = $0.lastPathComponent
            return name.hasPrefix(".") && name.hasSuffix(Self.recordSuffix)
        }

        var counts: [URL: Int] = [:]
        for url in recordURLs {
            let name = url.lastPathComponent
            let imageFilename = String(name.dropFirst().dropLast(Self.recordSuffix.count))
            try Self.validateFilename(imageFilename)
            let record = try loadRecord(at: url, expectedImageFilename: nil)
            let effectiveMemo = effectiveMemoFilename(
                for: record,
                currentImageFilename: imageFilename
            )
            let candidate = folderURL.appendingPathComponent(effectiveMemo)
            counts[VoiceMemoAssociationService.canonicalURL(candidate), default: 0] += 1
        }
        return counts
    }

    private static func validateFilename(_ filename: String) throws {
        guard !filename.isEmpty,
              filename != ".",
              filename != "..",
              !filename.contains("/"),
              !filename.contains("\\") else {
            throw RepositoryError.unsafeFilename(filename)
        }
    }

    private static func isValidIdentity(_ identity: VoiceMemoCompanionContentIdentity) -> Bool {
        identity.byteCount >= 0 && isLowercaseSHA256(identity.sha256)
    }

    private static func isLowercaseSHA256(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }
}
