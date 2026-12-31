import SwiftUI
import AppKit

extension View {
    /// Shows `preview` beside the view while the pointer rests on it, as the face thumbnails in
    /// the group grid do: after a short pause, or straight away when the pointer moves on from
    /// another preview. Clicks, keys and scrolling close it. The view keeps its own clicks.
    func hoverPreview<Preview: View>(@ViewBuilder _ preview: @escaping () -> Preview) -> some View {
        overlay(HoverPreviewAnchor(content: { AnyView(preview()) }).allowsHitTesting(false))
    }
}

/// The one hover preview on screen. An AppKit popover rather than a SwiftUI one, like the group
/// grid's, so showing it never takes the keyboard from the review queue.
@MainActor
final class HoverPreviewController {
    static let shared = HoverPreviewController()

    private var popover: NSPopover?
    private weak var shownAnchor: NSView?
    private weak var pendingAnchor: NSView?
    private var pendingTask: Task<Void, Never>?
    /// When a preview last closed because the pointer left: moving straight on to the next
    /// thumbnail shows its preview without the pause.
    private var closedAt: ContinuousClock.Instant?
    private var eventMonitor: Any?
    private var resignObserver: NSObjectProtocol?

    private static let pause: Duration = .milliseconds(450)
    private static let movingOnWindow: Duration = .milliseconds(300)

    func pointerEntered(_ anchor: NSView, content: @escaping () -> AnyView) {
        pendingTask?.cancel()
        let movingOn = popover != nil || closedAt.map { ContinuousClock.now - $0 < Self.movingOnWindow } ?? false
        close()
        pendingAnchor = anchor
        pendingTask = Task { @MainActor [weak self, weak anchor] in
            if !movingOn { try? await Task.sleep(for: Self.pause) }
            guard !Task.isCancelled, let self, let anchor, self.pendingAnchor === anchor else { return }
            self.show(content(), at: anchor)
        }
    }

    func pointerExited(_ anchor: NSView) {
        guard pendingAnchor === anchor || shownAnchor === anchor else { return }
        pendingTask?.cancel()
        pendingTask = nil
        pendingAnchor = nil
        if shownAnchor === anchor { close() }
    }

    /// Closes the preview, and the next one waits for the pause again.
    func dismiss() {
        pendingTask?.cancel()
        pendingTask = nil
        pendingAnchor = nil
        close()
        closedAt = nil
    }

    private func show(_ content: AnyView, at anchor: NSView) {
        pendingAnchor = nil
        guard let window = anchor.window, window.isKeyWindow, NSEvent.pressedMouseButtons == 0 else { return }
        let host = NSHostingController(rootView: content)
        host.sizingOptions = [.preferredContentSize]
        let popover = NSPopover()
        popover.behavior = .applicationDefined
        popover.animates = false
        popover.contentViewController = host
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxX)
        self.popover = popover
        shownAnchor = anchor

        eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .keyDown]
        ) { [weak self] event in
            MainActor.assumeIsolated { self?.dismiss() }
            return event
        }
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismiss() }
        }
    }

    private func close() {
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
        eventMonitor = nil
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        resignObserver = nil
        guard let popover else { return }
        popover.close()
        self.popover = nil
        shownAnchor = nil
        closedAt = .now
    }
}

/// An invisible view over the thumbnail that notices the pointer. It lets every click through.
private struct HoverPreviewAnchor: NSViewRepresentable {
    let content: () -> AnyView

    func makeNSView(context: Context) -> AnchorView { AnchorView() }

    func updateNSView(_ view: AnchorView, context: Context) {
        view.content = content
    }

    static func dismantleNSView(_ view: AnchorView, coordinator: ()) {
        HoverPreviewController.shared.pointerExited(view)
    }

    final class AnchorView: NSView {
        var content: (() -> AnyView)?
        private var trackingArea: NSTrackingArea?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let trackingArea { removeTrackingArea(trackingArea) }
            let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            trackingArea = area
        }

        override func mouseEntered(with event: NSEvent) {
            guard let content, NSEvent.pressedMouseButtons == 0 else { return }
            HoverPreviewController.shared.pointerEntered(self, content: content)
        }

        override func mouseExited(with event: NSEvent) {
            HoverPreviewController.shared.pointerExited(self)
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil { HoverPreviewController.shared.pointerExited(self) }
            super.viewWillMove(toWindow: newWindow)
        }
    }
}

extension View {
    /// Review queue cards: a click on a close-up or the photo makes the card active straight
    /// away, and the second click of a double-click opens the photo. One single-tap gesture reads
    /// the click count rather than pairing a single and a double tap, which would hold the first
    /// click back until the double-click time ran out.
    func reviewCardClick(activate: @escaping () -> Void, open: @escaping () -> Void) -> some View {
        contentShape(Rectangle())
            .onTapGesture {
                if (NSApp.currentEvent?.clickCount ?? 1) >= 2 { open() } else { activate() }
            }
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { open() }
    }
}
