import AppKit
import simd
import SwiftUI

// MARK: - Linear gradient overlay

struct LinearGradientOverlayRepresentable: NSViewRepresentable {
    let viewportOrigin: SIMD2<Float>
    let viewportSize: SIMD2<Float>
    let viewSize: CGSize
    let geometry: LinearGradientMaskGeometry
    let inverted: Bool
    let onStart: () -> Void
    let onChange: (LinearGradientMaskGeometry) -> Void
    let onCommit: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> LinearGradientOverlayNSView {
        let view = LinearGradientOverlayNSView(coordinator: context.coordinator)
        context.coordinator.overlayView = view
        context.coordinator.onStart = onStart
        context.coordinator.onChange = onChange
        context.coordinator.onCommit = onCommit
        view.viewportOrigin = viewportOrigin
        view.viewportSize = viewportSize
        view.gradientGeometry = geometry
        view.inverted = inverted
        return view
    }

    func updateNSView(_ nsView: LinearGradientOverlayNSView, context: Context) {
        context.coordinator.onStart = onStart
        context.coordinator.onChange = onChange
        context.coordinator.onCommit = onCommit
        if !context.coordinator.isDragging {
            nsView.viewportOrigin = viewportOrigin
            nsView.viewportSize = viewportSize
            nsView.gradientGeometry = geometry
            nsView.inverted = inverted
            nsView.needsDisplay = true
        } else if nsView.inverted != inverted {
            nsView.inverted = inverted
            nsView.needsDisplay = true
        }
    }

    final class Coordinator {
        enum DragPart { case none, start, end, move }
        weak var overlayView: LinearGradientOverlayNSView?
        var onStart: (() -> Void)?
        var onChange: ((LinearGradientMaskGeometry) -> Void)?
        var onCommit: (() -> Void)?
        var isDragging = false
        var dragPart: DragPart = .none
        var dragStartGeometry: LinearGradientMaskGeometry?
        var mouseDownLocation: CGPoint = .zero
    }
}

/// Interactive AppKit overlay for ACR-compatible linear gradients. Draws three parallel lines
/// perpendicular to the transition vector (solid 100% full-effect edge, medium-dashed 50%
/// midpoint, and sparse dotted 0% fade-out edge), a directional arrow pointing from the
/// affected side toward the fade-out side, plus draggable start, midpoint, and end handles.
/// Holding Shift snaps the gradient angle to 15° steps.
final class LinearGradientOverlayNSView: NSView {
    private weak var coordinator: LinearGradientOverlayRepresentable.Coordinator?

    var viewportOrigin: SIMD2<Float> = .zero
    var viewportSize: SIMD2<Float> = SIMD2<Float>(1, 1)
    var gradientGeometry: LinearGradientMaskGeometry = LinearGradientMaskGeometry()
    var inverted: Bool = false

    private let handleSize: CGFloat = 10
    private let handleHitRadius: CGFloat = 12

    init(coordinator: LinearGradientOverlayRepresentable.Coordinator) {
        self.coordinator = coordinator
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    private var uvToScreenScaleX: CGFloat {
        guard viewportSize.x > 0 else { return 0 }
        return bounds.width / CGFloat(viewportSize.x)
    }
    private var uvToScreenScaleY: CGFloat {
        guard viewportSize.y > 0 else { return 0 }
        return bounds.height / CGFloat(viewportSize.y)
    }

    private func screenPoint(uvX: Double, uvY: Double) -> CGPoint {
        CGPoint(
            x: (CGFloat(uvX) - CGFloat(viewportOrigin.x)) * uvToScreenScaleX,
            y: (CGFloat(uvY) - CGFloat(viewportOrigin.y)) * uvToScreenScaleY
        )
    }

    private func uvPoint(from screen: CGPoint) -> (Double, Double) {
        guard uvToScreenScaleX > 0, uvToScreenScaleY > 0 else { return (0.5, 0.5) }
        return (
            Double(viewportOrigin.x) + Double(screen.x / uvToScreenScaleX),
            Double(viewportOrigin.y) + Double(screen.y / uvToScreenScaleY)
        )
    }

    private var startPoint: CGPoint {
        screenPoint(uvX: gradientGeometry.startX, uvY: gradientGeometry.startY)
    }
    private var endPoint: CGPoint {
        screenPoint(uvX: gradientGeometry.endX, uvY: gradientGeometry.endY)
    }
    private var midPoint: CGPoint {
        CGPoint(x: (startPoint.x + endPoint.x) * 0.5, y: (startPoint.y + endPoint.y) * 0.5)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext,
              viewportSize.x > 0, viewportSize.y > 0 else { return }

        let p0 = startPoint
        let p1 = endPoint
        let mid = midPoint
        let (fullPoint, zeroPoint) = MaskOverlayGeometryMath.linearGradientEndpoints(
            start: p0,
            end: p1,
            inverted: inverted
        )
        let dx = zeroPoint.x - fullPoint.x
        let dy = zeroPoint.y - fullPoint.y
        let len = hypot(dx, dy)
        let fadeDir: CGPoint = len > 1e-3
            ? CGPoint(x: dx / len, y: dy / len)
            : CGPoint(x: 0, y: 1)
        let perp: CGPoint = len > 1e-3
            ? CGPoint(x: -fadeDir.y, y: fadeDir.x)
            : CGPoint(x: 1, y: 0)
        let span = max(bounds.width, bounds.height) * 2

        func drawHighContrastLine(from a: CGPoint, to b: CGPoint, whiteAlpha: CGFloat, lineWidth: CGFloat, dash: [CGFloat] = []) {
            ctx.saveGState()
            ctx.setLineDash(phase: 0, lengths: dash)
            ctx.setStrokeColor(CGColor(gray: 0, alpha: 0.45 * whiteAlpha))
            ctx.setLineWidth(lineWidth + 1.5)
            ctx.move(to: a); ctx.addLine(to: b); ctx.strokePath()

            ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: whiteAlpha))
            ctx.setLineWidth(lineWidth)
            ctx.move(to: a); ctx.addLine(to: b); ctx.strokePath()
            ctx.restoreGState()
        }

        // Transition lines graduate from solid on the 100% affected edge, to medium-dashed
        // at 50%, to sparse widely-spaced dashes on the 0% less-affected fade-out edge.
        for (anchor, alpha, width, dash) in [
            (fullPoint, CGFloat(0.90), CGFloat(1.4), [CGFloat]()),
            (mid, CGFloat(0.65), CGFloat(1.0), [CGFloat(6), CGFloat(5)]),
            (zeroPoint, CGFloat(0.45), CGFloat(0.9), [CGFloat(2), CGFloat(8)]),
        ] {
            let a = CGPoint(x: anchor.x - perp.x * span, y: anchor.y - perp.y * span)
            let b = CGPoint(x: anchor.x + perp.x * span, y: anchor.y + perp.y * span)
            drawHighContrastLine(from: a, to: b, whiteAlpha: alpha, lineWidth: width, dash: dash)
        }

        // Connecting spine graduates from solid (affected half) to dashed (fading half).
        drawHighContrastLine(from: fullPoint, to: mid, whiteAlpha: 0.80, lineWidth: 1.2)
        drawHighContrastLine(from: mid, to: zeroPoint, whiteAlpha: 0.55, lineWidth: 1.0, dash: [4, 4])

        // Directional arrowhead along the spine pointing from 100% affected → 0% fade-out.
        if len >= 24 {
            let tipInset: CGFloat = len >= 40 ? (handleSize * 0.5 + 4.5) : (len * 0.22)
            let tip = CGPoint(
                x: zeroPoint.x - fadeDir.x * tipInset,
                y: zeroPoint.y - fadeDir.y * tipInset
            )
            let wingLength: CGFloat = len >= 40 ? 8.0 : 6.0
            let wingHalfWidth: CGFloat = len >= 40 ? 5.0 : 3.8
            let base = CGPoint(
                x: tip.x - fadeDir.x * wingLength,
                y: tip.y - fadeDir.y * wingLength
            )
            let leftWing = CGPoint(
                x: base.x + perp.x * wingHalfWidth,
                y: base.y + perp.y * wingHalfWidth
            )
            let rightWing = CGPoint(
                x: base.x - perp.x * wingHalfWidth,
                y: base.y - perp.y * wingHalfWidth
            )

            ctx.saveGState()
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)

            ctx.setStrokeColor(CGColor(gray: 0, alpha: 0.5))
            ctx.setLineWidth(3.2)
            ctx.move(to: leftWing)
            ctx.addLine(to: tip)
            ctx.addLine(to: rightWing)
            ctx.strokePath()

            ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.92))
            ctx.setLineWidth(1.5)
            ctx.move(to: leftWing)
            ctx.addLine(to: tip)
            ctx.addLine(to: rightWing)
            ctx.strokePath()
            ctx.restoreGState()
        }

        // Handles: 100% affected edge (solid filled white dot), 50% midpoint (center pin),
        // 0% fade-out edge (hollow white ring).
        let fullRect = CGRect(
            x: fullPoint.x - handleSize / 2,
            y: fullPoint.y - handleSize / 2,
            width: handleSize,
            height: handleSize
        )
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.fillEllipse(in: fullRect)
        ctx.setStrokeColor(CGColor(gray: 0, alpha: 0.6))
        ctx.setLineWidth(1.0)
        ctx.strokeEllipse(in: fullRect)

        let midSize = handleSize + 2
        let midRect = CGRect(
            x: mid.x - midSize / 2,
            y: mid.y - midSize / 2,
            width: midSize,
            height: midSize
        )
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.fillEllipse(in: midRect)
        ctx.setStrokeColor(CGColor(gray: 0, alpha: 0.6))
        ctx.setLineWidth(1.0)
        ctx.strokeEllipse(in: midRect)
        let dot = CGRect(x: mid.x - 2, y: mid.y - 2, width: 4, height: 4)
        ctx.setFillColor(CGColor(gray: 0, alpha: 0.7))
        ctx.fillEllipse(in: dot)

        let zeroRect = CGRect(
            x: zeroPoint.x - handleSize / 2,
            y: zeroPoint.y - handleSize / 2,
            width: handleSize,
            height: handleSize
        )
        ctx.saveGState()
        ctx.setFillColor(CGColor(gray: 0, alpha: 0.18))
        ctx.fillEllipse(in: zeroRect)
        ctx.setStrokeColor(CGColor(gray: 0, alpha: 0.55))
        ctx.setLineWidth(3.0)
        ctx.strokeEllipse(in: zeroRect)
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.92))
        ctx.setLineWidth(1.5)
        ctx.strokeEllipse(in: zeroRect)
        ctx.restoreGState()
    }

    private func distanceFromPoint(_ p: CGPoint, toSegment a: CGPoint, _ b: CGPoint) -> CGFloat {
        let vx = b.x - a.x, vy = b.y - a.y
        let lenSq = vx * vx + vy * vy
        guard lenSq > 1e-6 else { return hypot(p.x - a.x, p.y - a.y) }
        let t = max(0, min(1, ((p.x - a.x) * vx + (p.y - a.y) * vy) / lenSq))
        return hypot(p.x - (a.x + t * vx), p.y - (a.y + t * vy))
    }

    private func hitPart(at local: CGPoint) -> LinearGradientOverlayRepresentable.Coordinator.DragPart {
        if hypot(local.x - startPoint.x, local.y - startPoint.y) <= handleHitRadius { return .start }
        if hypot(local.x - endPoint.x, local.y - endPoint.y) <= handleHitRadius { return .end }
        if hypot(local.x - midPoint.x, local.y - midPoint.y) <= handleHitRadius + 2 { return .move }
        if distanceFromPoint(local, toSegment: startPoint, endPoint) <= 8 { return .move }
        return .none
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard viewportSize.x > 0, viewportSize.y > 0 else { return nil }
        let local = convert(point, from: superview)
        return hitPart(at: local) == .none ? nil : self
    }

    override func mouseDown(with event: NSEvent) {
        guard let coordinator else { return }
        let loc = convert(event.locationInWindow, from: nil)
        let part = hitPart(at: loc)
        guard part != .none else {
            super.mouseDown(with: event)
            return
        }
        coordinator.isDragging = true
        coordinator.dragPart = part
        coordinator.dragStartGeometry = gradientGeometry
        coordinator.mouseDownLocation = loc
        coordinator.onStart?()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let coordinator, coordinator.isDragging,
              let startGeo = coordinator.dragStartGeometry else { return }
        let loc = convert(event.locationInWindow, from: nil)
        let snapAngle = NSEvent.modifierFlags.contains(.shift)

        func snappedEndpoint(_ moving: CGPoint, anchor: CGPoint) -> CGPoint {
            guard snapAngle else { return moving }
            let dx = moving.x - anchor.x
            let dy = moving.y - anchor.y
            let dist = hypot(dx, dy)
            let step = CGFloat.pi / 12.0 // 15° increments
            let snapped = (atan2(dy, dx) / step).rounded() * step
            return CGPoint(x: anchor.x + cos(snapped) * dist, y: anchor.y + sin(snapped) * dist)
        }

        var next = startGeo
        switch coordinator.dragPart {
        case .start:
            let anchor = screenPoint(uvX: startGeo.endX, uvY: startGeo.endY)
            let target = snappedEndpoint(loc, anchor: anchor)
            let uv = uvPoint(from: target)
            next.startX = uv.0
            next.startY = uv.1
        case .end:
            let anchor = screenPoint(uvX: startGeo.startX, uvY: startGeo.startY)
            let target = snappedEndpoint(loc, anchor: anchor)
            let uv = uvPoint(from: target)
            next.endX = uv.0
            next.endY = uv.1
        case .move:
            let dUVX = Double((loc.x - coordinator.mouseDownLocation.x) / max(uvToScreenScaleX, 1e-6))
            let dUVY = Double((loc.y - coordinator.mouseDownLocation.y) / max(uvToScreenScaleY, 1e-6))
            next.startX = startGeo.startX + dUVX
            next.startY = startGeo.startY + dUVY
            next.endX = startGeo.endX + dUVX
            next.endY = startGeo.endY + dUVY
        case .none:
            return
        }
        gradientGeometry = next
        needsDisplay = true
        coordinator.onChange?(next)
    }

    override func mouseUp(with event: NSEvent) {
        guard let coordinator, coordinator.isDragging else { return }
        coordinator.isDragging = false
        coordinator.dragPart = .none
        coordinator.dragStartGeometry = nil
        coordinator.onCommit?()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil, let coordinator, coordinator.isDragging {
            coordinator.isDragging = false
            coordinator.dragPart = .none
            coordinator.dragStartGeometry = nil
            coordinator.onCommit?()
        }
    }
}
