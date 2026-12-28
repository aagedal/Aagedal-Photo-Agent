import Foundation
import Observation

/// Download and admission state shared by Settings and Caption. No network work starts implicitly.
@MainActor @Observable
final class ManagedWhisperSetupModel {
    enum DownloadPhase {
        case downloading, preparing, cancelling
    }
    nonisolated struct Operations: Sendable {
        var installed: @Sendable (WhisperDownloadableModel) async throws -> URL?
        var download: @Sendable (WhisperDownloadableModel, @escaping WhisperModelDownloadService.Progress) async throws -> URL
        var remove: @Sendable (WhisperDownloadableModel) async throws -> Void
        var admit: @Sendable (URL, WhisperDownloadableModel) async throws -> FFmpegWhisperArtifactAdmissionService.Receipt
        var localModelIDs: @Sendable () async throws -> Set<String> = { [] }
        var sharedModelSources: @Sendable () async -> [String: String] = { [:] }
        var sharedModel: @Sendable (WhisperDownloadableModel) async throws -> DiscoveredWhisperModel? = { _ in nil }
    }

    static let shared = ManagedWhisperSetupModel()
    static let modelPreferenceKey = "voiceMemo.whisper.downloadableModel"
    private(set) var selectedModelID: String
    var selectedModel: WhisperDownloadableModel {
        models.first { $0.id == selectedModelID } ?? models[0]
    }
    private(set) var isInstalled = false
    /// Non-nil when the currently selected model is reused read-only from another app's cache.
    private(set) var selectedSharedModelSource: String?
    // Failed size/hash verification proves regular local weights exist, but grants
    // only recovery controls. It must never enable Retry Setup or a provider.
    // Never offer to delete a model owned by another application.
    var canRemoveModel: Bool { (isInstalled && selectedSharedModelSource == nil) || hasCorruptModel }
    var needsModelReplacement: Bool { hasCorruptModel }
    private(set) var localModelIDs = Set<String>()
    private(set) var sharedModelSources: [String: String] = [:]
    private(set) var catalogErrorMessage: String?
    var availableLocallyModelIDs: Set<String> { localModelIDs.union(sharedModelSources.keys) }
    var downloadedModels: [WhisperDownloadableModel] { models.filter { availableLocallyModelIDs.contains($0.id) } }
    var downloadableModels: [WhisperDownloadableModel] { models.filter { !availableLocallyModelIDs.contains($0.id) } }
    func sharedSource(for modelID: String) -> String? {
        localModelIDs.contains(modelID) ? nil : sharedModelSources[modelID]
    }
    private(set) var isReady = false
    private(set) var isRefreshing = false
    private(set) var isDownloading = false
    private(set) var downloadPhase: DownloadPhase?
    private(set) var progress = 0.0
    private(set) var errorMessage: String?
    @ObservationIgnored private let models: [WhisperDownloadableModel]
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let operations: Operations
    @ObservationIgnored private let admission: FFmpegWhisperArtifactAdmissionService
    @ObservationIgnored private var receipt: FFmpegWhisperArtifactAdmissionService.Receipt?
    @ObservationIgnored private var downloadTask: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var isRemoving = false
    private var hasCorruptModel = false
    @ObservationIgnored private var catalogGeneration = UUID()

    init(defaults: UserDefaults? = nil, downloads: WhisperModelDownloadService? = nil,
         admission: FFmpegWhisperArtifactAdmissionService = FFmpegWhisperArtifactAdmissionService(),
         operations: Operations? = nil,
         signedDistribution: WhisperSignedSettingsDistribution? = nil) {
        let defaults = defaults ?? FFmpegWhisperSetupModel.sessionDefaults
        self.defaults = defaults
        models = signedDistribution?.models ?? WhisperDownloadableModel.catalog
        let uiTestDir = Self.uiTestModelDirectory()
        let allowSharedDiscovery = (downloads == nil && uiTestDir == nil)
        let resolvedDownloads = downloads ?? WhisperModelDownloadService(directory: uiTestDir)
        let catalogModels = models
        self.operations = operations ?? signedDistribution?.operations(admission: admission) ?? Operations(
            installed: { try await resolvedDownloads.installedURL(for: $0) },
            download: { try await resolvedDownloads.download($0, progress: $1) },
            remove: { try await resolvedDownloads.remove($0) },
            admit: { try await admission.admitBundled(modelURL: $0, model: $1) },
            localModelIDs: { try await resolvedDownloads.localModelIDs() },
            sharedModelSources: {
                guard allowSharedDiscovery else { return [:] }
                return await Task.detached(priority: .utility) {
                    WhisperModelDiscovery.discoverCandidateSources(models: catalogModels)
                }.value
            },
            sharedModel: { model in
                guard allowSharedDiscovery else { return nil }
                return try await Task.detached(priority: .utility) {
                    try WhisperModelDiscovery.existingModel(for: model)
                }.value
            })
        self.admission = admission
        let saved = defaults.string(forKey: Self.modelPreferenceKey)
        selectedModelID = models.first { $0.id == saved }?.id
            ?? models.first { $0.id == "base" }?.id ?? models[0].id
    }

    /// UI tests must never discover or overwrite the user's downloaded weights.
    static func uiTestModelDirectory(arguments: [String] = ProcessInfo.processInfo.arguments) -> URL? {
        guard arguments.contains("--ui-testing") else { return nil }
        if let index = arguments.firstIndex(of: "--ui-test-whisper-model-root"),
           arguments.indices.contains(index + 1), arguments[index + 1].hasPrefix("/") {
            return URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
        }
        // Missing or malformed test arguments must never fall back to the user's cache.
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("WhisperUITests-\(UUID().uuidString)", isDirectory: true)
    }

    func selectModel(_ id: String) {
        guard id != selectedModelID, models.contains(where: { $0.id == id }) else { return }
        invalidate()
        selectedModelID = id
        defaults.set(id, forKey: Self.modelPreferenceKey)
    }

    func refresh() async {
        let request = generation
        let shouldShowRefreshing = !isReady && !isDownloading && !isRefreshing && !isRemoving
        if shouldShowRefreshing {
            isRefreshing = true
        }
        await refreshCatalog()
        // A retained provider may be using this receipt. Its authorizer revalidates
        // exact bytes at execution; reopening Settings must not revoke it.
        guard request == generation, !Task.isCancelled,
              !isReady, !isDownloading, !isRemoving,
              (shouldShowRefreshing || !isRefreshing) else {
            if shouldShowRefreshing, request == generation { isRefreshing = false }
            return
        }
        let selected = selectedModel
        isRefreshing = true
        errorMessage = nil
        // Inspection can be cancelled while hashing large weights. Keep the last
        // known recovery state until inspection establishes a new local state.
        var inspected = false
        defer { if request == generation { isRefreshing = false } }
        do {
            var resolvedURL = try await operations.installed(selected)
            var sharedSource: String?
            if resolvedURL == nil {
                if let shared = try await operations.sharedModel(selected) {
                    resolvedURL = shared.url
                    sharedSource = shared.source
                }
            }
            guard request == generation, !Task.isCancelled else { return }
            inspected = true
            isInstalled = resolvedURL != nil
            selectedSharedModelSource = sharedSource
            hasCorruptModel = false
            guard let url = resolvedURL else { revokeReceipt(); return }
            let admitted = try await operations.admit(url, selected)
            guard request == generation, !Task.isCancelled else {
                await admission.revoke(admitted)
                return
            }
            revokeReceipt()
            receipt = admitted
            isReady = true
        } catch {
            guard request == generation, !Task.isCancelled else { return }
            revokeReceipt()
            guard !(error is CancellationError) else { return }
            if !inspected {
                isInstalled = false
                selectedSharedModelSource = nil
            }
            hasCorruptModel = Self.isCorruptModelError(error)
            errorMessage = error.localizedDescription
        }
    }

    func refreshCatalog() async {
        let request = UUID(); catalogGeneration = request
        let validIDs = Set(models.map(\.id))
        let discoveredShared = await operations.sharedModelSources()
        do {
            let found = try await operations.localModelIDs()
            guard request == catalogGeneration, !Task.isCancelled else { return }
            localModelIDs = found.intersection(validIDs)
            sharedModelSources = discoveredShared.filter { validIDs.contains($0.key) }
            catalogErrorMessage = nil
        } catch {
            guard request == catalogGeneration, !Task.isCancelled else { return }
            localModelIDs = []
            sharedModelSources = discoveredShared.filter { validIDs.contains($0.key) }
            catalogErrorMessage = error.localizedDescription
        }
    }

    func downloadSelectedModel() {
        guard !isDownloading, !isRemoving else { return }
        let wasInstalled = isInstalled
        let wasCorrupt = hasCorruptModel
        invalidate()
        // Transfer failure/cancellation preserves the old installed file. Keep
        // its recovery controls while revoking all execution authority.
        isInstalled = wasInstalled
        hasCorruptModel = wasCorrupt
        let request = generation
        let selected = selectedModel
        isDownloading = true
        downloadPhase = .downloading
        downloadTask = Task { [weak self, operations, admission] in
            defer {
                if let self, self.generation == request {
                    self.isDownloading = false
                    self.downloadPhase = nil
                    self.downloadTask = nil
                }
            }
            do {
                let url: URL
                let reusedSharedSource: String?
                if let shared = try await operations.sharedModel(selected) {
                    if wasCorrupt {
                        // Clean up the corrupt local file so future launches don't hit it before
                        // falling back to the verified shared copy.
                        try? await operations.remove(selected)
                    }
                    url = shared.url
                    reusedSharedSource = shared.source
                } else {
                    url = try await operations.download(selected) { [weak self] fraction in
                        Task { @MainActor in
                            guard let self, self.generation == request, self.isDownloading,
                                  self.downloadTask?.isCancelled == false else { return }
                            guard self.downloadPhase == .downloading, fraction.isFinite else { return }
                            self.progress = max(self.progress, min(max(fraction, 0), 1))
                        }
                    }
                    reusedSharedSource = nil
                }
                guard let self, self.generation == request else { return }
                // A successful transfer has already verified and published the file.
                // Cancellation can race that publication; retain local recovery
                // controls before refusing further artifact admission.
                self.isInstalled = true
                self.selectedSharedModelSource = reusedSharedSource
                self.hasCorruptModel = false
                self.catalogGeneration = UUID()
                if let reusedSharedSource {
                    self.sharedModelSources[selected.id] = reusedSharedSource
                    if wasCorrupt {
                        self.localModelIDs.remove(selected.id)
                    }
                } else {
                    self.localModelIDs.insert(selected.id)
                }
                try Task.checkCancellation()
                self.downloadPhase = .preparing
                let admitted = try await operations.admit(url, selected)
                guard self.generation == request, !Task.isCancelled else {
                    await admission.revoke(admitted)
                    return
                }
                self.receipt = admitted
                self.isReady = true
                self.progress = 1
            } catch {
                guard let self, self.generation == request else { return }
                if !Task.isCancelled, !(error is CancellationError) { self.errorMessage = error.localizedDescription }
            }
        }
    }

    func cancelDownload() {
        guard isDownloading, downloadTask != nil else { return }
        downloadPhase = .cancelling
        downloadTask?.cancel()
    }

    func removeSelectedModel() async {
        guard !isDownloading, !isRefreshing, !isRemoving else { return }
        let selected = selectedModel
        let wasInstalled = isInstalled
        let wasCorrupt = hasCorruptModel
        invalidate()
        let request = generation
        isRemoving = true
        isRefreshing = true
        defer {
            isRemoving = false
            if request == generation { isRefreshing = false }
        }
        do {
            try await operations.remove(selected)
            catalogGeneration = UUID()
            localModelIDs.remove(selected.id)
            if request == generation, let shared = try? await operations.sharedModel(selected) {
                let admitted = try await operations.admit(shared.url, selected)
                guard request == generation, !Task.isCancelled else {
                    await admission.revoke(admitted)
                    return
                }
                isInstalled = true
                selectedSharedModelSource = shared.source
                sharedModelSources[selected.id] = shared.source
                hasCorruptModel = false
                receipt = admitted
                isReady = true
            }
        }
        catch {
            guard request == generation else { return }
            errorMessage = error.localizedDescription
            // Failure does not prove absence. Keep removal/retry available, but never
            // restore the revoked receipt. Reconcile a partially completed removal.
            isInstalled = wasInstalled
            hasCorruptModel = wasCorrupt
            do {
                let installed = try await operations.installed(selected)
                guard request == generation else { return }
                isInstalled = installed != nil
                hasCorruptModel = false
            } catch {
                guard request == generation else { return }
                if Self.isCorruptModelError(error) { hasCorruptModel = true; isInstalled = false }
                // Preserve the removal error and last known presence when inspection fails.
            }
        }
    }

    func provider(language: String, useGPU: Bool, translate: Bool, useVAD: Bool = true,
                  run: @escaping FFmpegWhisperTranscriptionProvider.Run = { try await FFmpegWhisperJobRunner().run($0) }) -> FFmpegWhisperTranscriptionProvider? {
        guard isReady, let receipt else { return nil }
        return FFmpegWhisperTranscriptionProvider(
            configuration: receipt.configuration(language: language, useGPU: useGPU, translate: translate, useVAD: useVAD),
            authorizeArtifacts: admission.authorizer(for: receipt), run: run)
    }

    private func revokeReceipt() {
        isReady = false
        if let receipt {
            self.receipt = nil
            Task { [admission] in await admission.revoke(receipt) }
        }
    }

    private static func isCorruptModelError(_ error: Error) -> Bool {
        if let error = error as? WhisperModelDistributionStateStore.StoreError { return error == .invalidModelBytes }
        guard let error = error as? WhisperModelDownloadService.DownloadError else { return false }
        return error == .sizeMismatch || error == .checksumMismatch
    }

    private func invalidate() {
        generation = UUID()
        downloadTask?.cancel()
        downloadTask = nil
        revokeReceipt()
        isRefreshing = false
        isDownloading = false
        downloadPhase = nil
        isInstalled = false
        selectedSharedModelSource = nil
        hasCorruptModel = false
        progress = 0
        errorMessage = nil
    }
}
