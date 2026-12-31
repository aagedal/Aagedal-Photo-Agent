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
    let sourceFolderURL: URL?
    /// Files the operation wrote, so the result banner can reveal them in Finder.
    var outputURLs: [URL] = []

    var failedFilenames: [String] { failures.map(\.displayName) }

    var hasFailures: Bool {
        !failedFilenames.isEmpty || !copyFailureFilenames.isEmpty
            || !overlayFailureFilenames.isEmpty || !cleanupFailurePaths.isEmpty
    }

    var hasWarnings: Bool {
        !staleSidecarFilenames.isEmpty || !missingWatermarkFilenames.isEmpty
    }

    var summaryLine: String {
        switch outcome {
        case .cancelled:
            return String(localized: "\(title) cancelled. \(successCount) of \(totalCount) completed.")
        case .success:
            return String(localized: "\(title): \(successCount) of \(totalCount) completed.")
        case .partial:
            var parts: [String] = []
            if !failedFilenames.isEmpty {
                let n = failedFilenames.count
                parts.append(n == 1 ? String(localized: "1 failure") : String(localized: "\(n) failures"))
            }
            if !copyFailureFilenames.isEmpty {
                let n = copyFailureFilenames.count
                parts.append(n == 1
                    ? String(localized: "metadata copy failed for 1 image")
                    : String(localized: "metadata copy failed for \(n) images"))
            }
            if !overlayFailureFilenames.isEmpty {
                let n = overlayFailureFilenames.count
                parts.append(n == 1
                    ? String(localized: "IPTC overlay failed for 1 image")
                    : String(localized: "IPTC overlay failed for \(n) images"))
            }
            if !cleanupFailurePaths.isEmpty {
                let n = cleanupFailurePaths.count
                parts.append(n == 1
                    ? String(localized: "1 private staging folder needs cleanup")
                    : String(localized: "\(n) private staging folders need cleanup"))
            }
            if !staleSidecarFilenames.isEmpty {
                let n = staleSidecarFilenames.count
                parts.append(n == 1
                    ? String(localized: "1 image used embedded metadata (.xmp sidecar looked stale)")
                    : String(localized: "\(n) images used embedded metadata (.xmp sidecar looked stale)"))
            }
            if !missingWatermarkFilenames.isEmpty {
                let n = missingWatermarkFilenames.count
                parts.append(n == 1
                    ? String(localized: "watermark image missing for 1 image (exported without it)")
                    : String(localized: "watermark image missing for \(n) images (exported without it)"))
            }
            let warning = parts.isEmpty ? "" : ": \(parts.joined(separator: "; "))"
            return String(localized: "\(title): \(successCount) of \(totalCount)\(warning).")
        }
    }
}
