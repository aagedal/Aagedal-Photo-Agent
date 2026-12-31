import Foundation
import Darwin
import os

private nonisolated let copyLog = Logger(subsystem: "com.aagedal.photo-agent", category: "ImportCopyService")

/// Streaming copy + verify + optional dual-destination service used by both
/// memory-card ingest and the "Back Up Edited Files" folder action.
///
/// Each file is copied in a single read pass, hashed during write, then re-read
/// from disk and re-hashed to confirm the bytes survived the filesystem round
/// trip. The destination is written to a `.partial` sidecar and atomically
/// renamed only after verification passes — partial files never become live.
///
/// Backup failures are isolated: if the secondary destination drops mid-copy,
/// the primary import still completes successfully. The `CopyResult` carries
/// the per-leg outcome so the UI can surface what happened.
actor ImportCopyService {
    /// Keep blocking volume reads and writes on a Dispatch worker while retaining the caller's task
    /// locals, priority, and cancellation state across the actor boundary.
    nonisolated let filesystemQueue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        filesystemQueue.asUnownedSerialExecutor()
    }

    typealias VerificationHasher = @Sendable (URL) throws -> Data
    private let verificationHasher: VerificationHasher

    init(
        verificationHasher: @escaping VerificationHasher = { url in
            try HashStream.hashFileSynchronously(at: url, bypassingCache: true)
        },
        filesystemQueue: DispatchSerialQueue = DispatchSerialQueue(
            label: "com.aagedal.photo-agent.import-copy", qos: .utility
        )
    ) {
        self.filesystemQueue = filesystemQueue
        self.verificationHasher = verificationHasher
    }

    // MARK: - Public Types

    struct CopyJob: Sendable, Identifiable {
        struct BackupLeg: Sendable, Equatable {
            let destination: URL
            var verifyAfterWrite: Bool? = nil
            var expectedCollision: Bool? = nil
            var skipReason: SkipReason? = nil
        }

        let id = UUID()
        let source: URL
        /// Desired primary destination. Conflicts resolved by `conflictPolicy`.
        let desiredPrimaryDest: URL
        /// Optional first mirror destination. If `nil`, no primary backup leg runs.
        let desiredBackupDest: URL?
        /// Optional per-leg verify override for `desiredBackupDest` (falls back to `run(..., verifyBackup:)`).
        var verifyPrimaryBackup: Bool? = nil
        /// Optional additional mirror destinations beyond the first backup leg.
        var additionalBackupLegs: [BackupLeg] = []
        /// When set, the job is intentionally not copied and returns a skipped result.
        var preflightSkipReason: SkipReason? = nil
        /// Companion jobs run only after this job completed successfully. This keeps an audio
        /// companion from being copied by itself when its image copy or verification failed.
        var prerequisiteJobID: UUID? = nil
        /// Frozen by overwrite preflight. When present, `run` verifies the complete
        /// collision set before processing the first job so confirmation cannot be
        /// reused after a destination appears or disappears.
        var expectedPrimaryCollision: Bool? = nil
        var expectedBackupCollision: Bool? = nil
        /// Set by import preflight, which resolves every file of an exposure together (one
        /// suffix for RAW, JPEG, voice memo and their sidecars). A frozen destination is used
        /// exactly as planned: the copy never re-resolves it per file, and a file that appeared
        /// there after preflight fails the job instead of splitting the exposure.
        var frozenDestination: Bool = false
        /// Reported as `wasRenamed` for a frozen destination.
        var plannedRename: Bool = false
        /// Skips only the first backup leg (its frozen backup file already exists).
        var backupSkipReason: SkipReason? = nil
        /// Skip Existing found a *different* file under this name, so the job was renamed
        /// instead of skipped. Surfaced to the user as a warning.
        var renamedAwayFromDifferentFile: Bool = false

        var allBackupLegs: [BackupLeg] {
            var legs: [BackupLeg] = []
            if let desiredBackupDest {
                legs.append(BackupLeg(
                    destination: desiredBackupDest,
                    verifyAfterWrite: verifyPrimaryBackup,
                    expectedCollision: expectedBackupCollision,
                    skipReason: backupSkipReason
                ))
            }
            legs.append(contentsOf: additionalBackupLegs)
            return legs
        }
    }

    enum SkipReason: String, Sendable, Equatable {
        case destinationExists
        case previouslyImported
        case associatedImageFailed
    }

    enum DestinationOutcome: Sendable, Equatable {
        case copied(URL, wasRenamed: Bool, wasReplaced: Bool, hash: Data)
        case skipped(SkipReason)
        case failed(String)
    }

    enum VerificationOutcome: Sendable, Equatable {
        case verified
        case mismatch(expected: Data, got: Data)
        case skipped
        case failed(String)
    }

    struct BackupLegResult: Sendable, Equatable {
        let outcome: DestinationOutcome
        let verification: VerificationOutcome
    }

    struct CopyResult: Sendable, Identifiable {
        let id: UUID
        let source: URL
        let primary: DestinationOutcome
        let primaryVerification: VerificationOutcome
        let backup: DestinationOutcome?
        let backupVerification: VerificationOutcome?
        var additionalBackups: [BackupLegResult] = []
        /// Skip Existing met a different file with the same name and copied under a new name.
        var renamedAwayFromDifferentFile: Bool = false

        var allBackupResults: [BackupLegResult] {
            var results: [BackupLegResult] = []
            if let backup {
                results.append(BackupLegResult(
                    outcome: backup,
                    verification: backupVerification ?? .skipped
                ))
            }
            results.append(contentsOf: additionalBackups)
            return results
        }
    }

    enum CopyError: Error, LocalizedError {
        case renameSuffixExhausted(URL)
        case overwritePreflightChanged
        var errorDescription: String? {
            switch self {
            case .renameSuffixExhausted(let url):
                return String(localized: "Could not resolve filename conflict for \(url.lastPathComponent) after 10000 attempts.")
            case .overwritePreflightChanged:
                return String(localized: "Destination files changed after overwrite confirmation. Review the updated preflight before importing.")
            }
        }
    }

    // MARK: - Run

    /// Execute all jobs sequentially, calling `progress` after each file completes.
    /// Throws `CancellationError` if the surrounding `Task` is cancelled, after publishing
    /// any committed primary copy through `progress`, including when its backup was cancelled.
    /// `willPlacePrimary` runs synchronously with a job's resolved primary URL before any
    /// bytes are staged there, so a browser refresh can never see the live file before the
    /// caller knows about it (`progress` comes only after the backup leg as well).
    func run(
        jobs: [CopyJob],
        conflictPolicy: ImportConflictPolicy,
        verificationMode: CopyVerificationMode,
        verifyBackup: Bool,
        willPlacePrimary: (@Sendable (CopyJob, URL) -> Void)? = nil,
        progress: @Sendable (CopyResult) async -> Void
    ) async throws -> [CopyResult] {
        try Task.checkCancellation()
        if conflictPolicy == .overwrite {
            try Self.validateOverwritePreflight(jobs: jobs)
        }

        var results: [CopyResult] = []
        results.reserveCapacity(jobs.count)

        for job in jobs {
            try Task.checkCancellation()
            if let prerequisiteID = job.prerequisiteJobID,
               let prerequisite = results.first(where: { $0.id == prerequisiteID }),
               !prerequisite.isPrimaryGood {
                let reason: SkipReason
                if case let .skipped(prerequisiteReason) = prerequisite.primary {
                    reason = prerequisiteReason
                } else {
                    reason = .associatedImageFailed
                }
                let result = Self.skippedResult(for: job, reason: reason)
                results.append(result)
                await progress(result)
                try Task.checkCancellation()
                continue
            }
            let result = try processJob(
                job,
                conflictPolicy: conflictPolicy,
                verificationMode: verificationMode,
                verifyBackup: verifyBackup,
                willPlacePrimary: willPlacePrimary
            )
            results.append(result)
            // A committed primary must reach the caller even if cancellation stopped its backup.
            await progress(result)
            try Task.checkCancellation()
        }
        return results
    }

    /// Validates the complete frozen collision set as one operation. The importer
    /// calls this immediately before creating destination folders; `run` repeats it
    /// defensively immediately before the first staged file is opened.
    nonisolated static func validateOverwritePreflight(jobs: [CopyJob]) throws {
        let fm = FileManager.default
        var plannedPrimaryPaths = Set<String>()
        var plannedBackupPaths = Set<String>()
        for job in jobs where job.preflightSkipReason == nil {
            let primaryPath = job.desiredPrimaryDest.standardizedFileURL.path
            let primaryWillReplace = fm.fileExists(atPath: primaryPath)
                || !plannedPrimaryPaths.insert(primaryPath).inserted
            if let expected = job.expectedPrimaryCollision,
               primaryWillReplace != expected {
                throw CopyError.overwritePreflightChanged
            }
            for leg in job.allBackupLegs {
                guard let expected = leg.expectedCollision else { continue }
                let backupPath = leg.destination.standardizedFileURL.path
                let backupWillReplace = fm.fileExists(atPath: backupPath)
                    || !plannedBackupPaths.insert(backupPath).inserted
                if backupWillReplace != expected {
                    throw CopyError.overwritePreflightChanged
                }
            }
        }
    }

    nonisolated private static func skippedResult(
        for job: CopyJob,
        reason: SkipReason
    ) -> CopyResult {
        let legs = job.allBackupLegs
        return CopyResult(
            id: job.id,
            source: job.source,
            primary: .skipped(reason),
            primaryVerification: .skipped,
            backup: legs.isEmpty ? nil : .skipped(reason),
            backupVerification: legs.isEmpty ? nil : .skipped,
            additionalBackups: legs.dropFirst().map { _ in
                BackupLegResult(outcome: .skipped(reason), verification: .skipped)
            }
        )
    }

    // MARK: - Per-Job Processing

    private func processJob(
        _ job: CopyJob,
        conflictPolicy: ImportConflictPolicy,
        verificationMode: CopyVerificationMode,
        verifyBackup: Bool,
        willPlacePrimary: (@Sendable (CopyJob, URL) -> Void)?
    ) throws -> CopyResult {
        let backupLegs = job.allBackupLegs
        if let reason = job.preflightSkipReason {
            // Skip Existing found this exposure's own file at the frozen primary path but not
            // at one or more backup paths (e.g. a backup drive added after the first import):
            // fill the missing backup leg(s) from the card instead of skipping everything.
            if reason == .destinationExists, job.frozenDestination,
               backupLegs.contains(where: { $0.skipReason == nil }) {
                var legResults: [BackupLegResult] = []
                legResults.reserveCapacity(backupLegs.count)
                var cancelled = false
                for leg in backupLegs {
                    if cancelled {
                        legResults.append(BackupLegResult(
                            outcome: .failed(String(localized: "Backup cancelled.")),
                            verification: .failed(String(localized: "Backup cancelled."))
                        ))
                        continue
                    }
                    if let legSkip = leg.skipReason {
                        legResults.append(BackupLegResult(outcome: .skipped(legSkip), verification: .skipped))
                        continue
                    }
                    let shouldVerify = verificationMode == .on && (leg.verifyAfterWrite ?? verifyBackup)
                    do {
                        let (outcome, verification) = try copyLeg(
                            source: job.source,
                            destination: leg.destination,
                            wasRenamed: job.plannedRename,
                            shouldVerify: shouldVerify,
                            allowOverwrite: false,
                            wasReplaced: false
                        )
                        legResults.append(BackupLegResult(outcome: outcome, verification: verification))
                    } catch is CancellationError {
                        let hasCommittedBackup = legResults.contains {
                            if case .copied = $0.outcome { return true }
                            return false
                        }
                        if hasCommittedBackup {
                            // Earlier backup legs already promoted to disk. Publish their durable
                            // outcomes before `run` stops on cancellation so progress and history
                            // reconcile every committed file.
                            cancelled = true
                            legResults.append(BackupLegResult(
                                outcome: .failed(String(localized: "Backup cancelled.")),
                                verification: .failed(String(localized: "Backup cancelled."))
                            ))
                        } else {
                            throw CancellationError()
                        }
                    } catch {
                        copyLog.warning("Backup copy failed for \(job.source.lastPathComponent, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)")
                        legResults.append(BackupLegResult(outcome: .failed(error.localizedDescription), verification: .skipped))
                    }
                }
                return CopyResult(
                    id: job.id,
                    source: job.source,
                    primary: .skipped(reason),
                    primaryVerification: .skipped,
                    backup: legResults.first?.outcome,
                    backupVerification: legResults.first?.verification,
                    additionalBackups: Array(legResults.dropFirst())
                )
            }
            return Self.skippedResult(for: job, reason: reason)
        }

        // Resolve primary destination (conflict policy). Import preflight freezes the
        // destination for the whole exposure; only unfrozen callers resolve per file.
        let primaryResolved: ResolvedDestination
        do {
            primaryResolved = job.frozenDestination
                ? .resolved(
                    job.desiredPrimaryDest,
                    wasRenamed: job.plannedRename,
                    differed: job.renamedAwayFromDifferentFile
                )
                : try Self.resolveDestination(
                    source: job.source,
                    desired: job.desiredPrimaryDest,
                    policy: conflictPolicy
                )
        } catch {
            return CopyResult(
                id: job.id,
                source: job.source,
                primary: .failed(error.localizedDescription),
                primaryVerification: .skipped,
                backup: nil,
                backupVerification: nil
            )
        }

        // Skip → skip primary and all backup legs.
        if case .skip(let reason) = primaryResolved {
            return Self.skippedResult(for: job, reason: reason)
        }
        guard case let .resolved(primaryURL, wasRenamed, renamedAwayFromDifferentFile) = primaryResolved else {
            return CopyResult(
                id: job.id,
                source: job.source,
                primary: .failed(String(localized: "Could not resolve destination.")),
                primaryVerification: .skipped,
                backup: nil,
                backupVerification: nil
            )
        }

        willPlacePrimary?(job, primaryURL)
        let (primaryOutcome, primaryVerification) = try copyLeg(
            source: job.source,
            destination: primaryURL,
            wasRenamed: wasRenamed,
            shouldVerify: verificationMode == .on,
            allowOverwrite: conflictPolicy == .overwrite,
            wasReplaced: conflictPolicy == .overwrite
                && (job.expectedPrimaryCollision
                    ?? FileManager.default.fileExists(atPath: job.desiredPrimaryDest.path))
        )

        // Backup legs (best-effort, each isolated from primary and from other backup legs).
        var legResults: [BackupLegResult] = []
        legResults.reserveCapacity(backupLegs.count)
        // Read the card once: a verified primary is byte-identical to the source, so every
        // backup leg copies from it and still verifies against the card's streamed hash.
        var backupSource = job.source
        var expectedBackupHash: Data?
        if primaryVerification == .verified,
           case let .copied(copiedPrimary, _, _, primaryHash) = primaryOutcome {
            backupSource = copiedPrimary
            expectedBackupHash = primaryHash
        }

        for leg in backupLegs {
            let backupResolved: ResolvedDestination
            do {
                if let reason = leg.skipReason {
                    backupResolved = .skip(reason)
                } else if job.frozenDestination {
                    backupResolved = .resolved(leg.destination, wasRenamed: job.plannedRename, differed: false)
                } else {
                    backupResolved = try Self.resolveDestination(
                        source: job.source,
                        desired: leg.destination,
                        policy: conflictPolicy
                    )
                }
            } catch {
                legResults.append(BackupLegResult(outcome: .failed(error.localizedDescription), verification: .skipped))
                continue
            }

            switch backupResolved {
            case .skip(let reason):
                legResults.append(BackupLegResult(outcome: .skipped(reason), verification: .skipped))
            case .resolved(let backupURL, let backupWasRenamed, _):
                let shouldVerify = verificationMode == .on && (leg.verifyAfterWrite ?? verifyBackup)
                do {
                    let (outcome, verification) = try copyLeg(
                        source: backupSource,
                        expectedSourceHash: expectedBackupHash,
                        destination: backupURL,
                        wasRenamed: backupWasRenamed,
                        shouldVerify: shouldVerify,
                        allowOverwrite: conflictPolicy == .overwrite,
                        wasReplaced: conflictPolicy == .overwrite
                            && (leg.expectedCollision
                                ?? FileManager.default.fileExists(atPath: leg.destination.path))
                    )
                    legResults.append(BackupLegResult(outcome: outcome, verification: verification))
                } catch is CancellationError {
                    // Primary promotion is durable. Publish it before `run` propagates
                    // cancellation, so callers can reconcile files that already exist on disk.
                    legResults.append(BackupLegResult(
                        outcome: .failed(String(localized: "Backup cancelled.")),
                        verification: .failed(String(localized: "Backup cancelled."))
                    ))
                } catch {
                    copyLog.warning("Backup copy failed for \(job.source.lastPathComponent, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)")
                    legResults.append(BackupLegResult(
                        outcome: .failed(error.localizedDescription),
                        verification: .skipped
                    ))
                }
            }
        }

        return CopyResult(
            id: job.id,
            source: job.source,
            primary: primaryOutcome,
            primaryVerification: primaryVerification,
            backup: legResults.first?.outcome,
            backupVerification: legResults.first?.verification,
            additionalBackups: Array(legResults.dropFirst()),
            renamedAwayFromDifferentFile: renamedAwayFromDifferentFile
        )
    }

    // MARK: - Streaming Copy

    private struct StagedCopy {
        let hash: Data
        let temporaryURL: URL
    }

    /// Copies one leg into a unique same-directory staging file, verifies that staging
    /// file, and only then promotes it to the live destination. Cancellation always
    /// propagates to `run`; it is never represented as a successful skipped verification.
    private func copyLeg(
        source: URL,
        expectedSourceHash: Data? = nil,
        destination: URL,
        wasRenamed: Bool,
        shouldVerify: Bool,
        allowOverwrite: Bool,
        wasReplaced: Bool
    ) throws -> (DestinationOutcome, VerificationOutcome) {
        try Task.checkCancellation()
        if Self.filesReferToSameItem(source, destination) {
            return (
                .failed(String(localized: "Source and destination refer to the same file.")),
                .skipped
            )
        }

        let staged: StagedCopy
        do {
            staged = try stageCopy(source: source, destination: destination, forVerification: shouldVerify)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return (.failed(error.localizedDescription), .skipped)
        }

        // A leg copied from an earlier verified copy must carry the bytes streamed from the card.
        if let expectedSourceHash, staged.hash != expectedSourceHash {
            try? FileManager.default.removeItem(at: staged.temporaryURL)
            return (
                .failed(String(localized: "The backup copy didn't match the original. Check the card and card reader, then import this file again.")),
                .mismatch(expected: expectedSourceHash, got: staged.hash)
            )
        }

        let verification: VerificationOutcome
        do {
            try Task.checkCancellation()
            verification = shouldVerify
                ? try verify(url: staged.temporaryURL, expected: staged.hash)
                : .skipped
            try Task.checkCancellation()
        } catch {
            try? FileManager.default.removeItem(at: staged.temporaryURL)
            throw error
        }

        switch verification {
        case .mismatch:
            try? FileManager.default.removeItem(at: staged.temporaryURL)
            return (.failed(String(localized: "The copy didn't match the original. Check the card and card reader, then import this file again.")), verification)
        case .failed(let detail):
            try? FileManager.default.removeItem(at: staged.temporaryURL)
            return (.failed(String(localized: "Verification failed: \(detail)")), verification)
        case .verified, .skipped:
            do {
                try Self.promote(
                    staged.temporaryURL,
                    to: destination,
                    allowOverwrite: allowOverwrite
                )
                return (.copied(
                    destination,
                    wasRenamed: wasRenamed,
                    wasReplaced: wasReplaced,
                    hash: staged.hash
                ), verification)
            } catch {
                try? FileManager.default.removeItem(at: staged.temporaryURL)
                return (.failed(error.localizedDescription), verification)
            }
        }
    }

    /// Copy `source` into a unique hidden sibling of `destination`, hashing as bytes flow.
    /// The caller owns promotion and cleanup after this method succeeds.
    ///
    /// When the copy will be verified, the staged file is written uncached (`F_NOCACHE`) and
    /// flushed with `F_FULLFSYNC`, so the verification read-back (also uncached) hashes bytes
    /// from the device itself rather than kernel pages or the drive's volatile write cache.
    private func stageCopy(source: URL, destination: URL, forVerification: Bool) throws -> StagedCopy {
        let fm = FileManager.default
        let partialURL = destination.deletingLastPathComponent().appendingPathComponent(
            Self.stagingFileName(for: destination.lastPathComponent)
        )

        // Ensure parent directory exists (defensive — caller should have created it).
        let parent = destination.deletingLastPathComponent()
        if !fm.fileExists(atPath: parent.path) {
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        }

        guard fm.createFile(atPath: partialURL.path, contents: nil) else {
            throw NSError(
                domain: "ImportCopyService",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: String(localized: "Couldn't create a file in \(partialURL.deletingLastPathComponent().lastPathComponent). Check that the destination disk has space and that you can write to it.")]
            )
        }

        let readHandle: FileHandle
        let writeHandle: FileHandle
        do {
            readHandle = try FileHandle(forReadingFrom: source)
        } catch {
            try? fm.removeItem(at: partialURL)
            throw error
        }
        do {
            writeHandle = try FileHandle(forWritingTo: partialURL)
        } catch {
            try? readHandle.close()
            try? fm.removeItem(at: partialURL)
            throw error
        }

        defer {
            try? readHandle.close()
            try? writeHandle.close()
        }
        if forVerification {
            _ = fcntl(writeHandle.fileDescriptor, F_NOCACHE, 1)
        }

        var hasher = HashStream()
        let chunkSize = 1 << 20  // 1 MB

        do {
            while true {
                try Task.checkCancellation()
                let chunk = try readHandle.read(upToCount: chunkSize) ?? Data()
                if chunk.isEmpty { break }
                hasher.update(chunk)
                try writeHandle.write(contentsOf: chunk)
            }
            // F_FULLFSYNC also drains the drive's write cache; volumes that don't support it
            // (network shares, some FAT/exFAT drivers) fall back to a plain fsync.
            if !forVerification || fcntl(writeHandle.fileDescriptor, F_FULLFSYNC) == -1 {
                try writeHandle.synchronize()
            }
        } catch is CancellationError {
            try? writeHandle.close()
            try? readHandle.close()
            try? fm.removeItem(at: partialURL)
            throw CancellationError()
        } catch {
            try? writeHandle.close()
            try? readHandle.close()
            try? fm.removeItem(at: partialURL)
            throw error
        }

        return StagedCopy(hash: hasher.finalize(), temporaryURL: partialURL)
    }

    // MARK: - Verification

    private func verify(url: URL, expected: Data) throws -> VerificationOutcome {
        do {
            let actual = try verificationHasher(url)
            if actual == expected {
                return .verified
            }
            copyLog.error("Verification mismatch for \(url.lastPathComponent, privacy: .private(mask: .hash)): expected \(expected.shortHex, privacy: .private(mask: .hash)), got \(actual.shortHex, privacy: .private(mask: .hash))")
            return .mismatch(expected: expected, got: actual)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    // MARK: - Conflict Resolution

    private enum ResolvedDestination {
        case skip(SkipReason)
        case resolved(URL, wasRenamed: Bool, differed: Bool)
    }

    nonisolated private static func resolveDestination(
        source: URL,
        desired: URL,
        policy: ImportConflictPolicy
    ) throws -> ResolvedDestination {
        let fm = FileManager.default
        guard fm.fileExists(atPath: desired.path) else {
            return .resolved(desired, wasRenamed: false, differed: false)
        }
        switch policy {
        case .skipExisting:
            // Skip only a true duplicate. A different file that merely shares the name (two
            // bodies with the same frame counter) is kept under a new name, never dropped.
            if filesHaveSameIdentity(source, desired) {
                return .skip(.destinationExists)
            }
            return .resolved(try renamedDestination(for: desired), wasRenamed: true, differed: true)
        case .overwrite:
            return .resolved(desired, wasRenamed: false, differed: false)
        case .renameWithSuffix:
            return .resolved(try renamedDestination(for: desired), wasRenamed: true, differed: false)
        }
    }

    nonisolated private static func renamedDestination(for desired: URL) throws -> URL {
        let fm = FileManager.default
        do {
            let directory = desired.deletingLastPathComponent()
            let basename = desired.deletingPathExtension().lastPathComponent
            let ext = desired.pathExtension
            let maxAttempts = 10_000
            for index in 1...maxAttempts {
                let candidateName = ext.isEmpty
                    ? "\(basename)-\(index)"
                    : "\(basename)-\(index).\(ext)"
                let candidate = directory.appendingPathComponent(candidateName)
                if !fm.fileExists(atPath: candidate.path) {
                    return candidate
                }
            }
            throw CopyError.renameSuffixExhausted(desired)
        }
    }

    /// True when two files have the same size and the same sampled checksum — the identity
    /// the importer uses for "this exact photo is already there".
    nonisolated static func filesHaveSameIdentity(_ lhs: URL, _ rhs: URL) -> Bool {
        let keys: Set<URLResourceKey> = [.fileSizeKey]
        guard let leftSize = try? lhs.resourceValues(forKeys: keys).fileSize,
              let rightSize = try? rhs.resourceValues(forKeys: keys).fileSize,
              leftSize == rightSize,
              let leftHash = try? HashStream.quickHashFile(at: lhs),
              let rightHash = try? HashStream.quickHashFile(at: rhs) else {
            return false
        }
        return leftHash == rightHash
    }

    // MARK: - Staging Files

    nonisolated static let stagingFileSuffix = ".partial"

    /// `.<name>.<UUID>.partial` beside the destination: hidden, unique, same directory.
    nonisolated static func stagingFileName(for destinationName: String) -> String {
        ".\(destinationName).\(UUID().uuidString)\(stagingFileSuffix)"
    }

    /// Matches exactly the staging names produced by `stagingFileName(for:)`: a leading dot,
    /// a non-empty destination name, a canonical UUID and the `.partial` suffix.
    nonisolated static func isStagingFileName(_ name: String) -> Bool {
        guard name.hasPrefix("."), name.hasSuffix(stagingFileSuffix) else { return false }
        let body = name.dropFirst().dropLast(stagingFileSuffix.count)
        guard let dot = body.lastIndex(of: ".") else { return false }
        let destinationName = body[..<dot]
        let uuidText = String(body[body.index(after: dot)...])
        guard !destinationName.isEmpty, uuidText.count == 36,
              let uuid = UUID(uuidString: uuidText) else { return false }
        return uuid.uuidString == uuidText
    }

    /// Removes staging files a crashed or force-quit import left behind. Only regular files
    /// directly inside the given folders whose names match the app's exact staging pattern and
    /// that have not been modified for `minimumAge` are deleted; nothing else is touched.
    @discardableResult
    nonisolated static func sweepStaleStagingFiles(
        in folders: [URL],
        olderThan minimumAge: TimeInterval = 3600,
        now: Date = Date()
    ) -> [URL] {
        let fm = FileManager.default
        var removed: [URL] = []
        var seen = Set<String>()
        for folder in folders where seen.insert(folder.standardizedFileURL.path).inserted {
            guard let names = try? fm.contentsOfDirectory(atPath: folder.path) else { continue }
            for name in names where isStagingFileName(name) {
                let url = folder.appendingPathComponent(name)
                guard let values = try? url.resourceValues(forKeys: [
                    .isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey,
                ]), values.isRegularFile == true, values.isSymbolicLink != true,
                      let modified = values.contentModificationDate,
                      now.timeIntervalSince(modified) >= minimumAge else { continue }
                do {
                    try fm.removeItem(at: url)
                    removed.append(url)
                } catch {
                    copyLog.warning("Could not remove stale staging file \(name, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .private)")
                }
            }
        }
        return removed
    }

    nonisolated private static func filesReferToSameItem(_ lhs: URL, _ rhs: URL) -> Bool {
        let left = lhs.standardizedFileURL
        let right = rhs.standardizedFileURL
        if left == right { return true }
        guard FileManager.default.fileExists(atPath: right.path) else { return false }
        let keys: Set<URLResourceKey> = [.fileResourceIdentifierKey]
        let leftID = try? left.resourceValues(forKeys: keys).fileResourceIdentifier
        let rightID = try? right.resourceValues(forKeys: keys).fileResourceIdentifier
        guard let leftID, let rightID else { return false }
        return String(describing: leftID) == String(describing: rightID)
    }

    /// POSIX rename is atomic within a directory and replaces an existing file without
    /// first unlinking it. If rename fails, the previous destination remains in place.
    nonisolated private static func promote(
        _ staged: URL,
        to destination: URL,
        allowOverwrite: Bool
    ) throws {
        if !allowOverwrite {
            try FileManager.default.moveItem(at: staged, to: destination)
            return
        }

        var failureCode: Int32 = 0
        let status: Int32 = staged.withUnsafeFileSystemRepresentation { stagedPath -> Int32 in
            destination.withUnsafeFileSystemRepresentation { destinationPath -> Int32 in
                guard let stagedPath, let destinationPath else {
                    failureCode = EINVAL
                    return -1
                }
                let result = Darwin.rename(stagedPath, destinationPath)
                if result != 0 { failureCode = errno }
                return result
            }
        }
        guard status == 0 else {
            let code = failureCode == 0 ? EIO : failureCode
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(code),
                userInfo: [NSLocalizedDescriptionKey: String(localized: "Could not atomically replace \(destination.lastPathComponent): \(String(cString: strerror(code)))")]
            )
        }
    }
}

// MARK: - Convenience extensions on CopyResult

nonisolated extension ImportCopyService.CopyResult {
    /// `true` only if the primary file was successfully copied AND verified
    /// (or verification was off). False on skip, failure, or mismatch.
    var isPrimaryGood: Bool {
        switch primary {
        case .copied:
            switch primaryVerification {
            case .verified, .skipped: return true
            case .mismatch, .failed: return false
            }
        case .skipped(_), .failed:
            return false
        }
    }

    /// The destination URL for a successfully copied primary, or nil otherwise.
    /// Used by metadata application step to know which files are eligible.
    var primaryURL: URL? {
        guard isPrimaryGood, case let .copied(url, _, _, _) = primary else { return nil }
        return url
    }

    var wasRenamed: Bool {
        if case let .copied(_, renamed, _, _) = primary { return renamed }
        return false
    }

    var wasReplaced: Bool {
        if case let .copied(_, _, replaced, _) = primary { return replaced }
        return false
    }

    var hasMismatch: Bool {
        if case .mismatch = primaryVerification { return true }
        if let bv = backupVerification, case .mismatch = bv { return true }
        return additionalBackups.contains {
            if case .mismatch = $0.verification { return true }
            return false
        }
    }
}
