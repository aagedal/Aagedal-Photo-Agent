import SwiftUI

/// Pure hover/drag hit-target resolution for the Develop crop overlay so cursor feedback
/// matches every interactive region (corners, full edges, interior move, exterior rotate).
nonisolated enum CropOverlayCursorTarget: Equatable, Sendable {
    case cornerTopLeft
    case cornerTopRight
    case cornerBottomLeft
    case cornerBottomRight
    case edgeTop
    case edgeBottom
    case edgeLeft
    case edgeRight
    case insideMove
    case outsideRotate

    static let handleHitRadius: CGFloat = 14

    static func resolve(
        location: CGPoint,
        in rect: CGRect,
        handleHitRadius: CGFloat = handleHitRadius
    ) -> Self {
        let corners: [(Self, CGPoint)] = [
            (.cornerTopLeft, CGPoint(x: rect.minX, y: rect.minY)),
            (.cornerTopRight, CGPoint(x: rect.maxX, y: rect.minY)),
            (.cornerBottomLeft, CGPoint(x: rect.minX, y: rect.maxY)),
            (.cornerBottomRight, CGPoint(x: rect.maxX, y: rect.maxY)),
        ]
        let radiusSq = handleHitRadius * handleHitRadius
        var nearestCorner: (target: Self, distSq: CGFloat)?
        for (target, point) in corners {
            let dx = location.x - point.x
            let dy = location.y - point.y
            let distSq = dx * dx + dy * dy
            if distSq <= radiusSq {
                if nearestCorner == nil || distSq < nearestCorner!.distSq {
                    nearestCorner = (target, distSq)
                }
            }
        }
        if let nearestCorner {
            return nearestCorner.target
        }

        var nearestEdge: (target: Self, dist: CGFloat)?
        let inHorizontalSpan = location.x >= rect.minX && location.x <= rect.maxX
        let inVerticalSpan = location.y >= rect.minY && location.y <= rect.maxY

        if inHorizontalSpan {
            let topDist = abs(location.y - rect.minY)
            if topDist <= handleHitRadius {
                nearestEdge = (.edgeTop, topDist)
            }
            let bottomDist = abs(location.y - rect.maxY)
            if bottomDist <= handleHitRadius, nearestEdge == nil || bottomDist < nearestEdge!.dist {
                nearestEdge = (.edgeBottom, bottomDist)
            }
        }
        if inVerticalSpan {
            let leftDist = abs(location.x - rect.minX)
            if leftDist <= handleHitRadius, nearestEdge == nil || leftDist < nearestEdge!.dist {
                nearestEdge = (.edgeLeft, leftDist)
            }
            let rightDist = abs(location.x - rect.maxX)
            if rightDist <= handleHitRadius, nearestEdge == nil || rightDist < nearestEdge!.dist {
                nearestEdge = (.edgeRight, rightDist)
            }
        }
        if let nearestEdge {
            return nearestEdge.target
        }

        if rect.contains(location) {
            return .insideMove
        }
        return .outsideRotate
    }
}

struct CropOverlayView: View {
    let imageRect: CGRect
    let viewSize: CGSize
    let crop: NormalizedCropRegion
    let angle: Double
    let aspectRatio: CropAspectRatio
    let imageAspectRatio: Double
    let onChange: (NormalizedCropRegion) -> Void
    let onAngleChange: (Double) -> Void
    let onCommit: () -> Void
    var onAspectRatioOverride: ((CropAspectRatio) -> Void)?

    @Environment(\.suppressesEditCursorOverlays) private var suppressesEditCursorOverlays

    @State private var interactionStartCrop: NormalizedCropRegion?
    @State private var interactionStartAngle: Double?
    @State private var interactionStartViewRect: CGRect?
    @State private var gestureImageRect: CGRect?
    @State private var activeDragCursor: CropOverlayCursorTarget?
    @State private var lastHoverLocation: CGPoint?
    @State private var commandUsedDuringResize = false

    // MARK: - Rotation cursor

    nonisolated(unsafe) private static let rotateCursor: NSCursor = {
        let size: CGFloat = 24
        let img = NSImage(size: NSSize(width: size, height: size), flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let c = CGPoint(x: size / 2, y: size / 2)
            let r: CGFloat = 8

            // 288° arc with 72° gap centered at top (pi/2)
            let halfGap: CGFloat = .pi / 5
            let arcStart = .pi / 2 + halfGap  // 126°
            let arcEnd = .pi / 2 - halfGap    // 54°

            // CCW from 126° to 54° is the long way around (288°)
            ctx.setStrokeColor(CGColor(gray: 0, alpha: 0.55))
            ctx.setLineWidth(3.5)
            ctx.setLineCap(.round)
            ctx.addArc(center: c, radius: r, startAngle: arcStart, endAngle: arcEnd, clockwise: false)
            ctx.strokePath()

            ctx.setStrokeColor(CGColor(gray: 1, alpha: 1))
            ctx.setLineWidth(1.5)
            ctx.addArc(center: c, radius: r, startAngle: arcStart, endAngle: arcEnd, clockwise: false)
            ctx.strokePath()

            // Arrowheads pointing into the gap (toward 90°)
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
            // At 126°: CW tangent (toward 90°) = (sin θ, -cos θ)
            drawArrow(atAngle: arcStart, tangentX: sin(arcStart), tangentY: -cos(arcStart))
            // At 54°: CCW tangent (toward 90°) = (-sin θ, cos θ)
            drawArrow(atAngle: arcEnd, tangentX: -sin(arcEnd), tangentY: cos(arcEnd))

            return true
        }
        return NSCursor(image: img, hotSpot: NSPoint(x: size / 2, y: size / 2))
    }()

    private enum HandleKind: Hashable {
        case topLeft, top, topRight
        case left, right
        case bottomLeft, bottom, bottomRight

        var movesHorizontal: Int {
            switch self {
            case .topLeft, .left, .bottomLeft: return -1
            case .topRight, .right, .bottomRight: return 1
            case .top, .bottom: return 0
            }
        }

        var movesVertical: Int {
            switch self {
            case .topLeft, .top, .topRight: return -1
            case .bottomLeft, .bottom, .bottomRight: return 1
            case .left, .right: return 0
            }
        }

        var isCorner: Bool { movesHorizontal != 0 && movesVertical != 0 }

        var cursorTarget: CropOverlayCursorTarget {
            switch self {
            case .topLeft: return .cornerTopLeft
            case .top: return .edgeTop
            case .topRight: return .cornerTopRight
            case .left: return .edgeLeft
            case .right: return .edgeRight
            case .bottomLeft: return .cornerBottomLeft
            case .bottom: return .edgeBottom
            case .bottomRight: return .cornerBottomRight
            }
        }
    }

    private func cursor(for target: CropOverlayCursorTarget, isDragging: Bool) -> NSCursor {
        switch target {
        case .cornerTopLeft:
            return NSCursor.frameResize(position: .topLeft, directions: .all)
        case .cornerTopRight:
            return NSCursor.frameResize(position: .topRight, directions: .all)
        case .cornerBottomLeft:
            return NSCursor.frameResize(position: .bottomLeft, directions: .all)
        case .cornerBottomRight:
            return NSCursor.frameResize(position: .bottomRight, directions: .all)
        case .edgeTop:
            return NSCursor.frameResize(position: .top, directions: .all)
        case .edgeBottom:
            return NSCursor.frameResize(position: .bottom, directions: .all)
        case .edgeLeft:
            return NSCursor.frameResize(position: .left, directions: .all)
        case .edgeRight:
            return NSCursor.frameResize(position: .right, directions: .all)
        case .insideMove:
            return isDragging ? .closedHand : .openHand
        case .outsideRotate:
            return Self.rotateCursor
        }
    }

    private func updateHoverCursor(for location: CGPoint?, in rect: CGRect) {
        guard !suppressesEditCursorOverlays else { return }
        if let dragTarget = activeDragCursor {
            cursor(for: dragTarget, isDragging: true).set()
            return
        }
        guard let location else {
            NSCursor.arrow.set()
            return
        }
        let target = CropOverlayCursorTarget.resolve(location: location, in: rect)
        cursor(for: target, isDragging: false).set()
    }

    private var normalizedCrop: NormalizedCropRegion {
        crop
    }

    /// Returns the locked image rect during resize, or the live image rect otherwise.
    private var activeImageRect: CGRect {
        gestureImageRect ?? imageRect
    }

    /// The effective aspect ratio for the current mode. Returns width/height in normalized
    /// image coordinates, or nil if unconstrained.
    private var effectiveRatio: Double? {
        if aspectRatio == .original {
            return imageAspectRatio > 0 ? imageAspectRatio : nil
        }
        return aspectRatio.value
    }

    // MARK: - View-space computed properties

    /// The rotation angle in radians (image is rotated by -angle, so view rotation is -angle).
    private var viewRotationRadians: Double {
        -angle * Double.pi / 180.0
    }

    /// The straight crop rectangle in view coordinates.
    /// The image is displayed rotated by -angle degrees. The crop rectangle stays upright on
    /// screen: we rotate its center offset from the image center by the image rotation, and
    /// use its stored (upright) dimensions directly.
    private var viewCropRect: CGRect {
        let nc = normalizedCrop
        let ir = activeImageRect
        let A = viewRotationRadians
        let cosA = cos(A)
        let sinA = sin(A)

        // Crop center offset from image center in image-rect pixel units
        let imgCX = (nc.centerX - 0.5) * ir.width
        let imgCY = (nc.centerY - 0.5) * ir.height

        // Rotate center offset to view space
        let viewCX = imgCX * cosA - imgCY * sinA + ir.midX
        let viewCY = imgCX * sinA + imgCY * cosA + ir.midY

        // The stored region is the upright crop rectangle — dimensions map directly.
        let actualW = nc.width * ir.width
        let actualH = nc.height * ir.height

        return CGRect(
            x: viewCX - actualW / 2,
            y: viewCY - actualH / 2,
            width: max(2, actualW),
            height: max(2, actualH)
        )
    }

    /// The 4 corners of the original (unrotated) image outline, rotated into view space.
    /// Used for the image boundary stroke.
    private var rotatedImageCorners: [CGPoint] {
        let ir = activeImageRect
        let A = viewRotationRadians
        let cosA = cos(A)
        let sinA = sin(A)
        let hw = ir.width * 0.5
        let hh = ir.height * 0.5
        let cx = ir.midX
        let cy = ir.midY

        let offsets: [(Double, Double)] = [(-1, -1), (1, -1), (1, 1), (-1, 1)]
        return offsets.map { (sx, sy) in
            let lx = sx * hw
            let ly = sy * hh
            return CGPoint(
                x: lx * cosA - ly * sinA + cx,
                y: lx * sinA + ly * cosA + cy
            )
        }
    }

    // MARK: - Body

    var body: some View {
        let rect = viewCropRect
        let corners = rotatedImageCorners

        ZStack {
            // Dimming: entire view with straight crop cutout
            Path { path in
                path.addRect(CGRect(origin: .zero, size: viewSize))
                path.addRect(rect)
            }
            .fill(Color(red: 0.10, green: 0.10, blue: 0.10).opacity(0.70), style: FillStyle(eoFill: true))

            // Image boundary stroke — subtle line showing rotated image edges
            Path { path in
                if let first = corners.first {
                    path.move(to: first)
                    for corner in corners.dropFirst() {
                        path.addLine(to: corner)
                    }
                    path.closeSubpath()
                }
            }
            .stroke(Color.white.opacity(0.25), lineWidth: 1)

            // Crop border — straight rectangle
            Rectangle()
                .stroke(Color.white, lineWidth: 2)
                .frame(width: rect.width, height: rect.height)
                .position(x: rect.midX, y: rect.midY)

            // Nine-part composition grid: stronger rule-of-thirds guides with two finer
            // subdivisions inside each third.
            compositionGrid(in: rect)

            // Rotation gesture area — full view, behind move area and handles
            Color.clear
                .contentShape(Rectangle())
                .gesture(rotationGesture(center: CGPoint(x: rect.midX, y: rect.midY)))

            // Move gesture area — straight rectangle
            Rectangle()
                .fill(.clear)
                .frame(width: rect.width, height: rect.height)
                .contentShape(Rectangle())
                .position(x: rect.midX, y: rect.midY)
                .gesture(moveGesture())

            // Resize handles: edge handles first, corner handles on top so corners always win hit-testing.
            ForEach(
                [
                    HandleKind.top, HandleKind.left, HandleKind.right, HandleKind.bottom,
                    HandleKind.topLeft, HandleKind.topRight, HandleKind.bottomLeft, HandleKind.bottomRight,
                ],
                id: \.self
            ) { handle in
                cropHandle(for: handle, in: rect)
            }
        }
        .coordinateSpace(name: "cropOverlay")
        .onContinuousHover(coordinateSpace: .local) { phase in
            switch phase {
            case .active(let location):
                lastHoverLocation = location
                updateHoverCursor(for: location, in: rect)
            case .ended:
                lastHoverLocation = nil
                if activeDragCursor == nil, !suppressesEditCursorOverlays {
                    NSCursor.arrow.set()
                }
            }
        }
        .onChange(of: suppressesEditCursorOverlays) { _, suppressed in
            if !suppressed, activeDragCursor == nil, let location = lastHoverLocation {
                updateHoverCursor(for: location, in: rect)
            }
        }
        .onChange(of: rect) { _, newRect in
            if activeDragCursor == nil, let location = lastHoverLocation {
                updateHoverCursor(for: location, in: newRect)
            }
        }
        .onDisappear {
            activeDragCursor = nil
            lastHoverLocation = nil
            if !suppressesEditCursorOverlays {
                NSCursor.arrow.set()
            }
        }
    }

    // MARK: - Handles

    @ViewBuilder
    private func cropHandle(for kind: HandleKind, in rect: CGRect) -> some View {
        let point = handlePoint(for: kind, in: rect)
        if kind.isCorner {
            cornerBracket(for: kind, in: rect)
                .gesture(resizeGesture(for: kind))
        } else {
            edgeHandle(for: kind, at: point, in: rect)
                .gesture(resizeGesture(for: kind))
        }
    }

    private func handlePoint(for kind: HandleKind, in rect: CGRect) -> CGPoint {
        let fx: Double
        switch kind.movesHorizontal {
        case -1: fx = rect.minX
        case 1: fx = rect.maxX
        default: fx = rect.midX
        }
        let fy: Double
        switch kind.movesVertical {
        case -1: fy = rect.minY
        case 1: fy = rect.maxY
        default: fy = rect.midY
        }
        return CGPoint(x: fx, y: fy)
    }

    @ViewBuilder
    private func cornerBracket(for kind: HandleKind, in rect: CGRect) -> some View {
        let armLength = min(16.0, min(rect.width, rect.height) * 0.15)
        let corner = handlePoint(for: kind, in: rect)
        let hDir = Double(kind.movesHorizontal)
        let vDir = Double(kind.movesVertical)

        // Arm endpoints extending inward from the corner
        let hPoint = CGPoint(x: corner.x - hDir * armLength, y: corner.y)
        let vPoint = CGPoint(x: corner.x, y: corner.y - vDir * armLength)

        ZStack {
            Path { path in
                path.move(to: hPoint)
                path.addLine(to: corner)
                path.addLine(to: vPoint)
            }
            .stroke(Color.white, style: StrokeStyle(lineWidth: 3.5, lineCap: .square))

            // Invisible hit area
            Circle()
                .fill(Color.clear)
                .frame(width: 28, height: 28)
                .contentShape(Circle())
                .position(corner)
        }
    }

    @ViewBuilder
    private func edgeHandle(for kind: HandleKind, at point: CGPoint, in rect: CGRect) -> some View {
        let isVerticalEdge = kind == .left || kind == .right
        let hitBand = CropOverlayCursorTarget.handleHitRadius * 2
        let hitWidth = isVerticalEdge ? hitBand : max(hitBand, rect.width)
        let hitHeight = isVerticalEdge ? max(hitBand, rect.height) : hitBand
        ZStack {
            RoundedRectangle(cornerRadius: 2)
                .fill(.white)
                .frame(
                    width: isVerticalEdge ? 4 : 24,
                    height: isVerticalEdge ? 24 : 4
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 2)
                        .stroke(Color.black.opacity(0.5), lineWidth: 0.5)
                )

            // Invisible hit area spanning the full edge between the corner handles
            Rectangle()
                .fill(Color.clear)
                .frame(width: hitWidth, height: hitHeight)
                .contentShape(Rectangle())
        }
        .position(point)
    }

    @ViewBuilder
    private func compositionGrid(in rect: CGRect) -> some View {
        ZStack {
            // Fine ninths retain the previous rule-of-thirds line weight.
            Path { path in
                for division in [1, 2, 4, 5, 7, 8] {
                    let fraction = CGFloat(division) / 9
                    let x = rect.minX + rect.width * fraction
                    let y = rect.minY + rect.height * fraction
                    path.move(to: CGPoint(x: x, y: rect.minY))
                    path.addLine(to: CGPoint(x: x, y: rect.maxY))
                    path.move(to: CGPoint(x: rect.minX, y: y))
                    path.addLine(to: CGPoint(x: rect.maxX, y: y))
                }
            }
            .stroke(Color.white.opacity(0.35), lineWidth: 0.5)

            // Primary thirds remain the dominant composition guides.
            Path { path in
                for division in [1, 2] {
                    let fraction = CGFloat(division) / 3
                    let x = rect.minX + rect.width * fraction
                    let y = rect.minY + rect.height * fraction
                    path.move(to: CGPoint(x: x, y: rect.minY))
                    path.addLine(to: CGPoint(x: x, y: rect.maxY))
                    path.move(to: CGPoint(x: rect.minX, y: y))
                    path.addLine(to: CGPoint(x: rect.maxX, y: y))
                }
            }
            .stroke(Color.white.opacity(0.45), lineWidth: 1)
        }
    }

    // MARK: - Gestures

    private func moveGesture() -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named("cropOverlay"))
            .onChanged { value in
                if activeDragCursor != .insideMove {
                    activeDragCursor = .insideMove
                }
                if !suppressesEditCursorOverlays {
                    cursor(for: .insideMove, isDragging: true).set()
                }
                let ir = activeImageRect
                guard ir.width > 0, ir.height > 0 else { return }
                let start = interactionStartCrop ?? normalizedCrop
                interactionStartCrop = start

                // View-space drag delta -> inverse rotate to image-space delta
                let viewDX = Double(value.translation.width)
                let viewDY = Double(value.translation.height)
                let A = viewRotationRadians
                let cosA = cos(A)
                let sinA = sin(A)
                let imgDX = viewDX * cosA + viewDY * sinA
                let imgDY = -viewDX * sinA + viewDY * cosA
                let dx = imgDX / ir.width
                let dy = imgDY / ir.height

                let ar = ir.width / ir.height
                let newCX = start.centerX + dx
                let newCY = start.centerY + dy
                let halfW = start.width * 0.5
                let halfH = start.height * 0.5
                let moved = NormalizedCropRegion(
                    top: newCY - halfH,
                    left: newCX - halfW,
                    bottom: newCY + halfH,
                    right: newCX + halfW
                ).centerClampedForRotation(angleDegrees: angle, aspectRatio: ar)
                onChange(moved)
            }
            .onEnded { value in
                interactionStartCrop = nil
                activeDragCursor = nil
                let endLocation = CGRect(origin: .zero, size: viewSize).contains(value.location)
                    ? value.location
                    : nil
                lastHoverLocation = endLocation
                onCommit()
                updateHoverCursor(for: endLocation, in: viewCropRect)
            }
    }

    private func resizeGesture(for kind: HandleKind) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named("cropOverlay"))
            .onChanged { value in
                let dragTarget = kind.cursorTarget
                if activeDragCursor != dragTarget {
                    activeDragCursor = dragTarget
                }
                if !suppressesEditCursorOverlays {
                    cursor(for: dragTarget, isDragging: true).set()
                }
                let ir = activeImageRect
                guard ir.width > 0, ir.height > 0 else { return }

                if interactionStartCrop == nil {
                    interactionStartCrop = normalizedCrop
                    // Lock image rect at gesture start to prevent re-centering during resize
                    gestureImageRect = imageRect
                    interactionStartViewRect = viewCropRect
                }

                guard let startViewRect = interactionStartViewRect else { return }

                let dvx = Double(value.translation.width)
                let dvy = Double(value.translation.height)
                let symmetric = NSEvent.modifierFlags.contains(.option)
                let shiftHeld = NSEvent.modifierFlags.contains(.shift)
                let mh = Double(kind.movesHorizontal)
                let mv = Double(kind.movesVertical)

                var newRect: CGRect

                if symmetric {
                    // Center-anchored: resize equally from center
                    let newHalfW = Swift.max(1, startViewRect.width / 2 + mh * dvx)
                    let newHalfH = Swift.max(1, startViewRect.height / 2 + mv * dvy)
                    newRect = CGRect(
                        x: startViewRect.midX - newHalfW,
                        y: startViewRect.midY - newHalfH,
                        width: newHalfW * 2,
                        height: newHalfH * 2
                    )
                } else {
                    // Opposite corner/edge anchored
                    var minX = startViewRect.minX
                    var minY = startViewRect.minY
                    var maxX = startViewRect.maxX
                    var maxY = startViewRect.maxY

                    if mh < 0 { minX += dvx }
                    else if mh > 0 { maxX += dvx }

                    if mv < 0 { minY += dvy }
                    else if mv > 0 { maxY += dvy }

                    // Ensure valid rect if user drags past opposite corner
                    if minX > maxX { swap(&minX, &maxX) }
                    if minY > maxY { swap(&minY, &maxY) }

                    newRect = CGRect(
                        x: minX,
                        y: minY,
                        width: Swift.max(2, maxX - minX),
                        height: Swift.max(2, maxY - minY)
                    )
                }

                // Determine if aspect ratio should be enforced
                let commandHeld = NSEvent.modifierFlags.contains(.command)
                if commandHeld { commandUsedDuringResize = true }

                let lockedRatio: Double?
                if commandHeld {
                    // Command overrides: free crop regardless of aspect ratio setting
                    lockedRatio = nil
                } else if let r = effectiveRatio {
                    lockedRatio = r
                } else if shiftHeld {
                    // Shift in free mode: lock to current crop ratio
                    lockedRatio = startViewRect.height > 0 ? startViewRect.width / startViewRect.height : nil
                } else {
                    lockedRatio = nil
                }

                if let ratio = lockedRatio, ratio > 0 {
                    let w = newRect.width
                    let h = newRect.height

                    if kind.isCorner {
                        // Fit ratio within dragged rect, anchor opposite corner
                        let fitW: Double
                        let fitH: Double
                        if w / h > ratio {
                            fitH = h; fitW = h * ratio
                        } else {
                            fitW = w; fitH = w / ratio
                        }

                        if symmetric {
                            newRect = CGRect(
                                x: newRect.midX - fitW / 2,
                                y: newRect.midY - fitH / 2,
                                width: fitW, height: fitH
                            )
                        } else {
                            let anchorRight = kind.movesHorizontal < 0
                            let anchorBottom = kind.movesVertical < 0
                            newRect = CGRect(
                                x: anchorRight ? newRect.maxX - fitW : newRect.minX,
                                y: anchorBottom ? newRect.maxY - fitH : newRect.minY,
                                width: fitW, height: fitH
                            )
                        }
                    } else {
                        // Edge handles: dragged dimension drives, adjust perpendicular
                        if kind.movesHorizontal != 0 {
                            let fitH = w / ratio
                            newRect = CGRect(
                                x: newRect.origin.x,
                                y: newRect.midY - fitH / 2,
                                width: w, height: fitH
                            )
                        } else {
                            let fitW = h * ratio
                            newRect = CGRect(
                                x: newRect.midX - fitW / 2,
                                y: newRect.origin.y,
                                width: fitW, height: h
                            )
                        }
                    }
                }

                // Convert view rect back to the image-space upright crop region
                let A = viewRotationRadians
                let cosA = cos(A)
                let sinA = sin(A)

                // Inverse-rotate center from view space to image space
                let viewCenterOffX = newRect.midX - ir.midX
                let viewCenterOffY = newRect.midY - ir.midY
                let imgCenterOffX = viewCenterOffX * cosA + viewCenterOffY * sinA
                let imgCenterOffY = -viewCenterOffX * sinA + viewCenterOffY * cosA
                let newCX = imgCenterOffX / ir.width + 0.5
                let newCY = imgCenterOffY / ir.height + 0.5

                // The stored region is the upright crop — view dims map directly.
                let halfW = newRect.width / ir.width / 2
                let halfH = newRect.height / ir.height / 2

                let ar = ir.width / ir.height
                let result = NormalizedCropRegion(
                    top: newCY - halfH,
                    left: newCX - halfW,
                    bottom: newCY + halfH,
                    right: newCX + halfW
                )
                .fittingRotated(angleDegrees: angle, aspectRatio: ar)

                onChange(result)
            }
            .onEnded { value in
                if commandUsedDuringResize {
                    commandUsedDuringResize = false
                    onAspectRatioOverride?(.free)
                }
                interactionStartCrop = nil
                interactionStartViewRect = nil
                gestureImageRect = nil
                activeDragCursor = nil
                let endLocation = CGRect(origin: .zero, size: viewSize).contains(value.location)
                    ? value.location
                    : nil
                lastHoverLocation = endLocation
                onCommit()
                updateHoverCursor(for: endLocation, in: viewCropRect)
            }
    }

    private func rotationGesture(center: CGPoint) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named("cropOverlay"))
            .onChanged { value in
                if activeDragCursor != .outsideRotate {
                    activeDragCursor = .outsideRotate
                }
                if !suppressesEditCursorOverlays {
                    cursor(for: .outsideRotate, isDragging: true).set()
                }
                let startAngle = interactionStartAngle ?? angle
                interactionStartAngle = startAngle

                let startVector = CGPoint(
                    x: value.startLocation.x - center.x,
                    y: value.startLocation.y - center.y
                )
                let currentVector = CGPoint(
                    x: value.location.x - center.x,
                    y: value.location.y - center.y
                )
                let startRadians = atan2(startVector.y, startVector.x)
                let currentRadians = atan2(currentVector.y, currentVector.x)
                var deltaDegrees = (currentRadians - startRadians) * 180.0 / .pi
                if deltaDegrees > 180 { deltaDegrees -= 360 }
                else if deltaDegrees <= -180 { deltaDegrees += 360 }
                let newAngle = min(max(startAngle + deltaDegrees, -45), 45)
                onAngleChange(newAngle)
            }
            .onEnded { value in
                interactionStartAngle = nil
                activeDragCursor = nil
                let endLocation = CGRect(origin: .zero, size: viewSize).contains(value.location)
                    ? value.location
                    : nil
                lastHoverLocation = endLocation
                onCommit()
                updateHoverCursor(for: endLocation, in: viewCropRect)
            }
    }
}
