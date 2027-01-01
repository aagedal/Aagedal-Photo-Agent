import CoreML
import Foundation
import Observation

/// Apple's Core ML conversion of MobileCLIP-S2 (`apple/coreml-mobileclip`, Apple sample-code
/// licence) plus OpenAI CLIP's BPE merges (`openai/clip-vit-base-patch32`, MIT), fetched on
/// demand for searching photos by describing their content. Every file is pinned to an immutable
/// revision, byte count and SHA-256 and downloaded through `WhisperModelDownloadService`'s
/// verified transfer; the two `.mlpackage`s are reassembled and compiled locally.
nonisolated enum ContentSearchModelStore {
    enum Component: String, CaseIterable, Sendable {
        case image
        case text

        var packageName: String {
            switch self {
            case .image: return "mobileclip_s2_image"
            case .text: return "mobileclip_s2_text"
            }
        }
    }

    struct PinnedFile: Sendable {
        /// Nil for the tokenizer merges, which live outside the model packages.
        let component: Component?
        let packagePath: String
        let byteCount: Int64
        let sha256: String

        var artifact: WhisperDownloadableModel {
            let url: URL
            let id: String
            if let component {
                var packageURL = URL(string: "https://huggingface.co/\(ContentSearchModelStore.repository)/resolve/\(ContentSearchModelStore.revision)")!
                    .appendingPathComponent("\(component.packageName).mlpackage")
                for part in packagePath.split(separator: "/") {
                    packageURL.appendPathComponent(String(part))
                }
                url = packageURL
                let kind = (packagePath as NSString).lastPathComponent
                    .replacingOccurrences(of: ".", with: "-")
                    .lowercased()
                id = "mobileclip-s2-\(component.rawValue)-\(kind)"
            } else {
                url = URL(string: "https://huggingface.co/\(ContentSearchModelStore.tokenizerRepository)/resolve/\(ContentSearchModelStore.tokenizerRevision)/\(packagePath)")!
                id = "clip-merges-txt"
            }
            return WhisperDownloadableModel(
                id: id,
                title: "MobileCLIP-S2 \(id)",
                byteCount: byteCount,
                sha256: sha256,
                url: url,
                fileName: "\(id).bin"
            )
        }
    }

    static let modelTitle = "MobileCLIP-S2"
    static let repository = "apple/coreml-mobileclip"
    static let revision = "3e0a7bfb9fe83da8a3efaa3fd8f7df24214bb947"
    static let tokenizerRepository = "openai/clip-vit-base-patch32"
    static let tokenizerRevision = "3d74acf9a28c67741b2f4f2ea7635f0aaf6f0268"
    /// Bumped whenever the encoders or preprocessing change, so cached embeddings are rebuilt.
    static let embeddingVersion = "mobileclip-s2-\(revision.prefix(12))-v1"

    static let files: [PinnedFile] = [
        PinnedFile(component: .image, packagePath: "Manifest.json", byteCount: 617,
                   sha256: "6a1a3f93b8dca6c237dbb5dc7b19bb3c987042d14860288304986c099d8796b6"),
        PinnedFile(component: .image, packagePath: "Data/com.apple.CoreML/model.mlmodel", byteCount: 299_056,
                   sha256: "2aeb3359f6cde65e9f9248ec2a742e9939bd4bbf48c2f55fcd255b4504d96a1b"),
        PinnedFile(component: .image, packagePath: "Data/com.apple.CoreML/weights/weight.bin", byteCount: 71_397_632,
                   sha256: "6cbc7fb06b6072c1cae9c4496d67e0e6217adbf726dfeb82e44d4efe87c34c00"),
        PinnedFile(component: .text, packagePath: "Manifest.json", byteCount: 617,
                   sha256: "ea6a189d82fee2ee36eadb99022cda66a7f6b50a4bf9cc1d9541c7ea3b4242a0"),
        PinnedFile(component: .text, packagePath: "Data/com.apple.CoreML/model.mlmodel", byteCount: 128_127,
                   sha256: "b8651b6d030bae419a9548b41c8fae11f96b59cfa21b6e532a4c4434522b4b80"),
        PinnedFile(component: .text, packagePath: "Data/com.apple.CoreML/weights/weight.bin", byteCount: 126_866_880,
                   sha256: "8e8d5454f104b6cbb58d98bf11e038ff1f1943599efea111260a832f094cd0ce"),
        PinnedFile(component: nil, packagePath: "merges.txt", byteCount: 524_657,
                   sha256: "f526393189112391ce6f9795d4695f704121ce452c3aad1f5335cc41337eba85"),
    ]

    static var totalByteCount: Int64 { files.reduce(0) { $0 + $1.byteCount } }
    static var downloadSizeText: String {
        ByteCountFormatter.string(fromByteCount: totalByteCount, countStyle: .decimal)
    }

    /// Where an installation lives; tests point this at a temporary directory.
    struct Locations: Sendable {
        let root: URL

        static var standard: Locations {
            Locations(root: AppPaths.applicationSupportDirectoryURL
                .appendingPathComponent("ContentSearchModels", isDirectory: true))
        }

        var downloadDirectory: URL { root.appendingPathComponent("Downloads", isDirectory: true) }
        var compiledDirectory: URL { root.appendingPathComponent("Compiled", isDirectory: true) }
        var mergesURL: URL { compiledDirectory.appendingPathComponent("merges.txt") }
        var revisionStamp: URL { compiledDirectory.appendingPathComponent("revision.txt") }

        func compiledModelURL(_ component: Component) -> URL {
            compiledDirectory.appendingPathComponent("\(component.packageName).mlmodelc", isDirectory: true)
        }

        /// Cheap presence check: the stamp is written last, so a half-finished install never counts.
        var isInstalled: Bool {
            guard let stamp = try? String(contentsOf: revisionStamp, encoding: .utf8),
                  stamp.trimmingCharacters(in: .whitespacesAndNewlines) == ContentSearchModelStore.embeddingVersion
            else { return false }
            let manager = FileManager.default
            return manager.fileExists(atPath: mergesURL.path)
                && Component.allCases.allSatisfy { manager.fileExists(atPath: compiledModelURL($0).path) }
        }
    }

    static var isInstalled: Bool { Locations.standard.isInstalled }

    /// Downloads, verifies, reassembles and compiles both encoders, then publishes them in one
    /// directory swap. `progress` covers the download (0...0.95) and compilation (to 1).
    static func install(
        at locations: Locations = .standard,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let service = WhisperModelDownloadService(
            directory: locations.downloadDirectory,
            maximumModelByteCount: 200_000_000
        )
        let total = Double(totalByteCount)
        var completed: Int64 = 0
        var downloaded: [(PinnedFile, URL)] = []
        for file in files {
            let base = Double(completed)
            let size = Double(file.byteCount)
            let url = try await service.download(file.artifact) { fraction in
                progress((base + fraction * size) / total * 0.95)
            }
            downloaded.append((file, url))
            completed += file.byteCount
        }

        let manager = FileManager.default
        let staging = locations.root.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        defer { try? manager.removeItem(at: staging) }
        let stagedCompiled = staging.appendingPathComponent("Compiled", isDirectory: true)
        try manager.createDirectory(at: stagedCompiled, withIntermediateDirectories: true)

        for (file, source) in downloaded where file.component == nil {
            try manager.copyItem(at: source, to: stagedCompiled.appendingPathComponent("merges.txt"))
        }
        // Fail before compiling if the merges don't parse.
        _ = try CLIPTokenizer(mergesURL: stagedCompiled.appendingPathComponent("merges.txt"))

        for component in Component.allCases {
            try Task.checkCancellation()
            let package = staging.appendingPathComponent("\(component.packageName).mlpackage", isDirectory: true)
            for (file, source) in downloaded where file.component == component {
                let destination = package.appendingPathComponent(file.packagePath)
                try manager.createDirectory(
                    at: destination.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try manager.copyItem(at: source, to: destination)
            }
            let compiled = try await MLModel.compileModel(at: package)
            try Task.checkCancellation()
            try manager.moveItem(
                at: compiled,
                to: stagedCompiled.appendingPathComponent("\(component.packageName).mlmodelc", isDirectory: true)
            )
            progress(0.95 + 0.025 * Double(Component.allCases.firstIndex(of: component)! + 1))
        }
        try Task.checkCancellation()
        try Data(embeddingVersion.utf8).write(to: stagedCompiled.appendingPathComponent("revision.txt"))

        try Task.checkCancellation()
        ContentSearchEncoder.shared.unloadModels()
        if manager.fileExists(atPath: locations.compiledDirectory.path) {
            _ = try manager.replaceItemAt(locations.compiledDirectory, withItemAt: stagedCompiled)
        } else {
            try manager.moveItem(at: stagedCompiled, to: locations.compiledDirectory)
        }

        // Only the compiled models are loaded; the verified downloads are no longer needed.
        for file in files {
            try? await service.remove(file.artifact)
        }
        progress(1)
    }

    static func remove(at locations: Locations = .standard) throws {
        ContentSearchEncoder.shared.unloadModels()
        if FileManager.default.fileExists(atPath: locations.root.path) {
            try FileManager.default.removeItem(at: locations.root)
        }
    }
}

/// Settings- and search-facing install manager for the content search model.
@MainActor
@Observable
final class ContentSearchModelManager {
    static let shared = ContentSearchModelManager()

    enum State: Equatable {
        case notInstalled
        case downloading(Double)
        case installed
        case failed(String)
    }

    typealias Installer = @Sendable (@escaping @Sendable (Double) -> Void) async throws -> Void

    private(set) var state: State
    /// True once a running download has been shown over the grid for `foldDelay`: the browser
    /// banner steps aside and the progress lives on in the sidebar's Activity section, so a
    /// long download doesn't keep covering the photos.
    private(set) var isDownloadFoldedIntoActivity = false
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var foldTask: Task<Void, Never>?
    @ObservationIgnored private let installer: Installer
    @ObservationIgnored private let remover: () throws -> Void
    @ObservationIgnored private let foldDelay: Duration
    @ObservationIgnored private var throughput = DownloadThroughput()
    /// Bytes received so far and the recent transfer rate, for "42 MB of 199 MB · 3.4 MB/s".
    private(set) var downloadedByteCount: Int64 = 0
    private(set) var bytesPerSecond: Double?
    let totalByteCount: Int64 = ContentSearchModelStore.totalByteCount

    init(
        initialState: State? = nil,
        installer: @escaping Installer = { progress in try await ContentSearchModelStore.install(progress: progress) },
        remover: @escaping () throws -> Void = { try ContentSearchModelStore.remove() },
        foldDelay: Duration = .seconds(4)
    ) {
        self.installer = installer
        self.remover = remover
        self.foldDelay = foldDelay
        state = initialState ?? (ContentSearchModelStore.isInstalled ? .installed : .notInstalled)
    }

    /// Download progress, or nil when no download is running.
    var downloadFraction: Double? {
        if case .downloading(let fraction) = state { return fraction }
        return nil
    }

    /// The last few percent are local Core ML compilation, not network transfer.
    var isPreparingModel: Bool {
        (downloadFraction ?? 0) >= 0.95
    }

    var isInstalled: Bool { state == .installed }

    var isDownloading: Bool {
        if case .downloading = state { return true }
        return false
    }

    func download() {
        guard task == nil, state != .installed else { return }
        state = .downloading(0)
        isDownloadFoldedIntoActivity = false
        throughput = DownloadThroughput()
        downloadedByteCount = 0
        bytesPerSecond = nil
        let foldDelay = self.foldDelay
        foldTask?.cancel()
        foldTask = Task { [weak self] in
            try? await Task.sleep(for: foldDelay)
            guard !Task.isCancelled, let self, self.isDownloading else { return }
            self.isDownloadFoldedIntoActivity = true
        }
        let installer = self.installer
        task = Task { [weak self] in
            do {
                try await installer { fraction in
                    Task { @MainActor in
                        guard let self, case .downloading(let current) = self.state,
                              fraction >= current else { return }
                        self.state = .downloading(fraction)
                        self.recordTransfer(fraction: fraction)
                    }
                }
                self?.state = .installed
            } catch is CancellationError {
                self?.state = ContentSearchModelStore.isInstalled ? .installed : .notInstalled
            } catch {
                self?.state = .failed(error.localizedDescription)
            }
            self?.task = nil
            self?.foldTask?.cancel()
            // A failure comes back over the grid, where the user can retry.
            self?.isDownloadFoldedIntoActivity = false
        }
    }

    func cancel() {
        task?.cancel()
    }

    private func recordTransfer(fraction: Double, now: ContinuousClock.Instant = .now) {
        // `install` reports the network transfer as 0…0.95 of its progress.
        let bytes = Int64((min(fraction / 0.95, 1) * Double(totalByteCount)).rounded())
        downloadedByteCount = bytes
        if let rate = throughput.record(bytes: bytes, at: now) {
            bytesPerSecond = rate
        }
    }

    func remove() {
        task?.cancel()
        do {
            try remover()
            ContentSearchIndex.shared.removeAllCachedEmbeddings()
            state = .notInstalled
        } catch {
            state = .failed(error.localizedDescription)
        }
    }
}

/// Transfer rate over a short sliding window, published at most twice a second so the readout
/// stays legible instead of flickering with every chunk.
nonisolated struct DownloadThroughput: Sendable {
    private var samples: [(time: ContinuousClock.Instant, bytes: Int64)] = []
    private var lastPublished: ContinuousClock.Instant?
    let window: Duration
    let publishInterval: Duration

    init(window: Duration = .seconds(3), publishInterval: Duration = .milliseconds(500)) {
        self.window = window
        self.publishInterval = publishInterval
    }

    /// Records a cumulative byte count; returns a new rate (bytes/second) when one is due.
    mutating func record(bytes: Int64, at time: ContinuousClock.Instant) -> Double? {
        samples.append((time, bytes))
        // Drop samples older than the window, but keep the newest of them as the baseline so a
        // stalled transfer reads as a falling rate instead of no rate at all.
        if let lastOld = samples.lastIndex(where: { time - $0.time > window }), lastOld > 0 {
            samples.removeFirst(lastOld)
        }
        guard let first = samples.first, samples.count >= 2 else { return nil }
        if let lastPublished, time - lastPublished < publishInterval { return nil }
        let elapsed = time - first.time
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        guard seconds > 0.2 else { return nil }
        lastPublished = time
        return max(0, Double(bytes - first.bytes) / seconds)
    }
}

/// "42 MB of 199 MB · 3.4 MB/s · 21 %" style readouts shared by the grid card and Activity.
nonisolated enum DownloadProgressText {
    static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .decimal)
    }

    static func amount(downloaded: Int64, total: Int64) -> String {
        String(localized: "\(bytes(downloaded)) of \(bytes(total))")
    }

    static func rate(_ bytesPerSecond: Double) -> String {
        String(localized: "\(bytes(Int64(bytesPerSecond)))/s", comment: "Download speed, e.g. 3.4 MB/s")
    }

    static func percent(_ fraction: Double) -> String {
        (min(max(fraction, 0), 1)).formatted(.percent.precision(.fractionLength(0)))
    }
}
