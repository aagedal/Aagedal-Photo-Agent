import Foundation

struct BatchOperationResult: Identifiable, Sendable {
    enum Outcome: Sendable {
        case success
        case partial
        case cancelled
    }

    /// One item that failed outright, with the reason the user needs to act on it.
    struct Failure: Sendable, Hashable {
        /// Name shown in the banner; may carry a qualifier such as "(Secondary)".
        let displayName: String
        /// Bare source filename, used to reveal the source in Finder.
        let filename: String
        /// Optional full source URL when the batch spans multiple subfolders.
        let url: URL?
        /// Human-readable reason, when one is known.
        let reason: String?

        init(displayName: String? = nil, filename: String, url: URL? = nil, reason: String?) {
            self.displayName = displayName ?? filename
            self.filename = filename
            self.url = url
            self.reason = reason
        }

        init(filename: String, url: URL? = nil, error: any Error) {
            self.init(filename: filename, url: url, reason: error.localizedDescription)
        }
    }

    let id = UUID()
    let title: String
    let outcome: Outcome
    let successCount: Int
    let totalCount: Int
    let failures: [Failure]
    let copyFailureFilenames: [String]
    let overlayFailureFilenames: [String]
    /// Exact paths to private operation-owned artifacts that could not be removed after a
    /// successful commit. The published output remains a success and must not be hidden.
    var cleanupFailurePaths: [String] = []
    /// Files exported from the embedded image rather than the `.xmp` sidecar because the
    /// sidecar looked stale (image file newer and metadata differed). A warning, not a
    /// failure — the file was still published, just from its embedded metadata.
    var staleSidecarFilenames: [String] = []
    /// Files exported without an enabled watermark layer whose library image was missing.
    /// A warning, not a failure — the file was still written.
    var missingWatermarkFilenames: [String] = []
    /// Photos that Auto Draft completed but flagged as uncertain for a quick manual review.
    var flaggedForReviewURLs: [URL] = []
    /// Human-readable per-photo reasons for `flaggedForReviewURLs`.
    var reviewFlagDetails: [Failure] = []
    let sourceFolderURL: URL?
    /// Files the operation wrote, so the result banner can reveal them in Finder.
    var outputURLs: [URL] = []

    var failedFilenames: [String] { failures.map(\.displayName) }

    var hasFailures: Bool {
        !failedFilenames.isEmpty || !copyFailureFilenames.isEmpty
            || !overlayFailureFilenames.isEmpty || !cleanupFailurePaths.isEmpty
    }

    var hasWarnings: Bool {
        !staleSidecarFilenames.isEmpty || !missingWatermarkFilenames.isEmpty || !reviewFlagDetails.isEmpty
    }

    var summaryLine: String {
        let flaggedSuffix: String = {
            let n = flaggedForReviewURLs.count
            guard n > 0 else { return "" }
            return " (\(n) flagged for review)"
        }()
        switch outcome {
        case .cancelled:
            return "\(title) cancelled. \(successCount) of \(totalCount) completed\(flaggedSuffix)."
        case .success:
            return "\(title): \(successCount) of \(totalCount) completed\(flaggedSuffix)."
        case .partial:
            var parts: [String] = []
            if !failedFilenames.isEmpty {
                let n = failedFilenames.count
                parts.append("\(n) \(n == 1 ? "failure" : "failures")")
            }
            if !copyFailureFilenames.isEmpty {
                let n = copyFailureFilenames.count
                parts.append("metadata copy failed for \(n) \(n == 1 ? "image" : "images")")
            }
            if !overlayFailureFilenames.isEmpty {
                let n = overlayFailureFilenames.count
                parts.append("IPTC overlay failed for \(n) \(n == 1 ? "image" : "images")")
            }
            if !cleanupFailurePaths.isEmpty {
                let n = cleanupFailurePaths.count
                parts.append("\(n) private \(n == 1 ? "staging folder needs" : "staging folders need") cleanup")
            }
            if !staleSidecarFilenames.isEmpty {
                let n = staleSidecarFilenames.count
                parts.append("\(n) \(n == 1 ? "image" : "images") used embedded metadata (.xmp sidecar looked stale)")
            }
            if !missingWatermarkFilenames.isEmpty {
                let n = missingWatermarkFilenames.count
                parts.append("watermark image missing for \(n) \(n == 1 ? "image" : "images") (exported without it)")
            }
            if !reviewFlagDetails.isEmpty {
                let n = reviewFlagDetails.count
                parts.append("\(n) flagged for review")
            }
            let warning = parts.isEmpty ? "" : ": \(parts.joined(separator: "; "))"
            return "\(title): \(successCount) of \(totalCount)\(warning)."
        }
    }
}
