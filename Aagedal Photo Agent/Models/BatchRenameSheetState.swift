import Foundation

nonisolated struct BatchRenameSheetRequest: Identifiable, Sendable {
    let id: UUID
    let folderURL: URL
    let items: [RenamePlanningItem]

    init(
        id: UUID = UUID(),
        folderURL: URL,
        items: [RenamePlanningItem]
    ) {
        self.id = id
        self.folderURL = folderURL
        self.items = items
    }
}

nonisolated enum BatchRenameEditorComponentKind: String, CaseIterable, Sendable {
    case literal
    case originalFilename
    case originalStem
    case originalExtension
    case sequence
    case captureDate
    case fileCreationDate
    case fileModificationDate
    case metadata
    case jobTitle
    case importTitle

    var displayName: String {
        switch self {
        case .literal: return String(localized: "Text")
        case .originalFilename: return String(localized: "Original filename")
        case .originalStem: return String(localized: "Original name")
        case .originalExtension: return String(localized: "Extension")
        case .sequence: return String(localized: "Sequence")
        case .captureDate: return String(localized: "Capture date")
        case .fileCreationDate: return String(localized: "File creation date")
        case .fileModificationDate: return String(localized: "File modification date")
        case .metadata: return String(localized: "Metadata")
        case .jobTitle: return String(localized: "Job title")
        case .importTitle: return String(localized: "Import title")
        }
    }
}

nonisolated struct BatchRenameEditorComponent: Identifiable, Equatable, Sendable {
    let id: UUID
    var kind: BatchRenameEditorComponentKind
    var literal: String
    var sequenceStart: Int
    var sequenceStep: Int
    var sequencePadding: Int
    var dateFormat: String
    var captureDateFallback: BatchRenameCaptureDateFallback
    var metadataField: BatchRenameMetadataField

    init(
        id: UUID = UUID(),
        kind: BatchRenameEditorComponentKind,
        literal: String = "",
        sequenceStart: Int = 1,
        sequenceStep: Int = 1,
        sequencePadding: Int = 3,
        dateFormat: String = "yyyyMMdd",
        captureDateFallback: BatchRenameCaptureDateFallback = .fileModification,
        metadataField: BatchRenameMetadataField = .title
    ) {
        self.id = id
        self.kind = kind
        self.literal = literal
        self.sequenceStart = sequenceStart
        self.sequenceStep = sequenceStep
        self.sequencePadding = sequencePadding
        self.dateFormat = dateFormat
        self.captureDateFallback = captureDateFallback
        self.metadataField = metadataField
    }

    var recipeComponent: BatchRenameComponent {
        switch kind {
        case .literal:
            return .literal(literal)
        case .originalFilename:
            return .token(.originalFilename)
        case .originalStem:
            return .token(.originalStem)
        case .originalExtension:
            return .token(.originalExtension)
        case .sequence:
            return .token(.sequence(BatchRenameSequence(
                start: sequenceStart,
                step: sequenceStep,
                padding: sequencePadding
            )))
        case .captureDate:
            return .token(.date(BatchRenameDateToken(
                source: .capture(fallback: captureDateFallback),
                format: dateFormat
            )))
        case .fileCreationDate:
            return .token(.date(BatchRenameDateToken(source: .fileCreation, format: dateFormat)))
        case .fileModificationDate:
            return .token(.date(BatchRenameDateToken(source: .fileModification, format: dateFormat)))
        case .metadata:
            return .token(.metadata(metadataField))
        case .jobTitle:
            return .token(.jobTitle)
        case .importTitle:
            return .token(.importTitle)
        }
    }

    init(recipeComponent: BatchRenameComponent) {
        switch recipeComponent {
        case let .literal(value):
            self.init(kind: .literal, literal: value)
        case .token(.originalFilename):
            self.init(kind: .originalFilename)
        case .token(.originalStem):
            self.init(kind: .originalStem)
        case .token(.originalExtension):
            self.init(kind: .originalExtension)
        case let .token(.sequence(sequence)):
            self.init(
                kind: .sequence,
                sequenceStart: sequence.start,
                sequenceStep: sequence.step,
                sequencePadding: sequence.padding
            )
        case let .token(.date(date)):
            switch date.source {
            case let .capture(fallback):
                self.init(
                    kind: .captureDate,
                    dateFormat: date.format,
                    captureDateFallback: fallback
                )
            case .fileCreation:
                self.init(kind: .fileCreationDate, dateFormat: date.format)
            case .fileModification:
                self.init(kind: .fileModificationDate, dateFormat: date.format)
            }
        case let .token(.metadata(field)):
            self.init(kind: .metadata, metadataField: field)
        case .token(.jobTitle):
            self.init(kind: .jobTitle)
        case .token(.importTitle):
            self.init(kind: .importTitle)
        }
    }
}

nonisolated enum BatchRenameCollisionChoice: String, CaseIterable, Codable, Equatable, Sendable {
    case block
    case skip
    case deterministicSuffix

    var displayName: String {
        switch self {
        case .block: return String(localized: "Block rename")
        case .skip: return String(localized: "Skip conflicts")
        case .deterministicSuffix: return String(localized: "Append number")
        }
    }

    var policy: RenameCollisionPolicy {
        switch self {
        case .block: return .block
        case .skip: return .skip
        case .deterministicSuffix: return .appendDeterministicSuffix()
        }
    }
}

/// UI-editable recipe state kept independent from SwiftUI so recipe assembly and default behavior
/// can be tested without presenting a sheet.
nonisolated struct BatchRenameEditorState: Equatable, Sendable {
    var components: [BatchRenameEditorComponent]
    var collisionChoice: BatchRenameCollisionChoice
    private var recipeTemplate: BatchRenameRecipe

    init(
        components: [BatchRenameEditorComponent],
        collisionChoice: BatchRenameCollisionChoice = .block
    ) {
        self.components = components
        self.collisionChoice = collisionChoice
        recipeTemplate = BatchRenameRecipe(
            name: "Browser rename",
            components: components.map(\.recipeComponent),
            missingValuePolicy: .block
        )
    }

    init(sourceFilenames: [String]) {
        if sourceFilenames.count == 1, let filename = sourceFilenames.first {
            components = [BatchRenameEditorComponent(kind: .literal, literal: filename)]
        } else {
            components = [
                BatchRenameEditorComponent(kind: .originalStem),
                BatchRenameEditorComponent(kind: .literal, literal: "-"),
                BatchRenameEditorComponent(kind: .sequence),
                BatchRenameEditorComponent(kind: .literal, literal: "."),
                BatchRenameEditorComponent(kind: .originalExtension),
            ]
        }
        collisionChoice = .block
        recipeTemplate = BatchRenameRecipe(
            name: "Browser rename",
            components: components.map(\.recipeComponent),
            missingValuePolicy: .block
        )
    }

    init(recipe: BatchRenameRecipe, collisionChoice: BatchRenameCollisionChoice) {
        components = recipe.components.map(BatchRenameEditorComponent.init(recipeComponent:))
        self.collisionChoice = collisionChoice
        recipeTemplate = recipe
    }

    var recipe: BatchRenameRecipe {
        var result = recipeTemplate
        result.components = components.map(\.recipeComponent)
        return result
    }

    func recipe(named name: String) -> BatchRenameRecipe {
        var result = recipe
        result.name = name
        return result
    }

    mutating func setRecipeName(_ name: String) {
        recipeTemplate.name = name
    }
}

nonisolated struct BatchRenamePreviewRow: Identifiable, Equatable, Sendable {
    let id: Int
    let oldName: String
    let requestedName: String
    let plannedName: String
    let disposition: RenamePlanEntryDisposition
    let blockingIssueCount: Int
    let warningIssueCount: Int
    let issueText: String

    init(entry: RenamePlanEntry) {
        id = entry.itemIndex
        oldName = entry.sourceImageURL.lastPathComponent
        requestedName = entry.requestedDestinationImageURL?.lastPathComponent ?? "—"
        plannedName = entry.plannedDestinationImageURL?.lastPathComponent ?? "—"
        disposition = entry.disposition
        blockingIssueCount = entry.issues.count { $0.severity == .blocking }
        warningIssueCount = entry.issues.count { $0.severity == .warning }
        issueText = entry.issues.map(Self.describe).joined(separator: "; ")
    }

    private static func describe(_ issue: RenamePlanIssue) -> String {
        switch issue.code {
        case .missingValue(_, let token, let resolution):
            return String(localized: "Missing \(tokenName(token)) (\(resolutionName(resolution)))")
        case .recipeProblem(.invalidRegularExpression(_, let pattern)):
            return String(localized: "Invalid regular expression: \(pattern)")
        case .recipeProblem(.regularExpressionTimedOut(_, let pattern)):
            return String(localized: "Regular expression took too long to evaluate: \(pattern)")
        case .invalidFilename(let reason):
            switch reason {
            case .empty: return String(localized: "Filename is empty")
            case .dotPathComponent: return String(localized: "Filename cannot be . or ..")
            case .forbiddenCharacter: return String(localized: "Filename contains a forbidden character")
            case .trailingSpaceOrPeriod: return String(localized: "Filename ends in a space or period")
            case .exceedsFilesystemByteLimit: return String(localized: "Filename is too long")
            }
        case .duplicateTarget(let otherIndex, _):
            return String(localized: "Duplicates row \(otherIndex + 1)")
        case .existingDestination(let existingURL):
            return String(localized: "Already exists: \(existingURL.lastPathComponent)")
        case .caseInsensitiveCollision(let existingURL):
            return String(localized: "Case-insensitive conflict: \(existingURL.lastPathComponent)")
        case .unrecognizedImageExtension:
            return String(localized: "No recognized image extension. This file will disappear from image views, including Compare. Keep a dot followed by an image extension, such as .jpg.")
        case .caseOnlyRename:
            return String(localized: "Case-only rename")
        case .deterministicSuffixApplied(_, let requestedName, let resolvedName):
            return String(localized: "Conflict resolved: \(requestedName) → \(resolvedName)")
        case .deterministicSuffixExhausted(let maximumAttempts):
            return String(localized: "Could not find a free suffix in \(maximumAttempts) attempts")
        case .originalFilenameXMPSidecarMissing:
            return String(localized: "Original-filename preservation requires an existing XMP sidecar for RAW")
        case .sharedArtifactSplit(let otherIndex):
            return String(localized: "Shares a sidecar with row \(otherIndex + 1) but would get a different name. Give paired files the same name.")
        }
    }

    private static func resolutionName(_ resolution: RenameMissingValueResolution) -> String {
        switch resolution {
        case .empty: return String(localized: "empty")
        case .fallback: return String(localized: "fallback")
        case .preserveOriginal: return String(localized: "preserve original")
        case .skip: return String(localized: "skip")
        case .block: return String(localized: "blocked")
        }
    }

    private static func tokenName(_ token: BatchRenameToken) -> String {
        switch token {
        case .originalFilename: return String(localized: "original filename")
        case .originalStem: return String(localized: "original name")
        case .originalExtension: return String(localized: "extension")
        case .sequence: return String(localized: "sequence")
        case .date: return String(localized: "date")
        case .metadata(let field): return field.rawValue
        case .jobTitle: return String(localized: "job title")
        case .importTitle: return String(localized: "import title")
        }
    }
}

nonisolated struct BatchRenameIssueSummary: Equatable, Sendable {
    let blockingCount: Int
    let warningCount: Int
    let missingValueCount: Int
    let invalidFilenameCount: Int
    let conflictCount: Int
    let caseWarningCount: Int

    init(plan: RenamePlan) {
        blockingCount = plan.issues.count { $0.severity == .blocking }
        warningCount = plan.issues.count { $0.severity == .warning }
        missingValueCount = plan.issues.count { $0.kind == .missingValue }
        invalidFilenameCount = plan.issues.count { $0.kind == .invalidFilename || $0.kind == .recipeProblem }
        conflictCount = plan.issues.count {
            $0.kind == .duplicateTarget
                || $0.kind == .existingDestination
                || $0.kind == .caseInsensitiveCollision
                || $0.kind == .deterministicSuffixApplied
                || $0.kind == .deterministicSuffixExhausted
        }
        caseWarningCount = plan.issues.count { $0.kind == .caseOnlyRename }
    }
}

nonisolated struct BatchRenameExecutionPresentation: Equatable, Sendable {
    struct Mapping: Equatable, Sendable {
        let sourceURL: URL
        let destinationURL: URL
    }

    let status: RenameExecutionStatus
    let rollbackStatus: RenameExecutionRollbackStatus
    let mappings: [Mapping]
    let headline: String
    let recoveryMessage: String
    let issueDetails: [String]
    let residualDetails: [String]
    /// Codes and full paths for support, shown behind a Details disclosure.
    let technicalDetails: [String]
    /// The original request may be planned again only when rollback proved every source path was
    /// restored. Residual/incomplete cases must close and reopen from the reloaded browser state.
    let canRefreshOriginalRequest: Bool

    init(result: RenameExecutionResult) {
        status = result.status
        rollbackStatus = result.rollbackStatus
        canRefreshOriginalRequest = !result.succeeded
            && result.status != .preflightFailed
            && result.rollbackStatus == .succeeded
            && result.residuals.isEmpty
        mappings = result.succeeded ? result.bundles.compactMap { bundle in
            guard let destination = bundle.destinationImageURL else { return nil }
            return Mapping(sourceURL: bundle.sourceImageURL, destinationURL: destination)
        } : []

        switch result.status {
        case .succeeded:
            headline = String(localized: "Rename complete")
            recoveryMessage = String(localized: "All photos and their related files were renamed.")
        case .cancelled:
            headline = String(localized: "Rename cancelled")
            recoveryMessage = Self.recoveryMessage(result: result)
        case .preflightFailed:
            headline = String(localized: "Couldn't start the rename")
            recoveryMessage = String(localized: "Nothing was renamed. The folder was reloaded so you see the files as they are now.")
        case .failed:
            headline = String(localized: "Couldn't finish the rename")
            recoveryMessage = Self.recoveryMessage(result: result)
        }

        issueDetails = result.issues.map(Self.issueLine)
        residualDetails = result.residuals.map(Self.residualLine)
        technicalDetails = result.issues.map { issue in
            var parts = [issue.code.rawValue, issue.detail]
            if let source = issue.sourceURL?.path { parts.append("source: \(source)") }
            if let destination = issue.destinationURL?.path { parts.append("destination: \(destination)") }
            return parts.joined(separator: " · ")
        } + result.residuals.map { residual in
            let current = residual.currentURL?.path ?? "missing"
            let metadataWarning = residual.metadataMayContainUpdatedSourceFile
                ? " · metadata sourceFile may require repair"
                : ""
            return "\(residual.artifactIdentifier): \(residual.location.rawValue) at \(current) · expected \(residual.expectedSourceURL.path) · intended \(residual.intendedDestinationURL.path)\(metadataWarning)"
        }
    }

    /// One readable line per affected file: "{old name} → {new name}: {cause}".
    private static func issueLine(_ issue: RenameExecutionIssue) -> String {
        let source = issue.sourceURL?.lastPathComponent
        let destination = issue.destinationURL?.lastPathComponent
        let cause: String
        switch issue.code {
        case .moveFailed, .injectedFailure:
            cause = String(localized: "Couldn't be renamed. \(issue.detail)")
        case .metadataUpdateFailed:
            cause = String(localized: "Couldn't update its metadata. \(issue.detail)")
        case .rollbackMoveFailed:
            cause = String(localized: "Couldn't be renamed back. \(issue.detail)")
        case .rollbackMetadataRestoreFailed:
            cause = String(localized: "Its metadata couldn't be put back. \(issue.detail)")
        default:
            cause = issue.detail
        }
        switch (source, destination) {
        case let (source?, destination?) where source != destination:
            return "\(source) → \(destination): \(cause)"
        case let (source?, _):
            return "\(source): \(cause)"
        case let (nil, destination?):
            return "\(destination): \(cause)"
        case (nil, nil):
            return cause
        }
    }

    /// A file rollback couldn't return to its original name, described by file name only.
    private static func residualLine(_ residual: RenameExecutionResidual) -> String {
        let original = residual.expectedSourceURL.lastPathComponent
        let newName = residual.intendedDestinationURL.lastPathComponent
        let current = residual.currentURL?.lastPathComponent
        var line: String
        switch residual.location {
        case .source:
            line = String(localized: "\(original): Is back under its original name.")
        case .temporary:
            line = String(localized: "\(original): Couldn't be put back. It's now a hidden file named \(current ?? original) in the same folder.")
        case .destination:
            line = String(localized: "\(original): Couldn't be put back. It's still named \(current ?? newName).")
        case .missing:
            line = String(localized: "\(original): Couldn't be found after the rename stopped.")
        }
        if residual.metadataMayContainUpdatedSourceFile {
            line += " " + String(localized: "Its saved metadata may still refer to \(newName).")
        }
        return line
    }

    private static func recoveryMessage(result: RenameExecutionResult) -> String {
        if result.rollbackStatus == .succeeded && result.residuals.isEmpty {
            return String(localized: "All files were put back under their original names. The folder was reloaded so you see the files as they are now.")
        }
        if result.rollbackStatus == .failed || !result.residuals.isEmpty {
            return String(localized: "Some files couldn't be put back automatically. Check these files in Finder before renaming again.")
        }
        return String(localized: "The folder was reloaded so you see the files as they are now.")
    }
}

nonisolated struct BatchRenameBrowserURLState: Equatable, Sendable {
    var selectedURLs: Set<URL>
    var lastClickedURL: URL?
    var manualOrder: [URL]

    func applying(_ mappings: [BatchRenameExecutionPresentation.Mapping]) -> Self {
        let destinations = Dictionary(uniqueKeysWithValues: mappings.map {
            ($0.sourceURL.standardizedFileURL, $0.destinationURL.standardizedFileURL)
        })
        func mapped(_ url: URL) -> URL {
            destinations[url.standardizedFileURL] ?? url
        }
        // A destination can already be listed as a stale entry (its old file was deleted outside
        // the app), so keep only the first occurrence of each mapped URL.
        var seen = Set<URL>()
        let mappedOrder = manualOrder.map(mapped).filter { seen.insert($0).inserted }
        return Self(
            selectedURLs: Set(selectedURLs.map(mapped)),
            lastClickedURL: lastClickedURL.map(mapped),
            manualOrder: mappedOrder
        )
    }
}

nonisolated enum BatchRenameSnapshotError: LocalizedError {
    case folderUnavailable(URL)

    var errorDescription: String? {
        switch self {
        case .folderUnavailable(let url): return String(localized: "Could not inspect \(url.path) before planning.")
        }
    }
}

/// Captures every path the standard artifact registry can consult on a serialized executor.
/// Planning receives only this immutable snapshot and therefore cannot race ad-hoc filesystem
/// reads while the recipe changes or block a caller isolated to the main actor.
actor BatchRenamePlanningSnapshotService {
    typealias DirectoryExists = @Sendable (URL) -> Bool
    typealias DirectoryContents = @Sendable (URL) throws -> [URL]
    typealias VolumeIsCaseSensitive = @Sendable (URL) -> Bool

    private let directoryExists: DirectoryExists
    private let directoryContents: DirectoryContents
    private let volumeIsCaseSensitive: VolumeIsCaseSensitive

    init(
        directoryExists: @escaping DirectoryExists = { url in
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
                && isDirectory.boolValue
        },
        directoryContents: @escaping DirectoryContents = { url in
            try FileManager.default.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: nil,
                options: []
            )
        },
        volumeIsCaseSensitive: @escaping VolumeIsCaseSensitive = { url in
            (try? url.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?
                .volumeSupportsCaseSensitiveNames == true
        }
    ) {
        self.directoryExists = directoryExists
        self.directoryContents = directoryContents
        self.volumeIsCaseSensitive = volumeIsCaseSensitive
    }

    func snapshot(
        folderURL: URL,
        artifactRegistry: RenameArtifactRegistry = .standard
    ) throws -> RenamePlanningEnvironment {
        try Task.checkCancellation()
        let folderExists = directoryExists(folderURL)
        try Task.checkCancellation()
        guard folderExists else {
            throw BatchRenameSnapshotError.folderUnavailable(folderURL)
        }

        var existingURLs = Set(try directoryContents(folderURL).map(\.standardizedFileURL))
        try Task.checkCancellation()

        let relativeDirectories = Set(artifactRegistry.rules.compactMap { rule -> String? in
            guard !rule.relativeDirectoryComponents.isEmpty else { return nil }
            return rule.relativeDirectoryComponents.joined(separator: "/")
        })
        for relativeDirectory in relativeDirectories.sorted() {
            try Task.checkCancellation()
            let directoryURL = folderURL.appendingPathComponent(relativeDirectory, isDirectory: true)
            let companionDirectoryExists = directoryExists(directoryURL)
            try Task.checkCancellation()
            guard companionDirectoryExists else { continue }
            let children = try directoryContents(directoryURL)
            try Task.checkCancellation()
            existingURLs.formUnion(children.map(\.standardizedFileURL))
        }

        try Task.checkCancellation()
        let isCaseSensitive = volumeIsCaseSensitive(folderURL)
        try Task.checkCancellation()
        let caseSensitivity: RenamePathCaseSensitivity = isCaseSensitive
            ? .caseSensitive
            : .caseInsensitive
        return RenamePlanningEnvironment(
            caseSensitivity: caseSensitivity,
            existingURLs: existingURLs
        )
    }
}
