import AppKit
import simd
import SwiftUI

private struct SuppressesEditCursorOverlaysKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// Set while a temporary interaction, such as the Space hand tool, owns the pointer.
    /// Cursor-following edit overlays should hide themselves whenever this is true.
    var suppressesEditCursorOverlays: Bool {
        get { self[SuppressesEditCursorOverlaysKey.self] }
        set { self[SuppressesEditCursorOverlaysKey.self] = newValue }
    }
}

// MARK: - NSViewRepresentable wrapper

struct MaskOverlayRepresentable: NSViewRepresentable {
    let viewportOrigin: SIMD2<Float>
    let viewportSize: SIMD2<Float>
    let viewSize: CGSize
    let geometry: EllipseMaskGeometry
    let inverted: Bool
    let onStart: () -> Void
    let onChange: (EllipseMaskGeometry) -> Void
    let onCommit: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> MaskOverlayNSView {
        let view = MaskOverlayNSView(coordinator: context.coordinator)
        context.coordinator.overlayView = view
        context.coordinator.onStart = onStart
        context.coordinator.onChange = onChange
        context.coordinator.onCommit = onCommit
        view.viewportOrigin = viewportOrigin
        view.viewportSize = viewportSize
        view.maskGeometry = geometry
        return view
    }

    func updateNSView(_ nsView: MaskOverlayNSView, context: Context) {
        context.coordinator.onStart = onStart
        context.coordinator.onChange = onChange
        context.coordinator.onCommit = onCommit
        // Don't override geometry during drag — coordinator owns it
        if !context.coordinator.isDragging {
            nsView.viewportOrigin = viewportOrigin
            nsView.viewportSize = viewportSize
            nsView.maskGeometry = geometry
            nsView.needsDisplay = true
        }
    }

    // MARK: - Coordinator

    class Coordinator {
        enum CursorMode { case arrow, rotate, feather }

        weak var overlayView: MaskOverlayNSView?
        var onStart: (() -> Void)?
        var onChange: ((EllipseMaskGeometry) -> Void)?
        var onCommit: (() -> Void)?

        var isDragging = false
        var dragStartGeometry: EllipseMaskGeometry?
        var dragType: DragType = .none
        var mouseDownLocation: CGPoint = .zero
        // For rotation: store the start angle from atan2
        var rotationStartAngle: CGFloat = 0
        var cursorMode: CursorMode = .arrow
        var isHoveringFeatherHandle = false
    }
}

// MARK: - Drag type

enum DragType {
    case none, move, rotate, resizeTop, resizeRight, resizeBottom, resizeLeft, adjustFeather
}

/// Pure geometry helpers for the ellipse/rounded-rectangle feather handle and
/// linear gradient direction indicator, shared between AppKit drawing and unit tests.
nonisolated enum MaskOverlayGeometryMath {
    private static let halfSqrt2 = CGFloat(2.0.squareRoot() * 0.5)

    /// Point on the nominal (scale = 1) rounded-rectangle/ellipse boundary along the
    /// top-right 45° diagonal in the mask's local screen-point frame (flipped Y: -Y is up).
    /// Lies on the exact zero contour of the rounded-box SDF for every `cornerRadius` in 0...1.
    static func nominalFeatherAxisPoint(
        screenRadiusX: CGFloat,
        screenRadiusY: CGFloat,
        normalizedCornerRadius: CGFloat
    ) -> CGPoint {
        let c = min(max(normalizedCornerRadius, 0), 1)
        let factor = (1 - c) + c * halfSqrt2
        return CGPoint(x: screenRadiusX * factor, y: -screenRadiusY * factor)
    }

    /// Visual inner-feather handle offset in the mask's local screen-point frame.
    /// Tracks `innerScale = max(1 - feather / 100, 0)` along the 45° diagonal, nudged
    /// slightly away from the center dot when `feather` approaches 100 so it remains
    /// visually distinct and grabbable.
    static func featherHandleLocalPoint(
        screenRadiusX: CGFloat,
        screenRadiusY: CGFloat,
        normalizedCornerRadius: CGFloat,
        feather: Double
    ) -> CGPoint {
        let nominal = nominalFeatherAxisPoint(
            screenRadiusX: screenRadiusX,
            screenRadiusY: screenRadiusY,
            normalizedCornerRadius: normalizedCornerRadius
        )
        let nominalDist = hypot(nominal.x, nominal.y)
        guard nominalDist > 1e-4 else { return .zero }
        let innerScale = CGFloat(min(max(1.0 - feather / 100.0, 0.0), 1.0))
        let minOffset = min(14.0, nominalDist * 0.35)
        let visualScale = max(innerScale, minOffset / nominalDist)
        return CGPoint(x: nominal.x * visualScale, y: nominal.y * visualScale)
    }

    /// Computes the updated `feather` value (0...100, rounded to integer) from a drag
    /// delta in the mask's local screen-point frame along the 45° feather axis.
    static func featherAfterDrag(
        startFeather: Double,
        localDelta: CGPoint,
        screenRadiusX: CGFloat,
        screenRadiusY: CGFloat,
        normalizedCornerRadius: CGFloat
    ) -> Double {
        let nominal = nominalFeatherAxisPoint(
            screenRadiusX: screenRadiusX,
            screenRadiusY: screenRadiusY,
            normalizedCornerRadius: normalizedCornerRadius
        )
        let nominalDist = hypot(nominal.x, nominal.y)
        guard nominalDist > 1e-4 else { return min(max(startFeather, 0), 100) }
        let ux = nominal.x / nominalDist
        let uy = nominal.y / nominalDist
        let deltaProj = localDelta.x * ux + localDelta.y * uy
        let startScale = min(max(1.0 - startFeather / 100.0, 0.0), 1.0)
        let newScale = min(max(startScale + Double(deltaProj / nominalDist), 0.0), 1.0)
        return ((1.0 - newScale) * 100.0).rounded()
    }

    /// Resolved gradient endpoints in screen coordinates accounting for `inverted`.
    /// `fullPoint` is the 100% affected edge; `zeroPoint` is the 0% faded edge.
    static func linearGradientEndpoints(
        start: CGPoint,
        end: CGPoint,
        inverted: Bool
    ) -> (fullPoint: CGPoint, zeroPoint: CGPoint) {
        inverted ? (fullPoint: end, zeroPoint: start) : (fullPoint: start, zeroPoint: end)
    }
}

// MARK: - Rotation cursor

nonisolated(unsafe) private let rotateCursor: NSCursor = {
    let size: CGFloat = 24
    let img = NSImage(size: NSSize(width: size, height: size), flipped: false) { _ in
        guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
        let c = CGPoint(x: size / 2, y: size / 2)
        let r: CGFloat = 8

        let halfGap: CGFloat = .pi / 5
        let arcStart = CGFloat.pi / 2 + halfGap
        let arcEnd = CGFloat.pi / 2 - halfGap

        ctx.setStrokeColor(CGColor(gray: 0, alpha: 0.55))
        ctx.setLineWidth(3.5)
        ctx.setLineCap(.round)
        ctx.addArc(center: c, radius: r, startAngle: arcStart, endAngle: arcEnd, clockwise: false)
        ctx.strokePath()

        ctx.setStrokeColor(CGColor(gray: 1, alpha: 1))
        ctx.setLineWidth(1.5)
        ctx.addArc(center: c, radius: r, startAngle: arcStart, endAngle: arcEnd, clockwise: false)
        ctx.strokePath()

        let al: CGFloat = 5.0
        let aw: CGFloat = 2.5
        func drawArrow(atAngle a: CGFloat, tangentX tx: CGFloat, tangentY ty: CGFloat) {
            let px = c.x + r * cos(a)
            let py = c.y + r * sin(a)
            let nx = cos(a), ny = sin(a)
            let tip = CGPoint(x: px + tx * al, y: py + ty * al)
            let w1 = CGPoint(x: px + nx * aw, y: py + ny * aw)
            let w2 = CGPoint(x: px - nx * aw, y: py - ny * aw)
            ctx.setFillColor(CGColor(gray: 0, alpha: 0.55))
            ctx.move(to: tip); ctx.addLine(to: w1); ctx.addLine(to: w2)
            ctx.closePath(); ctx.fillPath()
            ctx.setFillColor(CGColor(gray: 1, alpha: 1))
            ctx.move(to: tip); ctx.addLine(to: w1); ctx.addLine(to: w2)
            ctx.closePath(); ctx.fillPath()
        }
        drawArrow(atAngle: arcStart, tangentX: sin(arcStart), tangentY: -cos(arcStart))
        drawArrow(atAngle: arcEnd, tangentX: -sin(arcEnd), tangentY: cos(arcEnd))

        return true
    }
    return NSCursor(image: img, hotSpot: NSPoint(x: size / 2, y: size / 2))
}()

// MARK: - MaskOverlayNSView

final class MaskOverlayNSView: NSView {
    private weak var coordinator: MaskOverlayRepresentable.Coordinator?

    var viewportOrigin: SIMD2<Float> = .zero
    var viewportSize: SIMD2<Float> = SIMD2<Float>(1, 1)
    var maskGeometry: EllipseMaskGeometry = EllipseMaskGeometry()

    private let handleSize: CGFloat = 10
    private let handleHitRadius: CGFloat = 10 // 20pt diameter hit area

    init(coordinator: MaskOverlayRepresentable.Coordinator) {
        self.coordinator = coordinator
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError()
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    // MARK: - Viewport coordinate helpers

    /// Scale factor from UV delta to screen pixels (X axis)
    private var uvToScreenScaleX: CGFloat {
        guard viewportSize.x > 0 else { return 0 }
        return bounds.width / CGFloat(viewportSize.x)
    }

    /// Scale factor from UV delta to screen pixels (Y axis)
    private var uvToScreenScaleY: CGFloat {
        guard viewportSize.y > 0 else { return 0 }
        return bounds.height / CGFloat(viewportSize.y)
    }

    private var center: CGPoint {
        let cx = (CGFloat(maskGeometry.centerX) - CGFloat(viewportOrigin.x)) / CGFloat(viewportSize.x) * bounds.width
        let cy = (CGFloat(maskGeometry.centerY) - CGFloat(viewportOrigin.y)) / CGFloat(viewportSize.y) * bounds.height
        return CGPoint(x: cx, y: cy)
    }

    private var angleRadians: CGFloat { maskGeometry.rotation * .pi / 180 }

    /// True semi-axes in screen points, decoded from the ACR oriented-corner box
    /// half-extents stored in the geometry (see EllipseMaskGeometry). The screen
    /// mapping is aspect-true, so the decode and all rotation happen directly in
    /// screen points — rotating in UV space before the anisotropic UV→screen
    /// scale would shear the ellipse by the image aspect ratio. Clamped so
    /// degenerate foreign values stay grabbable.
    private func trueScreenRadii(of geo: EllipseMaskGeometry) -> (x: CGFloat, y: CGFloat) {
        let theta = geo.rotation * .pi / 180
        let dx = geo.radiusX * uvToScreenScaleX
        let dy = geo.radiusY * uvToScreenScaleY
        let a = dx * cos(theta) + dy * sin(theta)
        let b = -dx * sin(theta) + dy * cos(theta)
        return (max(a, 2), max(b, 2))
    }

    /// Re-encode true screen-point semi-axes into the stored oriented-corner box
    /// half-extents (UV), using the rotation already set on `geo`.
    private func settingTrueScreenRadii(_ geo: EllipseMaskGeometry, x: CGFloat, y: CGFloat) -> EllipseMaskGeometry {
        var out = geo
        let theta = geo.rotation * .pi / 180
        out.radiusX = (x * cos(theta) - y * sin(theta)) / uvToScreenScaleX
        out.radiusY = (x * sin(theta) + y * cos(theta)) / uvToScreenScaleY
        return out
    }

    private var screenRadiusX: CGFloat { trueScreenRadii(of: maskGeometry).x }
    private var screenRadiusY: CGFloat { trueScreenRadii(of: maskGeometry).y }

    /// Editable analytic outline. Corner radius is normalized independently along both axes:
    /// 1 produces the exact ACR ellipse, 0 a rectangle, and intermediate values elliptical
    /// rounded corners. Scaling produces the feather guides around the same nominal shape.
    private func maskPath(radiusScale: CGFloat = 1) -> CGPath {
        let radiusX = screenRadiusX * radiusScale
        let radiusY = screenRadiusY * radiusScale
        let corner = CGFloat(maskGeometry.normalizedCornerRadius)
        let localPath = CGPath(
            roundedRect: CGRect(x: -radiusX, y: -radiusY,
                                width: radiusX * 2, height: radiusY * 2),
            cornerWidth: radiusX * corner,
            cornerHeight: radiusY * corner,
            transform: nil
        )
        let transform = CGAffineTransform(rotationAngle: angleRadians)
            .concatenating(CGAffineTransform(translationX: center.x, y: center.y))
        return localPath.copy(using: [transform]) ?? localPath
    }

    private func handlePosition(screenDx: CGFloat, screenDy: CGFloat) -> CGPoint {
        let cosR = cos(angleRadians)
        let sinR = sin(angleRadians)
        return CGPoint(
            x: screenDx * cosR - screenDy * sinR + center.x,
            y: screenDx * sinR + screenDy * cosR + center.y
        )
    }

    private var topHandle: CGPoint { handlePosition(screenDx: 0, screenDy: -screenRadiusY) }
    private var rightHandle: CGPoint { handlePosition(screenDx: screenRadiusX, screenDy: 0) }
    private var bottomHandle: CGPoint { handlePosition(screenDx: 0, screenDy: screenRadiusY) }
    private var leftHandle: CGPoint { handlePosition(screenDx: -screenRadiusX, screenDy: 0) }

    private var featherAxisEdgePoint: CGPoint {
        let local = MaskOverlayGeometryMath.nominalFeatherAxisPoint(
            screenRadiusX: screenRadiusX,
            screenRadiusY: screenRadiusY,
            normalizedCornerRadius: CGFloat(maskGeometry.normalizedCornerRadius)
        )
        return handlePosition(screenDx: local.x, screenDy: local.y)
    }

    private var featherHandle: CGPoint {
        let local = MaskOverlayGeometryMath.featherHandleLocalPoint(
            screenRadiusX: screenRadiusX,
            screenRadiusY: screenRadiusY,
            normalizedCornerRadius: CGFloat(maskGeometry.normalizedCornerRadius),
            feather: maskGeometry.feather
        )
        return handlePosition(screenDx: local.x, screenDy: local.y)
    }

    /// Point's offset from the mask center, unrotated into the analytic shape's local
    /// frame, in screen points.
    private func localScreenOffset(_ point: CGPoint) -> CGPoint {
        let cosR = cos(angleRadians)
        let sinR = sin(angleRadians)
        let dx = point.x - center.x
        let dy = point.y - center.y
        return CGPoint(x: dx * cosR + dy * sinR, y: -dx * sinR + dy * cosR)
    }

    private func isInRotationZone(_ point: CGPoint) -> Bool {
        guard screenRadiusX > 0, screenRadiusY > 0 else { return false }
        return shapeSignedDistance(point, expansion: 20) > 0
            && shapeSignedDistance(point, expansion: 84) <= 0
    }

    /// Rounded-box SDF in the normalized local frame, matching the edit shader. The zero
    /// contour is the visible mask edge; negative is inside and positive outside.
    private func shapeSignedDistance(_ point: CGPoint, expansion: CGFloat = 0) -> CGFloat {
        let radiusX = screenRadiusX + expansion
        let radiusY = screenRadiusY + expansion
        guard radiusX > 0, radiusY > 0 else { return .greatestFiniteMagnitude }
        let local = localScreenOffset(point)
        let corner = CGFloat(maskGeometry.normalizedCornerRadius)
        let qx = abs(local.x / radiusX) - (1 - corner)
        let qy = abs(local.y / radiusY) - (1 - corner)
        let outside = hypot(max(qx, 0), max(qy, 0))
        return outside + min(max(qx, qy), 0) - corner
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        guard viewportSize.x > 0, viewportSize.y > 0 else { return }

        // Helper: dark halo underneath white stroke so outlines remain crisp over bright highlights
        // (e.g. moon, snow, sky).
        func strokeHighContrast(
            _ path: CGPath,
            whiteAlpha: CGFloat,
            lineWidth: CGFloat,
            dash: [CGFloat] = []
        ) {
            ctx.saveGState()
            ctx.setLineDash(phase: 0, lengths: dash)
            ctx.addPath(path)
            ctx.setStrokeColor(CGColor(gray: 0, alpha: 0.45 * whiteAlpha))
            ctx.setLineWidth(lineWidth + 1.5)
            ctx.strokePath()

            ctx.addPath(path)
            ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: whiteAlpha))
            ctx.setLineWidth(lineWidth)
            ctx.strokePath()
            ctx.restoreGState()
        }

        // Editable nominal shape. With feathering this is the Gaussian's 10%-coverage contour,
        // not a finite cutoff; the tail continues outside it.
        strokeHighContrast(maskPath(), whiteAlpha: 0.85, lineWidth: 1.5)

        // Full-strength inner feather boundary (dashed).
        let isAdjustingFeather = coordinator?.isDragging == true && coordinator?.dragType == .adjustFeather
        let isFeatherHighlighted = isAdjustingFeather || coordinator?.isHoveringFeatherHandle == true
        let featherNorm = maskGeometry.feather / 100.0
        if featherNorm > 0.01 {
            let innerScale = max(1.0 - featherNorm, 0.0)
            if innerScale > 0.05 {
                strokeHighContrast(
                    maskPath(radiusScale: innerScale),
                    whiteAlpha: isFeatherHighlighted ? 0.90 : 0.55,
                    lineWidth: isFeatherHighlighted ? 1.25 : 0.75,
                    dash: [4, 4]
                )
            }

            // A faint 1%-coverage guide communicates that the feather extends beyond the handles.
            let tailScale = innerScale + sqrt(2.0) * featherNorm
            strokeHighContrast(
                maskPath(radiusScale: tailScale),
                whiteAlpha: isFeatherHighlighted ? 0.55 : 0.35,
                lineWidth: 0.75,
                dash: [2, 4]
            )
        }

        // Subtle radial tether connecting the nominal boundary to the on-screen feather handle.
        let featherPos = featherHandle
        let featherEdgePos = featherAxisEdgePoint
        if hypot(featherEdgePos.x - featherPos.x, featherEdgePos.y - featherPos.y) > 4 {
            let tether = CGMutablePath()
            tether.move(to: featherEdgePos)
            tether.addLine(to: featherPos)
            strokeHighContrast(
                tether,
                whiteAlpha: isFeatherHighlighted ? 0.75 : 0.32,
                lineWidth: isFeatherHighlighted ? 1.0 : 0.75,
                dash: [2, 3]
            )
        }

        // Center dot (dark halo + white core)
        let c = center
        ctx.setFillColor(CGColor(gray: 0, alpha: 0.45))
        ctx.fillEllipse(in: CGRect(x: c.x - 4, y: c.y - 4, width: 8, height: 8))
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: c.x - 3, y: c.y - 3, width: 6, height: 6))

        // Edge resize handles (circular)
        for pos in [topHandle, rightHandle, bottomHandle, leftHandle] {
            let handleRect = CGRect(
                x: pos.x - handleSize / 2,
                y: pos.y - handleSize / 2,
                width: handleSize,
                height: handleSize
            )
            ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
            ctx.fillEllipse(in: handleRect)
            ctx.setStrokeColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.55))
            ctx.setLineWidth(1.0)
            ctx.strokeEllipse(in: handleRect)
        }

        // On-screen feather handle (high-contrast diamond along the 45° inner feather axis)
        let diamondRadius: CGFloat = isFeatherHighlighted ? 6.0 : 5.2
        let diamondPath = CGMutablePath()
        diamondPath.move(to: CGPoint(x: featherPos.x, y: featherPos.y - diamondRadius))
        diamondPath.addLine(to: CGPoint(x: featherPos.x + diamondRadius, y: featherPos.y))
        diamondPath.addLine(to: CGPoint(x: featherPos.x, y: featherPos.y + diamondRadius))
        diamondPath.addLine(to: CGPoint(x: featherPos.x - diamondRadius, y: featherPos.y))
        diamondPath.closeSubpath()

        ctx.saveGState()
        ctx.addPath(diamondPath)
        ctx.setStrokeColor(CGColor(gray: 0, alpha: 0.55))
        ctx.setLineWidth(3.0)
        ctx.setLineJoin(.round)
        ctx.strokePath()

        ctx.addPath(diamondPath)
        ctx.setFillColor(
            isFeatherHighlighted
                ? CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.95)
                : CGColor(gray: 0.12, alpha: 0.72)
        )
        ctx.fillPath()

        ctx.addPath(diamondPath)
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.setLineWidth(1.5)
        ctx.setLineJoin(.round)
        ctx.strokePath()

        let dotRadius: CGFloat = 1.5
        ctx.setFillColor(
            isFeatherHighlighted
                ? CGColor(gray: 0, alpha: 0.75)
                : CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.95)
        )
        ctx.fillEllipse(in: CGRect(
            x: featherPos.x - dotRadius,
            y: featherPos.y - dotRadius,
            width: dotRadius * 2,
            height: dotRadius * 2
        ))
        ctx.restoreGState()

        // Live HUD readout while rotating or adjusting feather
        func drawReadoutBadge(_ label: String) {
            let text = label as NSString
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
                .foregroundColor: NSColor.white,
            ]
            let textSize = text.size(withAttributes: attributes)
            let padding = CGSize(width: 8, height: 4)
            let badgeRect = CGRect(
                x: c.x - textSize.width / 2 - padding.width,
                y: c.y + 16,
                width: textSize.width + padding.width * 2,
                height: textSize.height + padding.height * 2
            )
            let badge = CGPath(
                roundedRect: badgeRect,
                cornerWidth: 5, cornerHeight: 5,
                transform: nil
            )
            ctx.addPath(badge)
            ctx.setFillColor(CGColor(gray: 0, alpha: 0.65))
            ctx.fillPath()
            text.draw(
                at: CGPoint(x: badgeRect.minX + padding.width, y: badgeRect.minY + padding.height),
                withAttributes: attributes
            )
        }

        if coordinator?.isDragging == true, coordinator?.dragType == .rotate {
            drawReadoutBadge(
                maskGeometry.rotation.formatted(.number.precision(.fractionLength(1)).grouping(.never)) + "°"
            )
        } else if isAdjustingFeather {
            drawReadoutBadge("Feather \(Int(maskGeometry.feather.rounded()))")
        }
    }

    // MARK: - Hit testing

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard viewportSize.x > 0, viewportSize.y > 0 else { return nil }

        // Check handle hit areas first (resize handles + on-screen feather handle)
        for pos in [topHandle, rightHandle, bottomHandle, leftHandle, featherHandle] {
            let dx = local.x - pos.x
            let dy = local.y - pos.y
            if dx * dx + dy * dy <= handleHitRadius * handleHitRadius {
                return self
            }
        }

        // Check inside analytic shape (move)
        if shapeSignedDistance(local) <= 0 {
            return self
        }

        // Check rotation zone
        if isInRotationZone(local) {
            return self
        }

        return nil
    }

    // MARK: - Mouse tracking for rotation & feather cursors

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas {
            removeTrackingArea(area)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInActiveApp],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
    }

    private func updateCursorMode(_ mode: MaskOverlayRepresentable.Coordinator.CursorMode) {
        guard let coordinator, coordinator.cursorMode != mode else { return }
        coordinator.cursorMode = mode
        switch mode {
        case .arrow:
            NSCursor.arrow.set()
        case .rotate:
            rotateCursor.set()
        case .feather:
            NSCursor.pointingHand.set()
        }
    }

    override func mouseMoved(with event: NSEvent) {
        guard let coordinator, !coordinator.isDragging else { return }
        let location = convert(event.locationInWindow, from: nil)
        let hoveringFeather = determineDragType(at: location) == .adjustFeather
        if coordinator.isHoveringFeatherHandle != hoveringFeather {
            coordinator.isHoveringFeatherHandle = hoveringFeather
            needsDisplay = true
        }
        if hoveringFeather {
            updateCursorMode(.feather)
        } else if isInRotationZone(location) {
            updateCursorMode(.rotate)
        } else {
            updateCursorMode(.arrow)
        }
    }

    override func mouseExited(with event: NSEvent) {
        guard let coordinator else { return }
        if coordinator.isHoveringFeatherHandle {
            coordinator.isHoveringFeatherHandle = false
            needsDisplay = true
        }
        updateCursorMode(.arrow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil, let coordinator {
            coordinator.isHoveringFeatherHandle = false
            updateCursorMode(.arrow)
            if coordinator.isDragging {
                coordinator.isDragging = false
                coordinator.dragStartGeometry = nil
                coordinator.dragType = .none
                coordinator.onCommit?()
            }
        }
    }

    // MARK: - Mouse event handling

    override func mouseDown(with event: NSEvent) {
        guard let coordinator else { return }
        let location = convert(event.locationInWindow, from: nil)
        coordinator.mouseDownLocation = location

        // Determine drag type by priority: handles > move (inside shape) > rotate
        let dragType = determineDragType(at: location)
        guard dragType != .none else {
            super.mouseDown(with: event)
            return
        }

        coordinator.isDragging = true
        coordinator.dragType = dragType
        coordinator.dragStartGeometry = maskGeometry

        if dragType == .rotate {
            // Store the initial atan2 angle for rotation
            let cx = center.x
            let cy = center.y
            coordinator.rotationStartAngle = atan2(location.y - cy, location.x - cx)
        } else if dragType == .adjustFeather {
            needsDisplay = true
        }

        coordinator.onStart?()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let coordinator, coordinator.isDragging,
              let startGeo = coordinator.dragStartGeometry else { return }
        let location = convert(event.locationInWindow, from: nil)

        if coordinator.dragType == .rotate {
            // Rotation: compute angle delta from start
            let cx = center.x
            let cy = center.y
            let currentAngle = atan2(location.y - cy, location.x - cx)
            let deltaDegrees = (currentAngle - coordinator.rotationStartAngle) * 180.0 / .pi

            var newAngle = startGeo.rotation + deltaDegrees
            newAngle = newAngle.truncatingRemainder(dividingBy: 360)
            if newAngle > 180 { newAngle -= 360 }
            if newAngle <= -180 { newAngle += 360 }

            // Canonicalize into ACR's (−45°, 45°] range, swapping the shape
            // axes per quarter turn — ACR's decoder renders nothing for angles
            // outside this range, and its own files always store the canonical
            // form. The displayed analytic shape is identical either way.
            var radii = trueScreenRadii(of: startGeo)
            let quarterTurns = (newAngle / 90).rounded()
            newAngle -= quarterTurns * 90
            if !Int(quarterTurns).isMultiple(of: 2) {
                radii = (x: radii.y, y: radii.x)
            }

            // Rotation keeps the true semi-axes fixed; the stored corner
            // half-extents change with the angle, so re-encode them.
            var geo = startGeo
            geo.rotation = newAngle
            geo = settingTrueScreenRadii(geo, x: radii.x, y: radii.y)
            maskGeometry = geo
            needsDisplay = true
            coordinator.onChange?(geo)
        } else {
            // Move/resize: compute cumulative translation
            let translation = CGSize(
                width: location.x - coordinator.mouseDownLocation.x,
                height: location.y - coordinator.mouseDownLocation.y
            )
            let newGeo = computeDrag(startGeometry: startGeo, translation: translation, dragType: coordinator.dragType)
            maskGeometry = newGeo
            needsDisplay = true
            coordinator.onChange?(newGeo)
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard let coordinator, coordinator.isDragging else { return }
        coordinator.isDragging = false
        coordinator.dragStartGeometry = nil
        coordinator.dragType = .none
        needsDisplay = true
        coordinator.onCommit?()
    }

    // MARK: - Drag type determination

    private func determineDragType(at point: CGPoint) -> DragType {
        // Check handles (highest priority), picking the closest handle within hit radius
        // so compact masks remain cleanly controllable.
        let handles: [(CGPoint, DragType)] = [
            (topHandle, .resizeTop),
            (rightHandle, .resizeRight),
            (bottomHandle, .resizeBottom),
            (leftHandle, .resizeLeft),
            (featherHandle, .adjustFeather),
        ]
        var bestHandle: (type: DragType, distSq: CGFloat)?
        let maxDistSq = handleHitRadius * handleHitRadius
        for (pos, type) in handles {
            let dx = point.x - pos.x
            let dy = point.y - pos.y
            let distSq = dx * dx + dy * dy
            if distSq <= maxDistSq {
                if bestHandle == nil || distSq < bestHandle!.distSq {
                    bestHandle = (type, distSq)
                }
            }
        }
        if let bestHandle {
            return bestHandle.type
        }

        // Check inside analytic shape (move)
        if shapeSignedDistance(point) <= 0 {
            return .move
        }

        // Check rotation zone
        if isInRotationZone(point) {
            return .rotate
        }

        return .none
    }

    // MARK: - Drag computation

    private func computeDrag(startGeometry: EllipseMaskGeometry, translation: CGSize, dragType: DragType) -> EllipseMaskGeometry {
        let cosR = cos(startGeometry.rotation * .pi / 180)
        let sinR = sin(startGeometry.rotation * .pi / 180)
        // Resize projections happen in screen space (where the rotation is rigid)
        // on the DECODED true radii; the result re-encodes into the stored corner
        // half-extents. Shift-uniform applies the same screen delta to both axes
        // so a screen circle stays a circle.
        let projX = translation.width * cosR + translation.height * sinR
        let projY = -translation.width * sinR + translation.height * cosR
        let start = trueScreenRadii(of: startGeometry)

        let uniform = NSEvent.modifierFlags.contains(.shift)

        switch dragType {
        case .move:
            var geo = startGeometry
            geo.centerX = startGeometry.centerX + translation.width / uvToScreenScaleX
            geo.centerY = startGeometry.centerY + translation.height / uvToScreenScaleY
            return geo

        case .resizeTop:
            return settingTrueScreenRadii(
                startGeometry,
                x: uniform ? max(start.x - projY, 2) : start.x,
                y: max(start.y - projY, 2)
            )

        case .resizeBottom:
            return settingTrueScreenRadii(
                startGeometry,
                x: uniform ? max(start.x + projY, 2) : start.x,
                y: max(start.y + projY, 2)
            )

        case .resizeRight:
            return settingTrueScreenRadii(
                startGeometry,
                x: max(start.x + projX, 2),
                y: uniform ? max(start.y + projX, 2) : start.y
            )

        case .resizeLeft:
            return settingTrueScreenRadii(
                startGeometry,
                x: max(start.x - projX, 2),
                y: uniform ? max(start.y - projX, 2) : start.y
            )

        case .adjustFeather:
            var geo = startGeometry
            geo.feather = MaskOverlayGeometryMath.featherAfterDrag(
                startFeather: startGeometry.feather,
                localDelta: CGPoint(x: projX, y: projY),
                screenRadiusX: start.x,
                screenRadiusY: start.y,
                normalizedCornerRadius: CGFloat(startGeometry.normalizedCornerRadius)
            )
            return geo

        case .rotate, .none:
            return startGeometry
        }
    }
}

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
