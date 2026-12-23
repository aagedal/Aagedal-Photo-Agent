import Foundation
import Observation

/// Owns the Develop workspace's process-local input session.
///
/// AppKit event monitors are registrations with explicit teardown requirements rather than view
/// values. Keeping all three registrations here prevents replacement presentations from leaking
/// a local monitor, while the observable hover and hand-tool state remains scoped to the same
/// workspace lifetime. Event interpretation stays injected at `EditWorkspaceView`.
@MainActor
@Observable
final class DevelopWorkspaceInputCoordinator {
    typealias MonitorRemoval = @MainActor (Any) -> Void

    private struct MonitorRegistration {
        let token: Any
        let remove: MonitorRemoval

        func cancel() {
            remove(token)
        }
    }

    private(set) var isWorkspaceActive = false
    /// Read only by AppKit event monitors, never by SwiftUI `body`; marking them
    /// `@ObservationIgnored` prevents 60–120 Hz `.onContinuousHover` ticks from firing
    /// Observation mutations.
    @ObservationIgnored var isCursorOverPreview = false
    @ObservationIgnored var hoveredFilmstripURL: URL?
    var isSpaceHandToolActive = false
    var filmstripKeyboardScrollTarget: URL?
    /// True while a window-level overlay (e.g. a template palette) is presented above the
    /// workspace. The key monitor then passes every event through untouched.
    @ObservationIgnored var isOverlayPresented = false

    @ObservationIgnored nonisolated(unsafe) private var scrollMonitor: MonitorRegistration?
    @ObservationIgnored nonisolated(unsafe) private var keyMonitor: MonitorRegistration?
    @ObservationIgnored nonisolated(unsafe) private var middleMouseMonitor: MonitorRegistration?

    deinit {
        let scroll = scrollMonitor
        let key = keyMonitor
        let middle = middleMouseMonitor
        if scroll != nil || key != nil || middle != nil {
            MainActor.assumeIsolated {
                scroll?.cancel()
                key?.cancel()
                middle?.cancel()
            }
        }
    }

    var hasScrollMonitor: Bool { scrollMonitor != nil }
    var hasKeyMonitor: Bool { keyMonitor != nil }
    var hasMiddleMouseMonitor: Bool { middleMouseMonitor != nil }

    /// Begins a clean presentation. Defensive teardown also makes a repeated SwiftUI appearance
    /// safe when an earlier disappearance was interrupted.
    func beginWorkspace() {
        removeAllMonitors()
        resetTransientState()
        isWorkspaceActive = true
    }

    func installScrollMonitor(_ token: Any, remove: @escaping MonitorRemoval) {
        guard isWorkspaceActive else {
            remove(token)
            return
        }
        scrollMonitor?.cancel()
        scrollMonitor = MonitorRegistration(token: token, remove: remove)
    }

    func installKeyMonitor(_ token: Any, remove: @escaping MonitorRemoval) {
        guard isWorkspaceActive else {
            remove(token)
            return
        }
        keyMonitor?.cancel()
        keyMonitor = MonitorRegistration(token: token, remove: remove)
    }

    func installMiddleMouseMonitor(_ token: Any, remove: @escaping MonitorRemoval) {
        guard isWorkspaceActive else {
            remove(token)
            return
        }
        middleMouseMonitor?.cancel()
        middleMouseMonitor = MonitorRegistration(token: token, remove: remove)
    }

    func removeScrollMonitor() {
        scrollMonitor?.cancel()
        scrollMonitor = nil
    }

    /// Ends the complete process-local input lifetime. Each installed token is removed exactly
    /// once and every hover/temporary-navigation value is cleared together.
    func endWorkspace() {
        removeAllMonitors()
        resetTransientState()
        isWorkspaceActive = false
    }

    /// Relinquishes held keys and hover state when another window or app owns input.
    /// Registrations remain installed so returning to this workspace needs no reappearance.
    func releaseTransientInput() {
        resetTransientState()
    }

    private func removeAllMonitors() {
        scrollMonitor?.cancel()
        keyMonitor?.cancel()
        middleMouseMonitor?.cancel()
        scrollMonitor = nil
        keyMonitor = nil
        middleMouseMonitor = nil
    }

    private func resetTransientState() {
        isCursorOverPreview = false
        hoveredFilmstripURL = nil
        isSpaceHandToolActive = false
        filmstripKeyboardScrollTarget = nil
    }
}
