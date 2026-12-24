import MetalKit
import os
import SwiftUI

nonisolated private let metalScopeLog = Logger(
    subsystem: "com.aagedal.photo-agent", category: "MetalScope"
)

/// Renders scope (waveform/parade/vectorscope) via Metal compute shaders,
/// displayed in an MTKView. Runs at display refresh rate during slider drag
/// for real-time feedback without CPU-based scope rendering.
struct MetalScopeView: NSViewRepresentable {
    let scopePipeline: MetalScopePipeline
    let editPipeline: MetalLivePreviewPipeline
    let mode: ScopeViewModel.ScopeMode
    let waveformScale: WaveformScale
    var showClippedGamut: Bool = false
    var targetGamut: UInt32 = 0
    var displayGamut: UInt32 = 0
    var isContinuouslyRendering = false
    var coordinator: Coordinator?
    var onRegisterCoordinator: ((Coordinator) -> Void)? = nil
    var onUnregisterCoordinator: ((Coordinator) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        coordinator ?? Coordinator(scopePipeline: scopePipeline)
    }

    private final class ObservingMTKView: MTKView {
        var onWindowChanged: ((NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowChanged?(window)
        }
    }

    func makeNSView(context: Context) -> MTKView {
        let mtkView = ObservingMTKView(frame: .zero, device: scopePipeline.device)
        mtkView.delegate = context.coordinator
        mtkView.framebufferOnly = false
        mtkView.colorPixelFormat = .bgra8Unorm
        mtkView.clearColor = MTLClearColorMake(0, 0, 0, 1)
        mtkView.layer?.isOpaque = true
        context.coordinator.mtkView = mtkView
        context.coordinator.editPipeline = editPipeline
        context.coordinator.mode = mode
        context.coordinator.waveformScale = waveformScale
        context.coordinator.clipMode = showClippedGamut
        context.coordinator.targetGamut = targetGamut
        context.coordinator.displayGamut = displayGamut
        context.coordinator.onUnregister = onUnregisterCoordinator
        mtkView.onWindowChanged = { [weak coordinator = context.coordinator] window in
            coordinator?.observeWindowVisibility(for: window)
        }
        context.coordinator.observeWindowVisibility(for: mtkView.window)
        onRegisterCoordinator?(context.coordinator)

        // Idle scopes render on demand; active adjustments switch to display-rate rendering.
        context.coordinator.setContinuousRendering(isContinuouslyRendering)

        return mtkView
    }

    func updateNSView(_ mtkView: MTKView, context: Context) {
        context.coordinator.editPipeline = editPipeline
        context.coordinator.mode = mode
        context.coordinator.waveformScale = waveformScale
        context.coordinator.clipMode = showClippedGamut
        context.coordinator.targetGamut = targetGamut
        context.coordinator.displayGamut = displayGamut
        context.coordinator.observeWindowVisibility(for: mtkView.window)
        context.coordinator.setContinuousRendering(isContinuouslyRendering)
        if let metalLayer = mtkView.layer as? CAMetalLayer {
            let backingScale = mtkView.window?.backingScaleFactor ?? 2.0
            metalLayer.contentsScale = backingScale
            let bounds = mtkView.bounds.size
            let targetSize = CGSize(
                width: (bounds.width * backingScale).rounded(),
                height: (bounds.height * backingScale).rounded()
            )
            if mtkView.drawableSize != targetSize {
                mtkView.drawableSize = targetSize
            }
        }
        if !isContinuouslyRendering {
            context.coordinator.requestRedraw()
        }
    }

    static func dismantleNSView(_ mtkView: MTKView, coordinator: Coordinator) {
        coordinator.stopObservingWindowVisibility()
        coordinator.onUnregister?(coordinator)
        coordinator.onUnregister = nil
        coordinator.stopContinuousRendering()
        mtkView.delegate = nil
        coordinator.mtkView = nil
    }

    class Coordinator: NSObject, MTKViewDelegate {
        let scopePipeline: MetalScopePipeline
        var editPipeline: MetalLivePreviewPipeline?
        var onUnregister: ((Coordinator) -> Void)?
        var mode: ScopeViewModel.ScopeMode = .waveform
        var waveformScale: WaveformScale = .percentage
        var clipMode: Bool = false
        var targetGamut: UInt32 = 0
        var displayGamut: UInt32 = 0
        var cropLeft: Float = 0
        var cropTop: Float = 0
        var cropRight: Float = 1
        var cropBottom: Float = 1
        weak var mtkView: MTKView?

        var drawCount: Int = 0
        var drawLogStart: ContinuousClock.Instant = .now
        private var isRenderingContinuously = false
        private weak var observedWindow: NSWindow?
        nonisolated(unsafe) private var visibilityObservers: [NSObjectProtocol] = []

        init(scopePipeline: MetalScopePipeline) {
            self.scopePipeline = scopePipeline
        }

        deinit {
            for token in visibilityObservers {
                NotificationCenter.default.removeObserver(token)
            }
        }

        /// Observe deminiaturize and occlusion-change notifications on the hosting window so
        /// main-window and detached Metal scopes redraw automatically after returning on screen.
        func observeWindowVisibility(for window: NSWindow?) {
            guard observedWindow !== window else { return }
            stopObservingWindowVisibility()
            observedWindow = window
            guard let window else { return }
            let center = NotificationCenter.default
            let demini = center.addObserver(
                forName: NSWindow.didDeminiaturizeNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.requestRedraw()
                }
            }
            let occlusion = center.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification,
                object: window,
                queue: .main
            ) { [weak self] notification in
                guard let win = notification.object as? NSWindow,
                      win.isVisible,
                      !win.isMiniaturized,
                      win.occlusionState.contains(.visible) else { return }
                MainActor.assumeIsolated {
                    self?.requestRedraw()
                }
            }
            visibilityObservers = [demini, occlusion]
        }

        func stopObservingWindowVisibility() {
            for token in visibilityObservers {
                NotificationCenter.default.removeObserver(token)
            }
            visibilityObservers.removeAll()
            observedWindow = nil
        }

        /// Direct redraw while the view is in its idle, on-demand rendering mode.
        func requestRedraw() {
            guard let mtkView else { return }
            mtkView.setNeedsDisplay(mtkView.bounds)
        }

        func setContinuousRendering(_ enabled: Bool) {
            if enabled {
                startContinuousRendering()
            } else {
                stopContinuousRendering()
            }
        }

        private func startContinuousRendering() {
            guard let mtkView, !isRenderingContinuously else { return }
            isRenderingContinuously = true
            drawCount = 0
            drawLogStart = .now
            mtkView.preferredFramesPerSecond = (mtkView.window?.screen ?? NSScreen.main)?.maximumFramesPerSecond ?? 60
            mtkView.enableSetNeedsDisplay = false
            mtkView.isPaused = false
            metalScopeLog.info("Scope continuous rendering started")
        }

        /// Stop continuous rendering (called when drag ends / view disappears).
        func stopContinuousRendering() {
            guard let mtkView else { return }
            if isRenderingContinuously {
                let elapsed = ContinuousClock.now - drawLogStart
                let totalSeconds = Double(elapsed.components.seconds)
                    + Double(elapsed.components.attoseconds) / 1e18
                let rate = drawCount > 0 && totalSeconds > 0
                    ? Double(drawCount) / totalSeconds
                    : 0
                metalScopeLog.info("Scope continuous rendering stopped: \(self.drawCount) draws = \(rate, format: .fixed(precision: 1)) FPS")
            }
            isRenderingContinuously = false
            mtkView.isPaused = true
            mtkView.enableSetNeedsDisplay = true
            requestRedraw()
        }

        nonisolated func draw(in view: MTKView) {
            MainActor.assumeIsolated {
                performDraw(in: view)
            }
        }

        nonisolated func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            MainActor.assumeIsolated {
                if !isRenderingContinuously {
                    requestRedraw()
                }
            }
        }

        private func performDraw(in view: MTKView) {
            guard !view.isHiddenOrHasHiddenAncestor,
                  let window = view.window,
                  window.isVisible,
                  !window.isMiniaturized,
                  window.occlusionState.contains(.visible) else { return }

            guard let editPipeline, editPipeline.hasSourceTexture,
                  let sourceTexture = editPipeline.sourceTexture,
                  let paramsBuffer = editPipeline.paramsBuffer,
                  let drawable = view.currentDrawable else { return }

            let drawableSize = view.drawableSize
            guard drawableSize.width > 0, drawableSize.height > 0 else { return }

            drawCount += 1

            _ = scopePipeline.renderToDrawable(
                sourceTexture: sourceTexture,
                editParamsBuffer: paramsBuffer,
                lutTexture: editPipeline.lutTexture,
                colorLUTTexture: editPipeline.colorLUTTexture,
                brushAlphaTexture: editPipeline.brushAlphaTexture,
                maskBuffer: editPipeline.maskBuffer,
                hslBuffer: editPipeline.hslBuffer,
                orderBuffer: editPipeline.orderBuffer,
                mode: mode,
                scale: waveformScale,
                clipMode: clipMode,
                targetGamut: targetGamut,
                displayGamut: displayGamut,
                cropLeft: cropLeft, cropTop: cropTop,
                cropRight: cropRight, cropBottom: cropBottom,
                drawable: drawable,
                drawableSize: drawableSize
            )
        }
    }
}
