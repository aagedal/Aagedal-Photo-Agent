import CoreGraphics
import CoreImage
import Foundation
import os

nonisolated struct AdvancedExportPreviewCleanupFileAccess: Sendable {
    let removeItem: @Sendable (URL) throws -> Void

    static let system = AdvancedExportPreviewCleanupFileAccess(
        removeItem: { try FileManager.default.removeItem(at: $0) }
    )
}

nonisolated enum AdvancedExportPreviewCleanupResult: Equatable, Sendable {
    case cancelledBeforeRemoval(URL)
    case removed(URL, cancellationRequestedAfterCommit: Bool)
    case failed(URL)
}

/// Serializes best-effort removal of full-resolution Advanced Export preview artifacts.
///
/// Preview storage is retained by SwiftUI state, so its final release commonly occurs on
/// MainActor. The synchronous Foundation removal can recursively delete a large artifact folder
/// and must therefore never run from `deinit`. Cancellation is sampled before the non-preemptible
/// removal and after its durable commit so explicit callers can reconcile the actual disk state.
actor AdvancedExportPreviewCleanupService {
    /// Keep synchronous volume access on a retained Dispatch worker while preserving the
    /// caller's task locals, cancellation, and serialized durable-operation boundaries.
    nonisolated let filesystemQueue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        filesystemQueue.asUnownedSerialExecutor()
    }

    static let shared = AdvancedExportPreviewCleanupService()

    private let access: AdvancedExportPreviewCleanupFileAccess
    private let signposter = OSSignposter(
        subsystem: "com.aagedal.photo-agent",
        category: "AdvancedExportPreviewCleanup"
    )

    init(
        access: AdvancedExportPreviewCleanupFileAccess = .system,
        filesystemQueue: DispatchSerialQueue = DispatchSerialQueue(
            label: "com.aagedal.photo-agent.advanced-export-preview-cleanup", qos: .utility
        )
    ) {
        self.filesystemQueue = filesystemQueue
        self.access = access
    }

    func removePreviewFolder(at folderURL: URL) -> AdvancedExportPreviewCleanupResult {
        let interval = signposter.beginInterval(
            "RemovePreviewFolder",
            id: signposter.makeSignpostID()
        )
        guard !Task.isCancelled else {
            signposter.endInterval(
                "RemovePreviewFolder",
                interval,
                "result=cancelled stage=before-removal"
            )
            return .cancelledBeforeRemoval(folderURL)
        }

        do {
            try access.removeItem(folderURL)
            let cancellationRequestedAfterCommit = Task.isCancelled
            signposter.endInterval(
                "RemovePreviewFolder",
                interval,
                "result=removed cancelledAfterCommit=\(cancellationRequestedAfterCommit)"
            )
            return .removed(
                folderURL,
                cancellationRequestedAfterCommit: cancellationRequestedAfterCommit
            )
        } catch {
            signposter.endInterval("RemovePreviewFolder", interval, "result=failed")
            return .failed(folderURL)
        }
    }

    /// `deinit` cannot await actor cleanup. This nonisolated handoff is intentionally
    /// non-cancellable: once a preview loses its final owner, its private artifacts are no longer
    /// useful and should be reclaimed even if the UI task that released them was cancelled.
    nonisolated func removeEventually(_ folderURL: URL) {
        Task {
            _ = await self.removePreviewFolder(at: folderURL)
        }
    }
}

nonisolated final class AdvancedExportPreviewStorage: @unchecked Sendable {
    let folderURL: URL
    let outputURL: URL
    private let cleanupService: AdvancedExportPreviewCleanupService

    init(
        folderURL: URL,
        outputURL: URL,
        cleanupService: AdvancedExportPreviewCleanupService = .shared
    ) {
        self.folderURL = folderURL
        self.outputURL = outputURL
        self.cleanupService = cleanupService
    }

    deinit {
        cleanupService.removeEventually(folderURL)
    }
}

nonisolated struct AdvancedExportPreview: @unchecked Sendable {
    let referenceImage: CGImage
    let exportImage: CGImage
    let encodedFileSize: Int64
    let pixelWidth: Int
    let pixelHeight: Int
    let configuration: AdvancedExportConfiguration
    let storage: AdvancedExportPreviewStorage
}

nonisolated struct AdvancedExportLoupe: @unchecked Sendable {
    let referenceImage: CGImage
    let exportImage: CGImage
    let configuration: AdvancedExportConfiguration
}

nonisolated struct AdvancedExportLoupeRenderRequest: @unchecked Sendable {
    let item: AdvancedExportItem
    let configuration: AdvancedExportConfiguration
    let outputURL: URL
    let normalizedPoint: CGPoint
    let pixelSize: Int
    let cachedReferenceImage: CGImage?
    let cachedDevelopedOutput: CIImage?
}

nonisolated struct AdvancedExportLoupeRenderer: Sendable {
    let render: @Sendable (AdvancedExportLoupeRenderRequest) throws -> AdvancedExportLoupe

    static let system = AdvancedExportLoupeRenderer { request in
        let referenceImage: CGImage
        if let cached = request.cachedReferenceImage {
            referenceImage = cached
        } else if let developed = request.cachedDevelopedOutput {
            referenceImage = try EditedImageRenderer.makeLoupeCrop(
                from: developed,
                isHDR: request.item.isHDR,
                configuration: request.configuration,
                normalizedPoint: request.normalizedPoint,
                pixelSize: request.pixelSize
            )
        } else {
            referenceImage = try EditedImageRenderer.makeAdvancedReferenceLoupe(
                from: request.item.sourceURL,
                cameraRaw: request.item.cameraRaw,
                isHDR: request.item.isHDR,
                configuration: request.configuration,
                normalizedPoint: request.normalizedPoint,
                pixelSize: request.pixelSize
            )
        }
        try Task.checkCancellation()

        let options: [CIImageOption: Any] = request.item.isHDR
            ? [.expandToHDR: true, .toneMapHDRtoSDR: false, .applyOrientationProperty: true]
            : [.applyOrientationProperty: true]
        let encoded: CIImage
        if FullScreenImageCache.isJPEGXL(request.outputURL),
           let jxl = FullScreenImageCache.loadJPEGXLCIImageWithOrientation(
               from: request.outputURL,
               maxPixelSize: nil
           ) {
            encoded = jxl.image
        } else if let loaded = CIImage(contentsOf: request.outputURL, options: options) {
            encoded = loaded
        } else {
            throw EditedImageRenderer.RenderError.unreadableImage
        }
        let exportImage = try EditedImageRenderer.makeLoupeCrop(
            from: encoded,
            isHDR: request.item.isHDR,
            configuration: request.configuration,
            normalizedPoint: request.normalizedPoint,
            pixelSize: request.pixelSize
        )
        return AdvancedExportLoupe(
            referenceImage: referenceImage,
            exportImage: exportImage,
            configuration: request.configuration
        )
    }
}

/// Creates real, full-resolution export artifacts in a private temporary folder,
/// then decodes display-sized versions for side-by-side inspection.
actor AdvancedExportPreviewService {
    /// Keep synchronous volume access on a retained Dispatch worker while preserving the
    /// caller's task locals, cancellation, and serialized durable-operation boundaries.
    nonisolated let filesystemQueue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        filesystemQueue.asUnownedSerialExecutor()
    }

    private struct ReferenceCacheKey: Hashable {
        let sourceURL: URL
        let signature: String
    }

    private struct ReferenceLoupeCacheKey: Hashable {
        let reference: ReferenceCacheKey
        /// Quantized to 1/1000th of image dimensions so minor pointer jitter hits cache
        /// instead of creating an unbounded entry per sub-pixel drag position.
        let quantizedX: Int
        let quantizedY: Int
        let pixelSize: Int

        init(reference: ReferenceCacheKey, normalizedPoint: CGPoint, pixelSize: Int) {
            self.reference = reference
            self.quantizedX = Int((normalizedPoint.x * 1_000).rounded())
            self.quantizedY = Int((normalizedPoint.y * 1_000).rounded())
            self.pixelSize = pixelSize
        }
    }

    private struct DevelopedOutputKey: Equatable {
        let sourceURL: URL
        let cameraRaw: CameraRawSettings?
        let isHDR: Bool
        let maximumPixelSize: Int?
    }

    private struct DevelopedOutputEntry {
        let key: DevelopedOutputKey
        let image: CIImage
    }

    private struct RenderWaiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private static let maxReferenceImages = 8
    private static let maxReferenceLoupeImages = 16
    private static let maxDevelopedOutputs = 2

    init(
        filesystemQueue: DispatchSerialQueue = DispatchSerialQueue(
            label: "com.aagedal.photo-agent.advanced-export-preview", qos: .utility
        ),
        loupeRenderer: AdvancedExportLoupeRenderer = .system,
        memoryCoordinator: ImageMemoryCoordinator = .shared
    ) {
        self.filesystemQueue = filesystemQueue
        self.loupeRenderer = loupeRenderer
        self.memoryCoordinator = memoryCoordinator
    }

    private let loupeRenderer: AdvancedExportLoupeRenderer
    private let memoryCoordinator: ImageMemoryCoordinator
    private var pressureRegistration: ImageMemoryCoordinator.Registration?
    private let maxDisplayPixelSize: CGFloat = 1_600
    private var isRendering = false
    private var renderWaiters: [RenderWaiter] = []
    private var referenceImages: [ReferenceCacheKey: CGImage] = [:]
    private var referenceImageOrder: [ReferenceCacheKey] = []
    private var referenceLoupeImages: [ReferenceLoupeCacheKey: CGImage] = [:]
    private var referenceLoupeOrder: [ReferenceLoupeCacheKey] = []
    private var developedOutputs: [DevelopedOutputEntry] = []

    private func ensurePressureRegistration() {
        guard pressureRegistration == nil else { return }
        pressureRegistration = memoryCoordinator.registerPressureEviction(level: .warning) { [weak self] in
            Task { await self?.evictCachedReferences() }
        }
    }

    func evictCachedReferences() {
        referenceImages.removeAll()
        referenceImageOrder.removeAll()
        referenceLoupeImages.removeAll()
        referenceLoupeOrder.removeAll()
        developedOutputs.removeAll()
    }

    private func cachedDevelopedOutput(for key: DevelopedOutputKey) -> CIImage? {
        guard let idx = developedOutputs.firstIndex(where: { $0.key == key }) else { return nil }
        let entry = developedOutputs.remove(at: idx)
        developedOutputs.append(entry)
        return entry.image
    }

    private func storeDevelopedOutput(_ image: CIImage, for key: DevelopedOutputKey) {
        ensurePressureRegistration()
        developedOutputs.removeAll { $0.key == key }
        developedOutputs.append(DevelopedOutputEntry(key: key, image: image))
        while developedOutputs.count > Self.maxDevelopedOutputs {
            developedOutputs.removeFirst()
        }
    }

    private func storeReferenceImage(_ image: CGImage, for key: ReferenceCacheKey) {
        ensurePressureRegistration()
        referenceImages[key] = image
        referenceImageOrder.removeAll { $0 == key }
        referenceImageOrder.append(key)
        while referenceImageOrder.count > Self.maxReferenceImages {
            let evicted = referenceImageOrder.removeFirst()
            referenceImages.removeValue(forKey: evicted)
        }
    }

    private func storeReferenceLoupeImage(_ image: CGImage, for key: ReferenceLoupeCacheKey) {
        ensurePressureRegistration()
        referenceLoupeImages[key] = image
        referenceLoupeOrder.removeAll { $0 == key }
        referenceLoupeOrder.append(key)
        while referenceLoupeOrder.count > Self.maxReferenceLoupeImages {
            let evicted = referenceLoupeOrder.removeFirst()
            referenceLoupeImages.removeValue(forKey: evicted)
        }
    }

    func makePreview(
        item: AdvancedExportItem,
        configuration: AdvancedExportConfiguration
    ) async throws -> AdvancedExportPreview {
        try await acquireRenderSlot()
        defer { releaseRenderSlot() }
        try Task.checkCancellation()

        let previewFolder = FileManager.default.temporaryDirectory
            .appendingPathComponent("apa-advanced-export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: previewFolder,
            withIntermediateDirectories: true
        )
        let referenceKey = ReferenceCacheKey(
            sourceURL: item.sourceURL,
            signature: configuration.referenceSignature(isHDR: item.isHDR)
        )
        let developedKey = DevelopedOutputKey(
            sourceURL: item.sourceURL,
            cameraRaw: item.cameraRaw,
            isHDR: item.isHDR,
            maximumPixelSize: configuration.resolutionLimit.maximumPixelSize
        )

        let artifact: AdvancedExportRenderedArtifact
        do {
            let developedOutput: CIImage
            if let cached = cachedDevelopedOutput(for: developedKey) {
                developedOutput = cached
            } else {
                developedOutput = try await EditedImageRenderer.developAdvancedOutput(
                    from: item.sourceURL,
                    cameraRaw: item.cameraRaw,
                    isHDR: item.isHDR,
                    maximumPixelSize: configuration.resolutionLimit.maximumPixelSize
                )
                storeDevelopedOutput(developedOutput, for: developedKey)
            }
            artifact = try await EditedImageRenderer.renderAdvancedPreview(
                from: item.sourceURL,
                cameraRaw: item.cameraRaw,
                isHDR: item.isHDR,
                configuration: configuration,
                outputFolder: previewFolder,
                maxReferencePixelSize: maxDisplayPixelSize,
                cachedReferenceImage: referenceImages[referenceKey],
                predevelopedOutput: developedOutput
            )
        } catch {
            try? FileManager.default.removeItem(at: previewFolder)
            throw error
        }
        storeReferenceImage(artifact.referenceImage, for: referenceKey)
        let storage = AdvancedExportPreviewStorage(
            folderURL: previewFolder,
            outputURL: artifact.outputURL
        )
        try Task.checkCancellation()

        let values = try artifact.outputURL.resourceValues(forKeys: [.fileSizeKey])
        let fileSize = Int64(values.fileSize ?? 0)
        let exportImage = try await decodePreview(
            at: artifact.outputURL,
            isHDR: item.isHDR,
            configuration: configuration,
            workingFolder: previewFolder
        )

        return AdvancedExportPreview(
            referenceImage: artifact.referenceImage,
            exportImage: exportImage,
            encodedFileSize: fileSize,
            pixelWidth: artifact.pixelWidth,
            pixelHeight: artifact.pixelHeight,
            configuration: configuration,
            storage: storage
        )
    }

    func makeLoupe(
        item: AdvancedExportItem,
        configuration: AdvancedExportConfiguration,
        preview: AdvancedExportPreview,
        normalizedPoint: CGPoint,
        pixelSize: Int
    ) async throws -> AdvancedExportLoupe {
        try await acquireRenderSlot()
        defer { releaseRenderSlot() }
        try Task.checkCancellation()

        let outputURL = preview.storage.outputURL
        let referenceKey = ReferenceCacheKey(
            sourceURL: item.sourceURL,
            signature: configuration.referenceSignature(isHDR: item.isHDR)
        )
        let loupeKey = ReferenceLoupeCacheKey(
            reference: referenceKey,
            normalizedPoint: normalizedPoint,
            pixelSize: pixelSize
        )
        let cachedReferenceImage = referenceLoupeImages[loupeKey]
        let developedKey = DevelopedOutputKey(
            sourceURL: item.sourceURL,
            cameraRaw: item.cameraRaw,
            isHDR: item.isHDR,
            maximumPixelSize: configuration.resolutionLimit.maximumPixelSize
        )
        let cachedDeveloped = cachedDevelopedOutput(for: developedKey)
        let result = try loupeRenderer.render(AdvancedExportLoupeRenderRequest(
            item: item,
            configuration: configuration,
            outputURL: outputURL,
            normalizedPoint: normalizedPoint,
            pixelSize: pixelSize,
            cachedReferenceImage: cachedReferenceImage,
            cachedDevelopedOutput: cachedDeveloped
        ))
        // A synchronous render cannot be interrupted, but superseded work must neither
        // populate the reference cache nor escape to the preview owner after it finishes.
        try Task.checkCancellation()
        storeReferenceLoupeImage(result.referenceImage, for: loupeKey)
        return result
    }

    /// Full-resolution RAW processing and image encoding are deliberately serialized.
    /// Lazy rows may overlap while scrolling, and running several of these jobs at once
    /// can multiply Metal textures and temporary 16-bit intermediates.
    private func acquireRenderSlot() async throws {
        try Task.checkCancellation()
        if !isRendering {
            isRendering = true
            return
        }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                self.enqueueRenderWaiter(id: waiterID, continuation: continuation)
            }
        } onCancel: {
            Task { await self.cancelRenderWaiter(id: waiterID) }
        }
    }

    private func enqueueRenderWaiter(id: UUID, continuation: CheckedContinuation<Void, Error>) {
        if Task.isCancelled {
            continuation.resume(throwing: CancellationError())
        } else if !isRendering {
            isRendering = true
            continuation.resume()
        } else {
            renderWaiters.append(RenderWaiter(id: id, continuation: continuation))
        }
    }

    private func cancelRenderWaiter(id: UUID) {
        guard let index = renderWaiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = renderWaiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func releaseRenderSlot() {
        if renderWaiters.isEmpty {
            isRendering = false
        } else {
            renderWaiters.removeFirst().continuation.resume()
        }
    }

    private func decodePreview(
        at url: URL,
        isHDR: Bool,
        configuration: AdvancedExportConfiguration,
        workingFolder: URL
    ) async throws -> CGImage {
        if isHDR,
           let image = FullScreenImageCache.loadHDRPreview(
               from: url,
               maxPixelSize: maxDisplayPixelSize
           ),
           let cgImage = CameraRawApproximation.ciContext.createCGImage(
               image,
               from: image.extent,
               format: .RGBAh,
               colorSpace: configuration.hdrGamut.hdrLinearColorSpace
           ) {
            return cgImage
        }

        if let image = FullScreenImageCache.loadDownsampled(
            from: url,
            maxPixelSize: maxDisplayPixelSize
        ) {
            return image
        }

        try Task.checkCancellation()
        let fallbackURL = workingFolder
            .appendingPathComponent("decoded-\(UUID().uuidString)")
            .appendingPathExtension("png")
        try await FFmpegService.decodePreview(
            input: url.path,
            output: fallbackURL.path,
            maxPixelSize: Int(maxDisplayPixelSize)
        )
        try Task.checkCancellation()

        guard let image = FullScreenImageCache.loadDownsampled(
            from: fallbackURL,
            maxPixelSize: maxDisplayPixelSize
        ) else {
            throw EditedImageRenderer.RenderError.unreadableImage
        }
        return image
    }
}
