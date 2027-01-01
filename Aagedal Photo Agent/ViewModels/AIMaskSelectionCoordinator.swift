import CoreImage
import Foundation
import Observation

/// Whether a refinement click includes or excludes the region under it.
enum AIMaskPointMode: Sendable {
    case add, subtract
}

/// Owns the transient lifecycle of AI mask generation (both one-click Subject/Sky/Background
/// masks and interactive Object/Person click & drag-box selections) for one source image.
/// The editor remains responsible for applying a generated raster to its layer model; this owner
/// guarantees that cancellation, image changes, and late generator results cannot mutate it.
@MainActor
@Observable
final class AIMaskSelectionCoordinator {
    typealias Generator = @Sendable (
        CIImage,
        [AIMaskPromptPoint],
        AIMaskPromptBox?,
        Int,
        AIMaskTarget,
        AIMaskSelectionSize
    ) async throws -> GeneratedAIMask
    typealias LegacyGenerator = @Sendable (
        CIImage,
        [AIMaskPromptPoint],
        Int,
        AIMaskTarget,
        AIMaskSelectionSize
    ) async throws -> GeneratedAIMask
    /// A live drag preview for the points/box, or nil when the active engine/target has none.
    typealias Previewer = @Sendable (
        CIImage,
        [AIMaskPromptPoint],
        AIMaskPromptBox?,
        AIMaskTarget,
        AIMaskSelectionSize
    ) async throws -> AIMaskPreview?
    typealias LegacyPreviewer = @Sendable (
        CIImage,
        [AIMaskPromptPoint],
        AIMaskTarget,
        AIMaskSelectionSize
    ) async throws -> AIMaskPreview?
    /// Analyses a photo ahead of the first click when the engine benefits from it.
    typealias Prewarmer = @Sendable (CIImage, AIMaskTarget) async -> Void

    var isSelecting = false
    var isGenerating = false
    var replacingMaskID: UUID?
    /// The AI mask that Add/Subtract clicks extend. Unlike a new selection or Select Again,
    /// refinement stays active after each click until the user finishes or changes layers.
    var refiningMaskID: UUID?
    var pointMode: AIMaskPointMode = .add
    var isRefining: Bool { refiningMaskID != nil }
    var target: AIMaskTarget = .object
    /// Which SAM proposal new and regenerated mattes use.
    var selectionSize: AIMaskSelectionSize = .automatic
    var errorMessage: String?
    /// Set alongside `errorMessage` when generation failed because an optional model isn't installed,
    /// allowing the editor UI to offer an inline download action.
    var missingModelKind: AIMaskModelKind?
    /// The mask the current drag would produce. It stays up while the release generates the real
    /// matte, so the overlay does not flicker off before the layer appears.
    var preview: AIMaskPreview?
    /// Live drag rectangle in pane coordinates while the user drags a box prompt.
    var dragBoxPaneRect: CGRect?

    @ObservationIgnored private var activeImageURL: URL?
    @ObservationIgnored private var requestID = UUID()
    @ObservationIgnored private var generationTask: Task<Void, Never>?
    @ObservationIgnored private let generator: Generator
    @ObservationIgnored private let previewer: Previewer
    @ObservationIgnored private let prewarmer: Prewarmer
    @ObservationIgnored private var previewID = UUID()
    @ObservationIgnored private var previewTask: Task<Void, Never>?
    @ObservationIgnored private var pendingPreview: (
        source: CIImage,
        points: [AIMaskPromptPoint],
        box: AIMaskPromptBox?
    )?
    @ObservationIgnored private var prewarmTask: Task<Void, Never>?

    init(
        generatorWithBox: @escaping Generator = { image, points, box, orientation, target, size in
            let engine = AIMaskEngine.effective(for: target, hasPromptBox: box != nil)
            return try await Task.detached(priority: .userInitiated) {
                try AIMaskGenerator.generate(
                    from: image,
                    points: points,
                    box: box,
                    sourceOrientation: orientation,
                    target: target,
                    engine: engine,
                    size: size
                )
            }.value
        },
        previewerWithBox: @escaping Previewer = { image, points, box, target, size in
            guard AIMaskEngine.effective(for: target, hasPromptBox: box != nil) == .sam21,
                  !target.isOneClick, target != .face else { return nil }
            return try await Task.detached(priority: .userInitiated) {
                try AIMaskGenerator.previewWithSAM(
                    from: image,
                    points: points,
                    box: box,
                    target: target,
                    size: size
                )
            }.value
        },
        prewarmer: @escaping Prewarmer = { image, target in
            guard AIMaskEngine.effective(for: target) == .sam21 else { return }
            await Task.detached(priority: .userInitiated) {
                AIMaskGenerator.prewarmSAM(for: image, target: target)
            }.value
        }
    ) {
        self.generator = generatorWithBox
        self.previewer = previewerWithBox
        self.prewarmer = prewarmer
    }

    /// Convenience initializer preserving the point-only closure signatures used by existing tests.
    convenience init(
        generator: @escaping LegacyGenerator,
        previewer: @escaping LegacyPreviewer = { _, _, _, _ in nil },
        prewarmer: @escaping Prewarmer = { _, _ in }
    ) {
        self.init(
            generatorWithBox: { image, points, _, orientation, target, size in
                try await generator(image, points, orientation, target, size)
            },
            previewerWithBox: { image, points, _, target, size in
                try await previewer(image, points, target, size)
            },
            prewarmer: prewarmer
        )
    }

    /// Starts a new image-scoped lifecycle and cancels any request from the previous image.
    func beginImageSession(_ imageURL: URL?) {
        cancelGenerationAndInvalidateRequest()
        activeImageURL = imageURL
        isSelecting = false
        isGenerating = false
        replacingMaskID = nil
        refiningMaskID = nil
        clearError()
        clearPreview()
        prewarmTask?.cancel()
        prewarmTask = nil
    }

    @discardableResult
    func beginSelection(replacing maskID: UUID?, resetsTarget: Bool, target overrideTarget: AIMaskTarget? = nil) -> Bool {
        guard activeImageURL != nil, !isGenerating else { return false }
        if let overrideTarget {
            target = overrideTarget
            selectionSize = .automatic
        } else if resetsTarget {
            target = .object
            selectionSize = .automatic
        }
        replacingMaskID = maskID
        refiningMaskID = nil
        clearError()
        isSelecting = true
        return true
    }

    /// Enters Add/Subtract mode for an existing AI mask. Each click regenerates the mask from its
    /// recorded recipe plus the new point; the mode stays active between clicks.
    @discardableResult
    func beginRefinement(of maskID: UUID, mode: AIMaskPointMode) -> Bool {
        guard activeImageURL != nil, !isGenerating else { return false }
        replacingMaskID = nil
        refiningMaskID = maskID
        pointMode = mode
        clearError()
        isSelecting = true
        return true
    }

    func cancelSelection() {
        cancelGenerationAndInvalidateRequest()
        clearPreview()
        isSelecting = false
        isGenerating = false
        replacingMaskID = nil
        refiningMaskID = nil
    }

    /// Layer selection changes dismiss an idle pick overlay, but must not invalidate a generation
    /// that is completing and about to select its resulting layer.
    func cancelSelectionIfIdle() {
        guard !isGenerating else { return }
        clearPreview()
        isSelecting = false
        replacingMaskID = nil
        refiningMaskID = nil
    }

    func adoptTarget(_ target: AIMaskTarget) {
        self.target = target
    }

    func adoptSelectionSize(_ size: AIMaskSelectionSize) {
        selectionSize = size
    }

    /// Starts analysing `source` for the current target in the background. Passing a short
    /// `delay` avoids loading SAM 2.1 Large on the Neural Engine before the user picks a
    /// one-click Subject/Sky/Background mask instead.
    func prewarm(_ source: CIImage, imageURL: URL, delay: Duration = .zero) {
        guard activeImageURL == imageURL else { return }
        let target = target
        let prewarmer = prewarmer
        prewarmTask?.cancel()
        prewarmTask = Task {
            if delay > .zero {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
            }
            await prewarmer(source, target)
        }
    }

    /// Shows what the selection would be for `points` and/or `box` while the pointer is down.
    func updatePreview(
        from source: CIImage,
        points: [AIMaskPromptPoint],
        box: AIMaskPromptBox? = nil,
        imageURL: URL
    ) {
        guard isSelecting, !isGenerating, activeImageURL == imageURL,
              box != nil || points.first?.isPositive == true else { return }
        pendingPreview = (source, points, box)
        if previewTask == nil { runPendingPreview(imageURL: imageURL) }
    }

    func clearPreview() {
        stopPreviewWork()
        preview = nil
        dragBoxPaneRect = nil
    }

    private func stopPreviewWork() {
        previewID = UUID()
        previewTask?.cancel()
        previewTask = nil
        pendingPreview = nil
    }

    private func runPendingPreview(imageURL: URL) {
        guard let request = pendingPreview else {
            previewTask = nil
            return
        }
        pendingPreview = nil
        let id = previewID
        let target = target
        let size = selectionSize
        let previewer = previewer
        previewTask = Task { [weak self] in
            let result = try? await previewer(request.source, request.points, request.box, target, size)
            guard let self, previewID == id, activeImageURL == imageURL else { return }
            preview = result
            runPendingPreview(imageURL: imageURL)
        }
    }

    /// Immediately generates a one-click photographic mask (`subject`, `sky`, `background`)
    /// without entering interactive canvas pick mode.
    @discardableResult
    func generateOneClick(
        target oneClickTarget: AIMaskTarget,
        replacing maskID: UUID?,
        from source: CIImage,
        sourceOrientation: Int,
        imageURL: URL,
        onGenerated: @escaping @MainActor (GeneratedAIMask, UUID?) -> Void
    ) -> Bool {
        guard oneClickTarget.isOneClick, !isGenerating, activeImageURL == imageURL else { return false }
        let previousTarget = target
        let previousSelectionSize = selectionSize
        prewarmTask?.cancel()
        prewarmTask = nil
        clearPreview()
        isSelecting = false
        refiningMaskID = nil
        replacingMaskID = maskID
        target = oneClickTarget
        selectionSize = .automatic
        clearError()
        return startGeneration(
            from: source,
            points: [],
            box: nil,
            sourceOrientation: sourceOrientation,
            imageURL: imageURL,
            replacementID: maskID,
            endsSelection: true,
            restoreOnFailure: (previousTarget, previousSelectionSize),
            onGenerated: onGenerated
        )
    }

    @discardableResult
    func generate(
        from source: CIImage,
        sourcePoint: CGPoint,
        sourceOrientation: Int,
        imageURL: URL,
        onGenerated: @escaping @MainActor (GeneratedAIMask, UUID?) -> Void
    ) -> Bool {
        generate(
            from: source,
            points: [AIMaskPromptPoint(x: sourcePoint.x, y: sourcePoint.y, isPositive: true)],
            box: nil,
            sourceOrientation: sourceOrientation,
            imageURL: imageURL,
            onGenerated: onGenerated
        )
    }

    /// Generates from an ordered point list and/or user-drawn prompt box.
    @discardableResult
    func generate(
        from source: CIImage,
        points: [AIMaskPromptPoint],
        box: AIMaskPromptBox? = nil,
        sourceOrientation: Int,
        imageURL: URL,
        onGenerated: @escaping @MainActor (GeneratedAIMask, UUID?) -> Void
    ) -> Bool {
        guard isSelecting, !isGenerating, activeImageURL == imageURL else { return false }
        return startGeneration(
            from: source,
            points: points,
            box: box,
            sourceOrientation: sourceOrientation,
            imageURL: imageURL,
            replacementID: refiningMaskID ?? replacingMaskID,
            endsSelection: refiningMaskID == nil,
            onGenerated: onGenerated
        )
    }

    /// Rebuilds an existing mask from its recorded points and/or box, e.g. after a Size change.
    @discardableResult
    func regenerate(
        replacing maskID: UUID,
        from source: CIImage,
        points: [AIMaskPromptPoint],
        box: AIMaskPromptBox? = nil,
        sourceOrientation: Int,
        imageURL: URL,
        onGenerated: @escaping @MainActor (GeneratedAIMask, UUID?) -> Void
    ) -> Bool {
        guard !isGenerating, activeImageURL == imageURL,
              !isSelecting || refiningMaskID == maskID else { return false }
        return startGeneration(
            from: source,
            points: points,
            box: box,
            sourceOrientation: sourceOrientation,
            imageURL: imageURL,
            replacementID: maskID,
            endsSelection: false,
            onGenerated: onGenerated
        )
    }

    private func startGeneration(
        from source: CIImage,
        points: [AIMaskPromptPoint],
        box: AIMaskPromptBox?,
        sourceOrientation: Int,
        imageURL: URL,
        replacementID: UUID?,
        endsSelection: Bool,
        restoreOnFailure: (AIMaskTarget, AIMaskSelectionSize)? = nil,
        onGenerated: @escaping @MainActor (GeneratedAIMask, UUID?) -> Void
    ) -> Bool {
        stopPreviewWork()
        dragBoxPaneRect = nil
        let requestedTarget = target
        let requestedSize = selectionSize
        let newRequestID = UUID()
        requestID = newRequestID
        isGenerating = true
        generationTask?.cancel()
        generationTask = Task { [weak self] in
            guard let self else { return }
            do {
                let generated = try await generator(
                    source,
                    points,
                    box,
                    sourceOrientation,
                    requestedTarget,
                    requestedSize
                )
                guard !Task.isCancelled,
                      requestID == newRequestID,
                      activeImageURL == imageURL else { return }

                isGenerating = false
                clearError()
                preview = nil
                if endsSelection {
                    isSelecting = false
                    replacingMaskID = nil
                }
                generationTask = nil
                onGenerated(generated, replacementID)
            } catch is CancellationError {
                guard requestID == newRequestID, activeImageURL == imageURL else { return }
                isGenerating = false
                preview = nil
                if let (previousTarget, previousSelectionSize) = restoreOnFailure {
                    target = previousTarget
                    selectionSize = previousSelectionSize
                    replacingMaskID = nil
                }
                generationTask = nil
            } catch {
                guard !Task.isCancelled,
                      requestID == newRequestID,
                      activeImageURL == imageURL else { return }
                isGenerating = false
                preview = nil
                if let (previousTarget, previousSelectionSize) = restoreOnFailure {
                    target = previousTarget
                    selectionSize = previousSelectionSize
                    replacingMaskID = nil
                }
                errorMessage = error.localizedDescription
                missingModelKind = (error as? AIMaskGeneratorError)?.missingModelKind
                generationTask = nil
            }
        }
        return true
    }

    func clearError() {
        errorMessage = nil
        missingModelKind = nil
    }

    func endImageSession() {
        beginImageSession(nil)
        // Each segmenter holds its lock for the whole (uncancellable) CoreML/Vision model load
        // and encode. Taking those locks here on the main actor froze the UI on leaving Develop
        // mid-prewarm until the work finished, so evict from a background task instead.
        Task.detached(priority: .utility) {
            SAM2Segmenter.shared.evictEncodingIfImageDeallocated()
            BiRefNetSegmenter.shared.evictCacheIfImageDeallocated()
            SkySegmenter.shared.evictCacheIfImageDeallocated()
            AIMaskGuidedFilter.evictCacheIfImageDeallocated()
            VisionInstanceIndexCache.shared.evictIfImageDeallocated()
        }
    }

    private func cancelGenerationAndInvalidateRequest() {
        requestID = UUID()
        generationTask?.cancel()
        generationTask = nil
    }
}
