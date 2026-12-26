import AppKit

/// Non-observable box holding a local AppKit `NSEvent` monitor and a mutable handler closure.
///
/// SwiftUI views can update `handler` on each `body` evaluation without triggering re-renders,
/// and `deinit` guarantees the monitor is removed even if a hosting window tears down without
/// invoking `.onDisappear`.
@MainActor
final class LocalEventMonitorBox {
    var handler: ((NSEvent) -> NSEvent?)?
    private nonisolated(unsafe) var monitor: Any?

    var isInstalled: Bool { monitor != nil }

    func installIfNeeded(matching mask: NSEvent.EventTypeMask) {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            self?.handler?(event) ?? event
        }
    }

    func reinstall(matching mask: NSEvent.EventTypeMask) {
        remove(keepHandler: true)
        installIfNeeded(matching: mask)
    }

    func remove(keepHandler: Bool = false) {
        if !keepHandler { handler = nil }
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    nonisolated deinit {
        if let monitor {
            DispatchQueue.main.async { NSEvent.removeMonitor(monitor) }
        }
    }
}
