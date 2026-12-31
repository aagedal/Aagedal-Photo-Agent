import Foundation
import MLX
import MLXLLM
import MLXVLM
import MLXLMCommon
import Observation
import CoreImage
import ImageIO

/// A single model owner shared by interactive requests and a future sequential batch worker.
/// Busy admission spans every await, so actor reentrancy cannot overlap GPU inference/loading.
actor DescriptionAssistantService {
    static let shared = DescriptionAssistantService()
    private var container: ModelContainer?
    private var loadedDirectory: URL?
    private var busy = false
    private let idleUnloadDelay: TimeInterval
    private let memoryCoordinator: ImageMemoryCoordinator
    private var idleUnloadTask: Task<Void, Never>?
    private var pressureRegistration: ImageMemoryCoordinator.Registration?
    private let appleGenerator: @Sendable (String, DescriptionAssistantLanguage) async throws -> String
    private let appleImageGenerator: @Sendable (String, DescriptionAssistantLanguage, CGImage) async throws -> String
    private let appleAutoDraftAnalyzer: @Sendable (String, String, CGImage) async throws -> String
    private let textGenerator: (@Sendable (String, URL) async throws -> String)?
    private let vlmFactory = VLMModelFactory(
        typeRegistry: ModelTypeRegistry(creators: ["gemma3": { sourceData in
            let data = try BorealisModelConfiguration.adapted(sourceData)
            return MLXVLM.Gemma3(try JSONDecoder().decode(MLXVLM.Gemma3Configuration.self, from: data))
        }]), processorRegistry: VLMProcessorTypeRegistry.shared, modelRegistry: VLMRegistry.shared)
    private let llmFactory = LLMModelFactory(
        typeRegistry: ModelTypeRegistry(creators: [
            "gemma3": { sourceData in
                let data = try BorealisModelConfiguration.adapted(sourceData)
                return Gemma3TextModel(try JSONDecoder().decode(MLXLLM.Gemma3TextConfiguration.self, from: data))
            },
            "gemma3_text": { sourceData in
                let data = try BorealisModelConfiguration.adapted(sourceData)
                return Gemma3TextModel(try JSONDecoder().decode(MLXLLM.Gemma3TextConfiguration.self, from: data))
            }
        ]), modelRegistry: LLMRegistry.shared)

    init(appleGenerator: @escaping @Sendable (String, DescriptionAssistantLanguage) async throws -> String = {
        try await AppleFoundationDescriptionBackend.generate(prompt: $0, language: $1)
    }, appleImageGenerator: @escaping @Sendable (String, DescriptionAssistantLanguage, CGImage) async throws -> String = {
        try await AppleFoundationDescriptionBackend.generate(prompt: $0, language: $1, image: $2)
    }, appleAutoDraftAnalyzer: @escaping @Sendable (String, String, CGImage) async throws -> String = {
        try await AppleFoundationDescriptionBackend.analyzeImage(prompt: $0, instructions: $1, image: $2)
    }, textGenerator: (@Sendable (String, URL) async throws -> String)? = nil,
       idleUnloadDelay: TimeInterval = 180,
       memoryCoordinator: ImageMemoryCoordinator = .shared) {
        self.appleGenerator = appleGenerator
        self.appleImageGenerator = appleImageGenerator
        self.appleAutoDraftAnalyzer = appleAutoDraftAnalyzer
        self.textGenerator = textGenerator
        self.idleUnloadDelay = idleUnloadDelay
        self.memoryCoordinator = memoryCoordinator
    }

    private func ensurePressureEvictionRegistered() {
        guard pressureRegistration == nil else { return }
        pressureRegistration = memoryCoordinator.registerPressureEviction(level: .critical) { [weak self] in
            guard let self else { return }
            Task { await self.unloadIfIdle() }
        }
    }

    private func releaseContainer() {
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        let hadContainer = container != nil
        container = nil
        loadedDirectory = nil
        if hadContainer {
            MLX.Memory.clearCache()
        }
    }

    private func scheduleIdleUnloadIfLoaded() {
        idleUnloadTask?.cancel()
        guard container != nil, idleUnloadDelay > 0 else {
            idleUnloadTask = nil
            return
        }
        let delay = idleUnloadDelay
        idleUnloadTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            await self.unloadIfIdle()
        }
    }

    func unloadIfIdle() {
        guard !busy else { return }
        releaseContainer()
    }

    func install(model: DescriptionAssistantDownloadModel = .recommended, progress: @Sendable @escaping (Double) -> Void) async throws -> URL {
        guard !busy else { throw DescriptionAssistantError.busy }
        busy = true
        defer { busy = false }
        // Runtime ships with the app. Only the pinned Q4 GGUF is downloaded.
        return try await LlamaCPPDescriptionBackend.install(model: model, progress: progress)
    }

    func unload() throws {
        guard !busy else { throw DescriptionAssistantError.busy }
        releaseContainer()
    }

    func generate(_ request: DescriptionAssistantRequest, modelDirectory: URL) async throws -> DescriptionAssistantProposal {
        try await generate(request, backend: .localModel(modelDirectory))
    }

    func generate(_ request: DescriptionAssistantRequest, backend: DescriptionAssistantBackend) async throws -> DescriptionAssistantProposal {
        let prompt = try request.prompt()
        if request.action == .writeFromImage, case .localModel(let directory) = backend,
           !Self.supportsImages(directory) {
            throw DescriptionAssistantError.visionModelRequired
        }
        guard !busy else { throw DescriptionAssistantError.busy }
        busy = true
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        defer {
            busy = false
            scheduleIdleUnloadIfLoaded()
        }
        try Task.checkCancellation()
        let text: String
        let modelName: String
        switch backend {
        case .localModel(let modelDirectory):
            modelName = modelDirectory.lastPathComponent
            if let textGenerator, request.action != .writeFromImage {
                text = try await textGenerator(prompt, modelDirectory)
            } else {
                text = try await generateText(prompt: prompt, modelDirectory: modelDirectory,
                    imageURL: request.action == .writeFromImage ? request.imageURL : nil)
            }
        case .appleFoundationModels:
            releaseContainer()
            modelName = "Apple Foundation Models (on-device)"
            if request.action == .writeFromImage {
                let image = try await DescriptionAssistantImageInput.loadAsync(request.imageURL)
                try Task.checkCancellation()
                text = try await appleImageGenerator(prompt, request.language, image)
            } else {
                text = try await appleGenerator(prompt, request.language)
            }
        }
        try Task.checkCancellation()
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { throw DescriptionAssistantError.emptyOutput }
        let reviewedText = request.personListing.map { cleaned + "\n\n" + $0 } ?? cleaned
        return DescriptionAssistantProposal(request: request, text: reviewedText,
                                            model: modelName)
    }

    /// Runs a compact vision prompt for Advanced Auto Draft under the same single-owner GPU
    /// admission guard used by Description Assistant so inference never overlaps.
    func analyzeImageForAutoDraft(
        cgImage: CGImage,
        prompt: String,
        instructions: String,
        backend: DescriptionAssistantBackend
    ) async throws -> String {
        if case .localModel(let directory) = backend, !Self.supportsImages(directory) {
            throw DescriptionAssistantError.visionModelRequired
        }
        guard !busy else { throw DescriptionAssistantError.busy }
        busy = true
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        defer {
            busy = false
            scheduleIdleUnloadIfLoaded()
        }
        try Task.checkCancellation()

        switch backend {
        case .appleFoundationModels:
            releaseContainer()
            return try await appleAutoDraftAnalyzer(prompt, instructions, cgImage)
        case .localModel(let modelDirectory):
            let accessing = modelDirectory.startAccessingSecurityScopedResource()
            defer { if accessing { modelDirectory.stopAccessingSecurityScopedResource() } }
            if loadedDirectory != modelDirectory || container == nil {
                releaseContainer()
                ensurePressureEvictionRegistered()
                let config = ModelConfiguration(directory: modelDirectory, extraEOSTokens: ["<end_of_turn>"])
                container = try await vlmFactory.loadContainer(configuration: config)
                loadedDirectory = modelDirectory
            }
            guard let container else { throw DescriptionAssistantError.modelNotInstalled }
            try Task.checkCancellation()
            let fullPrompt = "\(instructions)\n\n\(prompt)"
            let ciImage = CIImage(cgImage: cgImage)
            return try await container.perform { context in
                let input = try await context.processor.prepare(
                    input: UserInput(prompt: fullPrompt, images: [.ciImage(ciImage)])
                )
                guard input.text.tokens.size <= 3_072 else { throw DescriptionAssistantError.inputTooLong }
                let iterator = try TokenIterator(
                    input: input,
                    model: context.model,
                    parameters: GenerateParameters(maxTokens: 192, temperature: 0.0)
                )
                let (stream, generationTask) = MLXLMCommon.generateTask(
                    promptTokenCount: input.text.tokens.size,
                    modelConfiguration: context.configuration,
                    tokenizer: context.tokenizer,
                    iterator: iterator
                )
                let output = await withTaskCancellationHandler {
                    var text = ""
                    for await generation in stream {
                        if case .chunk(let chunk) = generation { text += chunk }
                    }
                    await generationTask.value
                    return text
                } onCancel: {
                    generationTask.cancel()
                }
                try Task.checkCancellation()
                return output.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
    }

    nonisolated static func supportsImages(_ directory: URL) -> Bool {
        guard !DescriptionModelDiscovery.isGGUF(directory) else { return false }
        let accessing = directory.startAccessingSecurityScopedResource()
        defer { if accessing { directory.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("config.json")),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return json["vision_config"] is [String: Any]
    }

    private func generateText(prompt: String, modelDirectory: URL, imageURL: URL? = nil) async throws -> String {
        let image: CGImage?
        if let imageURL {
            image = try await DescriptionAssistantImageInput.loadAsync(imageURL)
        } else {
            image = nil
        }
        try Task.checkCancellation()
        if DescriptionModelDiscovery.isGGUF(modelDirectory) {
            releaseContainer()
            return try await LlamaCPPDescriptionBackend.generate(prompt: prompt, model: modelDirectory)
        }
        let accessing = modelDirectory.startAccessingSecurityScopedResource()
        defer { if accessing { modelDirectory.stopAccessingSecurityScopedResource() } }
        if loadedDirectory != modelDirectory || container == nil {
            // Release the previous model and MLX GPU buffer cache before allocating a replacement.
            releaseContainer()
            ensurePressureEvictionRegistered()
            let config = ModelConfiguration(directory: modelDirectory, extraEOSTokens: ["<end_of_turn>"])
            let data = try Data(contentsOf: modelDirectory.appendingPathComponent("config.json"))
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            if json?["vision_config"] is [String: Any] {
                container = try await vlmFactory.loadContainer(configuration: config)
            } else {
                container = try await llmFactory.loadContainer(configuration: config)
            }
            loadedDirectory = modelDirectory
        }
        guard let container else { throw DescriptionAssistantError.modelNotInstalled }
        try Task.checkCancellation()
        // Return a String across actor boundaries, never MLX arrays or ModelContext.
        return try await container.perform { context in
            let input = try await context.processor.prepare(input: UserInput(prompt: prompt,
                images: image.map { [.ciImage(CIImage(cgImage: $0))] } ?? []))
            guard input.text.tokens.size <= 3_072 else { throw DescriptionAssistantError.inputTooLong }
            let iterator = try TokenIterator(input: input, model: context.model,
                parameters: GenerateParameters(maxTokens: 768, temperature: 0.1))
            let (stream, generationTask) = MLXLMCommon.generateTask(
                promptTokenCount: input.text.tokens.size,
                modelConfiguration: context.configuration,
                tokenizer: context.tokenizer,
                iterator: iterator)
            // Keep the model and admission guard until the producer has finished,
            // including GPU synchronization after cancellation of the stream consumer.
            let (output, tokenCount) = await withTaskCancellationHandler {
                var output = ""
                var tokenCount = 0
                for await generation in stream {
                    switch generation {
                    case .chunk(let text): output += text
                    case .info(let info): tokenCount = info.generationTokenCount
                    case .toolCall: break
                    }
                }
                await generationTask.value
                return (output, tokenCount)
            } onCancel: {
                generationTask.cancel()
            }
            try Task.checkCancellation()
            guard tokenCount < 768 else { throw DescriptionAssistantError.outputLimit }
            return output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}

/// Explicitly configured local directory: caption generation never starts a network download.
@MainActor @Observable
final class DescriptionAssistantModelSetup {
    static let shared = DescriptionAssistantModelSetup()
    private static let bookmarkKey = "descriptionAssistantModelBookmark"
    static let providerKey = "descriptionAssistantProvider"
    @ObservationIgnored private let defaults: UserDefaults
    var provider: DescriptionAssistantProvider {
        didSet { defaults.set(provider.rawValue, forKey: Self.providerKey) }
    }
    private(set) var appleAvailability = AppleFoundationDescriptionBackend.availability
    private(set) var appleSupportsImages = AppleFoundationDescriptionBackend.supportsImages
    private(set) var appleSupportedLanguages = Set(DescriptionAssistantLanguage.allCases.filter { AppleFoundationDescriptionBackend.supports($0) })
    var backend: DescriptionAssistantBackend? {
        switch provider {
        case .localModel: directory.map { .localModel($0) }
        case .appleFoundationModels: appleAvailability.isAvailable ? .appleFoundationModels : nil
        }
    }
    func generationIssue(for language: DescriptionAssistantLanguage, action: DescriptionAssistantAction = .grammar) -> String? {
        if action == .writeFromImage, provider == .localModel {
            guard let directory, DescriptionAssistantService.supportsImages(directory) else {
                return DescriptionAssistantError.visionModelRequired.localizedDescription
            }
        }
        switch provider {
        case .localModel: return directory == nil ? DescriptionAssistantError.modelNotInstalled.localizedDescription : nil
        case .appleFoundationModels:
            if !appleAvailability.isAvailable { return appleAvailability.message }
            if !appleSupportedLanguages.contains(language) {
                return DescriptionAssistantError.appleUnsupportedLanguage(language.displayName).localizedDescription
            }
            if action == .writeFromImage, !appleSupportsImages {
                return AppleFoundationDescriptionBackend.imageUnavailableMessage
            }
            return nil
        }
    }
    var directory: URL?
    var downloadedModels: Set<DescriptionAssistantDownloadModel> = []
    private(set) var discoveredModels: [DiscoveredDescriptionModel] = []
    private(set) var isDiscovering = false
    @ObservationIgnored private var discoveryTask: Task<Void, Never>?
    /// Selection contains only files already present, including app downloads and custom bookmarks.
    var availableModels: [DiscoveredDescriptionModel] {
        var models = discoveredModels.filter { FileManager.default.fileExists(atPath: $0.url.path) }
        var seen = Set(models.map { $0.url.resolvingSymlinksInPath().path })
        for model in DescriptionAssistantDownloadModel.allCases where downloadedModels.contains(model) {
            let url = model.installedFile
            guard FileManager.default.fileExists(atPath: url.path),
                  seen.insert(url.resolvingSymlinksInPath().path).inserted else { continue }
            models.append(.init(url: url, name: model.title, source: "Photo Agent", format: "GGUF"))
        }
        if let directory {
            let accessing = directory.startAccessingSecurityScopedResource()
            defer { if accessing { directory.stopAccessingSecurityScopedResource() } }
            guard FileManager.default.fileExists(atPath: directory.path) else {
                return models.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            }
            let resolved = directory.resolvingSymlinksInPath().path
            if let index = models.firstIndex(where: { $0.url.resolvingSymlinksInPath().path == resolved }) {
                // Keep the bookmark path as the picker value even when discovery found a symlink alias.
                let model = models[index]
                models[index] = .init(url: directory, name: model.name, source: model.source, format: model.format)
            } else {
                models.append(.init(url: directory, name: directory.lastPathComponent,
                                    source: String(localized: "Selected file"), format: DescriptionModelDiscovery.isGGUF(directory) ? "GGUF" : "MLX"))
            }
        }
        return models.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }
    var selectedModelName: String? {
        guard let directory else { return nil }
        return discoveredModels.first(where: {
            $0.url.resolvingSymlinksInPath() == directory.resolvingSymlinksInPath()
        })?.name ?? directory.lastPathComponent
    }
    var isInstalling = false
    var progress: Double = 0
    var message: String? {
        didSet { messageIsError = false }
    }
    /// True when `message` reports a failure, so views can style it as an error.
    private(set) var messageIsError = false
    @ObservationIgnored private var task: Task<Void, Never>?

    func reportError(_ text: String) {
        message = text
        messageIsError = true
    }

    init(defaults: UserDefaults? = nil) {
        let defaults = defaults ?? FFmpegWhisperSetupModel.sessionDefaults
        self.defaults = defaults
        provider = defaults.string(forKey: Self.providerKey).flatMap(DescriptionAssistantProvider.init(rawValue:)) ?? Self.defaultProvider
        refreshDownloadedModels()
        guard let data = defaults.data(forKey: Self.bookmarkKey) else { return }
        var stale = false
        do {
            directory = try URL(resolvingBookmarkData: data, options: .withSecurityScope,
                                bookmarkDataIsStale: &stale)
            if stale, let directory { try select(directory, activateProvider: false) }
        } catch { reportError(error.localizedDescription) }
    }

    /// Apple's model when this Mac and build can use it; otherwise the local model, so a fresh
    /// install doesn't default to a provider that can only report "unavailable".
    static var defaultProvider: DescriptionAssistantProvider {
        AppleFoundationDescriptionBackend.availability.isAvailable ? .appleFoundationModels : .localModel
    }

    func select(_ url: URL, activateProvider: Bool = true) throws {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        if DescriptionModelDiscovery.isGGUF(url) {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            guard try handle.read(upToCount: 4) == Data("GGUF".utf8) else {
                throw CocoaError(.fileReadCorruptFile, userInfo: [NSLocalizedDescriptionKey: String(localized: "Choose a valid instruction-tuned GGUF model file.")])
            }
        } else {
            guard FileManager.default.fileExists(atPath: url.appendingPathComponent("config.json").path),
                  FileManager.default.fileExists(atPath: url.appendingPathComponent("tokenizer_config.json").path),
                  try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
                    .contains(where: { $0.pathExtension == "safetensors" }) else {
                throw CocoaError(.fileReadCorruptFile, userInfo: [NSLocalizedDescriptionKey: String(localized: "Choose a GGUF model file or a converted MLX model folder.")])
            }
        }
        let bookmark = try url.bookmarkData(options: .withSecurityScope,
                                           includingResourceValuesForKeys: nil, relativeTo: nil)
        defaults.set(bookmark, forKey: Self.bookmarkKey)
        directory = url
        if activateProvider { provider = .localModel }
        message = String(localized: "Model selected. It will be loaded when you generate a description.")
    }

    func refreshDownloadedModels() {
        downloadedModels = Set(DescriptionAssistantDownloadModel.allCases.filter {
            FileManager.default.fileExists(atPath: $0.installedFile.path)
        })
    }

    func refreshDiscoveredModels() {
        guard !isDiscovering else { return }
        isDiscovering = true
        discoveryTask = Task {
            let models = await Task.detached(priority: .utility) {
                DescriptionModelDiscovery.discover()
            }.value
            discoveredModels = models
            isDiscovering = false
            discoveryTask = nil
        }
    }

    func refreshAppleAvailability() {
        appleAvailability = AppleFoundationDescriptionBackend.availability
        appleSupportsImages = AppleFoundationDescriptionBackend.supportsImages
        appleSupportedLanguages = Set(DescriptionAssistantLanguage.allCases.filter { AppleFoundationDescriptionBackend.supports($0) })
    }

    func install(_ model: DescriptionAssistantDownloadModel = .recommended) {
        guard !isInstalling else { return }
        isInstalling = true
        progress = 0
        message = String(localized: "Checking shared caches for an existing copy…")
        task = Task {
            defer { isInstalling = false; task = nil; refreshDownloadedModels(); refreshDiscoveredModels() }
            do {
                let lookup = Task.detached(priority: .utility) {
                    let artifact = model.artifact
                    return try DescriptionModelDiscovery.existingArtifact(byteCount: artifact.byteCount,
                        sha256: artifact.sha256, models: DescriptionModelDiscovery.discover())
                }
                let existing = try await withTaskCancellationHandler {
                    try await lookup.value
                } onCancel: { lookup.cancel() }
                try Task.checkCancellation()
                if existing != nil {
                    message = String(localized: "\(model.title) is already on this Mac. Select it in Description Assistant. No download needed.")
                    return
                }
                message = nil
                _ = try await DescriptionAssistantService.shared.install(model: model) { value in
                    Task { @MainActor in self.progress = value }
                }
                try Task.checkCancellation()
                message = String(localized: "\(model.title) is ready. Select it in Description Assistant.")
            } catch is CancellationError { message = String(localized: "Download cancelled. You can retry when ready.") }
            catch { reportError(error.localizedDescription) }
        }
    }

    func cancelInstall() { task?.cancel() }

    /// Deletes one of this app's own downloads: only the pinned file in `storageDirectory`.
    /// Copies in shared model caches and user-chosen files or folders are never touched.
    func removeDownloaded(_ model: DescriptionAssistantDownloadModel) async {
        guard !isInstalling else { return }
        let file = model.installedFile
        let wasSelected = directory?.resolvingSymlinksInPath().path == file.resolvingSymlinksInPath().path
        do {
            try await Task.detached(priority: .utility) {
                try FileManager.default.removeItem(at: file)
            }.value
            if wasSelected {
                directory = nil
                defaults.removeObject(forKey: Self.bookmarkKey)
                try? await DescriptionAssistantService.shared.unload()
            }
            message = String(localized: "\(model.title) was removed from this Mac.")
        } catch {
            reportError(String(localized: "Could not remove \(model.title): \(error.localizedDescription)"))
        }
        refreshDownloadedModels()
        refreshDiscoveredModels()
    }
}

/// Decode an upright, aspect-preserving thumbnail without loading full-resolution pixels.
nonisolated enum DescriptionAssistantImageInput {
    static let maximumPixels = 2_000_000

    static func thumbnailDimension(width: Int, height: Int) -> Int {
        guard width > 0, height > 0 else { return 1 }
        let scale = min(1, sqrt(Double(maximumPixels) / (Double(width) * Double(height))))
        let longSide = Double(max(width, height))
        let shortSide = Double(min(width, height))
        var dimension = max(1, min(maximumPixels, Int((longSide * scale).rounded(.down))))
        // ImageIO may round the short side up. Reserve room for that extra pixel.
        while Double(dimension) * ceil(shortSide * Double(dimension) / longSide) > Double(maximumPixels) {
            dimension -= 1
        }
        return dimension
    }

    /// The thumbnail bakes in the file's embedded tag; a rotation that lives only in the
    /// sidecar (RAW culling) is applied on top so the model sees the photo as the user does.
    /// When the photo carries an active Anonymizer redaction, those redactions are rendered
    /// before any pixels are returned (failing closed if redaction rendering fails).
    static func load(
        _ url: URL,
        sidecarOrientation: @Sendable (URL) -> Int? = ThumbnailSourceAccess.system.sidecarOrientation,
        savedDevelopAccess: ExportSavedRedactionAccess = .system
    ) throws -> CGImage {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: thumbnailDimension(width: width, height: height),
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary), image.width * image.height <= maximumPixels else {
            throw DescriptionAssistantError.imageUnavailable
        }
        let fileOrientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let orientation = FaceDisplayOrientation(
            fileOrientation: fileOrientation,
            displayOrientation: sidecarOrientation(url) ?? fileOrientation
        )
        guard let upright = orientation.orientImage(image) else {
            throw DescriptionAssistantError.imageUnavailable
        }

        let saved = savedDevelopAccess.load(url)
        if saved.embeddedReadFailed, saved.sidecar?.hasActiveRedaction == true {
            throw DescriptionAssistantError.imageUnavailable
        }
        if let settings = saved.persisted, settings.hasActiveRedaction {
            guard let redactedCI = MetalEditPipeline.renderOffscreen(
                source: CIImage(cgImage: upright),
                settings: settings,
                exifOrientation: orientation.displayOrientation
            ),
            let redactedCG = CameraRawApproximation.createDisplayCGImage(
                redactedCI,
                from: redactedCI.extent
            ) else {
                throw DescriptionAssistantError.imageUnavailable
            }
            return redactedCG
        }
        return upright
    }

    /// Async counterpart to `load(_:)` that suspends on `MetalEditPipeline.renderOffscreenAsync`
    /// instead of blocking a Swift cooperative thread when rendering Anonymizer redactions.
    static func loadAsync(
        _ url: URL,
        sidecarOrientation: @Sendable (URL) -> Int? = ThumbnailSourceAccess.system.sidecarOrientation,
        savedDevelopAccess: ExportSavedRedactionAccess = .system
    ) async throws -> CGImage {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: thumbnailDimension(width: width, height: height),
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary), image.width * image.height <= maximumPixels else {
            throw DescriptionAssistantError.imageUnavailable
        }
        let fileOrientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let orientation = FaceDisplayOrientation(
            fileOrientation: fileOrientation,
            displayOrientation: sidecarOrientation(url) ?? fileOrientation
        )
        guard let upright = orientation.orientImage(image) else {
            throw DescriptionAssistantError.imageUnavailable
        }

        let saved = savedDevelopAccess.load(url)
        if saved.embeddedReadFailed, saved.sidecar?.hasActiveRedaction == true {
            throw DescriptionAssistantError.imageUnavailable
        }
        if let settings = saved.persisted, settings.hasActiveRedaction {
            guard let redactedCI = await MetalEditPipeline.renderOffscreenAsync(
                source: CIImage(cgImage: upright),
                settings: settings,
                exifOrientation: orientation.displayOrientation
            ),
            let redactedCG = CameraRawApproximation.createDisplayCGImage(
                redactedCI,
                from: redactedCI.extent
            ) else {
                throw DescriptionAssistantError.imageUnavailable
            }
            return redactedCG
        }
        return upright
    }
}
