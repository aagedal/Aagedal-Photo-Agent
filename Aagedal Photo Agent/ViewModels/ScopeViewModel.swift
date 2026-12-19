import AppKit
import CoreGraphics

@Observable
final class ScopeViewModel {

    nonisolated enum ScopeMode: String, CaseIterable, Sendable {
        case waveform
        case parade
        case vectorscope
        case chromaticity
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
            guard targetGamut != oldValue, scopeMode == .chromaticity else { return }
            rerender()
        }
    }

    var displayGamut: TargetColorGamut = .sRGB {
        didSet {
            guard displayGamut != oldValue, scopeMode == .chromaticity else { return }
            rerender()
        }
    }

    var scopeImage: NSImage?
    var isComputing = false
    private(set) var outputPixelSize: CGSize

    var isDragMode = false

    // MARK: - Metal Scope

    /// Set by EditWorkspaceView when entering edit mode.
    @ObservationIgnored var metalScopePipeline: MetalScopePipeline?
    @ObservationIgnored var metalEditPipeline: MetalLivePreviewPipeline?
    @ObservationIgnored var metalScopeCoordinator: MetalScopeView.Coordinator?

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
    @ObservationIgnored private let service = ScopeRenderWorker.shared
    @ObservationIgnored private var lastCGImage: CGImage?
    @ObservationIgnored private let persistsScopeMode: Bool

    func updateImage(_ cgImage: CGImage?) {
        // During active drag, Metal handles scope rendering
        if isDragMode, metalScopePipeline != nil { return }

        guard cgImage !== lastCGImage else { return }
        lastCGImage = cgImage

        guard let cgImage else {
            computeTask?.cancel()
            scopeImage = nil
            isComputing = false
            return
        }

        render(cgImage)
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
        render(image)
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

        computeTask = Task(priority: .utility) {
            let result = await svc.render(request, from: cgImage)

            guard !Task.isCancelled else { return }

            if let result {
                scopeImage = NSImage(
                    cgImage: result,
                    size: NSSize(width: result.width, height: result.height)
                )
            } else {
                scopeImage = nil
            }
            isComputing = false
        }
    }
}
