import CryptoKit
import Darwin
import Foundation

nonisolated struct DiscoveredWhisperModel: Equatable, Sendable {
    let url: URL
    let source: String
}

/// Discovers verified Whisper GGML models already downloaded by other local apps
/// (Aagedal Media Converter, Aagedal Agent Superviser, Handy, Unsloth Studio / Hugging Face,
/// and whisper.cpp). Reads shared caches in place; never copies, modifies, or deletes them.
nonisolated enum WhisperModelDiscovery {
    struct Location: Sendable {
        let url: URL
        let source: String
    }

    static func locations(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [Location] {
        func path(_ key: String, fallback: URL) -> URL {
            guard let value = environment[key], !value.isEmpty else { return fallback }
            let expanded = (value as NSString).expandingTildeInPath
            guard expanded.hasPrefix("/") else { return fallback }
            return URL(fileURLWithPath: expanded)
        }
        let cache = path("XDG_CACHE_HOME", fallback: home.appendingPathComponent(".cache"))
        let hf = path("HF_HOME", fallback: cache.appendingPathComponent("huggingface"))
        let appSupport = home.appendingPathComponent("Library/Application Support")
        return [
            Location(url: appSupport.appendingPathComponent("AagedalMediaConverter/whisper-models"), source: "Aagedal Media Converter"),
            Location(url: appSupport.appendingPathComponent("me.aagedal.AgentSuperviser/speech/models"), source: "Aagedal Agent Superviser"),
            Location(url: appSupport.appendingPathComponent("com.pais.handy/models"), source: "Handy"),
            Location(url: path("HF_HUB_CACHE", fallback: hf.appendingPathComponent("hub")), source: "Hugging Face"),
            Location(url: home.appendingPathComponent(".cache/huggingface/hub"), source: "Hugging Face"),
            Location(url: home.appendingPathComponent(".unsloth/studio/models"), source: "Unsloth Studio"),
            Location(url: cache.appendingPathComponent("unsloth"), source: "Unsloth Studio"),
            Location(url: home.appendingPathComponent("Library/Caches/whisper.cpp"), source: "whisper.cpp"),
            Location(url: cache.appendingPathComponent("whisper.cpp"), source: "whisper.cpp")
        ]
    }

    private struct FileCandidate {
        let logicalURL: URL
        let physicalURL: URL
        let byteCount: Int64
        let source: String
    }

    /// Fast inventory hint for the Settings picker: matches regular `.bin` files by exact byte
    /// count (plus a Norwegian path hint when two catalog models share an identical byte count).
    /// Full SHA-256 verification always happens in `existingModel(for:locations:)` on selection.
    static func discoverCandidateSources(
        models: [WhisperDownloadableModel] = WhisperDownloadableModel.catalog,
        locations: [Location] = locations()
    ) -> [String: String] {
        let sizes = Set(models.map(\.byteCount))
        guard !sizes.isEmpty else { return [:] }
        let candidates = scanCandidates(matchingSizes: sizes, locations: locations)
        let countsBySize = Dictionary(grouping: models, by: \.byteCount).mapValues(\.count)

        var sources: [String: String] = [:]
        for candidate in candidates {
            for model in models where model.byteCount == candidate.byteCount {
                guard sources[model.id] == nil else { continue }
                if (countsBySize[model.byteCount] ?? 1) > 1,
                   !matchesVariantHint(model: model, path: candidate.logicalURL.path) {
                    continue
                }
                sources[model.id] = candidate.source
            }
        }
        return sources
    }

    /// Returns a physical symlink-free URL to an existing shared model only when its exact
    /// byte count and SHA-256 match the pinned catalog artifact.
    static func existingModel(
        for model: WhisperDownloadableModel,
        locations: [Location] = locations()
    ) throws -> DiscoveredWhisperModel? {
        let candidates = scanCandidates(matchingSizes: [model.byteCount], locations: locations)
        guard !candidates.isEmpty else { return nil }
        // Check candidates whose path matches the model variant first (e.g. nb-whisper vs standard),
        // then fall back to any other same-size candidate in case a file was renamed.
        let ordered = candidates.sorted { lhs, rhs in
            let lMatch = matchesVariantHint(model: model, path: lhs.logicalURL.path)
            let rMatch = matchesVariantHint(model: model, path: rhs.logicalURL.path)
            if lMatch != rMatch { return lMatch }
            return false
        }
        for candidate in ordered {
            try Task.checkCancellation()
            if try verifySHA256(at: candidate.physicalURL, expectedByteCount: model.byteCount, expectedSHA256: model.sha256) {
                return DiscoveredWhisperModel(url: candidate.physicalURL, source: candidate.source)
            }
        }
        return nil
    }

    private static func matchesVariantHint(model: WhisperDownloadableModel, path: String) -> Bool {
        let lower = path.lowercased()
        let looksNorwegian = lower.contains("nb-whisper") || lower.contains("nb-") || lower.contains("nbailab")
        return model.id.hasPrefix("nb-") ? looksNorwegian : !looksNorwegian
    }

    private static func scanCandidates(
        matchingSizes: Set<Int64>,
        locations: [Location]
    ) -> [FileCandidate] {
        var found: [FileCandidate] = []
        var seenPhysical = Set<String>()
        var seenRoots = Set<String>()

        for location in locations {
            guard !Task.isCancelled,
                  seenRoots.insert(location.url.standardizedFileURL.path).inserted else { continue }
            guard let enumerator = FileManager.default.enumerator(
                at: location.url,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            var visited = 0
            while let url = enumerator.nextObject() as? URL {
                if Task.isCancelled { return found }
                visited += 1
                if visited > 5_000 { break }
                let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                if values?.isDirectory == true {
                    if ["blobs", "refs", ".git", "word-aligners"].contains(url.lastPathComponent)
                        || enumerator.level > 6 {
                        enumerator.skipDescendants()
                    }
                    continue
                }
                guard url.pathExtension.lowercased() == "bin" else { continue }
                guard let physical = resolveRegularPhysicalFile(url),
                      matchingSizes.contains(physical.byteCount),
                      seenPhysical.insert(physical.url.path).inserted else { continue }
                found.append(FileCandidate(
                    logicalURL: url,
                    physicalURL: physical.url,
                    byteCount: physical.byteCount,
                    source: location.source
                ))
            }
        }
        return found
    }

    /// Resolves symlinks (including Hugging Face `snapshots -> blobs` and `/var -> /private/var`)
    /// to a canonical physical path compatible with `FFmpegWhisperArtifactAdmissionService`'s
    /// `O_NOFOLLOW` path walk, and verifies regular-file invariants.
    private static func resolveRegularPhysicalFile(_ url: URL) -> (url: URL, byteCount: Int64)? {
        guard let resolved = realpath(url.path, nil) else { return nil }
        defer { free(resolved) }
        let physicalPath = String(cString: resolved)
        var info = stat()
        guard lstat(physicalPath, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_nlink == 1,
              info.st_size > 0,
              (info.st_mode & (S_ISUID | S_ISGID)) == 0 else {
            return nil
        }
        return (URL(fileURLWithPath: physicalPath), Int64(info.st_size))
    }

    private static func verifySHA256(at url: URL, expectedByteCount: Int64, expectedSHA256: String) throws -> Bool {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              Int64(info.st_size) == expectedByteCount else {
            close(fd)
            return false
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        do {
            var hash = SHA256()
            var total: Int64 = 0
            while let bytes = try handle.read(upToCount: 1_048_576), !bytes.isEmpty {
                try Task.checkCancellation()
                total += Int64(bytes.count)
                if total > expectedByteCount { return false }
                hash.update(data: bytes)
            }
            guard total == expectedByteCount else { return false }
            let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
            return digest == expectedSHA256
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return false
        }
    }
}
