import CryptoKit
import Foundation
import ImageIO

/// Background image-embedding index behind content search ("describe the photo").
///
/// Each photo is embedded once with MobileCLIP and the vector is cached on disk, one small binary
/// file per folder in Application Support, keyed by filename + size + modification date (the same
/// identity `ImageSimilarityService` uses). Nothing is written next to the photos or into their
/// metadata. Original pixels are used; develop edits don't affect the index.
actor ContentSearchIndex {
    static let shared = ContentSearchIndex()

    nonisolated struct Progress: Equatable, Sendable {
        let completed: Int
        let total: Int
    }

    nonisolated struct Input: Equatable, Sendable {
        let url: URL
        let size: Int64
        let modified: Date
        let canAnalyze: Bool

        init(url: URL, size: Int64, modified: Date, canAnalyze: Bool) {
            self.url = url
            self.size = size
            self.modified = modified
            self.canAnalyze = canAnalyze
        }

        @MainActor init(_ image: ImageFile) {
            url = image.url
            size = image.fileSize
            modified = image.dateModified
            canAnalyze = image.isImageFile && !image.isICloudDownloadPending
        }

        var folder: URL { url.deletingLastPathComponent().standardizedFileURL }

        fileprivate var identity: FileIdentity {
            FileIdentity(name: url.lastPathComponent, size: size, modified: modified.timeIntervalSince1970)
        }
    }

    nonisolated fileprivate struct FileIdentity: Hashable, Sendable {
        let name: String
        let size: Int64
        let modified: Double
    }

    /// One folder's embeddings, mirrored to `<root>/<version>/<folder hash>.embeddings`.
    nonisolated private struct FolderStore {
        var entries: [FileIdentity: [Float16]] = [:]
        var isDirty = false
        var lastUsed = ContinuousClock.now
    }

    private let root: URL
    private let embed: @Sendable (URL) throws -> [Float]?
    private var folders: [URL: FolderStore] = [:]
    private let maximumLoadedFolders = 12
    private let saveInterval = 64

    init(
        root: URL = ContentSearchIndex.standardRoot,
        embed: @escaping @Sendable (URL) throws -> [Float]? = ContentSearchIndex.embedImage
    ) {
        self.root = root
        self.embed = embed
    }

    nonisolated static var standardRoot: URL {
        AppPaths.applicationSupportDirectoryURL.appendingPathComponent("ContentSearchIndex", isDirectory: true)
    }

    /// Deletes every cached embedding (all model versions). Called when the model is removed.
    nonisolated func removeAllCachedEmbeddings() {
        Task { await self.clearAll() }
    }

    private func clearAll() {
        folders.removeAll()
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Indexing

    /// Number of analyzable inputs that already have a cached embedding.
    func indexedCount(_ inputs: [Input]) -> Int {
        var count = 0
        for input in inputs where input.canAnalyze {
            if loadedFolder(input.folder).entries[input.identity] != nil { count += 1 }
        }
        return count
    }

    /// Embeds every analyzable input missing from the index. Embeddings are kept as they finish,
    /// so a cancelled run resumes where it stopped.
    func ensureIndexed(
        _ inputs: [Input],
        progress: @Sendable (Progress) async -> Void = { _ in }
    ) async throws {
        let analyzable = inputs.filter(\.canAnalyze)
        var missing: [Input] = []
        for input in analyzable where loadedFolder(input.folder).entries[input.identity] == nil {
            missing.append(input)
        }
        let total = analyzable.count
        var completed = total - missing.count
        await progress(Progress(completed: completed, total: total))
        guard !missing.isEmpty else { return }

        let clock = ContinuousClock()
        var lastReport = clock.now
        var sinceSave = 0
        defer { saveDirtyFolders() }
        let embed = self.embed
        // Decode + inference run off the actor, a few at a time: ImageIO decoding dominates and
        // parallelises well, while Core ML serialises predictions on the Neural Engine itself.
        let width = max(2, min(4, ProcessInfo.processInfo.activeProcessorCount / 2))
        try await withThrowingTaskGroup(of: (Input, [Float]?).self) { group in
            var iterator = missing.makeIterator()
            func addNext() -> Bool {
                guard let input = iterator.next() else { return false }
                group.addTask {
                    (input, try await Self.embedOffActor(input.url, embed: embed))
                }
                return true
            }
            for _ in 0..<width where !addNext() { break }
            while let (input, vector) = try await group.next() {
                try Task.checkCancellation()
                if let vector {
                    store(vector, for: input)
                    sinceSave += 1
                    if sinceSave >= saveInterval {
                        saveDirtyFolders()
                        sinceSave = 0
                    }
                }
                completed += 1
                if completed == total || lastReport.duration(to: clock.now) >= .milliseconds(150) {
                    await progress(Progress(completed: completed, total: total))
                    lastReport = clock.now
                }
                _ = addNext()
            }
        }
    }

    /// Cosine similarity of each indexed input to `query` (a normalized text embedding).
    /// Inputs without an embedding are absent from the result.
    func scores(_ inputs: [Input], query: [Float]) -> [URL: Float] {
        var result: [URL: Float] = [:]
        result.reserveCapacity(inputs.count)
        for input in inputs where input.canAnalyze {
            guard let vector = loadedFolder(input.folder).entries[input.identity],
                  vector.count == query.count else { continue }
            var dot: Float = 0
            for index in vector.indices {
                dot += Float(vector[index]) * query[index]
            }
            result[input.url] = dot
        }
        return result
    }

    private func store(_ vector: [Float], for input: Input) {
        let folder = input.folder
        var store = loadedFolder(folder)
        store.entries[input.identity] = vector.map { Float16($0) }
        store.isDirty = true
        folders[folder] = store
    }

    // MARK: - Image embedding

    /// One photo's embedding on the global executor. A file that fails to decode or encode is
    /// skipped (nil) rather than failing the whole run; only cancellation propagates.
    @concurrent
    nonisolated private static func embedOffActor(
        _ url: URL,
        embed: @Sendable (URL) throws -> [Float]?
    ) async throws -> [Float]? {
        try Task.checkCancellation()
        do {
            return try autoreleasepool { try embed(url) }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
    }

    /// Decodes a small oriented rendition of the file and embeds it. Nil for unreadable files.
    nonisolated static func embedImage(_ url: URL) throws -> [Float]? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  // Long side 512 keeps the short side ≥ the encoder's 256 px for up to 2:1 frames.
                  kCGImageSourceThumbnailMaxPixelSize: 512,
                  kCGImageSourceShouldCacheImmediately: true,
              ] as CFDictionary) else { return nil }
        try Task.checkCancellation()
        return try ContentSearchEncoder.shared.embedding(for: image)
    }

    // MARK: - Persistence

    private var versionDirectory: URL {
        root.appendingPathComponent(ContentSearchModelStore.embeddingVersion, isDirectory: true)
    }

    private func fileURL(for folder: URL) -> URL {
        let digest = SHA256.hash(data: Data(folder.path.utf8))
        let name = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        return versionDirectory.appendingPathComponent("\(name).embeddings")
    }

    private func loadedFolder(_ folder: URL) -> FolderStore {
        if var store = folders[folder] {
            store.lastUsed = .now
            folders[folder] = store
            return store
        }
        var store = FolderStore()
        if let data = try? Data(contentsOf: fileURL(for: folder)) {
            store.entries = Self.decode(data) ?? [:]
        }
        folders[folder] = store
        evictFoldersIfNeeded()
        return store
    }

    private func evictFoldersIfNeeded() {
        guard folders.count > maximumLoadedFolders else { return }
        saveDirtyFolders()
        let victims = folders.sorted { $0.value.lastUsed < $1.value.lastUsed }
            .prefix(folders.count - maximumLoadedFolders)
        for (folder, _) in victims { folders[folder] = nil }
    }

    private func saveDirtyFolders() {
        for (folder, store) in folders where store.isDirty {
            let url = fileURL(for: folder)
            do {
                try FileManager.default.createDirectory(at: versionDirectory, withIntermediateDirectories: true)
                try Self.encode(store.entries).write(to: url, options: .atomic)
                folders[folder]?.isDirty = false
            } catch {
                // The index is a cache: a failed save only means re-embedding next session.
            }
        }
    }

    // Binary layout: "APCS" magic, UInt32 version, UInt32 count, then per entry
    // UInt16 name length, UTF-8 name, Int64 size, Float64 modification time, 512 × Float16.
    nonisolated private static let magic: [UInt8] = Array("APCS".utf8)
    nonisolated private static let formatVersion: UInt32 = 1

    nonisolated fileprivate static func encode(_ allEntries: [FileIdentity: [Float16]]) -> Data {
        let entries = allEntries.filter { $0.value.count == ContentSearchEncoder.dimension }
        var data = Data()
        data.reserveCapacity(12 + entries.count * (64 + ContentSearchEncoder.dimension * 2))
        data.append(contentsOf: magic)
        append(formatVersion, to: &data)
        append(UInt32(entries.count), to: &data)
        for (identity, vector) in entries {
            let name = Array(identity.name.utf8.prefix(Int(UInt16.max)))
            append(UInt16(name.count), to: &data)
            data.append(contentsOf: name)
            append(identity.size, to: &data)
            append(identity.modified.bitPattern, to: &data)
            vector.withUnsafeBytes { data.append(contentsOf: $0) }
        }
        return data
    }

    nonisolated fileprivate static func decode(_ data: Data) -> [FileIdentity: [Float16]]? {
        var reader = ByteReader(data: data)
        guard reader.bytes(4) == magic,
              reader.read(UInt32.self) == formatVersion,
              let count = reader.read(UInt32.self) else { return nil }
        var entries: [FileIdentity: [Float16]] = [:]
        entries.reserveCapacity(Int(count))
        for _ in 0..<count {
            guard let nameLength = reader.read(UInt16.self),
                  let nameBytes = reader.bytes(Int(nameLength)),
                  let size = reader.read(Int64.self),
                  let modifiedBits = reader.read(UInt64.self),
                  let vectorBytes = reader.bytes(ContentSearchEncoder.dimension * 2) else { return nil }
            let vector = vectorBytes.withUnsafeBytes { Array($0.bindMemory(to: Float16.self)) }
            let identity = FileIdentity(
                name: String(decoding: nameBytes, as: UTF8.self),
                size: size,
                modified: Double(bitPattern: modifiedBits)
            )
            entries[identity] = vector
        }
        return entries
    }

    nonisolated private static func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }

    nonisolated private struct ByteReader {
        let data: Data
        var offset = 0

        mutating func bytes(_ count: Int) -> [UInt8]? {
            guard count >= 0, offset + count <= data.count else { return nil }
            let start = data.startIndex + offset
            offset += count
            return Array(data[start..<(start + count)])
        }

        mutating func read<T: FixedWidthInteger>(_: T.Type) -> T? {
            guard let raw = bytes(MemoryLayout<T>.size) else { return nil }
            var value: T = 0
            withUnsafeMutableBytes(of: &value) { $0.copyBytes(from: raw) }
            return T(littleEndian: value)
        }
    }
}

// MARK: - Test seams

extension ContentSearchIndex {
    nonisolated static func encodedForTesting(_ entries: [(name: String, size: Int64, modified: Double, vector: [Float16])]) -> Data {
        encode(Dictionary(uniqueKeysWithValues: entries.map {
            (FileIdentity(name: $0.name, size: $0.size, modified: $0.modified), $0.vector)
        }))
    }

    nonisolated static func decodedCountForTesting(_ data: Data) -> Int? {
        decode(data)?.count
    }
}
