import CoreML
import Foundation
import Observation

/// On-demand, SHA-256–pinned Core ML models that upgrade Develop's AI masking tools.
/// None are bundled in the app; Apple Vision remains the built-in zero-download baseline.
nonisolated enum AIMaskModelKind: String, CaseIterable, Identifiable, Sendable {
    case subject
    case sky
    case object

    var id: String { rawValue }

    var title: String {
        switch self {
        case .subject: return String(localized: "Subject & Background")
        case .sky: return String(localized: "Sky")
        case .object: return String(localized: "Object Selection")
        }
    }

    var modelTitle: String {
        switch self {
        case .subject: return "BiRefNet Lite 1024"
        case .sky: return "SkySeg (U²-Net)"
        case .object: return "SAM 2.1 Large"
        }
    }

    var licenseName: String {
        switch self {
        case .subject, .sky: return "MIT"
        case .object: return "Apache-2.0"
        }
    }

    var detail: String {
        switch self {
        case .subject:
            return String(localized: "High-resolution 1024×1024 alpha matte for one-click Subject and Background masks, including fine hair and edges.")
        case .sky:
            return String(localized: "Dedicated sky segmentation paired with color-guided edge refinement for clean horizons, trees, and rooflines.")
        case .object:
            return String(localized: "Meta's Segment Anything 2.1 Large for click and drag-box selection of any object, including background elements.")
        }
    }

    var repository: String {
        switch self {
        case .subject: return AIMaskModelStore.BiRefNet.repository
        case .sky: return AIMaskModelStore.SkySeg.repository
        case .object: return SAM2ModelStore.repository
        }
    }

    var totalByteCount: Int64 {
        switch self {
        case .subject: return AIMaskModelStore.BiRefNet.totalByteCount
        case .sky: return AIMaskModelStore.SkySeg.totalByteCount
        case .object: return SAM2ModelStore.totalByteCount
        }
    }

    var downloadSizeText: String {
        ByteCountFormatter.string(fromByteCount: totalByteCount, countStyle: .decimal)
    }

    /// Fraction of overall `install` progress spent downloading bytes before local Core ML
    /// compilation and Neural Engine warm-up begin.
    var downloadPhaseWeight: Double {
        switch self {
        case .subject: return 0.98
        case .sky: return 0.92
        case .object: return 0.95
        }
    }
}

/// Verified on-demand storage for optional single-package Core ML AI mask models (BiRefNet Lite
/// and SkySeg), alongside `SAM2ModelStore` for SAM 2.1 Large.
nonisolated enum AIMaskModelStore {
    struct PinnedFile: Sendable {
        let id: String
        let title: String
        /// Path inside the published `.mlpackage` or `.mlmodelc` bundle.
        let relativePath: String
        let byteCount: Int64
        let sha256: String

        func artifact(repository: String, revision: String, bundleDirectory: String) -> WhisperDownloadableModel {
            var url = URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)")!
                .appendingPathComponent(bundleDirectory)
            for part in relativePath.split(separator: "/") {
                url.appendPathComponent(String(part))
            }
            return WhisperDownloadableModel(
                id: id,
                title: title,
                byteCount: byteCount,
                sha256: sha256,
                url: url,
                fileName: "\(id).bin"
            )
        }
    }

    /// Precompiled Core ML conversion of `ZhengPeng7/BiRefNet_lite` (MIT, 1024×1024 FP16 on ANE).
    enum BiRefNet {
        static let repository = "Thuul/birefnet-lite-coreml"
        static let revision = "4b516d95f0034632196f7068caad47a8f8bc8e6a"
        static let bundleDirectory = "birefnet-lite.mlmodelc"
        static let isPrecompiled = true
        static let files: [PinnedFile] = [
            PinnedFile(
                id: "birefnet-lite-analytics-coremldata",
                title: "BiRefNet Lite analytics metadata",
                relativePath: "analytics/coremldata.bin",
                byteCount: 243,
                sha256: "c06097d1c6967e1c6c6834e78c2940c9717ce6935c5b7731b65a79e25004e35c"
            ),
            PinnedFile(
                id: "birefnet-lite-coremldata",
                title: "BiRefNet Lite core metadata",
                relativePath: "coremldata.bin",
                byteCount: 756,
                sha256: "f4052be3d5453bf3e5a4db4fa66af59f368454c798875fdd5d4a16330280237b"
            ),
            PinnedFile(
                id: "birefnet-lite-metadata-json",
                title: "BiRefNet Lite manifest",
                relativePath: "metadata.json",
                byteCount: 2_691,
                sha256: "70dcac3d728b199f9297a0868424278a0d4c97c698cb5cc17b07d0c76468839e"
            ),
            PinnedFile(
                id: "birefnet-lite-model-mil",
                title: "BiRefNet Lite graph",
                relativePath: "model.mil",
                byteCount: 728_984,
                sha256: "44d9fae4699e333e25bf97036bdf0f6323727f90dfac64d6d30e8e1ab945a699"
            ),
            PinnedFile(
                id: "birefnet-lite-weight-bin",
                title: "BiRefNet Lite weights",
                relativePath: "weights/weight.bin",
                byteCount: 98_315_504,
                sha256: "d638a6c69c4abee09ab1d0679b98fcf16fecc58372093e988568418b990681d4"
            ),
        ]

        static var totalByteCount: Int64 { files.reduce(0) { $0 + $1.byteCount } }
        static var artifacts: [WhisperDownloadableModel] {
            files.map { $0.artifact(repository: repository, revision: revision, bundleDirectory: bundleDirectory) }
        }
    }

    /// Core ML FP16 conversion of `JianyuanWang/skyseg` (MIT, U²-Net 320×320, ~17 ms on ANE).
    enum SkySeg {
        static let repository = "melmass/skyseg-coreml"
        static let revision = "0072739591cf0074bfb5d57a32810e7085b15f4c"
        static let bundleDirectory = "SkySegmentation.mlpackage"
        static let compiledDirectoryName = "SkySegmentation.mlmodelc"
        static let isPrecompiled = false
        static let files: [PinnedFile] = [
            PinnedFile(
                id: "skyseg-manifest-json",
                title: "SkySeg manifest",
                relativePath: "Manifest.json",
                byteCount: 617,
                sha256: "5e052e2066110f56df5ba9bad1994bd70a29f9ba8e5f5be9139dd37092a1e6a0"
            ),
            PinnedFile(
                id: "skyseg-model-mlmodel",
                title: "SkySeg graph",
                relativePath: "Data/com.apple.CoreML/model.mlmodel",
                byteCount: 248_782,
                sha256: "e7bdf3db8311bcbf234cb5f8588ca35eb56960ceb74b3800f992d548df23e459"
            ),
            PinnedFile(
                id: "skyseg-weight-bin",
                title: "SkySeg weights",
                relativePath: "Data/com.apple.CoreML/weights/weight.bin",
                byteCount: 87_977_280,
                sha256: "432cc9d7de9c19b9c9ba8309af3f120cfa9df5d273263a6269233cc61f60c869"
            ),
        ]

        static var totalByteCount: Int64 { files.reduce(0) { $0 + $1.byteCount } }
        static var artifacts: [WhisperDownloadableModel] {
            files.map { $0.artifact(repository: repository, revision: revision, bundleDirectory: bundleDirectory) }
        }
    }

    nonisolated(unsafe) static var rootOverride: URL?

    static var root: URL {
        rootOverride ?? AppPaths.applicationSupportDirectoryURL
            .appendingPathComponent("AIMaskModels", isDirectory: true)
    }

    static func modelRoot(for kind: AIMaskModelKind) -> URL {
        switch kind {
        case .subject:
            return root.appendingPathComponent("BiRefNetLite", isDirectory: true)
        case .sky:
            return root.appendingPathComponent("SkySeg", isDirectory: true)
        case .object:
            return SAM2ModelStore.root
        }
    }

    static func compiledModelURL(for kind: AIMaskModelKind) -> URL? {
        switch kind {
        case .subject:
            return modelRoot(for: .subject)
                .appendingPathComponent("Compiled", isDirectory: true)
                .appendingPathComponent(BiRefNet.bundleDirectory, isDirectory: true)
        case .sky:
            return modelRoot(for: .sky)
                .appendingPathComponent("Compiled", isDirectory: true)
                .appendingPathComponent(SkySeg.compiledDirectoryName, isDirectory: true)
        case .object:
            return nil
        }
    }

    static func isInstalled(_ kind: AIMaskModelKind) -> Bool {
        switch kind {
        case .object:
            return SAM2ModelStore.isInstalled
        case .subject:
            return hasValidInstall(
                compiledDirectory: modelRoot(for: .subject).appendingPathComponent("Compiled", isDirectory: true),
                modelURL: compiledModelURL(for: .subject)!,
                revision: BiRefNet.revision
            )
        case .sky:
            return hasValidInstall(
                compiledDirectory: modelRoot(for: .sky).appendingPathComponent("Compiled", isDirectory: true),
                modelURL: compiledModelURL(for: .sky)!,
                revision: SkySeg.revision
            )
        }
    }

    private static func hasValidInstall(compiledDirectory: URL, modelURL: URL, revision: String) -> Bool {
        let stampURL = compiledDirectory.appendingPathComponent("revision.txt")
        guard let stamp = try? String(contentsOf: stampURL, encoding: .utf8),
              stamp.trimmingCharacters(in: .whitespacesAndNewlines) == revision else {
            return false
        }
        return FileManager.default.fileExists(atPath: modelURL.path)
    }

    static func install(_ kind: AIMaskModelKind, progress: @escaping @Sendable (Double) -> Void) async throws {
        switch kind {
        case .object:
            try await SAM2ModelStore.install(progress: progress)
        case .subject:
            try await installSingleModel(
                root: modelRoot(for: .subject),
                repository: BiRefNet.repository,
                revision: BiRefNet.revision,
                bundleDirectory: BiRefNet.bundleDirectory,
                compiledDirectoryName: BiRefNet.bundleDirectory,
                isPrecompiled: true,
                files: BiRefNet.files,
                maximumByteCount: 200_000_000,
                unload: { BiRefNetSegmenter.shared.unloadModel() },
                progress: progress
            )
        case .sky:
            try await installSingleModel(
                root: modelRoot(for: .sky),
                repository: SkySeg.repository,
                revision: SkySeg.revision,
                bundleDirectory: SkySeg.bundleDirectory,
                compiledDirectoryName: SkySeg.compiledDirectoryName,
                isPrecompiled: false,
                files: SkySeg.files,
                maximumByteCount: 200_000_000,
                unload: { SkySegmenter.shared.unloadModel() },
                progress: progress
            )
        }
    }

    static func remove(_ kind: AIMaskModelKind) throws {
        switch kind {
        case .object:
            try SAM2ModelStore.remove()
        case .subject:
            BiRefNetSegmenter.shared.unloadModel()
            let dir = modelRoot(for: .subject)
            if FileManager.default.fileExists(atPath: dir.path) {
                try FileManager.default.removeItem(at: dir)
            }
        case .sky:
            SkySegmenter.shared.unloadModel()
            let dir = modelRoot(for: .sky)
            if FileManager.default.fileExists(atPath: dir.path) {
                try FileManager.default.removeItem(at: dir)
            }
        }
    }

    private static func installSingleModel(
        root: URL,
        repository: String,
        revision: String,
        bundleDirectory: String,
        compiledDirectoryName: String,
        isPrecompiled: Bool,
        files: [PinnedFile],
        maximumByteCount: Int64,
        unload: () -> Void,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let downloadDirectory = root.appendingPathComponent("Downloads", isDirectory: true)
        let compiledDirectory = root.appendingPathComponent("Compiled", isDirectory: true)
        let service = WhisperModelDownloadService(
            directory: downloadDirectory,
            maximumModelByteCount: maximumByteCount
        )
        let total = Double(files.reduce(0) { $0 + $1.byteCount })
        let downloadWeight = isPrecompiled ? 0.98 : 0.92
        var completed: Int64 = 0
        var downloaded: [(PinnedFile, WhisperDownloadableModel, URL)] = []

        for file in files {
            let artifact = file.artifact(
                repository: repository,
                revision: revision,
                bundleDirectory: bundleDirectory
            )
            let base = Double(completed)
            let size = Double(file.byteCount)
            let url = try await service.download(artifact) { fraction in
                progress((base + fraction * size) / total * downloadWeight)
            }
            downloaded.append((file, artifact, url))
            completed += file.byteCount
        }

        let manager = FileManager.default
        let staging = root.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        defer { try? manager.removeItem(at: staging) }
        let stagedCompiled = staging.appendingPathComponent("Compiled", isDirectory: true)
        try manager.createDirectory(at: stagedCompiled, withIntermediateDirectories: true)

        try Task.checkCancellation()
        let assembledBundle = staging.appendingPathComponent(bundleDirectory, isDirectory: true)
        for (file, _, source) in downloaded {
            let destination = assembledBundle.appendingPathComponent(file.relativePath)
            try manager.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try manager.copyItem(at: source, to: destination)
        }

        let finalModelDestination = stagedCompiled.appendingPathComponent(compiledDirectoryName, isDirectory: true)
        if isPrecompiled {
            try manager.moveItem(at: assembledBundle, to: finalModelDestination)
        } else {
            let compiled = try await MLModel.compileModel(at: assembledBundle)
            try Task.checkCancellation()
            try manager.moveItem(at: compiled, to: finalModelDestination)
        }
        try Task.checkCancellation()
        try Data(revision.utf8).write(to: stagedCompiled.appendingPathComponent("revision.txt"))

        try Task.checkCancellation()
        unload()
        if manager.fileExists(atPath: compiledDirectory.path) {
            _ = try manager.replaceItemAt(compiledDirectory, withItemAt: stagedCompiled)
        } else {
            try manager.moveItem(at: stagedCompiled, to: compiledDirectory)
        }

        for (_, artifact, _) in downloaded {
            try? await service.remove(artifact)
        }

        // Warm up macOS's Neural Engine compilation cache right after install so the first mask
        // in Develop doesn't pause on first-time ANE compilation.
        try Task.checkCancellation()
        let config = MLModelConfiguration()
        config.computeUnits = isPrecompiled ? .cpuAndNeuralEngine : .all
        _ = try? MLModel(contentsOf: compiledDirectory.appendingPathComponent(compiledDirectoryName, isDirectory: true), configuration: config)
        try Task.checkCancellation()
        progress(1)
    }
}

/// Settings and Develop-facing install manager for all optional AI mask models.
@MainActor
@Observable
final class AIMaskModelManager {
    static let shared = AIMaskModelManager()

    typealias Installer = @Sendable (
        AIMaskModelKind,
        @escaping @Sendable (Double) -> Void
    ) async throws -> Void

    enum State: Equatable {
        case notInstalled
        case downloading(Double)
        case installed
        case failed(String)
    }

    struct DownloadOverlayBanner: Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            case downloading(
                kinds: [AIMaskModelKind],
                fraction: Double,
                isPreparingModel: Bool
            )
            case ready(kinds: [AIMaskModelKind])
            case failed(kinds: [AIMaskModelKind], message: String)
        }

        let kind: Kind

        var title: String {
            switch kind {
            case .downloading(let kinds, _, _):
                if kinds.count == 1, let single = kinds.first {
                    return String(localized: "Downloading \(single.title) Model…")
                }
                return String(localized: "Downloading Masking Models…")
            case .ready(let kinds):
                if kinds.count == 1, let single = kinds.first {
                    return String(localized: "\(single.title) Model Ready")
                }
                return String(localized: "Masking Models Ready")
            case .failed(let kinds, _):
                if kinds.count == 1, let single = kinds.first {
                    return String(localized: "\(single.title) Model Download Failed")
                }
                return String(localized: "Masking Model Download Failed")
            }
        }

        var subtitle: String {
            switch kind {
            case .downloading(let kinds, _, let isPreparing):
                if isPreparing {
                    return kinds.count == 1
                        ? String(localized: "Preparing model for Neural Engine…")
                        : String(localized: "Preparing models for Neural Engine…")
                }
                if kinds.count == 1, let single = kinds.first {
                    return "\(single.modelTitle) · \(single.downloadSizeText)"
                }
                return kinds.map(\.modelTitle).joined(separator: ", ")
            case .ready(let kinds):
                if kinds.count == 1, let single = kinds.first {
                    return String(localized: "\(single.modelTitle) is ready. Masking tools can now be used.")
                }
                return String(localized: "Downloaded models are ready. Masking tools can now be used.")
            case .failed(_, let message):
                return message
            }
        }
    }

    private(set) var states: [AIMaskModelKind: State]
    private(set) var downloadOverlayBanner: DownloadOverlayBanner?
    @ObservationIgnored private var tasks: [AIMaskModelKind: Task<Void, Never>] = [:]
    @ObservationIgnored private var trackedOverlayKinds: [AIMaskModelKind] = []
    @ObservationIgnored private var completedOverlayKinds: [AIMaskModelKind] = []
    @ObservationIgnored private var failedOverlayKinds: [AIMaskModelKind] = []
    @ObservationIgnored private var lastOverlayFailureMessage: String?
    @ObservationIgnored private var overlayAutoDismissTask: Task<Void, Never>?
    @ObservationIgnored private let installer: Installer
    @ObservationIgnored private let readyDismissDelay: Duration

    init(
        initialStates: [AIMaskModelKind: State]? = nil,
        installer: @escaping Installer = { kind, progress in
            try await AIMaskModelStore.install(kind, progress: progress)
        },
        readyDismissDelay: Duration = .seconds(5)
    ) {
        self.installer = installer
        self.readyDismissDelay = readyDismissDelay
        if let initialStates {
            states = initialStates
        } else {
            var initial: [AIMaskModelKind: State] = [:]
            for kind in AIMaskModelKind.allCases {
                initial[kind] = AIMaskModelStore.isInstalled(kind) ? .installed : .notInstalled
            }
            states = initial
        }
    }

    func state(for kind: AIMaskModelKind) -> State {
        states[kind] ?? .notInstalled
    }

    func isInstalled(_ kind: AIMaskModelKind) -> Bool {
        state(for: kind) == .installed
    }

    var missingKinds: [AIMaskModelKind] {
        AIMaskModelKind.allCases.filter { !isInstalled($0) }
    }

    var allInstalled: Bool {
        AIMaskModelKind.allCases.allSatisfy { isInstalled($0) }
    }

    var anyInstalled: Bool {
        AIMaskModelKind.allCases.contains { isInstalled($0) }
    }

    var anyDownloading: Bool {
        states.values.contains {
            if case .downloading = $0 { return true }
            return false
        }
    }

    var missingDownloadSizeText: String {
        let missingBytes = missingKinds
            .reduce(Int64(0)) { $0 + $1.totalByteCount }
        return ByteCountFormatter.string(fromByteCount: missingBytes, countStyle: .decimal)
    }

    func download(_ kind: AIMaskModelKind) {
        guard tasks[kind] == nil else { return }
        overlayAutoDismissTask?.cancel()
        overlayAutoDismissTask = nil
        if tasks.isEmpty {
            trackedOverlayKinds = []
            completedOverlayKinds = []
            failedOverlayKinds = []
            lastOverlayFailureMessage = nil
        }
        if !trackedOverlayKinds.contains(kind) {
            trackedOverlayKinds.append(kind)
        }
        failedOverlayKinds.removeAll { $0 == kind }
        states[kind] = .downloading(0)
        refreshDownloadOverlay()

        let installer = self.installer
        tasks[kind] = Task { [weak self] in
            do {
                try await installer(kind) { fraction in
                    Task { @MainActor in
                        guard let self, case .downloading = self.states[kind] else { return }
                        self.states[kind] = .downloading(fraction)
                        self.refreshDownloadOverlay()
                    }
                }
                guard let self else { return }
                self.states[kind] = .installed
                if !self.completedOverlayKinds.contains(kind) {
                    self.completedOverlayKinds.append(kind)
                }
            } catch is CancellationError {
                guard let self else { return }
                self.states[kind] = AIMaskModelStore.isInstalled(kind) ? .installed : .notInstalled
                self.trackedOverlayKinds.removeAll { $0 == kind }
            } catch {
                guard let self else { return }
                let message = error.localizedDescription
                self.states[kind] = .failed(message)
                if !self.failedOverlayKinds.contains(kind) {
                    self.failedOverlayKinds.append(kind)
                }
                self.lastOverlayFailureMessage = message
            }
            guard let self else { return }
            self.tasks[kind] = nil
            self.refreshDownloadOverlay()
        }
    }

    func downloadAll() {
        for kind in AIMaskModelKind.allCases where !isInstalled(kind) && tasks[kind] == nil {
            download(kind)
        }
    }

    func cancel(_ kind: AIMaskModelKind) {
        tasks[kind]?.cancel()
    }

    func cancelAll() {
        for task in tasks.values {
            task.cancel()
        }
    }

    func cancelOverlayDownloads(_ kinds: [AIMaskModelKind]) {
        overlayAutoDismissTask?.cancel()
        overlayAutoDismissTask = nil
        let cancellingAllActiveTasks = tasks.keys.allSatisfy { kinds.contains($0) }
        for kind in kinds {
            tasks[kind]?.cancel()
            trackedOverlayKinds.removeAll { $0 == kind }
        }
        if cancellingAllActiveTasks {
            trackedOverlayKinds = []
            completedOverlayKinds = []
            failedOverlayKinds = []
            lastOverlayFailureMessage = nil
            downloadOverlayBanner = nil
        } else {
            refreshDownloadOverlay()
        }
    }

    func retryOverlayDownloads(_ kinds: [AIMaskModelKind]) {
        let targets = kinds.isEmpty ? failedOverlayKinds : kinds
        for kind in targets {
            download(kind)
        }
    }

    func dismissDownloadOverlay() {
        overlayAutoDismissTask?.cancel()
        overlayAutoDismissTask = nil
        if tasks.isEmpty {
            trackedOverlayKinds = []
            completedOverlayKinds = []
            failedOverlayKinds = []
            lastOverlayFailureMessage = nil
        }
        downloadOverlayBanner = nil
    }

    func remove(_ kind: AIMaskModelKind) {
        guard tasks[kind] == nil else { return }
        do {
            try AIMaskModelStore.remove(kind)
            states[kind] = .notInstalled
        } catch {
            states[kind] = .failed(error.localizedDescription)
        }
    }

    func removeAll() {
        for kind in AIMaskModelKind.allCases where tasks[kind] == nil && isInstalled(kind) {
            remove(kind)
        }
    }

    private func refreshDownloadOverlay() {
        let activeKinds = trackedOverlayKinds.filter {
            if case .downloading = state(for: $0) { return true }
            return false
        }

        if !activeKinds.isEmpty {
            overlayAutoDismissTask?.cancel()
            overlayAutoDismissTask = nil

            let batchKinds = trackedOverlayKinds.isEmpty ? activeKinds : trackedOverlayKinds
            let totalBytes = Double(batchKinds.reduce(Int64(0)) { $0 + $1.totalByteCount })
            let completedBytes = batchKinds.reduce(0.0) { partial, kind in
                let weight = Double(kind.totalByteCount)
                switch state(for: kind) {
                case .installed:
                    return partial + weight
                case .downloading(let fraction):
                    return partial + min(max(fraction, 0), 1) * weight
                case .notInstalled, .failed:
                    return partial
                }
            }
            let aggregateFraction = totalBytes > 0 ? min(max(completedBytes / totalBytes, 0), 1) : 0
            let isPreparing = activeKinds.allSatisfy { kind in
                guard case .downloading(let fraction) = state(for: kind) else { return false }
                return fraction >= kind.downloadPhaseWeight
            }

            downloadOverlayBanner = DownloadOverlayBanner(
                kind: .downloading(
                    kinds: batchKinds,
                    fraction: aggregateFraction,
                    isPreparingModel: isPreparing
                )
            )
            return
        }

        if !failedOverlayKinds.isEmpty {
            overlayAutoDismissTask?.cancel()
            overlayAutoDismissTask = nil
            downloadOverlayBanner = DownloadOverlayBanner(
                kind: .failed(
                    kinds: failedOverlayKinds,
                    message: lastOverlayFailureMessage ?? String(localized: "The model could not be downloaded.")
                )
            )
            return
        }

        if !completedOverlayKinds.isEmpty {
            let readyBanner = DownloadOverlayBanner(kind: .ready(kinds: completedOverlayKinds))
            downloadOverlayBanner = readyBanner
            scheduleReadyOverlayAutoDismiss(matching: readyBanner)
            return
        }

        downloadOverlayBanner = nil
    }

    private func scheduleReadyOverlayAutoDismiss(matching banner: DownloadOverlayBanner) {
        overlayAutoDismissTask?.cancel()
        let delay = readyDismissDelay
        overlayAutoDismissTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            if self.downloadOverlayBanner == banner {
                self.downloadOverlayBanner = nil
                self.trackedOverlayKinds = []
                self.completedOverlayKinds = []
            }
        }
    }
}
