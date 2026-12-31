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
        guard uvToScreenScaleX > 0, uvToScreenScaleY > 0 else { return geo }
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
            drawReadoutBadge(String(localized: "Feather \(Int(maskGeometry.feather.rounded()))", comment: "Mask feather readout"))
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
            guard uvToScreenScaleX > 0, uvToScreenScaleY > 0 else { return startGeometry }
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
