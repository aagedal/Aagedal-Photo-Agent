import Foundation

/// Canonical lookup key for filename-derived associations. Resolve the parent independently so the
/// old leaf may already have been moved while a symlinked folder still resolves deterministically.
nonisolated func renameReassociationLookupURL(_ url: URL) -> URL {
    let standardized = url.standardizedFileURL
    let resolvedParent = standardized.deletingLastPathComponent().resolvingSymlinksInPath()
    return resolvedParent
        .appendingPathComponent(standardized.lastPathComponent, isDirectory: false)
        .standardizedFileURL
}

nonisolated struct RenameReassociationIssue: Equatable, Sendable {
    enum Subsystem: String, Equatable, Sendable {
        case faceData
        case imageAnalysis
        case voiceMemoCompanion
    }

    let subsystem: Subsystem
    let detail: String
}

nonisolated struct RenameReassociationResult: Equatable, Sendable {
    let faceReferenceCount: Int
    let analysisCaseCount: Int
    let voiceMemoCompanionCount: Int
    let issues: [RenameReassociationIssue]

    var succeeded: Bool { issues.isEmpty }

    static let noChanges = RenameReassociationResult(
        faceReferenceCount: 0,
        analysisCaseCount: 0,
        voiceMemoCompanionCount: 0,
        issues: []
    )
}

/// Updates persistent records that genuinely use image paths as lookup keys after the filesystem
/// transaction succeeds. Hash-keyed Develop catalogs and source-identity evidence are intentionally
/// excluded: their association already survives a rename and rewriting them would weaken identity.
nonisolated struct RenameReassociationService: Sendable {
    func reassociate(
        folderURL: URL,
        mappings: [BatchRenameExecutionPresentation.Mapping]
    ) async -> RenameReassociationResult {
        guard !mappings.isEmpty else { return .noChanges }

        var faceReferenceCount = 0
        var analysisCaseCount = 0
        var voiceMemoCompanionCount = 0
        var issues: [RenameReassociationIssue] = []

        let faceLoad = await FaceDataFolderLoadService.shared.loadDocument(folderURL: folderURL)
        if case .complete(let snapshot) = faceLoad, var faceData = snapshot.faceData {
            faceReferenceCount = faceData.reassociateImageURLs(using: mappings)
            if faceReferenceCount > 0 {
                let persistence = await FaceDataFolderLoadService.shared.persist(faceData)
                if let failure = persistence.failureMessage {
                    issues.append(RenameReassociationIssue(
                        subsystem: .faceData,
                        detail: failure
                    ))
                }
            }
        } else if case .complete(let snapshot) = faceLoad, snapshot.documentExisted {
            issues.append(RenameReassociationIssue(
                subsystem: .faceData,
                detail: String(localized: "The saved face data couldn't be read, so it still uses the old file names.")
            ))
        } else if case .cancelled = faceLoad {
            issues.append(RenameReassociationIssue(
                subsystem: .faceData,
                detail: String(localized: "Updating face data was cancelled, so it still uses the old file names.")
            ))
        }

        do {
            let repository = try await AnalysisCaseRepository.open(sourceFolderURL: folderURL)
            analysisCaseCount = try await repository.relocateSourceHints(using: mappings)
        } catch {
            issues.append(RenameReassociationIssue(
                subsystem: .imageAnalysis,
                detail: UserFacingErrorCause.sentence(for: error)
            ))
        }

        // The import ledger keys previous imports by destination path; follow the rename so
        // re-inserting the card does not import these photos again. Best effort (logged).
        ImportLedger.recordRelocations(mappings.map { (from: $0.sourceURL, to: $0.destinationURL) })

        do {
            voiceMemoCompanionCount = try VoiceMemoCompanionRepository()
                .reassociateRenamedRecords(using: mappings)
        } catch {
            issues.append(RenameReassociationIssue(
                subsystem: .voiceMemoCompanion,
                detail: UserFacingErrorCause.sentence(for: error)
            ))
        }

        return RenameReassociationResult(
            faceReferenceCount: faceReferenceCount,
            analysisCaseCount: analysisCaseCount,
            voiceMemoCompanionCount: voiceMemoCompanionCount,
            issues: issues
        )
    }
}
