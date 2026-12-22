import Foundation

/// Finds files on additional import sources that are copies of a file on an earlier source,
/// such as a dual-slot camera recording every frame to both cards. A name match alone is not
/// enough: the size and the sampled content hash (`HashStream.quickHashFile`, the check "skip
/// previously imported" uses) must agree too.
nonisolated enum ImportCrossSourceDuplicateDetector {
    /// The companion files that duplicate a primary file (or an earlier companion file), or nil when cancelled.
    @concurrent
    static func duplicates(
        companionFiles: [URL],
        primaryFiles: [URL],
        primaryRoot: URL?,
        companionRoot: URL?,
        additionalCompanionRoots: [URL] = []
    ) async -> Set<URL>? {
        let allRoots = ([primaryRoot, companionRoot].compactMap { $0 } + additionalCompanionRoots)
        var startedRoots: [URL] = []
        for root in allRoots where root.startAccessingSecurityScopedResource() {
            startedRoots.append(root)
        }
        defer {
            for root in startedRoots.reversed() {
                root.stopAccessingSecurityScopedResource()
            }
        }

        var seenByName = Dictionary(grouping: primaryFiles) { $0.lastPathComponent.lowercased() }
        // The hash covers the file size; an unreadable file has no hash and is never a copy.
        var hashes: [URL: Data?] = [:]
        func hash(_ url: URL) -> Data? {
            if let cached = hashes[url] { return cached }
            let value = try? HashStream.quickHashFile(at: url)
            hashes.updateValue(value, forKey: url)
            return value
        }

        var duplicates = Set<URL>()
        for companion in companionFiles {
            guard !Task.isCancelled else { return nil }
            let nameKey = companion.lastPathComponent.lowercased()
            let candidates = seenByName[nameKey] ?? []
            var isDuplicate = false
            if !candidates.isEmpty, let companionHash = hash(companion) {
                for earlier in candidates {
                    guard !Task.isCancelled else { return nil }
                    // Same path means two selected folders overlap; that is one file, not a duplicate.
                    guard earlier.standardizedFileURL != companion.standardizedFileURL,
                          hash(earlier) == companionHash else { continue }
                    duplicates.insert(companion)
                    isDuplicate = true
                    break
                }
            }
            if !isDuplicate {
                seenByName[nameKey, default: []].append(companion)
            }
        }
        return duplicates
    }
}
