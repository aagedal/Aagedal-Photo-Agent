import AppKit
import CoreGraphics

@Observable
final class ScopeViewModel {

    nonisolated enum ScopeMode: String, CaseIterable, Sendable {
        case waveform
        case parade
        case vectorscope
        case chromaticity

        var fullDisplayName: String {
            switch self {
            case .waveform: String(localized: "Waveform")
            case .parade: String(localized: "RGB Parade")
            case .vectorscope: String(localized: "Vectorscope")
            case .chromaticity: String(localized: "Chromaticity")
            }
        }
    }

    var scopeMode: ScopeMode = .waveform {
        didSet {
            guard scopeMode != oldValue else { return }
            if persistsScopeMode {
                AppDefaults.store.set(scopeMode.rawValue, forKey: UserDefaultsKeys.lastScopeMode)
            }
            rerender()
        }
    }

    init(
        scopeMode: ScopeMode? = nil,
        outputPixelSize: CGSize = ScopeRenderRequest.defaultOutputSize,
        persistsScopeMode: Bool = true
    ) {
        self.persistsScopeMode = persistsScopeMode
        self.outputPixelSize = ScopeRenderRequest(
            mode: scopeMode ?? .waveform,
            outputSize: outputPixelSize
        ).outputSize

        if let scopeMode {
            self.scopeMode = scopeMode
        } else if let raw = AppDefaults.store.string(
            forKey: UserDefaultsKeys.lastScopeMode
        ), let mode = ScopeMode(rawValue: raw) {
            self.scopeMode = mode
        }
    }

    deinit {
        computeTask?.cancel()
        for task in multiScopeTasks.values {
            task.cancel()
        }
    }

    var waveformScale: WaveformScale = .percentage {
        didSet {
            guard waveformScale != oldValue else { return }
            rerender()
        }
    }

    var showClippedGamut: Bool = false {
        didSet {
            guard showClippedGamut != oldValue else { return }
            rerender()
        }
    }

    var targetGamut: TargetColorGamut = .sRGB {
        didSet {
            guard targetGamut != oldValue,
                  scopeMode == .chromaticity || activeMultiScopeModes.contains(.chromaticity) else { return }
            rerender()
        }
    }

    var displayGamut: TargetColorGamut = .sRGB {
        didSet {
            guard displayGamut != oldValue,
                  scopeMode == .chromaticity || activeMultiScopeModes.contains(.chromaticity) else { return }
            rerender()
        }
    }

    var scopeImage: NSImage?
    var isComputing = false
    private(set) var outputPixelSize: CGSize

    /// Distinguishes Develop's multi-scope sidebar (where all 4 cards may be collapsed)
    /// from the Browser's single-scope display so collapsing every Develop card does not
    /// trigger hidden single-scope CPU rendering.
    var isMultiScopeLayoutActive = false {
        didSet {
            guard isMultiScopeLayoutActive != oldValue else { return }
            if isMultiScopeLayoutActive {
                computeTask?.cancel()
                computeTask = nil
                isComputing = !multiScopeTasks.isEmpty
            } else {
                for task in multiScopeTasks.values {
                    task.cancel()
                }
                multiScopeTasks.removeAll()
                multiScopeImages.removeAll()
                if let image = lastCGImage {
                    render(image)
                } else {
                    isComputing = false
                }
            }
        }
    }

    /// Active modes rendered simultaneously when in Develop's multi-scope sidebar.
    /// Empty when all Develop cards are collapsed or when using the single-scope browser display.
    var activeMultiScopeModes: Set<ScopeMode> = [] {
        didSet {
            guard activeMultiScopeModes != oldValue else { return }
            let removed = oldValue.subtracting(activeMultiScopeModes)
            for mode in removed {
                multiScopeTasks[mode]?.cancel()
                multiScopeTasks[mode] = nil
                multiScopeImages[mode] = nil
            }
            if !activeMultiScopeModes.isEmpty {
                computeTask?.cancel()
                computeTask = nil
                if let image = lastCGImage {
                    let modesToRender = activeMultiScopeModes.filter {
                        multiScopeImages[$0] == nil && multiScopeTasks[$0] == nil
                    }
                    if !modesToRender.isEmpty {
                        renderMultiScopes(image, modes: modesToRender)
                    } else {
                        isComputing = !multiScopeTasks.isEmpty
                    }
                } else {
                    isComputing = false
                }
            } else if isMultiScopeLayoutActive {
                computeTask?.cancel()
                computeTask = nil
                isComputing = false
            } else if let image = lastCGImage {
                render(image)
            }
        }
    }
    var multiScopeImages: [ScopeMode: NSImage] = [:]

    var isDragMode = false

    // MARK: - Metal Scope

    private final class WeakCoordinatorBox {
        weak var coordinator: MetalScopeView.Coordinator?
        init(_ coordinator: MetalScopeView.Coordinator) {
            self.coordinator = coordinator
        }
    }

    /// Set by EditWorkspaceView when entering edit mode.
    @ObservationIgnored var metalScopePipeline: MetalScopePipeline?
    @ObservationIgnored var metalEditPipeline: MetalLivePreviewPipeline?
    @ObservationIgnored var metalScopeCoordinator: MetalScopeView.Coordinator?
    @ObservationIgnored private var registeredMetalCoordinators: [WeakCoordinatorBox] = []
    @ObservationIgnored private var metalCropLeft: Float = 0
    @ObservationIgnored private var metalCropTop: Float = 0
    @ObservationIgnored private var metalCropRight: Float = 1
    @ObservationIgnored private var metalCropBottom: Float = 1

    func registerMetalCoordinator(_ coordinator: MetalScopeView.Coordinator) {
        registeredMetalCoordinators.removeAll { $0.coordinator == nil }
        if !registeredMetalCoordinators.contains(where: { $0.coordinator === coordinator }) {
            registeredMetalCoordinators.append(WeakCoordinatorBox(coordinator))
        }
        coordinator.cropLeft = metalCropLeft
        coordinator.cropTop = metalCropTop
        coordinator.cropRight = metalCropRight
        coordinator.cropBottom = metalCropBottom
    }

    func unregisterMetalCoordinator(_ coordinator: MetalScopeView.Coordinator) {
        registeredMetalCoordinators.removeAll { $0.coordinator == nil || $0.coordinator === coordinator }
    }

    private func allMetalCoordinators() -> [MetalScopeView.Coordinator] {
        registeredMetalCoordinators.removeAll { $0.coordinator == nil }
        var result: [MetalScopeView.Coordinator] = []
        if let primary = metalScopeCoordinator {
            result.append(primary)
        }
        for box in registeredMetalCoordinators {
            if let coord = box.coordinator, !result.contains(where: { $0 === coord }) {
                result.append(coord)
            }
        }
        return result
    }

    func updateMetalScopeCrop(left: Float, top: Float, right: Float, bottom: Float) {
        metalCropLeft = left
        metalCropTop = top
        metalCropRight = right
        metalCropBottom = bottom
        for coordinator in allMetalCoordinators() {
            coordinator.cropLeft = left
            coordinator.cropTop = top
            coordinator.cropRight = right
            coordinator.cropBottom = bottom
        }
    }

    func requestMetalScopeRedraw() {
        for coordinator in allMetalCoordinators() {
            coordinator.requestRedraw()
        }
    }

    func stopMetalScopeContinuousRendering() {
        for coordinator in allMetalCoordinators() {
            coordinator.stopContinuousRendering()
        }
    }

    /// Keep the live Metal renderer as the scope presentation throughout edit mode.
    /// `MetalScopeView` pauses itself between adjustments and redraws only when needed,
    /// so the idle presentation matches the adjusting presentation without continuously
    /// consuming GPU time.
    var isMetalScopeActive: Bool {
        // The pipelines and their texture are not observable; reading the revision makes every
        // view that branches on this re-evaluate when the source texture appears or goes away.
        _ = metalSourceRevision
        return metalScopePipeline != nil && metalEditPipeline?.hasSourceTexture == true
    }

    /// Observable stand-in for the edit pipeline's source-texture state. Bumped by
    /// `refreshMetalSourceRevision()` whenever the pipeline's texture revision changes (upload,
    /// precache promotion, clear) or the Metal objects are replaced.
    private(set) var metalSourceRevision = 0
    @ObservationIgnored private var lastSeenPipelineSourceRevision: UInt64?
    @ObservationIgnored private var lastSeenHasScopePipeline = false

    /// Call after anything that may have published or cleared the edit pipeline's source
    /// texture, or replaced the Metal objects. Notifies observers only when that state changed.
    func refreshMetalSourceRevision() {
        let current = metalEditPipeline?.sourceTextureRevision
        let hasScopePipeline = metalScopePipeline != nil
        guard current != lastSeenPipelineSourceRevision
                || hasScopePipeline != lastSeenHasScopePipeline else { return }
        lastSeenPipelineSourceRevision = current
        lastSeenHasScopePipeline = hasScopePipeline
        metalSourceRevision &+= 1
    }

    func clearMetal() {
        metalScopePipeline = nil
        metalEditPipeline = nil
        metalScopeCoordinator = nil
        refreshMetalSourceRevision()
    }

    /// Detaches the active edit pipeline when leaving Develop while retaining the compiled
    /// `MetalScopePipeline` and coordinator so re-entering Develop doesn't reallocate 10
    /// Metal pipelines on the main thread.
    func detachMetalEditPipeline() {
        metalEditPipeline = nil
        refreshMetalSourceRevision()
    }

    // MARK: - CPU Scope

    @ObservationIgnored private var computeTask: Task<Void, Never>?
    @ObservationIgnored private var multiScopeTasks: [ScopeMode: Task<Void, Never>] = [:]
    @ObservationIgnored private let service = ScopeRenderWorker.shared
    @ObservationIgnored private var lastCGImage: CGImage?
    @ObservationIgnored private let persistsScopeMode: Bool

    /// Bumped whenever `lastCGImage` changes so detached scope windows in CPU fallback mode
    /// observe new source images without polling.
    private(set) var sourceImageRevision = 0

    var currentSourceImage: CGImage? {
        _ = sourceImageRevision
        return lastCGImage
    }

    func updateImage(_ cgImage: CGImage?) {
        // During active drag, Metal handles scope rendering
        if isDragMode, metalScopePipeline != nil { return }

        guard cgImage !== lastCGImage else { return }
        lastCGImage = cgImage
        sourceImageRevision &+= 1

        guard let cgImage else {
            computeTask?.cancel()
            for task in multiScopeTasks.values {
                task.cancel()
            }
            multiScopeTasks.removeAll()
            scopeImage = nil
            multiScopeImages.removeAll()
            isComputing = false
            return
        }

        if isMultiScopeLayoutActive {
            if !activeMultiScopeModes.isEmpty {
                renderMultiScopes(cgImage)
            } else {
                isComputing = false
            }
        } else if !activeMultiScopeModes.isEmpty {
            renderMultiScopes(cgImage)
        } else {
            render(cgImage)
        }
    }

    func setOutputPixelSize(_ proposedSize: CGSize) {
        let boundedSize = ScopeRenderRequest(
            mode: scopeMode,
            outputSize: proposedSize
        ).outputSize
        guard boundedSize != outputPixelSize else { return }
        outputPixelSize = boundedSize
        rerender()
    }

    // MARK: - Private

    private func rerender() {
        guard let image = lastCGImage else { return }
        if isMultiScopeLayoutActive {
            if !activeMultiScopeModes.isEmpty {
                renderMultiScopes(image)
            }
        } else if !activeMultiScopeModes.isEmpty {
            renderMultiScopes(image)
        } else {
            render(image)
        }
    }

    private func renderMultiScopes(_ cgImage: CGImage, modes requestedModes: Set<ScopeMode>? = nil) {
        let modes = requestedModes ?? activeMultiScopeModes
        guard !modes.isEmpty else {
            isComputing = !multiScopeTasks.isEmpty
            return
        }
        isComputing = true
        let scale = waveformScale
        let clipped = showClippedGamut
        let gamut = targetGamut
        let dispGamut = displayGamut
        let svc = service
        let outputSize = outputPixelSize

        for mode in modes {
            multiScopeTasks[mode]?.cancel()
            let request = ScopeRenderRequest(
                mode: mode,
                outputSize: outputSize,
                waveformScale: scale,
                showClippedGamut: clipped,
                targetGamut: gamut,
                displayGamut: dispGamut
            )
            multiScopeTasks[mode] = Task(priority: .utility) { [weak self] in
                let result = await svc.render(request, from: cgImage)
                guard !Task.isCancelled, let self else { return }
                self.multiScopeTasks[mode] = nil
                self.isComputing = !self.multiScopeTasks.isEmpty
                if let result {
                    self.multiScopeImages[mode] = NSImage(
                        cgImage: result,
                        size: NSSize(width: result.width, height: result.height)
                    )
                } else {
                    self.multiScopeImages[mode] = nil
                }
            }
        }
    }

    private func render(_ cgImage: CGImage) {
        computeTask?.cancel()
        isComputing = true

        let mode = scopeMode
        let scale = waveformScale
        let clipped = showClippedGamut
        let gamut = targetGamut
        let dispGamut = displayGamut
        let svc = service
        let outputSize = outputPixelSize
        let request = ScopeRenderRequest(
            mode: mode,
            outputSize: outputSize,
            waveformScale: scale,
            showClippedGamut: clipped,
            targetGamut: gamut,
            displayGamut: dispGamut
        )

        computeTask = Task(priority: .utility) { [weak self] in
            let result = await svc.render(request, from: cgImage)

            guard !Task.isCancelled, let self else { return }

            if let result {
                self.scopeImage = NSImage(
                    cgImage: result,
                    size: NSSize(width: result.width, height: result.height)
                )
            } else {
                self.scopeImage = nil
            }
            self.isComputing = false
        }
    }
}
