import AppKit
import simd
import SwiftUI

// MARK: - Brush paint overlay (Phase 4)

/// SwiftUI wrapper for the freeform brush-paint overlay — the sibling of
/// `MaskOverlayRepresentable`, but instead of dragging discrete ellipse handles it interprets a
/// continuous mouse drag as a paint gesture. It collects spacing-filtered dabs in the DISPLAY
/// frame, streams each incremental batch to `onStrokeChanged` for immediate GPU feedback while
/// the user drags, and hands the finished stroke to `onStrokeEnded` on mouse-up for a single
/// model commit (one undo entry per gesture, matching ellipse dragging).
struct BrushMaskOverlayRepresentable: NSViewRepresentable {
    @Environment(\.suppressesEditCursorOverlays) private var suppressesCursorOverlays

    let viewportOrigin: SIMD2<Float>
    let viewportSize: SIMD2<Float>
    let viewSize: CGSize
    let imageSize: CGSize          // display-frame image pixel dimensions
    let straightenAngle: Double
    let straightenPivot: CGPoint
    let activeMaskID: UUID?
    let radius: Double             // brush radius as a fraction of the long edge (BrushStroke.radius)
    let hardness: Double           // 0-1 (dab CenterWeight)
    let flow: Double               // 0-1 (dab flow)
    let erase: Bool
    /// Called on mouse-down: ensure a target brush mask exists and its GPU alpha slice is
    /// allocated, returning the slice index to live-stamp into (nil aborts the gesture).
    let onStrokeBegan: () -> Int?
    /// Called per new dab batch during the drag: the incremental dabs (display frame) + the
    /// slice to stamp into.
    let onStrokeChanged: (BrushStroke, Int) -> Void
    /// Called on mouse-up with the whole gesture's dabs (display frame) for one model commit.
    let onStrokeEnded: (BrushStroke) -> Void
    /// Photoshop-style brush HUD adjustment. Horizontal drag changes size, vertical drag changes
    /// hardness; this updates transient brush settings only and does not paint.
    let onBrushSettingsChanged: (_ radius: Double, _ hardness: Double) -> Void

    func makeNSView(context: Context) -> BrushMaskOverlayNSView {
        let view = BrushMaskOverlayNSView(coordinator: context.coordinator)
        context.coordinator.view = view
        view.suppressesCursorOverlays = suppressesCursorOverlays
        return view
    }

    func updateNSView(_ nsView: BrushMaskOverlayNSView, context: Context) {
        context.coordinator.parent = self
        if nsView.activeMaskID != activeMaskID {
            nsView.activeMaskID = activeMaskID
            nsView.resetStrokeAnchor()
        }
        nsView.viewportOrigin = viewportOrigin
        nsView.viewportSize = viewportSize
        nsView.imageSize = imageSize
        nsView.straightenAngle = straightenAngle
        nsView.straightenPivot = straightenPivot
        nsView.radius = radius
        nsView.hardness = hardness
        nsView.flow = flow
        nsView.erase = erase
        nsView.suppressesCursorOverlays = suppressesCursorOverlays
        nsView.needsDisplay = true
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator {
        var parent: BrushMaskOverlayRepresentable
        weak var view: BrushMaskOverlayNSView?
        init(parent: BrushMaskOverlayRepresentable) { self.parent = parent }
    }
}

/// Axis inference and projection for Photoshop-style Shift-drag brush strokes.
nonisolated enum BrushStrokeAxis: Equatable {
    case horizontal
    case vertical

    static func inferred(from start: CGPoint, to point: CGPoint) -> Self {
        abs(point.x - start.x) >= abs(point.y - start.y) ? .horizontal : .vertical
    }

    func constrain(_ point: CGPoint, from start: CGPoint) -> CGPoint {
        switch self {
        case .horizontal:
            CGPoint(x: point.x, y: start.y)
        case .vertical:
            CGPoint(x: start.x, y: point.y)
        }
    }
}

/// The paint-capture NSView. Captures every mouse event within the image area (unlike the
/// ellipse overlay, which only hit-tests near its handles) and draws a brush-size cursor ring.
final class BrushMaskOverlayNSView: NSView {
    private weak var coordinator: BrushMaskOverlayRepresentable.Coordinator?

    var viewportOrigin: SIMD2<Float> = .zero
    var viewportSize: SIMD2<Float> = SIMD2<Float>(1, 1)
    var imageSize: CGSize = .zero
    var straightenAngle: Double = 0
    var straightenPivot: CGPoint = CGPoint(x: 0.5, y: 0.5)
    var activeMaskID: UUID?
    var radius: Double = 0.04
    var hardness: Double = 0.5
    var flow: Double = 1.0
    var erase: Bool = false
    var suppressesCursorOverlays = false {
        didSet {
            guard suppressesCursorOverlays != oldValue else { return }
            if suppressesCursorOverlays { cursorPoint = nil }
            needsDisplay = true
        }
    }

    // Active gesture state.
    private var isPainting = false
    private var isAdjustingBrush = false
    private var targetLayer = 0
    private var allDabs: [BrushDab] = []
    private var lastDabImagePx: CGPoint?
    private var lastCommittedEndUV: CGPoint?
    private var cursorPoint: CGPoint?
    private var strokeStartPoint: CGPoint?
    private var strokeAxis: BrushStrokeAxis?
    private var isStrokeAxisConstrained = false
    private var adjustStartPoint: CGPoint = .zero
    private var adjustStartRadius: Double = 0.04
    private var adjustStartHardness: Double = 0.5
    private var adjustDelta: CGPoint = .zero
    private var isMouseCursorDetached = false

    func resetStrokeAnchor() {
        lastCommittedEndUV = nil
    }

    init(coordinator: BrushMaskOverlayRepresentable.Coordinator) {
        self.coordinator = coordinator
        super.init(frame: .zero)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if isMouseCursorDetached {
            CGAssociateMouseAndMouseCursorPosition(1)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window == nil else { return }
        if isAdjustingBrush {
            isAdjustingBrush = false
            adjustDelta = .zero
            restoreMouseCursorIfNeeded()
        }
        if isPainting {
            isPainting = false
            let stroke = makeStroke(allDabs)
            allDabs.removeAll(keepingCapacity: true)
            lastDabImagePx = nil
            strokeStartPoint = nil
            strokeAxis = nil
            isStrokeAxisConstrained = false
            if !stroke.dabs.isEmpty {
                coordinator?.parent.onStrokeEnded(stroke)
            }
        }
    }

    override var isFlipped: Bool { true }        // top-left origin, y-down — matches UV space
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self, userInfo: nil
        ))
    }

    // MARK: Coordinate mapping (matches Metal viewport + confirmed straighten rotation)

    private func uv(for point: CGPoint) -> CGPoint {
        guard bounds.width > 0, bounds.height > 0 else { return .zero }
        var u = Double(viewportOrigin.x) + Double(point.x / bounds.width) * Double(viewportSize.x)
        var v = Double(viewportOrigin.y) + Double(point.y / bounds.height) * Double(viewportSize.y)
        if abs(straightenAngle) > 1e-9, imageSize.width > 0, imageSize.height > 0 {
            let aspect = Double(imageSize.width / imageSize.height)
            let rad = straightenAngle * .pi / 180.0
            let c = cos(rad)
            let s = sin(rad)
            let dx = (u - Double(straightenPivot.x)) * aspect
            let dy = v - Double(straightenPivot.y)
            u = Double(straightenPivot.x) + (dx * c - dy * s) / aspect
            v = Double(straightenPivot.y) + (dx * s + dy * c)
        }
        return CGPoint(x: u, y: v)
    }
    private func imagePx(_ uvPoint: CGPoint) -> CGPoint {
        CGPoint(x: uvPoint.x * imageSize.width, y: uvPoint.y * imageSize.height)
    }
    /// Brush radius projected to screen points. The image is displayed at a uniform scale, so a
    /// single conversion factor (points per image pixel) covers both axes.
    private var screenRadius: CGFloat {
        guard imageSize.width > 0, viewportSize.x > 0, bounds.width > 0 else { return 12 }
        let longEdgePx = CGFloat(max(imageSize.width, imageSize.height))
        let ptsPerImagePx = bounds.width / (CGFloat(viewportSize.x) * imageSize.width)
        return max(2, CGFloat(radius) * longEdgePx * ptsPerImagePx)
    }
    /// Zoom-aware dab spacing in image pixels. At fit zoom it matches 12% of the brush radius
    /// (6% diameter); when zoomed in, it caps cursor travel to ~2.0 screen points (floored at
    /// 0.5 image px) so curved brushwork and erasing stay silky smooth without scalloping.
    private var dabSpacingPx: CGFloat {
        let longEdgePx = CGFloat(max(imageSize.width, imageSize.height))
        let radiusBased = 0.12 * CGFloat(radius) * longEdgePx
        let maxScreenStepPt: CGFloat = 2.0
        if imageSize.width > 0, viewportSize.x > 0, bounds.width > 0 {
            let ptsPerImagePx = bounds.width / (CGFloat(viewportSize.x) * imageSize.width)
            if ptsPerImagePx > 0 {
                let screenCapped = maxScreenStepPt / ptsPerImagePx
                return max(0.5, min(radiusBased, screenCapped))
            }
        }
        return max(0.5, radiusBased)
    }

    private func makeDab(at uvPoint: CGPoint) -> BrushDab {
        BrushDab(x: Double(uvPoint.x), y: Double(uvPoint.y), flow: flow, hardness: hardness)
    }
    private func makeStroke(_ dabs: [BrushDab]) -> BrushStroke {
        BrushStroke(dabs: dabs, radius: radius, density: 1.0, erase: erase)
    }
    private func isBrushAdjustmentShortcut(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        return modifiers.contains(.option) && modifiers.contains(.control)
    }
    private func clamped(_ value: Double, to range: ClosedRange<Double>) -> Double {
        min(max(value, range.lowerBound), range.upperBound)
    }
    private func detachMouseCursorForAdjustment() {
        guard !isMouseCursorDetached else { return }
        if CGAssociateMouseAndMouseCursorPosition(0) == .success {
            isMouseCursorDetached = true
        }
    }
    private func restoreMouseCursorIfNeeded() {
        guard isMouseCursorDetached else { return }
        CGAssociateMouseAndMouseCursorPosition(1)
        isMouseCursorDetached = false
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)
        cursorPoint = loc

        if isBrushAdjustmentShortcut(event) {
            isAdjustingBrush = true
            isPainting = false
            adjustStartPoint = loc
            adjustStartRadius = radius
            adjustStartHardness = hardness
            adjustDelta = .zero
            detachMouseCursorForAdjustment()
            needsDisplay = true
            return
        }

        guard let coordinator, imageSize.width > 0,
              let layer = coordinator.parent.onStrokeBegan() else { return }
        isPainting = true
        let shiftHeld = event.modifierFlags.contains(.shift)
        isStrokeAxisConstrained = shiftHeld
        strokeStartPoint = loc
        strokeAxis = nil
        targetLayer = layer
        allDabs.removeAll(keepingCapacity: true)
        let uvPoint = uv(for: loc)
        let initialDabs: [BrushDab]
        // Shift-click connects a straight line from the previous stroke's endpoint to the clicked point.
        if shiftHeld, let anchorUV = lastCommittedEndUV {
            let anchorPx = imagePx(anchorUV)
            let targetPx = imagePx(uvPoint)
            let travel = hypot(targetPx.x - anchorPx.x, targetPx.y - anchorPx.y)
            if travel >= 0.5 {
                let steps = max(1, Int((travel / dabSpacingPx).rounded(.up)))
                var lineDabs: [BrushDab] = []
                lineDabs.reserveCapacity(steps)
                for s in 1...steps {
                    let t = CGFloat(s) / CGFloat(steps)
                    let interp = CGPoint(
                        x: anchorUV.x + (uvPoint.x - anchorUV.x) * t,
                        y: anchorUV.y + (uvPoint.y - anchorUV.y) * t
                    )
                    lineDabs.append(makeDab(at: interp))
                }
                initialDabs = lineDabs
            } else {
                initialDabs = [makeDab(at: uvPoint)]
            }
        } else {
            initialDabs = [makeDab(at: uvPoint)]
        }
        allDabs.append(contentsOf: initialDabs)
        lastDabImagePx = imagePx(uvPoint)
        coordinator.parent.onStrokeChanged(makeStroke(initialDabs), targetLayer)
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        if isAdjustingBrush, let coordinator {
            cursorPoint = adjustStartPoint
            adjustDelta.x += event.deltaX
            adjustDelta.y += event.deltaY
            let newRadius = clamped(adjustStartRadius * pow(2.0, Double(adjustDelta.x) / 180.0), to: 0.001...0.20)
            let newHardness = clamped(adjustStartHardness - Double(adjustDelta.y) / 300.0, to: 0...1)
            radius = newRadius
            hardness = newHardness
            coordinator.parent.onBrushSettingsChanged(newRadius, newHardness)
            needsDisplay = true
            return
        }

        guard isPainting, let coordinator else { return }
        var loc = convert(event.locationInWindow, from: nil)
        if isStrokeAxisConstrained, let start = strokeStartPoint {
            if strokeAxis == nil {
                // The first drag event chooses the axis; it remains fixed for this stroke.
                strokeAxis = BrushStrokeAxis.inferred(from: start, to: loc)
            }
            loc = strokeAxis?.constrain(loc, from: start) ?? loc
        }
        cursorPoint = loc
        let uvPoint = uv(for: loc)
        let px = imagePx(uvPoint)
        defer { needsDisplay = true }
        guard let last = lastDabImagePx else { return }
        let travel = hypot(px.x - last.x, px.y - last.y)
        guard travel >= dabSpacingPx else { return }
        // Interpolate intermediate dabs so a fast drag lays down a continuous line, not gaps.
        // `ceil` keeps every inter-dab step at or below the target spacing (no residual gap).
        let steps = max(1, Int((travel / dabSpacingPx).rounded(.up)))
        let startUV = allDabs.last.map { CGPoint(x: $0.x, y: $0.y) } ?? uvPoint
        var newDabs: [BrushDab] = []
        for s in 1...steps {
            let t = CGFloat(s) / CGFloat(steps)
            let interp = CGPoint(x: startUV.x + (uvPoint.x - startUV.x) * t,
                                 y: startUV.y + (uvPoint.y - startUV.y) * t)
            newDabs.append(makeDab(at: interp))
        }
        allDabs.append(contentsOf: newDabs)
        lastDabImagePx = px
        coordinator.parent.onStrokeChanged(makeStroke(newDabs), targetLayer)
    }

    override func mouseUp(with event: NSEvent) {
        if isAdjustingBrush {
            isAdjustingBrush = false
            adjustDelta = .zero
            restoreMouseCursorIfNeeded()
            needsDisplay = true
            return
        }

        guard isPainting, let coordinator else { return }
        isPainting = false
        // Stamp any trailing pointer movement shorter than `dabSpacingPx` so precision drags
        // always finish right under the cursor on release.
        var releaseLoc = convert(event.locationInWindow, from: nil)
        if isStrokeAxisConstrained, let start = strokeStartPoint, let axis = strokeAxis {
            releaseLoc = axis.constrain(releaseLoc, from: start)
        }
        let releaseUV = uv(for: releaseLoc)
        let releasePx = imagePx(releaseUV)
        if let last = lastDabImagePx, hypot(releasePx.x - last.x, releasePx.y - last.y) >= 0.25 {
            let finalDab = makeDab(at: releaseUV)
            allDabs.append(finalDab)
            coordinator.parent.onStrokeChanged(makeStroke([finalDab]), targetLayer)
        }
        if let endDab = allDabs.last {
            lastCommittedEndUV = CGPoint(x: endDab.x, y: endDab.y)
        }
        let stroke = makeStroke(allDabs)
        allDabs.removeAll(keepingCapacity: true)
        lastDabImagePx = nil
        strokeStartPoint = nil
        strokeAxis = nil
        isStrokeAxisConstrained = false
        needsDisplay = true
        guard !stroke.dabs.isEmpty else { return }
        coordinator.parent.onStrokeEnded(stroke)
    }

    override func rightMouseDown(with event: NSEvent) {
        if isBrushAdjustmentShortcut(event) {
            mouseDown(with: event)
        } else {
            super.rightMouseDown(with: event)
        }
    }

    override func rightMouseDragged(with event: NSEvent) {
        if isAdjustingBrush {
            mouseDragged(with: event)
        } else {
            super.rightMouseDragged(with: event)
        }
    }

    override func rightMouseUp(with event: NSEvent) {
        if isAdjustingBrush {
            mouseUp(with: event)
        } else {
            super.rightMouseUp(with: event)
        }
    }

    override func mouseMoved(with event: NSEvent) {
        guard !suppressesCursorOverlays else { return }
        cursorPoint = convert(event.locationInWindow, from: nil)
        needsDisplay = true
    }
    override func mouseExited(with event: NSEvent) {
        cursorPoint = nil
        needsDisplay = true
    }

    // MARK: Cursor

    override func draw(_ dirtyRect: NSRect) {
        guard !suppressesCursorOverlays, let point = cursorPoint else { return }
        let r = screenRadius
        let accentColor = erase ? NSColor.systemRed : NSColor.white

        func strokeRing(radius: CGFloat, lightWidth: CGFloat, darkWidth: CGFloat, alpha: CGFloat, dashed: Bool = false) {
            guard radius > 0 else { return }
            let rect = NSRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2)
            let shadow = NSBezierPath(ovalIn: rect)
            shadow.lineWidth = darkWidth
            if dashed {
                var dash: [CGFloat] = [5, 4]
                shadow.setLineDash(&dash, count: dash.count, phase: 0)
            }
            NSColor.black.withAlphaComponent(0.55 * alpha).setStroke()
            shadow.stroke()

            let highlight = NSBezierPath(ovalIn: rect)
            highlight.lineWidth = lightWidth
            if dashed {
                var dash: [CGFloat] = [5, 4]
                highlight.setLineDash(&dash, count: dash.count, phase: 0)
            }
            accentColor.withAlphaComponent(alpha).setStroke()
            highlight.stroke()
        }

        strokeRing(radius: r, lightWidth: 1.0, darkWidth: 2.5, alpha: 1.0)

        // The solid ring remains the nominal 50%-coverage contour. Dashed rings show the
        // full-strength inner region and the Gaussian tail's 10%-coverage contour; the actual
        // raster tail continues beyond the latter until it is visually negligible.
        let innerRadius = CGFloat(BrushDabProfile.innerRadius(
            nominalRadius: Double(r), hardness: hardness
        ))
        let outerRadius = CGFloat(BrushDabProfile.tenPercentRadius(
            nominalRadius: Double(r), hardness: hardness
        ))
        if innerRadius > 2, innerRadius < r - 1 {
            strokeRing(radius: innerRadius, lightWidth: 0.75, darkWidth: 2.0, alpha: 0.65, dashed: true)
        }
        if outerRadius > r + 1 {
            strokeRing(radius: outerRadius, lightWidth: 0.75, darkWidth: 2.0, alpha: 0.65, dashed: true)
        }
    }
}
