import Foundation

/// Finds files on additional import sources that are copies of a file on an earlier source,
/// such as a dual-slot camera recording every frame to both cards. A name match alone is not
/// enough: the size and the sampled content hash (`HashStream.quickHashFile`, the check "skip
/// previously imported" uses) must agree too.
nonisolated enum ImportCrossSourceDuplicateDetector {
    /// The companion files that duplicate a file on an earlier source (primary or an earlier
    /// additional source), or nil when cancelled. Two identical files inside the same source
    /// folder hierarchy are never treated as cross-source duplicates.
    @concurrent
    static func duplicates(
        companionFiles: [URL],
        primaryFiles: [URL],
        primaryRoot: URL?,
        companionRoot: URL?,
        additionalCompanionRoots: [URL] = [],
        companionFileGroups: [[URL]]? = nil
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

        // Source index 0 = primary; 1, 2, ... = each additional source in selection order.
        let groupedCompanions: [[URL]]
        if let companionFileGroups {
            groupedCompanions = companionFileGroups
        } else {
            let companionRoots = ([companionRoot].compactMap { $0 } + additionalCompanionRoots)
                .map { $0.standardizedFileURL.path }
            if companionRoots.count > 1 {
                var buckets = Array(repeating: [URL](), count: companionRoots.count)
                var unmatched: [URL] = []
                for file in companionFiles {
                    let filePath = file.standardizedFileURL.path
                    if let idx = companionRoots.firstIndex(where: { rootPath in
                        filePath == rootPath || filePath.hasPrefix(rootPath.hasSuffix("/") ? rootPath : rootPath + "/")
                    }) {
                        buckets[idx].append(file)
                    } else {
                        unmatched.append(file)
                    }
                }
                if !unmatched.isEmpty { buckets.append(unmatched) }
                groupedCompanions = buckets
            } else {
                groupedCompanions = [companionFiles]
            }
        }

        var seenByName: [String: [(url: URL, sourceIndex: Int)]] = [:]
        for file in primaryFiles {
            seenByName[file.lastPathComponent.lowercased(), default: []].append((file, 0))
        }
        // The hash covers the file size; an unreadable file has no hash and is never a copy.
        var hashes: [URL: Data?] = [:]
        func hash(_ url: URL) -> Data? {
            if let cached = hashes[url] { return cached }
            let value = try? HashStream.quickHashFile(at: url)
            hashes.updateValue(value, forKey: url)
            return value
        }

        var duplicates = Set<URL>()
        for (offset, group) in groupedCompanions.enumerated() {
            let sourceIndex = offset + 1
            for companion in group {
                guard !Task.isCancelled else { return nil }
                let nameKey = companion.lastPathComponent.lowercased()
                let candidates = seenByName[nameKey] ?? []
                var isDuplicate = false
                if !candidates.isEmpty, let companionHash = hash(companion) {
                    for earlier in candidates where earlier.sourceIndex != sourceIndex {
                        guard !Task.isCancelled else { return nil }
                        // Same path means two selected folders overlap; that is one file, not a duplicate.
                        guard earlier.url.standardizedFileURL != companion.standardizedFileURL,
                              hash(earlier.url) == companionHash else { continue }
                        duplicates.insert(companion)
                        isDuplicate = true
                        break
                    }
                }
                if !isDuplicate {
                    seenByName[nameKey, default: []].append((companion, sourceIndex))
                }
            }
        }
        return duplicates
    }
}
