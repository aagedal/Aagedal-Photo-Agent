import Foundation

nonisolated enum DeadlineWorkspaceFilter: String, CaseIterable, Hashable, Identifiable, Sendable {
    case blockers = "Blockers"
    case warnings = "Warnings"
    case ready = "Ready"

    var id: Self { self }

    /// Localized label for UI; `rawValue` stays stable English.
    var displayName: String {
        switch self {
        case .blockers: String(localized: "Blockers")
        case .warnings: String(localized: "Warnings")
        case .ready: String(localized: "Ready", comment: "Filter: images with no preflight issues")
        }
    }
}

/// A semantic, UI-independent place where a preflight issue can actually be addressed. Image
/// destinations retain the exact source identity; metadata destinations additionally retain the
/// exact editor field whenever the Caption workspace has an editor for it.
nonisolated enum DeadlineRemediationDestination: Equatable, Sendable {
    case caption(imageURL: URL, field: MetadataFieldID?)
    case sourceImage(URL)
    case profileSettings
    case renameSettings(imageURL: URL?)
    case exportSettings(imageURL: URL?)
    case connectionSettings(identifier: String?)
    case stagingSettings

    static func resolve(
        code: DeadlinePreflightIssueCode,
        imageURL: URL?
    ) -> DeadlineRemediationDestination? {
        switch code {
        case .missingValidationProfile,
             .missingMetadataTemplate,
             .missingRequiredList,
             .unresolvedStructuredVariable,
             .unsupportedDeliveryWriteStrategy,
             .remotePathInvalid,
             .remotePathHasUnresolvedVariables:
            return .profileSettings

        case .voiceMemoExcluded, .voiceMemoIncluded, .voiceMemoUnavailable:
            guard let imageURL else { return .profileSettings }
            return .caption(imageURL: imageURL, field: nil)

        case let .metadataValidation(_, field), let .unresolvedVariable(field):
            guard let imageURL else { return nil }
            return .caption(imageURL: imageURL, field: field)

        case .sidecarPending, .sidecarFailed, .staleDescriptiveMetadataConflict:
            guard let imageURL else { return nil }
            return .caption(imageURL: imageURL, field: nil)

        case .missingRenameRecipe, .renameEnvironmentUnavailable, .rename:
            return .renameSettings(imageURL: imageURL)

        case .sourceUnavailable,
             .sourceUnreadable,
             .sourceWritabilityUnknown,
             .sourceNotWritable,
             .unsupportedSourceFormat,
             .sourceCannotDecode,
             .invalidSourceDimensions:
            guard let imageURL else { return nil }
            return .sourceImage(imageURL)

        case .c2pa:
            return .profileSettings

        case .missingExportConfiguration,
             .exportCapabilitiesUnknown,
             .unavailableSDRExportFormat,
             .unavailableHDRExportFormat,
             .unavailableSDRExportGamut,
             .unavailableHDRExportGamut,
             .invalidExportQuality,
             .invalidMaximumOutputByteCount,
             .exportWillDownscale,
             .outputSizeEstimateUnknown,
             .estimatedOutputExceedsMaximum,
             .deliverySizeUnknown:
            return .exportSettings(imageURL: imageURL)

        case .destinationSpaceUnknown, .insufficientDestinationSpace:
            return .connectionSettings(identifier: nil)

        case .stagingUnavailable, .stagingInsufficientSpace:
            return .stagingSettings

        case let .connectionNotConfigured(identifier),
             let .connectionReachabilityUnknown(identifier),
             let .connectionUnreachable(identifier):
            return .connectionSettings(identifier: identifier)
        }
    }
}

nonisolated extension DeadlinePreflightIssue {
    var remediationDestination: DeadlineRemediationDestination? {
        DeadlineRemediationDestination.resolve(code: code, imageURL: imageURL)
    }
}

nonisolated enum DeadlineWorkspaceReadiness: String, Equatable, Sendable {
    case blocked
    case warnings
    case ready
}

nonisolated enum DeadlineWorkspaceStage: String, CaseIterable, Hashable, Sendable {
    case select = "Select"
    case caption = "Caption"
    case verify = "Verify"
    case send = "Send"

    /// Localized label for UI; `rawValue` stays stable English.
    var displayName: String {
        switch self {
        case .select: String(localized: "Select", comment: "Deadline workflow stage")
        case .caption: String(localized: "Caption", comment: "Deadline workflow stage")
        case .verify: String(localized: "Verify", comment: "Deadline workflow stage")
        case .send: String(localized: "Send", comment: "Deadline workflow stage")
        }
    }
}

nonisolated enum DeadlineWorkspaceStageStatus: Equatable, Sendable {
    case complete
    case current
    case locked
}

nonisolated struct DeadlineWorkspaceRow: Identifiable, Equatable, Sendable {
    var id: URL { imageURL }
    let imageIndex: Int
    let imageURL: URL
    let plannedOutputFilename: String?
    let readiness: DeadlineWorkspaceReadiness
    let blockerCount: Int
    let warningCount: Int
    let informationCount: Int
    let issues: [DeadlinePreflightIssue]
    let voiceMemoSummary: String
}

/// Ready-to-render projection built when progress arrives, never from SwiftUI's body traversal.
nonisolated struct DeadlineWorkspaceProgressState: Equatable, Sendable {
    let stageTitle: String
    let completedImageCount: Int
    let totalImageCount: Int
    let workspaceState: DeadlineWorkspaceState

    init(request: DeadlinePreflightRequest, progress: DeadlinePreflightProgress) {
        stageTitle = switch progress.stage {
        case .resolvingDependencies: String(localized: "Resolving dependencies")
        case .checkingImages: String(localized: "Checking images")
        case .planningRename: String(localized: "Planning rename")
        case .checkingDelivery: String(localized: "Checking delivery")
        }
        completedImageCount = progress.completedImageCount
        totalImageCount = progress.totalImageCount
        workspaceState = DeadlineWorkspaceState(
            request: request,
            report: progress.reportSnapshot
        )
    }
}

/// Presentation-ready, deterministic projection of a preflight request and report.
nonisolated struct DeadlineWorkspaceState: Equatable, Sendable {
    /// Delivery workflow and receipt summaries deliberately contain no image identity. Adding
    /// Failed/Sent here would therefore invent per-image delivery state; those batch summaries
    /// remain in Activity while this picker stays scoped to the current preflight.
    static let filterScopeExplanation =
        String(localized: "Filters show this preflight only. Sent and failed delivery history remains batch-level in Activity.")

    let profileName: String
    let rows: [DeadlineWorkspaceRow]
    let blockerCount: Int
    let warningCount: Int
    let informationCount: Int
    let readyCount: Int
    let writeStrategySummary: String
    let destinationSummary: String
    let voiceMemoPolicySummary: String
    let nextIssue: DeadlinePreflightIssue?

    var selectedImageCount: Int { rows.count }

    var readinessSummary: String {
        String(localized: "\(readyCount) of \(selectedImageCount) ready")
    }

    var currentStage: DeadlineWorkspaceStage {
        DeadlineWorkspaceStage.allCases.first { status(for: $0) == .current } ?? .send
    }

    var nextRequiredAction: String {
        if let nextIssue,
           nextIssue.severity == .blocker || nextIssue.severity == .warning {
            return nextIssue.message
        }
        if rows.isEmpty { return String(localized: "Select at least one image for this Deadline profile.") }
        return String(localized: "Review the planned outputs, then start Send.")
    }

    var nextRemediation: DeadlineRemediationDestination? {
        nextIssue.flatMap { issue in
            guard issue.severity == .blocker || issue.severity == .warning else { return nil }
            return issue.remediationDestination
        }
    }

    init(request: DeadlinePreflightRequest, report: DeadlinePreflightReport) {
        profileName = request.profile.name
        blockerCount = report.blockerCount
        warningCount = report.warningCount
        informationCount = report.informationCount
        nextIssue = report.nextIssue
        writeStrategySummary = Self.writeStrategySummary(request.profile.metadataWriteStrategy)
        destinationSummary = Self.destinationSummary(request.profile.destination)
        voiceMemoPolicySummary = request.profile.voiceMemoDeliveryPolicy.title

        let renameEntries = Dictionary(uniqueKeysWithValues: (report.renamePlan?.entries ?? []).map {
            ($0.itemIndex, $0)
        })
        rows = report.imageReports.map { imageReport in
            let blockers = imageReport.issues.count { $0.severity == .blocker }
            let warnings = imageReport.issues.count { $0.severity == .warning }
            let information = imageReport.issues.count { $0.severity == .information }
            let readiness: DeadlineWorkspaceReadiness = blockers > 0
                ? .blocked
                : (warnings > 0 ? .warnings : .ready)
            let entry = renameEntries[imageReport.imageIndex]
            let outputURL = entry?.plannedDestinationImageURL
                ?? (entry?.disposition == .unchanged ? imageReport.imageURL : nil)
                ?? (report.renamePlan == nil ? imageReport.imageURL : nil)
            return DeadlineWorkspaceRow(
                imageIndex: imageReport.imageIndex,
                imageURL: imageReport.imageURL,
                plannedOutputFilename: outputURL?.lastPathComponent,
                readiness: readiness,
                blockerCount: blockers,
                warningCount: warnings,
                informationCount: information,
                issues: imageReport.issues,
                voiceMemoSummary: Self.voiceMemoSummary(
                    request.items[imageReport.imageIndex].voiceMemo,
                    policy: request.profile.voiceMemoDeliveryPolicy
                )
            )
        }
        readyCount = rows.count { $0.readiness == .ready }
    }

    private static func voiceMemoSummary(
        _ snapshot: DeadlineVoiceMemoSnapshot,
        policy: DeadlineVoiceMemoDeliveryPolicy
    ) -> String {
        switch (policy, snapshot) {
        case (.exclude, .available): String(localized: "Voice memo: excluded")
        case (.exclude, _): String(localized: "Voice memo: not delivered")
        case (_, .available(let revision, _)): String(localized: "Voice memo: include \(revision.filenameAtCreation)")
        case (.includeWhenAvailable, .none): String(localized: "Voice memo: none")
        case (.includeWhenAvailable, .missing): String(localized: "Voice memo: missing, skipped")
        case (.includeWhenAvailable, .invalid): String(localized: "Voice memo: unverified, skipped")
        case (.require, .none): String(localized: "Voice memo: required, none found")
        case (.require, .missing): String(localized: "Voice memo: required, missing")
        case (.require, .invalid): String(localized: "Voice memo: required, unverified")
        }
    }

    func rows(matching filter: DeadlineWorkspaceFilter) -> [DeadlineWorkspaceRow] {
        switch filter {
        case .blockers: return rows.filter { $0.readiness == .blocked }
        case .warnings: return rows.filter { $0.readiness == .warnings }
        case .ready: return rows.filter { $0.readiness == .ready }
        }
    }

    func status(for stage: DeadlineWorkspaceStage) -> DeadlineWorkspaceStageStatus {
        switch stage {
        case .select:
            return rows.isEmpty ? .current : .complete
        case .caption:
            if rows.isEmpty { return .locked }
            return hasCaptionBlocker ? .current : .complete
        case .verify:
            guard !rows.isEmpty else { return .locked }
            if hasCaptionBlocker { return .locked }
            return blockerCount > 0 ? .current : .complete
        case .send:
            guard !rows.isEmpty else { return .locked }
            return blockerCount == 0 ? .current : .locked
        }
    }

    private var hasCaptionBlocker: Bool {
        rows.lazy.flatMap(\.issues).contains {
            switch $0.code {
            case .metadataValidation, .unresolvedVariable, .unresolvedStructuredVariable,
                 .sidecarPending, .sidecarFailed:
                return $0.severity == .blocker
            default:
                return false
            }
        }
    }

    private static func writeStrategySummary(_ strategy: DeadlineMetadataWriteStrategy) -> String {
        switch strategy {
        case .originals: return String(localized: "Write metadata to originals")
        case .xmpSidecars: return String(localized: "Write metadata to XMP sidecars")
        case .stagedCopies: return String(localized: "Write metadata to staged copies")
        }
    }

    private static func destinationSummary(_ destination: DeadlineDestinationConfiguration?) -> String {
        guard let destination else { return String(localized: "No delivery destination configured") }
        return "\(destination.connectionIdentifier): \(destination.remotePathTemplate)"
    }
}
