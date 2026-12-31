import Foundation

nonisolated protocol RenameExecutionFileSystem: Sendable {
    func itemExists(at url: URL) -> Bool
    func directoryAllowsChanges(at directoryURL: URL) -> Bool
    func itemsReferToSameFile(_ firstURL: URL, _ secondURL: URL) throws -> Bool
    func moveItem(at sourceURL: URL, to destinationURL: URL) throws
    func copyItem(at sourceURL: URL, to destinationURL: URL) throws
    func removeItem(at url: URL) throws
    func data(at url: URL) throws -> Data
    func writeDataAtomically(_ data: Data, to url: URL) throws
}

nonisolated struct FoundationRenameExecutionFileSystem: RenameExecutionFileSystem {
    func itemExists(at url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    func directoryAllowsChanges(at directoryURL: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: directoryURL.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
            && FileManager.default.isWritableFile(atPath: directoryURL.path)
    }

    func itemsReferToSameFile(_ firstURL: URL, _ secondURL: URL) throws -> Bool {
        if firstURL.standardizedFileURL.path == secondURL.standardizedFileURL.path {
            return true
        }
        guard itemExists(at: firstURL), itemExists(at: secondURL) else { return false }
        let keys: Set<URLResourceKey> = [.fileResourceIdentifierKey]
        let first = try firstURL.resourceValues(forKeys: keys).fileResourceIdentifier
        let second = try secondURL.resourceValues(forKeys: keys).fileResourceIdentifier
        guard let first, let second else { return false }
        return (first as AnyObject).isEqual(second)
    }

    func moveItem(at sourceURL: URL, to destinationURL: URL) throws {
        try FileManager.default.moveItem(at: sourceURL, to: destinationURL)
    }

    func copyItem(at sourceURL: URL, to destinationURL: URL) throws {
        try FileManager.default.copyItem(at: sourceURL, to: destinationURL)
    }

    func removeItem(at url: URL) throws {
        try FileManager.default.removeItem(at: url)
    }

    func data(at url: URL) throws -> Data {
        try Data(contentsOf: url)
    }

    func writeDataAtomically(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
    }
}

nonisolated enum RenameExecutionStatus: String, Equatable, Sendable {
    case succeeded
    case cancelled
    case preflightFailed
    case failed
}

nonisolated enum RenameExecutionRollbackStatus: String, Equatable, Sendable {
    case notNeeded
    case succeeded
    case failed
}

nonisolated enum RenameExecutionArtifactLocation: String, Equatable, Sendable {
    case source
    case temporary
    case destination
    case missing
}

nonisolated struct RenameExecutionIssue: Equatable, Sendable {
    enum Code: String, Equatable, Sendable {
        case planNotExecutable
        case malformedPlan
        case sourceMissing
        case duplicateSource
        case duplicateDestination
        case destinationOccupied
        case directoryNotWritable
        case destinationNotReserved
        case temporaryPathUnavailable
        case invalidMetadataSidecar
        case invalidOriginalFilenameMetadata
        case cancelled
        case moveFailed
        case injectedFailure
        case metadataUpdateFailed
        case rollbackMoveFailed
        case rollbackMetadataRestoreFailed
        /// Post-commit, non-fatal: a split RAW+JPEG `.xmp` left beside only the JPEG kept the
        /// RAW's develop block.
        case pairedDevelopDetachFailed
    }

    let code: Code
    let itemIndex: Int?
    let artifactIdentifier: String?
    let sourceURL: URL?
    let destinationURL: URL?
    let detail: String
}

nonisolated struct RenameExecutionMove: Equatable, Sendable {
    enum Phase: String, Equatable, Sendable {
        case stage
        case commit
        case rollbackStage
        case rollbackRestore
    }

    let ordinal: Int
    let phase: Phase
    let itemIndex: Int
    let artifactIdentifier: String
    let sourceURL: URL
    let destinationURL: URL
}

nonisolated struct RenameExecutionResidual: Equatable, Sendable {
    let itemIndex: Int
    let artifactIdentifier: String
    let location: RenameExecutionArtifactLocation
    let currentURL: URL?
    let expectedSourceURL: URL
    let intendedDestinationURL: URL
    let temporaryURL: URL
    /// True means the executor could not prove that the original JSON bytes were restored.
    let metadataMayContainUpdatedSourceFile: Bool
}

nonisolated struct RenameExecutionBundleResult: Equatable, Sendable {
    let itemIndex: Int
    let sourceImageURL: URL
    let destinationImageURL: URL?
    let artifactIdentifiers: [String]
    let completedArtifactIdentifiers: [String]
}

nonisolated struct RenameExecutionResult: Equatable, Sendable {
    let status: RenameExecutionStatus
    let rollbackStatus: RenameExecutionRollbackStatus
    let bundles: [RenameExecutionBundleResult]
    let moves: [RenameExecutionMove]
    let issues: [RenameExecutionIssue]
    let residuals: [RenameExecutionResidual]

    var succeeded: Bool { status == .succeeded }
}

/// Executes a previously generated immutable plan. It never re-renders a recipe or discovers new
/// artifacts: the plan is the complete authority for which paths belong to each bundle.
nonisolated struct RenameExecutionService: Sendable {
    typealias CancellationCheck = @Sendable () -> Bool
    typealias MoveCompletionHook = @Sendable (RenameExecutionMove) -> String?

    private let fileSystem: any RenameExecutionFileSystem
    private let temporaryNameToken: @Sendable () -> String
    private let cancellationRequested: CancellationCheck
    private let afterMove: MoveCompletionHook
    private let originalFilenameMetadataCodec: any RenameOriginalFilenameMetadataCodec

    init(
        fileSystem: any RenameExecutionFileSystem = FoundationRenameExecutionFileSystem(),
        temporaryNameToken: @escaping @Sendable () -> String = { UUID().uuidString },
        cancellationRequested: @escaping CancellationCheck = { false },
        afterMove: @escaping MoveCompletionHook = { _ in nil },
        originalFilenameMetadataCodec: any RenameOriginalFilenameMetadataCodec =
            SwiftExifRenameOriginalFilenameMetadataCodec()
    ) {
        self.fileSystem = fileSystem
        self.temporaryNameToken = temporaryNameToken
        self.cancellationRequested = cancellationRequested
        self.afterMove = afterMove
        self.originalFilenameMetadataCodec = originalFilenameMetadataCodec
    }

    func execute(_ plan: RenamePlan) async -> RenameExecutionResult {
        switch prepare(plan) {
        case let .failure(failure):
            return RenameExecutionResult(
                status: .preflightFailed,
                rollbackStatus: .notNeeded,
                bundles: Self.bundleResults(plan: plan, states: []),
                moves: [],
                issues: failure.issues,
                residuals: []
            )
        case let .success(prepared):
            return await executePrepared(plan: plan, actions: prepared)
        }
    }

    private func executePrepared(
        plan: RenamePlan,
        actions: [PreparedAction]
    ) async -> RenameExecutionResult {
        guard !isCancellationRequested else {
            return RenameExecutionResult(
                status: .cancelled,
                rollbackStatus: .notNeeded,
                bundles: Self.bundleResults(plan: plan, states: []),
                moves: [],
                issues: [Self.cancellationIssue()],
                residuals: []
            )
        }
        guard !actions.isEmpty else {
            return RenameExecutionResult(
                status: .succeeded,
                rollbackStatus: .notNeeded,
                bundles: Self.bundleResults(plan: plan, states: []),
                moves: [],
                issues: [],
                residuals: []
            )
        }

        var states = actions.map { ActionState(action: $0) }
        var moves: [RenameExecutionMove] = []
        var moveOrdinal = 0

        func completedMove(
            phase: RenameExecutionMove.Phase,
            stateIndex: Int,
            source: URL,
            destination: URL
        ) -> RenameExecutionMove {
            moveOrdinal += 1
            let action = states[stateIndex].action
            return RenameExecutionMove(
                ordinal: moveOrdinal,
                phase: phase,
                itemIndex: action.itemIndex,
                artifactIdentifier: action.artifact.identifier,
                sourceURL: source,
                destinationURL: destination
            )
        }

        for index in states.indices {
            let action = states[index].action
            if isCancellationRequested {
                return rollback(
                    plan: plan,
                    states: &states,
                    moves: &moves,
                    triggeringStatus: .cancelled,
                    triggeringIssue: Self.cancellationIssue()
                )
            }
            do {
                guard !fileSystem.itemExists(at: action.temporaryURL) else {
                    throw ExecutionError(String(localized: "Another file appeared with the temporary name used while renaming."))
                }
                // A source shared with an image outside the rename (RAW+JPEG partner left
                // behind) is copied, so the partner keeps its sidecar.
                if action.artifact.preservesSource {
                    try fileSystem.copyItem(at: action.artifact.sourceURL, to: action.temporaryURL)
                } else {
                    try fileSystem.moveItem(at: action.artifact.sourceURL, to: action.temporaryURL)
                }
                states[index].location = .temporary
                let event = completedMove(
                    phase: .stage,
                    stateIndex: index,
                    source: action.artifact.sourceURL,
                    destination: action.temporaryURL
                )
                moves.append(event)
                if let detail = afterMove(event) {
                    return rollback(
                        plan: plan,
                        states: &states,
                        moves: &moves,
                        triggeringStatus: .failed,
                        triggeringIssue: Self.issue(.injectedFailure, action: action, detail: detail)
                    )
                }
                if isCancellationRequested {
                    return rollback(
                        plan: plan,
                        states: &states,
                        moves: &moves,
                        triggeringStatus: .cancelled,
                        triggeringIssue: Self.cancellationIssue()
                    )
                }
            } catch {
                return rollback(
                    plan: plan,
                    states: &states,
                    moves: &moves,
                    triggeringStatus: .failed,
                    triggeringIssue: Self.issue(.moveFailed, action: action, detail: UserFacingErrorCause.sentence(for: error))
                )
            }
            await Task.yield()
        }

        // Metadata is changed only after every source is safely staged. Original bytes remain in
        // memory and are restored before rollback puts the file back at its source path. This
        // applies equally to JSON sourceFile updates, embedded JPEG XMP, and RAW XMP sidecars.
        for index in states.indices {
            guard let updatedData = states[index].action.updatedMetadataData else { continue }
            if isCancellationRequested {
                return rollback(
                    plan: plan,
                    states: &states,
                    moves: &moves,
                    triggeringStatus: .cancelled,
                    triggeringIssue: Self.cancellationIssue()
                )
            }
            do {
                try fileSystem.writeDataAtomically(updatedData, to: states[index].action.temporaryURL)
                states[index].metadataWasUpdated = true
            } catch {
                return rollback(
                    plan: plan,
                    states: &states,
                    moves: &moves,
                    triggeringStatus: .failed,
                    triggeringIssue: Self.issue(
                        .metadataUpdateFailed,
                        action: states[index].action,
                        detail: UserFacingErrorCause.sentence(for: error)
                    )
                )
            }
            await Task.yield()
        }

        for index in states.indices {
            let action = states[index].action
            if isCancellationRequested {
                return rollback(
                    plan: plan,
                    states: &states,
                    moves: &moves,
                    triggeringStatus: .cancelled,
                    triggeringIssue: Self.cancellationIssue()
                )
            }
            do {
                guard !fileSystem.itemExists(at: action.artifact.destinationURL) else {
                    throw ExecutionError(String(localized: "A file with that name appeared while renaming."))
                }
                try fileSystem.moveItem(at: action.temporaryURL, to: action.artifact.destinationURL)
                states[index].location = .destination
                let event = completedMove(
                    phase: .commit,
                    stateIndex: index,
                    source: action.temporaryURL,
                    destination: action.artifact.destinationURL
                )
                moves.append(event)
                if let detail = afterMove(event) {
                    return rollback(
                        plan: plan,
                        states: &states,
                        moves: &moves,
                        triggeringStatus: .failed,
                        triggeringIssue: Self.issue(.injectedFailure, action: action, detail: detail)
                    )
                }
                if isCancellationRequested {
                    return rollback(
                        plan: plan,
                        states: &states,
                        moves: &moves,
                        triggeringStatus: .cancelled,
                        triggeringIssue: Self.cancellationIssue()
                    )
                }
            } catch {
                return rollback(
                    plan: plan,
                    states: &states,
                    moves: &moves,
                    triggeringStatus: .failed,
                    triggeringIssue: Self.issue(.moveFailed, action: action, detail: UserFacingErrorCause.sentence(for: error))
                )
            }
            await Task.yield()
        }

        // A RAW renamed away from its JPEG left the shared `.xmp` beside only the JPEG: strip the
        // RAW's develop block there too (the renamed copy already carries it). Best effort after
        // commit — the rename itself succeeded — but a failure is reported.
        var postCommitIssues: [RenameExecutionIssue] = []
        for state in states where state.action.detachesRawDevelopAtSourceAfterCommit {
            let action = state.action
            do {
                let data = try fileSystem.data(at: action.artifact.sourceURL)
                if let stripped = XMPSidecarService.removingDevelopBlock(from: data) {
                    try fileSystem.writeDataAtomically(stripped, to: action.artifact.sourceURL)
                }
            } catch {
                postCommitIssues.append(Self.issue(
                    .pairedDevelopDetachFailed,
                    action: action,
                    detail: String(localized: "The RAW's edits couldn't be removed from the XMP file left with its JPEG. \(UserFacingErrorCause.sentence(for: error))")
                ))
            }
        }

        return RenameExecutionResult(
            status: .succeeded,
            rollbackStatus: .notNeeded,
            bundles: Self.bundleResults(plan: plan, states: states),
            moves: moves,
            issues: postCommitIssues,
            residuals: []
        )
    }

    private func prepare(_ plan: RenamePlan) -> Result<[PreparedAction], PreflightFailure> {
        var issues: [RenameExecutionIssue] = []
        guard plan.canExecute else {
            return .failure(PreflightFailure(issues: [RenameExecutionIssue(
                code: .planNotExecutable,
                itemIndex: nil,
                artifactIdentifier: nil,
                sourceURL: nil,
                destinationURL: nil,
                detail: String(localized: "Some files in the preview have problems. Fix them and try again.")
            )]))
        }

        let reservedPaths = Set(plan.reservedDestinationURLs.map(Self.path))
        var moving: [(entry: RenamePlanEntry, artifact: RenameArtifactAction)] = []
        for entry in plan.entries where entry.disposition == .blocked {
            issues.append(Self.issue(
                .planNotExecutable,
                entry: entry,
                artifact: nil,
                detail: String(localized: "This file is blocked from renaming. Fix it in the preview and try again.")
            ))
        }
        for entry in plan.entries where entry.disposition == .rename {
            let imageActions = entry.plannedArtifactActions.filter { $0.role == .image }
            if imageActions.count != 1
                || imageActions.first?.sourceURL.standardizedFileURL != entry.sourceImageURL.standardizedFileURL
                || imageActions.first?.destinationURL.standardizedFileURL != entry.plannedDestinationImageURL?.standardizedFileURL {
                issues.append(Self.issue(
                    .malformedPlan,
                    entry: entry,
                    artifact: imageActions.first,
                    detail: String(localized: "The rename preview doesn't match this photo. Refresh the preview and try again.")
                ))
            }
            for artifact in entry.plannedArtifactActions where artifact.changesPath {
                moving.append((entry, artifact))
                if Self.path(artifact.sourceURL.deletingLastPathComponent())
                    != Self.path(artifact.destinationURL.deletingLastPathComponent()) {
                    issues.append(Self.issue(
                        .malformedPlan,
                        entry: entry,
                        artifact: artifact,
                        detail: String(localized: "Renaming can't move files to another folder.")
                    ))
                }
                if !reservedPaths.contains(Self.path(artifact.destinationURL)) {
                    issues.append(Self.issue(
                        .destinationNotReserved,
                        entry: entry,
                        artifact: artifact,
                        detail: String(localized: "The new name wasn't checked in the preview. Refresh the preview and try again.")
                    ))
                }
            }
        }

        for index in moving.indices {
            let candidate = moving[index]
            guard fileSystem.itemExists(at: candidate.artifact.sourceURL) else {
                issues.append(Self.issue(
                    .sourceMissing,
                    entry: candidate.entry,
                    artifact: candidate.artifact,
                    detail: String(localized: "The file is no longer there.")
                ))
                continue
            }
            for otherIndex in moving.indices where otherIndex < index {
                let other = moving[otherIndex]
                do {
                    if try fileSystem.itemsReferToSameFile(candidate.artifact.sourceURL, other.artifact.sourceURL) {
                        issues.append(Self.issue(
                            .duplicateSource,
                            entry: candidate.entry,
                            artifact: candidate.artifact,
                            detail: String(localized: "This file appears twice in the rename.")
                        ))
                    }
                } catch {
                    issues.append(Self.issue(
                        .malformedPlan,
                        entry: candidate.entry,
                        artifact: candidate.artifact,
                        detail: String(localized: "Couldn't check the files. \(UserFacingErrorCause.sentence(for: error))")
                    ))
                }
                if Self.path(candidate.artifact.destinationURL) == Self.path(other.artifact.destinationURL) {
                    issues.append(Self.issue(
                        .duplicateDestination,
                        entry: candidate.entry,
                        artifact: candidate.artifact,
                        detail: String(localized: "Two files would get the same name.")
                    ))
                }
            }
        }

        for candidate in moving where fileSystem.itemExists(at: candidate.artifact.destinationURL) {
            var destinationIsMovingSource = false
            for source in moving where !source.artifact.preservesSource {
                do {
                    if try fileSystem.itemsReferToSameFile(candidate.artifact.destinationURL, source.artifact.sourceURL) {
                        destinationIsMovingSource = true
                        break
                    }
                } catch {
                    issues.append(Self.issue(
                        .malformedPlan,
                        entry: candidate.entry,
                        artifact: candidate.artifact,
                        detail: String(localized: "Couldn't check the existing file with that name. \(UserFacingErrorCause.sentence(for: error))")
                    ))
                }
            }
            if !destinationIsMovingSource {
                issues.append(Self.issue(
                    .destinationOccupied,
                    entry: candidate.entry,
                    artifact: candidate.artifact,
                    detail: String(localized: "A file with that name already exists.")
                ))
            }
        }


        let requiredDirectories = Set(moving.flatMap {
            [$0.artifact.sourceURL.deletingLastPathComponent(), $0.artifact.destinationURL.deletingLastPathComponent()]
        })
        for directory in requiredDirectories where !fileSystem.directoryAllowsChanges(at: directory) {
            issues.append(RenameExecutionIssue(
                code: .directoryNotWritable,
                itemIndex: nil,
                artifactIdentifier: nil,
                sourceURL: directory,
                destinationURL: nil,
                detail: String(localized: "The folder is read-only or access was denied.")
            ))
        }

        guard issues.isEmpty else { return .failure(PreflightFailure(issues: issues)) }

        var prepared: [PreparedAction] = []
        var unavailableTemporaryPaths = Set(moving.flatMap {
            [Self.path($0.artifact.sourceURL), Self.path($0.artifact.destinationURL)]
        })
        for candidate in moving {
            guard let temporaryURL = makeTemporaryURL(
                nextTo: candidate.artifact.sourceURL,
                unavailablePaths: &unavailableTemporaryPaths
            ) else {
                issues.append(Self.issue(
                    .temporaryPathUnavailable,
                    entry: candidate.entry,
                    artifact: candidate.artifact,
                    detail: String(localized: "Couldn't find a free temporary name in the folder. Try again.")
                ))
                continue
            }
            do {
                let split = splitPairDevelopPlan(plan: plan, artifact: candidate.artifact)
                var metadata = try preparedMetadataUpdate(
                    plan: plan,
                    entry: candidate.entry,
                    artifact: candidate.artifact
                )
                if split.detachAtDestination {
                    // The copy lands beside only non-RAW photos: it carries the descriptive
                    // record but not the RAW's develop block (the JPEG keeps its embedded one).
                    let original = try metadata?.original ?? fileSystem.data(at: candidate.artifact.sourceURL)
                    let base = metadata?.updated ?? original
                    if let stripped = XMPSidecarService.removingDevelopBlock(from: base) {
                        metadata = (original, stripped)
                    }
                }
                var action = PreparedAction(
                    itemIndex: candidate.entry.itemIndex,
                    artifact: candidate.artifact,
                    temporaryURL: temporaryURL,
                    originalMetadataData: metadata?.original,
                    updatedMetadataData: metadata?.updated
                )
                action.detachesRawDevelopAtSourceAfterCommit = split.detachAtSource
                prepared.append(action)
            } catch {
                issues.append(Self.issue(
                    candidate.artifact.originalFilenameMetadataMutation == nil
                        ? .invalidMetadataSidecar
                        : .invalidOriginalFilenameMetadata,
                    entry: candidate.entry,
                    artifact: candidate.artifact,
                    detail: Self.metadataPreparationCause(error)
                ))
            }
        }
        return issues.isEmpty ? .success(prepared) : .failure(PreflightFailure(issues: issues))
    }

    /// For a stem `.xmp` copied because its RAW+JPEG pair is split by this rename: the RAW owns
    /// its Camera Raw block, so whichever half ends up beside only non-RAW photos must lose it —
    /// otherwise that JPEG adopts the RAW's develop in place of its own embedded settings (and
    /// its own redactions). The half that stays with a RAW keeps it.
    private func splitPairDevelopPlan(
        plan: RenamePlan,
        artifact: RenameArtifactAction
    ) -> (detachAtDestination: Bool, detachAtSource: Bool) {
        guard artifact.identifier == "xmp", artifact.preservesSource else { return (false, false) }
        let sourceStem = artifact.sourceURL.deletingPathExtension().lastPathComponent
        let sourceFolder = artifact.sourceURL.deletingLastPathComponent()
        // Probed before anything moves: does this pair include a RAW at all?
        guard !rawImageURLs(stem: sourceStem, in: sourceFolder).isEmpty else { return (false, false) }
        let destinationStem = artifact.destinationURL.deletingPathExtension().lastPathComponent
        let destinationFolder = artifact.destinationURL.deletingLastPathComponent()
        return (
            !rawWillRemain(stem: destinationStem, in: destinationFolder, plan: plan),
            !rawWillRemain(stem: sourceStem, in: sourceFolder, plan: plan)
        )
    }

    /// Whether a RAW named `stem` sits in `folder` once the plan has run: one renamed onto that
    /// stem, or one already there that the plan doesn't move away.
    private func rawWillRemain(stem: String, in folder: URL, plan: RenamePlan) -> Bool {
        func stemKey(_ url: URL) -> String {
            Self.path(url.deletingPathExtension()).lowercased()
        }
        let key = stemKey(folder.appendingPathComponent(stem))
        let renamed = plan.entries.filter { $0.disposition == .rename }
        if renamed.contains(where: { entry in
            guard let destination = entry.plannedDestinationImageURL else { return false }
            return SupportedImageFormats.isRaw(url: destination) && stemKey(destination) == key
        }) {
            return true
        }
        let movingAway = Set(renamed.map { Self.path($0.sourceImageURL).lowercased() })
        return rawImageURLs(stem: stem, in: folder).contains { !movingAway.contains(Self.path($0).lowercased()) }
    }

    /// Existing RAW files named `stem` in `folder`, probed through the injected file system.
    private func rawImageURLs(stem: String, in folder: URL) -> [URL] {
        SupportedImageFormats.rawExtensions.sorted().flatMap { ext in
            Set([ext.lowercased(), ext.uppercased()]).map {
                folder.appendingPathComponent(stem).appendingPathExtension($0)
            }
        }.filter { fileSystem.itemExists(at: $0) }
    }

    private func preparedMetadataUpdate(
        plan: RenamePlan,
        entry: RenamePlanEntry,
        artifact: RenameArtifactAction
    ) throws -> (original: Data, updated: Data)? {
        if let mutation = artifact.originalFilenameMetadataMutation {
            let expectedStorage: RenameOriginalFilenameMetadataMutation.Storage =
                artifact.role == .image ? .embeddedImageXMP : .xmpSidecar
            guard mutation.storage == expectedStorage else {
                throw ExecutionError(String(localized: "The planned metadata change doesn't match this file. Refresh the preview and try again."))
            }
            let original = try fileSystem.data(at: artifact.sourceURL)
            return (
                original,
                try originalFilenameMetadataCodec.applying(mutation, to: original)
            )
        }

        guard artifact.identifier == "photo-metadata-current"
                || artifact.identifier == "photo-metadata-legacy" else { return nil }
        guard let destinationImageURL = entry.plannedDestinationImageURL else {
            throw ExecutionError(String(localized: "Its saved metadata has no photo to follow. Refresh the preview and try again."))
        }
        let original = try fileSystem.data(at: artifact.sourceURL)
        guard var object = try JSONSerialization.jsonObject(with: original) as? [String: Any],
              let currentOwner = object["sourceFile"] as? String else {
            throw ExecutionError(String(localized: "Its saved metadata file couldn't be read."))
        }
        // A stem-named legacy record is shared by a RAW+JPEG pair but owned by one of them.
        // When both are renamed it moves once; keep it pointing at its actual owner.
        let sourceFolder = Self.path(entry.sourceImageURL.deletingLastPathComponent())
        let owningDestination = plan.entries.first {
            $0.sourceImageURL.lastPathComponent == currentOwner
                && Self.path($0.sourceImageURL.deletingLastPathComponent()) == sourceFolder
        }?.plannedDestinationImageURL
        object["sourceFile"] = (owningDestination ?? destinationImageURL).lastPathComponent
        let updated = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        return (original, updated)
    }

    private func makeTemporaryURL(nextTo sourceURL: URL, unavailablePaths: inout Set<String>) -> URL? {
        let directory = sourceURL.deletingLastPathComponent()
        for attempt in 1...256 {
            let token = temporaryNameToken()
                .replacingOccurrences(of: "/", with: "-")
                .replacingOccurrences(of: ":", with: "-")
            let candidate = directory.appendingPathComponent(
                ".aagedal-rename-\(token)-\(attempt)-\(sourceURL.lastPathComponent)"
            )
            let candidatePath = Self.path(candidate)
            if unavailablePaths.insert(candidatePath).inserted,
               !fileSystem.itemExists(at: candidate) {
                return candidate
            }
        }
        return nil
    }

    private func rollback(
        plan: RenamePlan,
        states: inout [ActionState],
        moves: inout [RenameExecutionMove],
        triggeringStatus: RenameExecutionStatus,
        triggeringIssue: RenameExecutionIssue
    ) -> RenameExecutionResult {
        var rollbackIssues: [RenameExecutionIssue] = []
        var moveOrdinal = moves.count

        // Copies never vacated their source: undo them by deleting the copy.
        for index in states.indices.reversed()
        where states[index].action.artifact.preservesSource && states[index].location != .source {
            let action = states[index].action
            do {
                try fileSystem.removeItem(
                    at: states[index].location == .destination ? action.artifact.destinationURL : action.temporaryURL
                )
                states[index].location = .source
                states[index].metadataWasUpdated = false
            } catch {
                rollbackIssues.append(Self.issue(
                    .rollbackMoveFailed,
                    action: action,
                    detail: UserFacingErrorCause.sentence(for: error)
                ))
            }
        }

        // Re-stage committed destinations first. This vacates every cycle destination before any
        // action attempts to reclaim its original source path.
        for index in states.indices.reversed()
        where states[index].location == .destination && !states[index].action.artifact.preservesSource {
            let action = states[index].action
            do {
                guard !fileSystem.itemExists(at: action.temporaryURL) else {
                    throw ExecutionError(String(localized: "Another file is using the temporary name needed to put it back."))
                }
                try fileSystem.moveItem(at: action.artifact.destinationURL, to: action.temporaryURL)
                states[index].location = .temporary
                moveOrdinal += 1
                moves.append(RenameExecutionMove(
                    ordinal: moveOrdinal,
                    phase: .rollbackStage,
                    itemIndex: action.itemIndex,
                    artifactIdentifier: action.artifact.identifier,
                    sourceURL: action.artifact.destinationURL,
                    destinationURL: action.temporaryURL
                ))
            } catch {
                rollbackIssues.append(Self.issue(
                    .rollbackMoveFailed,
                    action: action,
                    detail: UserFacingErrorCause.sentence(for: error)
                ))
            }
        }

        // Put byte-for-byte original JSON back before returning sidecars to their original names.
        for index in states.indices
        where states[index].metadataWasUpdated && !states[index].action.artifact.preservesSource {
            let action = states[index].action
            guard let original = action.originalMetadataData else { continue }
            let currentURL: URL
            switch states[index].location {
            case .temporary: currentURL = action.temporaryURL
            case .destination: currentURL = action.artifact.destinationURL
            case .source: currentURL = action.artifact.sourceURL
            }
            do {
                try fileSystem.writeDataAtomically(original, to: currentURL)
                states[index].metadataWasUpdated = false
            } catch {
                rollbackIssues.append(Self.issue(
                    .rollbackMetadataRestoreFailed,
                    action: action,
                    detail: UserFacingErrorCause.sentence(for: error)
                ))
            }
        }

        for index in states.indices
        where states[index].location == .temporary && !states[index].action.artifact.preservesSource {
            let action = states[index].action
            do {
                guard !fileSystem.itemExists(at: action.artifact.sourceURL) else {
                    throw ExecutionError(String(localized: "A file with the original name already exists."))
                }
                try fileSystem.moveItem(at: action.temporaryURL, to: action.artifact.sourceURL)
                states[index].location = .source
                moveOrdinal += 1
                moves.append(RenameExecutionMove(
                    ordinal: moveOrdinal,
                    phase: .rollbackRestore,
                    itemIndex: action.itemIndex,
                    artifactIdentifier: action.artifact.identifier,
                    sourceURL: action.temporaryURL,
                    destinationURL: action.artifact.sourceURL
                ))
            } catch {
                rollbackIssues.append(Self.issue(
                    .rollbackMoveFailed,
                    action: action,
                    detail: UserFacingErrorCause.sentence(for: error)
                ))
            }
        }

        let residuals = states.compactMap { state -> RenameExecutionResidual? in
            guard state.location != .source || state.metadataWasUpdated else { return nil }
            let expected: (location: RenameExecutionArtifactLocation, url: URL)
            switch state.location {
            case .source: expected = (.source, state.action.artifact.sourceURL)
            case .temporary: expected = (.temporary, state.action.temporaryURL)
            case .destination: expected = (.destination, state.action.artifact.destinationURL)
            }
            // Failed filesystem operations are not assumed to be atomic. Report missing when no
            // candidate path exists, and otherwise prefer the state transition we last observed.
            let candidates: [(RenameExecutionArtifactLocation, URL)] = [
                expected,
                (.source, state.action.artifact.sourceURL),
                (.temporary, state.action.temporaryURL),
                (.destination, state.action.artifact.destinationURL),
            ]
            let observed = candidates.first { fileSystem.itemExists(at: $0.1) }
            return RenameExecutionResidual(
                itemIndex: state.action.itemIndex,
                artifactIdentifier: state.action.artifact.identifier,
                location: observed?.0 ?? .missing,
                currentURL: observed?.1,
                expectedSourceURL: state.action.artifact.sourceURL,
                intendedDestinationURL: state.action.artifact.destinationURL,
                temporaryURL: state.action.temporaryURL,
                metadataMayContainUpdatedSourceFile: state.metadataWasUpdated
            )
        }
        let rollbackSucceeded = rollbackIssues.isEmpty && residuals.isEmpty
        return RenameExecutionResult(
            status: triggeringStatus,
            rollbackStatus: rollbackSucceeded ? .succeeded : .failed,
            bundles: Self.bundleResults(plan: plan, states: states),
            moves: moves,
            issues: [triggeringIssue] + rollbackIssues,
            residuals: residuals
        )
    }

    private var isCancellationRequested: Bool {
        Task.isCancelled || cancellationRequested()
    }

    private static func bundleResults(
        plan: RenamePlan,
        states: [ActionState]
    ) -> [RenameExecutionBundleResult] {
        plan.entries.filter { $0.disposition == .rename || $0.disposition == .unchanged }.map { entry in
            let entryStates = states.filter { $0.action.itemIndex == entry.itemIndex }
            return RenameExecutionBundleResult(
                itemIndex: entry.itemIndex,
                sourceImageURL: entry.sourceImageURL,
                destinationImageURL: entry.plannedDestinationImageURL,
                artifactIdentifiers: entry.plannedArtifactActions.map(\.identifier),
                completedArtifactIdentifiers: entryStates.compactMap {
                    $0.location == .destination ? $0.action.artifact.identifier : nil
                }
            )
        }
    }

    private static func cancellationIssue() -> RenameExecutionIssue {
        RenameExecutionIssue(
            code: .cancelled,
            itemIndex: nil,
            artifactIdentifier: nil,
            sourceURL: nil,
            destinationURL: nil,
            detail: String(localized: "The rename was cancelled before it finished.")
        )
    }

    private static func issue(
        _ code: RenameExecutionIssue.Code,
        entry: RenamePlanEntry,
        artifact: RenameArtifactAction?,
        detail: String
    ) -> RenameExecutionIssue {
        RenameExecutionIssue(
            code: code,
            itemIndex: entry.itemIndex,
            artifactIdentifier: artifact?.identifier,
            sourceURL: artifact?.sourceURL ?? entry.sourceImageURL,
            destinationURL: artifact?.destinationURL ?? entry.plannedDestinationImageURL,
            detail: detail
        )
    }

    private static func issue(
        _ code: RenameExecutionIssue.Code,
        action: PreparedAction,
        detail: String
    ) -> RenameExecutionIssue {
        RenameExecutionIssue(
            code: code,
            itemIndex: action.itemIndex,
            artifactIdentifier: action.artifact.identifier,
            sourceURL: action.artifact.sourceURL,
            destinationURL: action.artifact.destinationURL,
            detail: detail
        )
    }

    /// Reading or parsing a file's metadata failed; a parse error isn't a disk problem.
    private static func metadataPreparationCause(_ error: Error) -> String {
        if error is ExecutionError { return UserFacingErrorCause.sentence(for: error) }
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain, ns.code == NSPropertyListReadCorruptError {
            return String(localized: "Its saved metadata file is damaged.")
        }
        if ns.domain == NSCocoaErrorDomain || ns.domain == NSPOSIXErrorDomain {
            return String(localized: "Its saved metadata couldn't be read. \(UserFacingErrorCause.sentence(for: error))")
        }
        return String(localized: "Its saved metadata couldn't be read.")
    }

    private static func path(_ url: URL) -> String {
        url.standardizedFileURL.path
    }

    private struct PreparedAction: Sendable {
        let itemIndex: Int
        let artifact: RenameArtifactAction
        let temporaryURL: URL
        let originalMetadataData: Data?
        let updatedMetadataData: Data?
        /// A split RAW+JPEG `.xmp` whose source stays beside only non-RAW photos.
        var detachesRawDevelopAtSourceAfterCommit = false
    }

    private struct ActionState: Sendable {
        enum Location: Sendable {
            case source
            case temporary
            case destination

            var publicLocation: RenameExecutionArtifactLocation {
                switch self {
                case .source: return .source
                case .temporary: return .temporary
                case .destination: return .destination
                }
            }
        }

        let action: PreparedAction
        var location: Location = .source
        var metadataWasUpdated = false
    }

    private struct ExecutionError: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    private struct PreflightFailure: Error {
        let issues: [RenameExecutionIssue]
    }
}
