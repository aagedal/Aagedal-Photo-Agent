import CoreImage
import MetalKit
import os
import SwiftUI

nonisolated private let metalPreviewLog = Logger(
    subsystem: "com.aagedal.photo-agent", category: "MetalPreview"
)

/// Renders a CIImage directly to a Metal drawable, bypassing the GPU→CPU→GPU
/// round-trip of CIContext.createCGImage + NSImage + SwiftUI Image.
/// Supports HDR via rgba16Float pixel format and extended dynamic range.
///
/// Dual rendering mode:
/// - **Metal compute path** (primary): MetalEditPipeline dispatches a single
///   compute kernel with LUT-based tonal adjustments directly to the drawable.
/// - **CIImage path** (fallback): Renders the CIFilter graph via CIContext
///   when compute shader is unavailable (e.g. "before" toggle).
struct MetalPreviewView: NSViewRepresentable {
    let ciImage: CIImage?
    let isHDR: Bool
    var metalPipeline: MetalLivePreviewPipeline?
    var useComputeShader: Bool = false
    /// Shared display scaling preference used by both the full-screen viewer and editor.
    var useNearestNeighbor: Bool = false
    /// Shared coordinator owned by the parent view for direct redraw requests.
    var coordinator: Coordinator?

    func makeCoordinator() -> Coordinator {
        // Use the shared coordinator if provided, otherwise create one
        coordinator ?? Coordinator()
    }

    func makeNSView(context: Context) -> MTKView {
        _ = Coordinator.ciContextPressureRegistration
        let mtkView = MTKView(frame: .zero, device: Coordinator.device)
        mtkView.delegate = context.coordinator
        mtkView.enableSetNeedsDisplay = true
        mtkView.isPaused = true
        mtkView.framebufferOnly = false
        mtkView.colorPixelFormat = .rgba16Float
        mtkView.clearColor = MTLClearColorMake(0.0197, 0.0197, 0.0197, 1)
        if let metalLayer = mtkView.layer as? CAMetalLayer {
            metalLayer.colorspace = Coordinator.colorSpace
            // Configure EDR eagerly so the first draw can show HDR content.
            metalLayer.wantsExtendedDynamicRangeContent = isHDR
            if #available(macOS 26.0, *) {
                metalLayer.preferredDynamicRange = isHDR ? .high : .standard
            }
        }
        // Opaque when HDR — non-opaque layer compositing can clip EDR values to SDR.
        mtkView.layer?.isOpaque = isHDR
        context.coordinator.mtkView = mtkView
        return mtkView
    }

    func updateNSView(_ mtkView: MTKView, context: Context) {
        context.coordinator.ciImage = ciImage
        context.coordinator.metalPipeline = metalPipeline
        context.coordinator.useComputeShader = useComputeShader
        context.coordinator.useNearestNeighbor = useNearestNeighbor
        if let metalLayer = mtkView.layer as? CAMetalLayer {
            // Always set wantsExtendedDynamicRangeContent — this is the fundamental
            // CAMetalLayer EDR enabler. preferredDynamicRange (macOS 26+) controls
            // layer compositing but doesn't replace this property.
            metalLayer.wantsExtendedDynamicRangeContent = isHDR
            if #available(macOS 26.0, *) {
                metalLayer.preferredDynamicRange = isHDR ? .high : .standard
            }
            // Always render at full Retina resolution — Apple Silicon GPUs handle
            // the compute shader at full 2x with ease (<1ms for typical preview sizes).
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
        // Opaque when HDR to prevent alpha compositing from clipping EDR values.
        mtkView.layer?.isOpaque = isHDR
        // Walk the entire view hierarchy from the MTKView up to the window content view
        // and enable EDR on every ancestor layer only when HDR mode or hosting window changes.
        let windowID = mtkView.window.map(ObjectIdentifier.init)
        if context.coordinator.lastEDRIsHDR != isHDR || context.coordinator.lastEDRWindowID != windowID {
            Self.enableEDRAncestors(for: mtkView, isHDR: isHDR)
            context.coordinator.lastEDRIsHDR = isHDR
            context.coordinator.lastEDRWindowID = windowID
        }
        if mtkView.isPaused {
            mtkView.setNeedsDisplay(mtkView.bounds)
        }
    }

    static func dismantleNSView(_ mtkView: MTKView, coordinator: Coordinator) {
        mtkView.isPaused = true
        mtkView.delegate = nil
        if coordinator.mtkView === mtkView {
            coordinator.mtkView = nil
        }
    }

    /// Walk from the given view up to the window content view, enabling EDR on every
    /// ancestor layer. Without this, SwiftUI's intermediate hosting layers clip
    /// extended-range pixel values to [0, 1] during compositing.
    /// Shared with the clean-feed render view (`CleanFeedRenderView`) so both EDR paths
    /// stay in lockstep.
    static func enableEDRAncestors(for view: NSView, isHDR: Bool) {
        var current: NSView? = view.superview
        while let ancestor = current {
            ancestor.wantsLayer = true
            if let layer = ancestor.layer {
                if #available(macOS 26.0, *) {
                    let target: CALayer.DynamicRange = isHDR ? .high : .standard
                    if layer.preferredDynamicRange != target {
                        layer.preferredDynamicRange = target
                    }
                }
                // wantsExtendedDynamicRangeContent is only on CAMetalLayer,
                // but preferredDynamicRange is on all CALayers (macOS 26+).
            }
            current = ancestor.superview
        }
    }

    class Coordinator: NSObject, MTKViewDelegate {
        nonisolated static let device = MTLCreateSystemDefaultDevice()!
        nonisolated static let commandQueue = device.makeCommandQueue()!
        nonisolated static let colorSpace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
        /// Matches `MTKView.clearColor` (sRGB 0.15 ≈ linear 0.0197) so the CIImage fallback
        /// paints the full drawable and never leaves a recycled drawable's previous photo in
        /// the letterbox bars during fast portrait ↔ landscape switching.
        nonisolated static let clearBackgroundColor = CIColor(
            red: 0.0197, green: 0.0197, blue: 0.0197, alpha: 1.0, colorSpace: colorSpace
        )!
        nonisolated static let ciContext = MetalPipelineStateCache.shared.ciContext(
            device: device,
            purpose: "live",
            workingFormat: .RGBAh,
            workingColorSpace: colorSpace,
            cacheIntermediates: false
        )
        /// Clears the shared preview context's Core Image caches on critical memory pressure.
        /// Installed once, the first time a preview coordinator is created.
        nonisolated static let ciContextPressureRegistration = ImageMemoryCoordinator.shared
            .registerPressureEviction(level: .critical) {
                ciContext.clearCaches()
            }

        var ciImage: CIImage?
        var metalPipeline: MetalLivePreviewPipeline?
        var useComputeShader: Bool = false
        var useNearestNeighbor: Bool = false
        weak var mtkView: MTKView?
        var lastEDRIsHDR: Bool?
        var lastEDRWindowID: ObjectIdentifier?

        /// Viewport for CIImage fallback rendering (set from EditWorkspaceView)
        var viewportOrigin: SIMD2<Float> = .zero
        var viewportSize: SIMD2<Float> = SIMD2<Float>(1, 1)

        // Draw rate logging
        var drawCount: Int = 0
        var drawLogStart: ContinuousClock.Instant = .now
        var lastDrawTimestamp: ContinuousClock.Instant = .now

        /// Direct redraw bypassing SwiftUI state propagation.
        func requestRedraw() {
            guard let mtkView, mtkView.isPaused else { return }
            mtkView.setNeedsDisplay(mtkView.bounds)
        }

        /// Switch MTKView to continuous rendering at the display's native refresh rate.
        /// Call when slider drag begins — decouples render rate from input event rate.
        func startContinuousRendering() {
            guard let mtkView, mtkView.isPaused else { return }
            let targetFPS = (mtkView.window?.screen ?? NSScreen.main)?.maximumFramesPerSecond ?? 60
            drawCount = 0
            drawLogStart = .now
            metalPreviewLog.debug("⏱ Continuous rendering started (target: \(targetFPS) FPS)")
            mtkView.preferredFramesPerSecond = targetFPS
            mtkView.isPaused = false
            mtkView.enableSetNeedsDisplay = false
        }

        /// Return MTKView to manual rendering mode.
        /// Call when slider drag ends — avoids burning GPU cycles when idle.
        func stopContinuousRendering() {
            guard let mtkView, !mtkView.isPaused else { return }
            // `.components.attoseconds` is only the sub-second remainder — must add `.seconds`
            // or any drag past 1s under-reports the elapsed time and wildly inflates the FPS.
            let elapsed = ContinuousClock.now - drawLogStart
            let totalSeconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
            let totalMs = Int(totalSeconds * 1000)
            let rate = drawCount > 0 && totalSeconds > 0 ? Double(drawCount) / totalSeconds : 0
            metalPreviewLog.debug("⏱ Continuous rendering stopped: \(self.drawCount) draws over \(totalMs)ms = \(rate, format: .fixed(precision: 1)) FPS")
            mtkView.isPaused = true
            mtkView.enableSetNeedsDisplay = true
            mtkView.setNeedsDisplay(mtkView.bounds)
        }

        nonisolated func draw(in view: MTKView) {
            MainActor.assumeIsolated {
                performDraw(in: view)
            }
        }

        nonisolated func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            MainActor.assumeIsolated {
                requestRedraw()
            }
        }

        private func performDraw(in view: MTKView) {
            if let window = view.window,
               window.isMiniaturized || !window.occlusionState.contains(.visible) {
                return
            }
            let drawableSize = view.drawableSize
            guard drawableSize.width > 0, drawableSize.height > 0 else { return }

            let canUseCompute = useComputeShader && (metalPipeline?.hasSourceTexture == true)
            guard canUseCompute || ciImage != nil else { return }
            guard let drawable = view.currentDrawable else { return }

            drawCount += 1
            let now = ContinuousClock.now
            let sinceLast = now - lastDrawTimestamp
            let sinceLastMs = Int((Double(sinceLast.components.seconds)
                + Double(sinceLast.components.attoseconds) / 1e18) * 1000)
            lastDrawTimestamp = now
            if drawCount % 10 == 0 {
                metalPreviewLog.debug("⏱ Draw #\(self.drawCount) — \(sinceLastMs)ms since last")
            }

            // Fast path: Metal compute shader during slider drag
            if canUseCompute, let pipeline = metalPipeline {
                if pipeline.render(
                    to: drawable,
                    drawableSize: drawableSize,
                    useNearestNeighbor: useNearestNeighbor
                ) {
                    return
                }
            }

            // Standard path: CIImage → CIContext → drawable (viewport-aware)
            guard let ciImage,
                  let commandBuffer = Self.commandQueue.makeCommandBuffer() else { return }

            let extent = ciImage.extent
            guard extent.width > 0, extent.height > 0 else { return }

            // Compute viewport region in CIImage coordinates (bottom-left origin),
            // converting from normalized top-left-origin viewport UV.
            let vpOriginX = CGFloat(viewportOrigin.x) * extent.width + extent.origin.x
            let vpOriginY = CGFloat(1.0 - viewportOrigin.y - viewportSize.y) * extent.height + extent.origin.y
            let vpWidth = CGFloat(viewportSize.x) * extent.width
            let vpHeight = CGFloat(viewportSize.y) * extent.height

            // Scale the viewport region to fill the drawable
            let scaleX = drawableSize.width / vpWidth
            let scaleY = drawableSize.height / vpHeight
            let sampledImage = useNearestNeighbor ? ciImage.samplingNearest() : ciImage
            let scaled = sampledImage
                .transformed(by: CGAffineTransform(
                    translationX: -vpOriginX,
                    y: -vpOriginY
                ))
                .transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))

            let drawableRect = CGRect(origin: .zero, size: drawableSize)
            let background = CIImage(color: Self.clearBackgroundColor).cropped(to: drawableRect)
            let composited = scaled.composited(over: background)

            let destination = CIRenderDestination(
                width: Int(drawableSize.width),
                height: Int(drawableSize.height),
                pixelFormat: view.colorPixelFormat,
                commandBuffer: commandBuffer,
                mtlTextureProvider: { drawable.texture }
            )
            destination.isFlipped = true
            destination.colorSpace = Self.colorSpace

            do {
                try Self.ciContext.startTask(
                    toRender: composited,
                    from: drawableRect,
                    to: destination,
                    at: .zero
                )
            } catch {
                return
            }

            commandBuffer.present(drawable)
            commandBuffer.commit()
        }
    }
}
