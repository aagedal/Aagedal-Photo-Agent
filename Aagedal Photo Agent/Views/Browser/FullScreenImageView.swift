import SwiftUI
import AppKit
import QuartzCore
import ImageIO
import CoreImage
import os.log

nonisolated private let imageLogger = Logger(subsystem: "com.aagedal.photo-agent", category: "ImageLoading")

// MARK: - Loaded Image

private struct LoadedImage {
    let cgImage: CGImage
    let size: CGSize
}

// MARK: - CGFloat Clamping Extension

private extension CGFloat {
    func clamped(to range: ClosedRange<CGFloat>) -> CGFloat {
        return Swift.min(Swift.max(self, range.lowerBound), range.upperBound)
    }
}

/// Presents the shared image-deletion confirmation from the window that is actually visible.
/// The full-screen viewer is a separate always-on-top window, so leaving this alert on the
/// browser window makes the app appear frozen when a menu shortcut triggers deletion.
private struct ImageDeletionConfirmationModifier: ViewModifier {
    @Bindable var viewModel: BrowserViewModel
    let isFullScreenHost: Bool

    private var isActiveHost: Bool {
        isFullScreenHost ? viewModel.isFullScreen : !viewModel.isFullScreen
    }

    private var isPresented: Binding<Bool> {
        Binding(
            get: { isActiveHost && viewModel.showDeleteConfirmation },
            set: { newValue in
                // An inactive window must not dismiss confirmation state owned by the
                // active window while SwiftUI updates the two presentation hosts.
                guard isActiveHost else { return }
                viewModel.showDeleteConfirmation = newValue
            }
        )
    }

    func body(content: Content) -> some View {
        content
            .alert("Move to Trash", isPresented: isPresented) {
                // Omit `role: .destructive` because AppKit's NSAlert clears the Return key
                // equivalent on destructive buttons; marking "Move to Trash" as the default
                // action auto-selects it so Enter/Return confirms (and Escape still cancels).
                Button("Move to Trash") {
                    viewModel.deleteConfirmedImages()
                }
                .keyboardShortcut(.defaultAction)
                Button("Cancel", role: .cancel) {
                    viewModel.cancelDeleteConfirmation()
                }
            } message: {
                let count = viewModel.deleteConfirmationCount
                Text(count == 1
                     ? "Are you sure you want to move 1 image to the Trash?\n\n\(TrashOperationFeedback.recoveryGuidance)"
                     : "Are you sure you want to move \(count) images to the Trash?\n\n\(TrashOperationFeedback.recoveryGuidance)")
            }
    }
}

extension View {
    func imageDeletionConfirmation(
        viewModel: BrowserViewModel,
        isFullScreenHost: Bool
    ) -> some View {
        modifier(ImageDeletionConfirmationModifier(
            viewModel: viewModel,
            isFullScreenHost: isFullScreenHost
        ))
    }
}

// MARK: - Zoom Controller (bridges window events to view)

@Observable
fileprivate class ZoomController {
    /// Live hold-preview flags observed directly by `FullScreenImageView` (reference-type
    /// `@Observable` storage avoids capturing a stale SwiftUI `View` struct snapshot inside
    /// `.onAppear` closures).
    var isHoldingDisableEdits = false
    var isHoldingBefore = false
    /// Marked true by `FullScreenPresenter.closeFullScreen()` once shared cache teardown
    /// has already run synchronously, so the deferred `NSHostingView` teardown cannot wipe
    /// caches started by a rapidly reopened Full Screen or Compare session.
    @ObservationIgnored var isClosing = false

    @ObservationIgnored var toggleZoomAction: ((CGPoint) -> Void)?
    @ObservationIgnored var scrollZoomAction: ((CGFloat, CGPoint) -> Void)?
    @ObservationIgnored var toggleUIAction: (() -> Void)?
    @ObservationIgnored var toggleScalingAction: (() -> Void)?
    @ObservationIgnored var toggleFaceRectanglesAction: (() -> Void)?
    @ObservationIgnored var toggleEditRenderingAction: (() -> Void)?
    @ObservationIgnored var openComparisonAction: (() -> Void)?
    @ObservationIgnored var isVideoActive: (() -> Bool)?
    @ObservationIgnored var toggleVideoPlayPauseAction: (() -> Void)?
    @ObservationIgnored var toggleVideoMuteAction: (() -> Void)?
    @ObservationIgnored var stepVideoFrameAction: ((Int) -> Void)?
    @ObservationIgnored var seekVideoAction: ((Double) -> Void)?

    /// Breaks strong closures registered by `FullScreenImageView` (which itself retains this
    /// controller) so closing full screen releases the SwiftUI state and decoded full-res bitmaps.
    func clearActions() {
        toggleZoomAction = nil
        scrollZoomAction = nil
        toggleUIAction = nil
        toggleScalingAction = nil
        toggleFaceRectanglesAction = nil
        toggleEditRenderingAction = nil
        openComparisonAction = nil
        isVideoActive = nil
        toggleVideoPlayPauseAction = nil
        toggleVideoMuteAction = nil
        stepVideoFrameAction = nil
        seekVideoAction = nil
    }

    func toggleZoom(at location: CGPoint) {
        toggleZoomAction?(location)
    }

    func scrollZoom(_ delta: CGFloat, at location: CGPoint) {
        scrollZoomAction?(delta, location)
    }

    func toggleUI() {
        toggleUIAction?()
    }

    func toggleScaling() {
        toggleScalingAction?()
    }

    func toggleFaceRectangles() {
        toggleFaceRectanglesAction?()
    }

    func toggleEditRendering() {
        toggleEditRenderingAction?()
    }

    func beginHoldDisableEdits() {
        guard !isHoldingDisableEdits else { return }
        isHoldingDisableEdits = true
    }

    func endHoldDisableEdits() {
        guard isHoldingDisableEdits else { return }
        isHoldingDisableEdits = false
    }

    func beginHoldBefore() {
        guard !isHoldingBefore else { return }
        isHoldingBefore = true
    }

    func endHoldBefore() {
        guard isHoldingBefore else { return }
        isHoldingBefore = false
    }

    func openComparison() {
        openComparisonAction?()
    }

    func toggleVideoPlayPause() {
        toggleVideoPlayPauseAction?()
    }

    func toggleVideoMute() {
        toggleVideoMuteAction?()
    }

    func stepVideoFrame(_ count: Int) {
        stepVideoFrameAction?(count)
    }

    func seekVideo(by seconds: Double) {
        seekVideoAction?(seconds)
    }
}

// MARK: - Full-screen keyboard shortcuts

enum FullScreenNumberShortcut: Equatable, Sendable {
    case rating(Int)
    case colorLabel(Int)

    private static let numberByKeyCode: [Int: Int] = [
        29: 0,
        18: 1,
        19: 2,
        20: 3,
        21: 4,
        23: 5,
        22: 6,
        26: 7,
        28: 8,
        25: 9,
    ]

    static func resolve(keyCode: Int, command: Bool, option: Bool) -> Self? {
        guard let number = numberByKeyCode[keyCode] else { return nil }

        if command && option {
            return number <= 8 ? .colorLabel(number) : nil
        }
        if command {
            return number <= 5 ? .rating(number) : nil
        }
        guard !option else { return nil }

        if number <= 5 {
            return .rating(number)
        }
        return .colorLabel(number - 5)
    }
}

// MARK: - Full-screen loading presentation

enum FullScreenLoadingGuidance {
    static let editedPreview = String(localized: "Edited previews can take longer. Press E to turn off edits when faster high-resolution loading matters.")

    static func message(isRenderingEdits: Bool, hasEdits: Bool) -> String? {
        guard isRenderingEdits, hasEdits else { return nil }
        return editedPreview
    }
}

/// Effective edit rendering mode for full-screen photo inspection, matching Develop's
/// transient preview shortcuts:
/// - `.edited`: normal edited preview (develop adjustments + crop/overlays)
/// - `.cropOnly`: `D` held — mutes develop adjustments while keeping crop, redactions,
///   watermarks, and HDR headroom
/// - `.original`: `E` off or `M` held — full unedited, uncropped original ("Before")
nonisolated enum FullScreenEditRenderMode: Equatable, Hashable, Sendable {
    case edited
    case cropOnly
    case original

    static func resolve(
        renderEdits: Bool,
        isHoldingBefore: Bool,
        isHoldingMuteDevelop: Bool
    ) -> Self {
        if !renderEdits || isHoldingBefore {
            return .original
        }
        if isHoldingMuteDevelop {
            return .cropOnly
        }
        return .edited
    }

    var keepsCrop: Bool {
        self != .original
    }

    /// Projects `editedSettings` for this render mode. Returns `nil` for `.original`, and
    /// also returns `nil` for `.cropOnly` when no crop, anonymizer, or watermark remains so
    /// uncropped photos reuse the cached original bitmap without a redundant render.
    func projectedSettings(
        from editedSettings: CameraRawSettings?,
        isNativeHDR: Bool
    ) -> CameraRawSettings? {
        switch self {
        case .original:
            return nil
        case .edited:
            return FullScreenImageCache.hdrNormalized(editedSettings, isNativeHDR: isNativeHDR)
        case .cropOnly:
            guard var projected = editedSettings else { return nil }
            // Match DevelopTransientPreviewCoordinator.project(isMutingDevelop: true)
            projected.whiteBalance = nil
            projected.temperature = nil
            projected.tint = nil
            projected.incrementalTemperature = nil
            projected.incrementalTint = nil
            projected.asShotNeutralTemperature = nil
            projected.asShotNeutralTint = nil
            projected.saturation = nil
            projected.vibrance = nil
            projected.globalDensity = nil
            projected.exposure2012 = nil
            projected.contrast2012 = nil
            projected.highlights2012 = nil
            projected.shadows2012 = nil
            projected.whites2012 = nil
            projected.blacks2012 = nil
            projected.highlightReconstruction = nil
            projected.sharpness = nil
            projected.clarity2012 = nil
            projected.dehaze = nil
            projected.toneCurve = nil
            projected.hslAdjustments = nil
            projected.filmEmulation = nil
            // Keep local masks that carry an active Anonymizer redaction, stripping their
            // tonal/color adjustments so holding D never exposes redacted faces or regions.
            let originalMasks = projected.localAdjustments ?? []
            let preservedRedactionsRaw: [MaskAdjustment] = originalMasks.compactMap { mask in
                guard mask.enabled, mask.anonymizer?.isEmpty == false else { return nil }
                var redactionOnly = mask
                redactionOnly.exposure = nil
                redactionOnly.contrast = nil
                redactionOnly.highlights = nil
                redactionOnly.shadows = nil
                redactionOnly.whites = nil
                redactionOnly.blacks = nil
                redactionOnly.saturation = nil
                redactionOnly.vibrance = nil
                redactionOnly.temperature = nil
                redactionOnly.tint = nil
                redactionOnly.dehaze = nil
                redactionOnly.colorTransform = nil
                return redactionOnly
            }
            let keptMaskIDs = Set(preservedRedactionsRaw.map(\.id))
            let preservedRedactions = preservedRedactionsRaw.map {
                $0.materializingLinkedShapeIfNeeded(in: originalMasks, retaining: keptMaskIDs)
            }
            projected.localAdjustments = preservedRedactions.isEmpty ? nil : preservedRedactions
            if let existingOrder = projected.layerOrder {
                let filteredOrder = existingOrder.filter { ref in
                    switch ref {
                    case .global, .watermark: return true
                    case .mask(let id): return keptMaskIDs.contains(id)
                    }
                }
                projected.layerOrder = filteredOrder.isEmpty ? nil : filteredOrder
            }

            let hasPreservedGeometryOrOverlay =
                projected.crop?.isEffectiveCrop == true
                || projected.anonymizer?.isEmpty == false
                || projected.localAdjustments?.isEmpty == false
                || projected.watermarkLayers?.isEmpty == false
            guard hasPreservedGeometryOrOverlay else { return nil }
            return FullScreenImageCache.hdrNormalized(projected, isNativeHDR: isNativeHDR)
        }
    }
}

/// Pure presentation state for full-screen preview loading feedback so edited and unedited
/// high-resolution renders always communicate progress clearly — including when overlays are hidden —
/// without obscuring already-displayed thumbnails.
enum FullScreenLoadingIndicatorState: Equatable, Sendable {
    case idle
    case loadingCold
    case renderingEdits(showsCenterOverlay: Bool)
    case mutingEdits(showsCenterOverlay: Bool)
    case loadingOriginal(showsCenterOverlay: Bool)
    case loadingHighResolution

    static func resolve(
        isVideo: Bool,
        hasFailure: Bool,
        hasDisplayedCurrentURL: Bool,
        isRenderingFullPreview: Bool,
        displayedImageMatchesEditMode: Bool,
        renderEdits: Bool,
        hasEdits: Bool
    ) -> Self {
        resolve(
            isVideo: isVideo,
            hasFailure: hasFailure,
            hasDisplayedCurrentURL: hasDisplayedCurrentURL,
            isRenderingFullPreview: isRenderingFullPreview,
            displayedImageMatchesEditMode: displayedImageMatchesEditMode,
            editRenderMode: renderEdits ? .edited : .original,
            hasEdits: hasEdits
        )
    }

    static func resolve(
        isVideo: Bool,
        hasFailure: Bool,
        hasDisplayedCurrentURL: Bool,
        isRenderingFullPreview: Bool,
        displayedImageMatchesEditMode: Bool,
        editRenderMode: FullScreenEditRenderMode,
        hasEdits: Bool
    ) -> Self {
        guard !isVideo, !hasFailure else { return .idle }
        if !hasDisplayedCurrentURL {
            return .loadingCold
        }
        guard isRenderingFullPreview else { return .idle }
        if hasEdits {
            switch editRenderMode {
            case .edited:
                return .renderingEdits(showsCenterOverlay: !displayedImageMatchesEditMode)
            case .cropOnly:
                return .mutingEdits(showsCenterOverlay: !displayedImageMatchesEditMode)
            case .original:
                return .loadingOriginal(showsCenterOverlay: !displayedImageMatchesEditMode)
            }
        }
        return .loadingHighResolution
    }

    var centerOverlayText: String? {
        switch self {
        case .idle, .loadingHighResolution:
            return nil
        case .loadingCold:
            return String(localized: "Loading\u{2026}")
        case .renderingEdits(let showCenter):
            return showCenter ? String(localized: "Rendering edits\u{2026}") : nil
        case .mutingEdits(let showCenter):
            return showCenter ? String(localized: "Muting edits\u{2026}") : nil
        case .loadingOriginal(let showCenter):
            return showCenter ? String(localized: "Loading original\u{2026}") : nil
        }
    }

    var showsBadgeSpinner: Bool {
        switch self {
        case .renderingEdits, .mutingEdits, .loadingOriginal, .loadingHighResolution:
            return true
        case .idle, .loadingCold:
            return false
        }
    }

    /// Compact corner indicator text shown while loading when overlays are hidden (or for
    /// unedited high-resolution upgrades that do not display the edit-mode badge).
    var compactStatusText: String? {
        switch self {
        case .idle:
            return nil
        case .loadingCold:
            return String(localized: "Loading\u{2026}")
        case .renderingEdits:
            return String(localized: "Rendering edits\u{2026}")
        case .mutingEdits:
            return String(localized: "Muting edits\u{2026}")
        case .loadingOriginal:
            return String(localized: "Loading original\u{2026}")
        case .loadingHighResolution:
            return String(localized: "Loading high-res\u{2026}")
        }
    }

    static func hiddenOverlayLoadingText(
        isVideo: Bool,
        isVideoLoading: Bool,
        imageState: Self,
        isLoadingHires: Bool,
        zoomScale: CGFloat
    ) -> String? {
        if isVideo {
            return isVideoLoading ? String(localized: "Loading video\u{2026}") : nil
        }
        if let text = imageState.compactStatusText {
            return text
        }
        if isLoadingHires && zoomScale > 1.0 {
            return String(localized: "Loading hires\u{2026}")
        }
        return nil
    }
}

struct FullScreenLoadRequest: Equatable, Sendable {
    let url: URL?
    let editRenderMode: FullScreenEditRenderMode

    var renderEdits: Bool {
        editRenderMode != .original
    }

    init(url: URL?, editRenderMode: FullScreenEditRenderMode) {
        self.url = url
        self.editRenderMode = editRenderMode
    }

    init(url: URL?, renderEdits: Bool) {
        self.url = url
        self.editRenderMode = renderEdits ? .edited : .original
    }

    /// A `.task(id:)` invocation may only mutate viewer state and start a load if it has not
    /// already been cancelled and still targets the currently selected photo and edit mode.
    /// Checking this before bumping `renderGeneration` prevents a late-running cancelled task
    /// from cancelling the active photo's `fullLoadTask` during rapid navigation.
    static func shouldStart(
        requested: Self,
        current: Self,
        isTaskCancelled: Bool
    ) -> Bool {
        !isTaskCancelled && requested == current
    }
}

struct FullScreenLoadFailure: Equatable, Sendable {
    let url: URL
    let isRenderingEdits: Bool

    var message: String {
        String(localized: "Unable to load this image at high resolution.")
    }

    var details: String {
        """
        Full-screen image load failed
        File: \(url.lastPathComponent)
        Path: \(url.path)
        Preview mode: \(isRenderingEdits ? "Edited" : "Original")
        """
    }
}

// MARK: - Full-screen window behavior

enum FullScreenWindowBehavior {
    /// Auxiliary panel behavior so the preview opens directly inside the active macOS Space,
    /// including when the main window is in native macOS Full Screen (green traffic light),
    /// instead of being pushed onto a separate Desktop Space by `.fullScreenPrimary`.
    static let collectionBehavior: NSWindow.CollectionBehavior = [
        .moveToActiveSpace,
        .fullScreenAuxiliary,
        .ignoresCycle,
    ]
    /// Strictly above both `.mainMenu` (24) and `.statusBar` (25) so macOS menu-bar or
    /// status-item re-ordering (e.g. from menu shortcuts or focus shifts) can never paint
    /// over the full-screen preview, while staying below `.popUpMenu` (101) so alerts and
    /// popovers presented from the preview still appear above it.
    static let windowLevel: NSWindow.Level = NSWindow.Level(
        rawValue: NSWindow.Level.statusBar.rawValue + 1
    )

    /// Returns the `NSApplication.PresentationOptions` to apply while the borderless
    /// full-screen preview is visible on a regular Desktop Space, or `nil` when the host
    /// app is already in native macOS Full Screen (where `.hideMenuBar`/`.hideDock` cannot
    /// be combined with `.fullScreen`).
    static func presentationOptions(
        for currentOptions: NSApplication.PresentationOptions
    ) -> NSApplication.PresentationOptions? {
        guard !currentOptions.contains(.fullScreen) else { return nil }
        var options = currentOptions
        options.remove([.autoHideMenuBar, .autoHideDock])
        options.insert([.hideMenuBar, .hideDock])
        return options
    }

    /// Computes the preview window frame on `screenFrame`.
    ///
    /// In native macOS Full Screen on a notched MacBook (or when the menu bar stays visible
    /// in full screen), macOS reserves the top camera-housing / menu-bar strip and clips
    /// windows extending into it. Trimming the preview window to that usable area below the
    /// notch keeps both the photo and the top overlay badges completely unobscured while
    /// macOS paints the notch strip black. On regular Desktop Spaces, the preview fills all
    /// of `screenFrame` so the areas beside the notch stay solid black with the menu bar hidden.
    static func windowFrame(
        forScreenFrame screenFrame: NSRect,
        safeAreaTopInset: CGFloat,
        hostWindowFrame: NSRect?,
        isHostNativeFullScreen: Bool
    ) -> NSRect {
        guard isHostNativeFullScreen else { return screenFrame }
        let hostTopInset: CGFloat
        if let hostWindowFrame,
           hostWindowFrame.maxY < screenFrame.maxY,
           hostWindowFrame.minY >= screenFrame.minY - 1 {
            hostTopInset = screenFrame.maxY - hostWindowFrame.maxY
        } else {
            hostTopInset = 0
        }
        let topInset = max(0, max(safeAreaTopInset, hostTopInset))
        guard topInset > 0, topInset < screenFrame.height else { return screenFrame }
        return NSRect(
            x: screenFrame.origin.x,
            y: screenFrame.origin.y,
            width: screenFrame.width,
            height: screenFrame.height - topInset
        )
    }
}

enum FullScreenDismissalPolicy {
    static func shouldRestoreReturnWindow(
        restoreFocus: Bool,
        appIsActive: Bool,
        returnWindowVisible: Bool,
        returnWindowOnActiveSpace: Bool
    ) -> Bool {
        restoreFocus && appIsActive && returnWindowVisible && returnWindowOnActiveSpace
    }

    /// Returns `true` when `previousResponder` is a live interactive view in `returnWindow`
    /// that should retain focus on dismissal (such as `SportsReviewSidebar`, a text field, or
    /// the collection view itself), and `false` when focus should fall back to the active grid
    /// (e.g., `nil`, the window itself, or a transient toolbar `NSButton`).
    @MainActor
    static func shouldRestoreSpecificResponder(
        _ previousResponder: NSResponder?,
        in returnWindow: NSWindow
    ) -> Bool {
        guard let responderView = previousResponder as? NSView,
              responderView.window === returnWindow,
              !responderView.isHiddenOrHasHiddenAncestor,
              !(responderView is NSButton) else {
            return false
        }
        return true
    }
}

// MARK: - Custom NSPanel that intercepts Escape, Space, and Close

class FullScreenWindow: NSPanel {
    var onDismiss: (() -> Void)?
    var onStepPhoto: ((Int) -> Void)?
    var onOpenComparison: (() -> Void)?
    var onSetRating: ((Int) -> Void)?
    var onSetLabel: ((Int) -> Void)?
    var onToggleZoom: ((CGPoint) -> Void)?
    var onScrollZoom: ((CGFloat, CGPoint) -> Void)?
    var onToggleUI: (() -> Void)?
    var onToggleScaling: (() -> Void)?
    var onToggleFaceRectangles: (() -> Void)?
    var onToggleEditRendering: (() -> Void)?
    var onBeginHoldDisableEdits: (() -> Void)?
    var onEndHoldDisableEdits: (() -> Void)?
    var onBeginHoldBefore: (() -> Void)?
    var onEndHoldBefore: (() -> Void)?
    var isVideoActive: (() -> Bool)?
    var onToggleVideoPlayPause: (() -> Void)?
    var onToggleVideoMute: (() -> Void)?
    var onStepVideoFrame: ((Int) -> Void)?
    var onSeekVideo: ((Double) -> Void)?

    override var canBecomeKey: Bool { true }
    /// Keep the browser's main window as `NSApp.mainWindow` so native macOS Full Screen
    /// Space ownership and app-level window commands stay anchored to it.
    override var canBecomeMain: Bool { false }

    override func performClose(_ sender: Any?) {
        onEndHoldDisableEdits?()
        onEndHoldBefore?()
        onDismiss?()
    }

    override func resignKey() {
        super.resignKey()
        // Never leave hold previews stuck if focus leaves the panel while D or M is held.
        onEndHoldDisableEdits?()
        onEndHoldBefore?()
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(performClose(_:)) {
            return true
        }
        if item.action == #selector(performMiniaturize(_:)) {
            return false
        }
        return super.validateUserInterfaceItem(item)
    }

    override func keyDown(with event: NSEvent) {
        let keyCode = Int(event.keyCode)
        let flags = event.modifierFlags
        let hasCmd = flags.contains(.command)
        let hasOption = flags.contains(.option)
        let hasControl = flags.contains(.control)
        let keyChar = event.charactersIgnoringModifiers?.lowercased()

        // Escape or Space → dismiss
        if keyCode == 53 || keyCode == 49 {
            onDismiss?()
            return
        }

        // Resolve user-configured culling shortcuts first (matching EditWorkspaceView)
        // so custom profile bindings take precedence over contextual full-screen hotkeys.
        let inputState = keyboardTextInputState(in: self)
        if let chord = KeyboardShortcutChord(event: event),
           let action = KeyboardShortcutRouter.resolve(
            KeyboardShortcutRouteInput(
                key: chord.key,
                modifiers: chord.modifiers,
                textEditorOwnsInput: inputState.textEditorOwnsInput,
                imeHasMarkedText: inputState.imeHasMarkedText,
                isRepeat: event.isARepeat
            ),
            profile: KeyboardShortcutProfileRegistry.shared.selectedProfile
           ) {
            switch action {
            case let .rating(value): onSetRating?(value)
            case let .colorLabel(index): onSetLabel?(index)
            }
            return
        }

        // Route arrow keys when no text editor or IME owns input, so photo stepping keeps
        // working even if SwiftUI view focus moved away (e.g. after FaceNamePopover dismisses).
        if !inputState.textEditorOwnsInput && !inputState.imeHasMarkedText
            && !hasCmd && !hasOption && !hasControl {
            switch keyCode {
            case 123, 126: // Left / Up arrow
                onStepPhoto?(-1)
                return
            case 124, 125: // Right / Down arrow
                onStepPhoto?(1)
                return
            default:
                break
            }
        }

        // Match contextual letter hotkeys by character (layout-independent across QWERTY/AZERTY/QWERTZ/Dvorak).
        // H → toggle UI visibility
        if keyChar == "h" && !hasCmd && !hasOption && !hasControl && !event.isARepeat {
            onToggleUI?()
            return
        }

        if isVideoActive?() == true {
            // K → play/pause, M → mute, J/L → seek ±5s, ,/. → step frame
            if !hasCmd && !hasOption && !hasControl {
                switch keyChar {
                case "k" where !event.isARepeat:
                    onToggleVideoPlayPause?()
                    return
                case "m" where !event.isARepeat:
                    onToggleVideoMute?()
                    return
                case "j":
                    onSeekVideo?(-5)
                    return
                case "l":
                    onSeekVideo?(5)
                    return
                case ",":
                    onStepVideoFrame?(-1)
                    return
                case ".":
                    onStepVideoFrame?(1)
                    return
                default:
                    break
                }
            }
        } else {
            // C → transition to Compare. Modified C remains available to system commands.
            if keyChar == "c" && !hasCmd && !hasOption && !hasControl && !event.isARepeat,
               let onOpenComparison {
                onOpenComparison()
                return
            }

            // Z → toggle zoom towards cursor
            if keyChar == "z" && !hasCmd && !hasOption && !hasControl && !event.isARepeat {
                let mouseLoc = NSEvent.mouseLocation
                // Convert screen coordinates to window coordinates (top-left origin)
                let windowLoc = CGPoint(
                    x: mouseLoc.x - frame.origin.x,
                    y: frame.height - (mouseLoc.y - frame.origin.y)
                )
                onToggleZoom?(windowLoc)
                return
            }

            // Option+S → toggle scaling filter.
            // Bare S is reserved for "select" cull shortcut above.
            if keyChar == "s" && !hasCmd && hasOption && !hasControl && !event.isARepeat {
                onToggleScaling?()
                return
            }

            // F → toggle face rectangles
            if keyChar == "f" && !hasCmd && !hasOption && !hasControl && !event.isARepeat {
                onToggleFaceRectangles?()
                return
            }

            // E → toggle edit rendering
            if keyChar == "e" && !hasCmd && !hasOption && !hasControl && !event.isARepeat {
                onToggleEditRendering?()
                return
            }

            // D → hold to mute develop adjustments while keeping crop (matching Develop);
            // consume repeats so holding the key never triggers the system alert beep.
            if keyChar == "d" && !hasCmd && !hasOption && !hasControl {
                if !event.isARepeat {
                    onBeginHoldDisableEdits?()
                }
                return
            }

            // M → hold to view unedited, uncropped original ("Before", matching Develop);
            // consume repeats so holding the key never triggers the system alert beep.
            if keyChar == "m" && !hasCmd && !hasOption && !hasControl {
                if !event.isARepeat {
                    onBeginHoldBefore?()
                }
                return
            }
        }

        super.keyDown(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        // Intercept keyUp before NSHostingView (which consumes keyUp for SwiftUI `.onKeyPress`
        // tracking and does not forward it to `NSWindow.keyUp`) so hold-D / hold-M previews
        // always release immediately on key-up regardless of modifier order or first responder.
        if event.type == .keyUp {
            let keyChar = event.charactersIgnoringModifiers?.lowercased()
            if keyChar == "d" {
                onEndHoldDisableEdits?()
            } else if keyChar == "m" {
                onEndHoldBefore?()
            }
        }
        super.sendEvent(event)
    }

    override func keyUp(with event: NSEvent) {
        let keyChar = event.charactersIgnoringModifiers?.lowercased()
        if keyChar == "d" {
            onEndHoldDisableEdits?()
            return
        }
        if keyChar == "m" {
            onEndHoldBefore?()
            return
        }
        super.keyUp(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        guard isVideoActive?() != true else { return }
        // Only handle direct scroll input; ignore momentum to avoid coasting past the target zoom.
        guard event.phase != [] || event.momentumPhase == [] else { return }
        // Use scroll wheel for zooming (deltaY), anchored at mouse position
        let delta = event.scrollingDeltaY
        if abs(delta) > 0.01 {
            // Convert mouse location to top-left origin (SwiftUI coordinate space)
            let windowLoc = event.locationInWindow
            let flipped = CGPoint(x: windowLoc.x, y: frame.height - windowLoc.y)
            onScrollZoom?(delta, flipped)
        }
    }

    override func cancelOperation(_ sender: Any?) {
        onDismiss?()
    }
}

// MARK: - Zoom Behavior

/// Scroll-wheel zoom scaling for the full-screen preview (50% of the original 0.02).
nonisolated enum FullScreenZoomBehavior {
    static let scrollZoomSensitivity: CGFloat = 0.01

    /// Multiplicative zoom factor for a scroll-wheel `scrollingDeltaY` tick. Exponential
    /// scaling keeps zoom-in/zoom-out symmetric and stays positive for large downward deltas.
    static func scrollZoomFactor(forDelta delta: CGFloat) -> CGFloat {
        exp(delta * scrollZoomSensitivity)
    }
}

/// Pure resolution and counterpart-warming policy for zoomed full-screen A/B inspection.
nonisolated enum FullScreenZoomHiResPolicy {
    /// Display-oriented pixel dimensions for a photo in either edited (cropped) or unedited
    /// (full-frame) mode from immutable presentation facts.
    static func displayPixelSize(
        pixelWidth: Int?,
        pixelHeight: Int?,
        fileOrientation: Int,
        displayOrientation: Int,
        cameraRaw: CameraRawSettings?,
        renderEdits: Bool
    ) -> CGSize? {
        guard let pixelWidth, let pixelHeight, pixelWidth > 0, pixelHeight > 0 else {
            return nil
        }
        let swapped = (5...8).contains(fileOrientation)
        var size = swapped
            ? CGSize(width: CGFloat(pixelHeight), height: CGFloat(pixelWidth))
            : CGSize(width: CGFloat(pixelWidth), height: CGFloat(pixelHeight))

        if renderEdits, let crop = cameraRaw?.crop, !crop.isEmpty {
            let displayCrop = crop.transformedForDisplay(orientation: fileOrientation)
            let cropW = ((displayCrop.right ?? 1) - (displayCrop.left ?? 0)) * size.width
            let cropH = ((displayCrop.bottom ?? 1) - (displayCrop.top ?? 0)) * size.height
            if cropW > 1, cropH > 1 {
                size = CGSize(width: cropW, height: cropH)
            }
        }

        let delta = ImageFile.rotationDelta(from: fileOrientation, to: displayOrientation)
        if delta == 1 || delta == 3 {
            size = CGSize(width: size.height, height: size.width)
        }
        return size
    }

    /// True when the variant's display dimensions exceed the 1.5× threshold where Phase 2
    /// downsamples to `screenMaxPx`, so zooming in requires a full-resolution decode.
    static func needsFullResolution(
        sourcePixelSize: CGSize?,
        screenMaxPx: CGFloat
    ) -> Bool {
        guard let sourcePixelSize else { return false }
        let sourceMax = max(sourcePixelSize.width, sourcePixelSize.height)
        return sourceMax > screenMaxPx * 1.5
    }

    /// Returns the counterpart `renderEdits` mode to warm in hi-res when zoomed in on a photo
    /// that has develop/crop edits, or `nil` when both modes render identical pixels.
    static func counterpartRenderEdits(
        currentRenderEdits: Bool,
        isSupportedPhoto: Bool,
        editedCameraRaw: CameraRawSettings?
    ) -> Bool? {
        guard isSupportedPhoto, editedCameraRaw != nil else { return nil }
        return !currentRenderEdits
    }

    /// Returns the ordered counterpart render modes to warm in hi-res when zoomed in so
    /// switching with E, hold-D (mute develop / keep crop), and hold-M (uncropped original)
    /// stays instantaneous without redundant decodes when two modes produce identical settings.
    static func counterpartEditModes(
        currentMode: FullScreenEditRenderMode,
        isSupportedPhoto: Bool,
        rawEditedSettings: CameraRawSettings?,
        isNativeHDR: Bool
    ) -> [FullScreenEditRenderMode] {
        guard isSupportedPhoto, rawEditedSettings != nil else { return [] }
        let editedSettings = FullScreenEditRenderMode.edited.projectedSettings(
            from: rawEditedSettings,
            isNativeHDR: isNativeHDR
        )
        guard editedSettings != nil else { return [] }
        let cropOnlySettings = FullScreenEditRenderMode.cropOnly.projectedSettings(
            from: rawEditedSettings,
            isNativeHDR: isNativeHDR
        )
        let hasDistinctCropOnly = cropOnlySettings != nil && cropOnlySettings != editedSettings

        switch currentMode {
        case .edited:
            return hasDistinctCropOnly ? [.cropOnly, .original] : [.original]
        case .cropOnly:
            return [.edited, .original]
        case .original:
            return hasDistinctCropOnly ? [.edited, .cropOnly] : [.edited]
        }
    }
}

// MARK: - SwiftUI View

struct FullScreenImageView: View {
    @Bindable var viewModel: BrowserViewModel
    let scopeViewModel: ScopeViewModel
    let canOpenComparison: Bool
    let onRequestComparison: (Bool) -> Void
    let windowFrame: NSRect
    let backingScaleFactor: CGFloat
    fileprivate var zoomController: ZoomController?

    fileprivate init(
        viewModel: BrowserViewModel,
        scopeViewModel: ScopeViewModel,
        canOpenComparison: Bool = false,
        onRequestComparison: @escaping (Bool) -> Void = { _ in },
        windowFrame: NSRect = NSScreen.main?.frame ?? .zero,
        backingScaleFactor: CGFloat = NSScreen.main?.backingScaleFactor ?? 2.0,
        zoomController: ZoomController? = nil
    ) {
        self.viewModel = viewModel
        self.scopeViewModel = scopeViewModel
        self.canOpenComparison = canOpenComparison
        self.onRequestComparison = onRequestComparison
        self.windowFrame = windowFrame
        self.backingScaleFactor = backingScaleFactor
        self.zoomController = zoomController

        // Initialize toggle states in `init` instead of `.onAppear` so `.task(id:)` doesn't
        // start with `renderEdits == false`, immediately cancel, and restart on frame 2.
        let initialRenderEdits = !viewModel.showOriginalThumbnails
        _renderEdits = State(initialValue: initialRenderEdits)
        _showFaceRectangles = State(
            initialValue: viewModel.fullScreenFaceContext?.highlightedFaceID != nil
        )

        // Seed Frame 1 synchronously from the retina cache or grid thumbnail so the window
        // displays the photo immediately without a black/spinner flash.
        if !scopeViewModel.showClippedGamut,
           let file = viewModel.fullScreenImage,
           !BrowserFileVisibility.isVideo(file.url),
           SupportedImageFormats.isViewableImage(url: file.url) {
            let url = file.url
            let isSupportedPhoto = SupportedImageFormats.isSupported(url: url)
            let isEdited = isSupportedPhoto && initialRenderEdits
            let hasEdits = file.hasDevelopEdits || file.hasCropEdits
            let orientation = file.exifOrientation
            var seededImage: CGImage?
            var seededHiRes = false
            var seededMatchesEditMode = false

            if !isEdited || file.developSettingsLoaded {
                let cameraRaw = isEdited
                    ? FullScreenImageCache.hdrNormalized(
                        file.cameraRawSettings,
                        isNativeHDR: isSupportedPhoto && file.isNativeHDR
                    )
                    : nil
                let token = FullScreenImageCache.renderToken(settings: cameraRaw, isEdited: isEdited)
                if let cached = viewModel.fullScreenImageCache.cachedImage(
                    for: url,
                    orientation: orientation,
                    renderToken: token,
                    isEdited: isEdited
                ) {
                    seededImage = cached
                    seededHiRes = true
                    seededMatchesEditMode = true
                }
            }
            if seededImage == nil,
               let thumb = viewModel.thumbnailService.thumbnail(for: url, preferOriginal: !initialRenderEdits),
               let cg = thumb.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                seededImage = cg
                seededMatchesEditMode = !initialRenderEdits
                    || !hasEdits
                    || viewModel.thumbnailService.hasEditedThumbnail(for: url)
            }
            if let seededImage {
                _originalCGImage = State(initialValue: seededImage)
                _currentImage = State(
                    initialValue: LoadedImage(
                        cgImage: seededImage,
                        size: CGSize(width: seededImage.width, height: seededImage.height)
                    )
                )
                _displayedImageURL = State(initialValue: url)
                _lastLoadedOrientation = State(initialValue: orientation)
                _hiResApplied = State(initialValue: seededHiRes)
                _displayedImageMatchesEditMode = State(initialValue: seededMatchesEditMode)
                _isRenderingFullPreview = State(initialValue: !seededHiRes)
            }
        }
    }

    @State private var currentImage: LoadedImage?
    @State private var originalCGImage: CGImage?
    @State private var videoController = FullScreenVideoPlaybackController()
    @State private var isLoading = false
    /// True while Phase 2 (`fullLoadTask`) is rendering the retina preview for the active
    /// image/edit mode. Drives loading feedback on edited RAWs instead of disappearing early
    /// when a low-res or unedited placeholder is on screen.
    @State private var isRenderingFullPreview = false
    /// True when the pixels currently displayed match the requested `renderEdits` mode
    /// (e.g., false when showing an unedited thumbnail while waiting for edited RAW Phase 2,
    /// or right after toggling `E` before the target mode renders).
    @State private var displayedImageMatchesEditMode = false
    /// True while the zoom-triggered full-resolution decode is in flight. Drives
    /// the "Loading hires…" overlay, which is shown only while zoomed — the
    /// retina/preview background upgrades stay silent.
    @State private var isLoadingHires = false
    @State private var loadFailure: FullScreenLoadFailure?
    @State private var fullLoadTask: Task<Void, Never>?
    @State private var phase05Task: Task<CGImage?, Never>?
    @State private var fullResTask: Task<Void, Never>?
    @State private var isFullResLoaded = false
    /// Set once the retina Phase 2 decode has applied its result for the current
    /// load generation. Phase 0.5 (the quick low-res preview) runs concurrently
    /// and finishes its `await` after Phase 2 in some cases (cached/fast retina
    /// decode) — without this guard it would overwrite the sharp image with the
    /// 960px preview, leaving the view stuck on low-res.
    @State private var hiResApplied = false
    @State private var showLabelPicker = false
    /// Persisted overlay visibility toggled by the H key so Full Screen remembers whether
    /// overlays were hidden across sessions.
    @AppStorage(UserDefaultsKeys.fullScreenHideOverlays) private var hideOverlays = false
    /// Persisted collapsed/expanded state of the bottom-right keyboard-shortcuts
    /// hint card. Collapses to a small keyboard pill rather than disappearing, so
    /// the user can always re-expand it; state survives across sessions.
    @AppStorage("fullScreenShortcutsCollapsed") private var shortcutsCollapsed = false
    @FocusState private var isFocused: Bool

    // Image cache and prefetch
    private var imageCache: FullScreenImageCache { viewModel.fullScreenImageCache }
    @State private var lastNavigationIndex: Int?

    // Edit rendering state (E key toggle, D key hold-to-mute-develop keeping crop,
    // M key hold-for-original uncropped)
    @State private var renderEdits: Bool = false
    private var isHoldingDisableEdits: Bool { zoomController?.isHoldingDisableEdits ?? false }
    private var isHoldingBefore: Bool { zoomController?.isHoldingBefore ?? false }
    private var effectiveEditRenderMode: FullScreenEditRenderMode {
        FullScreenEditRenderMode.resolve(
            renderEdits: renderEdits,
            isHoldingBefore: isHoldingBefore,
            isHoldingMuteDevelop: isHoldingDisableEdits
        )
    }
    private var effectiveRenderEdits: Bool { effectiveEditRenderMode != .original }
    @State private var renderGeneration: Int = 0
    @State private var presentationFactsRequestID: UUID?
    /// Cached immutable presentation facts for the currently displayed URL so toggling E or
    /// holding D can resolve exact sidecar settings, orientation, and dimensions synchronously
    /// without waiting on disk/actor hops.
    @State private var cachedPresentationFacts: FullScreenImagePresentationFacts?
    @State private var settingsReloadTask: Task<Void, Never>?
    @State private var manualReloadTask: Task<Void, Never>?
    @State private var fitViewWarmURL: URL?

    // Face overlay state
    @State private var showFaceRectangles: Bool = false
    // The face whose name popover is open (keyed by face id, carrying its group id).
    @State private var renamingFace: RenamingFace?
    // File-tag → display frame for the shown photo's stored face boxes (resolved off-main).
    // Boxes are hidden until it matches the current photo and display orientation.
    @State private var faceOverlayOrientation: FaceOverlayOrientationKey.Resolved?

    /// Identifies the photo + model display orientation the face overlay frame belongs to.
    private struct FaceOverlayOrientationKey: Hashable {
        let url: URL
        let displayOrientation: Int

        struct Resolved: Equatable {
            let key: FaceOverlayOrientationKey
            let orientation: FaceDisplayOrientation
        }
    }

    /// Identifies the face box whose inline rename popover is currently presented.
    private struct RenamingFace: Identifiable {
        let id: UUID        // face id — keeps the popover unique even when two faces share a group
        let groupID: UUID
        let initialName: String
    }

    // Zoom state
    @State private var zoomScale: CGFloat = 1.0
    @State private var lastZoomScale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero
    @State private var isZoomedTo100: Bool = false
    @State private var sourcePixelSize: CGSize?
    /// URL + settings loadImage() last decoded. Used to tell an in-place edit (settings
    /// changed for the image on screen → must reload) apart from a navigation (handled by
    /// the .task(id:) below). Comparing settings too makes this robust to the order in
    /// which SwiftUI runs the .task body vs the onChange handler on a navigation — either
    /// way the reload is correctly skipped, so we don't discard the prefetched image.
    @State private var lastDecodedURL: URL?
    /// Photo whose pixels (placeholder or decoded) `currentImage` holds. While it differs
    /// from the current photo, nothing of that photo is on screen yet.
    @State private var displayedImageURL: URL?
    @State private var lastDecodedSettings: CameraRawSettings?
    /// Shared linear/nearest-neighbor scaling toggle (View menu + Option+S).
    @ObservedObject private var scaling = ImageScalingController.shared
    @State private var lastTaskURL: URL?
    @State private var lastOrientationURL: URL?
    /// Display orientation already baked into `currentImage`. This is deliberately
    /// the target display orientation, not the embedded file tag: cache hits and
    /// thumbnail placeholders have already been corrected to sidecar orientation.
    @State private var lastLoadedOrientation: Int = 1

    /// Minimum zoom allows zooming out to 1:1 pixel mapping for small images.
    private var minZoom: CGFloat {
        min(calculateZoomTo100(), 1.0)
    }
    private let maxZoom: CGFloat = 40.0

    /// Narrow read: edits to other rows of `images` don't re-evaluate the viewer.
    private var currentImageFile: ImageFile? {
        viewModel.fullScreenImage
    }

    private var currentLoadRequest: FullScreenLoadRequest {
        FullScreenLoadRequest(
            url: currentImageFile?.url,
            editRenderMode: effectiveEditRenderMode
        )
    }

    private var isCurrentVideo: Bool {
        currentImageFile.map { BrowserFileVisibility.isVideo($0.url) } ?? false
    }

    private var isHDR: Bool {
        currentImageFile?.isNativeHDR == true
            || (effectiveRenderEdits && currentImageFile?.cameraRawSettings?.hdrEditMode == 1)
    }

    /// Calculate the scale factor for 100% zoom (1:1 pixel mapping).
    /// Uses the original source file pixel dimensions, not the loaded NSImage size.
    private func calculateZoomTo100() -> CGFloat {
        let viewportPoints = windowFrame.size
        guard viewportPoints.width > 0, viewportPoints.height > 0 else { return 1.0 }

        // Use source pixel dimensions for accurate 100% calculation
        let imagePixels: CGSize
        if let src = sourcePixelSize {
            imagePixels = src
        } else if let image = currentImage {
            imagePixels = image.size
        } else {
            return 1.0
        }

        let backingScale = max(backingScaleFactor, 1.0)

        // The image is fitted to viewport points. At 100% zoom, 1 source pixel = 1 screen pixel.
        // fitScale = how much the image is scaled to fit the viewport in points.
        let fitScaleX = viewportPoints.width / imagePixels.width
        let fitScaleY = viewportPoints.height / imagePixels.height
        let fitScale = min(fitScaleX, fitScaleY)

        // At zoomScale=1, the image fills fitScale * imagePixels points.
        // Each point = backingScale pixels. So displayed pixels = fitScale * imagePixels * backingScale.
        // For 1:1 pixel mapping: fitScale * zoom100 * backingScale = 1
        // zoom100 = 1 / (fitScale * backingScale)
        let zoom100 = 1.0 / (fitScale * backingScale)
        return zoom100
    }

    func toggleZoom(at cursorLocation: CGPoint) {
        let viewportSize = windowFrame.size
        guard viewportSize.width > 0, viewportSize.height > 0 else { return }
        withAnimation(.easeInOut(duration: 0.2)) {
            if isZoomedTo100 {
                // Zoom to fit
                zoomScale = 1.0
                offset = .zero
                isZoomedTo100 = false
            } else {
                // Zoom to 100% anchored at cursor
                let oldScale = zoomScale
                let newScale = calculateZoomTo100()

                let viewCenter = CGPoint(x: viewportSize.width / 2, y: viewportSize.height / 2)
                let cursorFromCenter = CGSize(
                    width: cursorLocation.x - viewCenter.x,
                    height: cursorLocation.y - viewCenter.y
                )
                let ratio = newScale / oldScale
                offset = CGSize(
                    width: offset.width * ratio + cursorFromCenter.width * (1 - ratio),
                    height: offset.height * ratio + cursorFromCenter.height * (1 - ratio)
                )

                zoomScale = newScale
                isZoomedTo100 = true
            }
            lastZoomScale = zoomScale
            lastOffset = offset
        }
        loadFullResIfNeeded()
    }

    func handleScrollZoom(_ delta: CGFloat, at cursorLocation: CGPoint) {
        let viewportSize = windowFrame.size
        guard viewportSize.width > 0, viewportSize.height > 0 else { return }
        let zoomFactor = FullScreenZoomBehavior.scrollZoomFactor(forDelta: delta)
        let oldScale = zoomScale
        let newScale = (oldScale * zoomFactor).clamped(to: minZoom...maxZoom)
        guard newScale != oldScale else { return }

        // Cursor position relative to view center
        let viewCenter = CGPoint(x: viewportSize.width / 2, y: viewportSize.height / 2)
        let cursorFromCenter = CGSize(
            width: cursorLocation.x - viewCenter.x,
            height: cursorLocation.y - viewCenter.y
        )

        // To keep the content under the cursor fixed:
        // cursor_content = (cursorFromCenter - offset) / oldScale
        // After zoom: newOffset = cursorFromCenter - cursor_content * newScale
        // Simplifies to: newOffset = offset * (newScale / oldScale) + cursorFromCenter * (1 - newScale / oldScale)
        let ratio = newScale / oldScale
        let newOffset = CGSize(
            width: offset.width * ratio + cursorFromCenter.width * (1 - ratio),
            height: offset.height * ratio + cursorFromCenter.height * (1 - ratio)
        )

        withAnimation(.easeOut(duration: 0.1)) {
            zoomScale = newScale
            lastZoomScale = newScale

            // At fit level (1.0) or below, no panning is needed
            if newScale <= 1.0 {
                offset = .zero
                lastOffset = .zero
            } else {
                offset = newOffset
                lastOffset = newOffset
            }

            let zoom100 = calculateZoomTo100()
            isZoomedTo100 = abs(zoomScale - zoom100) < 0.01
        }
        loadFullResIfNeeded()
    }

    func toggleUI() {
        hideOverlays.toggle()
    }

    var body: some View {
        let loadRequest = currentLoadRequest
        GeometryReader { geometry in
            ZStack {
                Color.black

                if isCurrentVideo {
                    VideoStillPlayerSurface(player: videoController.player)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            videoController.togglePlayPause()
                        }
                } else if let currentImage {
                    HDRImageView(
                        cgImage: currentImage.cgImage,
                        isHDR: isHDR,
                        useNearestNeighbor: scaling.useNearestNeighbor,
                        onPanChanged: { translation in
                            updatePan(translation)
                        },
                        onPanEnded: { translation in
                            endPan(translation, in: geometry.size)
                        }
                    )
                        .aspectRatio(
                            currentImage.size.width / currentImage.size.height,
                            contentMode: .fit
                        )
                        .scaleEffect(zoomScale)
                        .offset(offset)
                        .gesture(magnifyGesture)
                        .onTapGesture(count: 2) {
                            let mouse = NSEvent.mouseLocation
                            let location = CGPoint(
                                x: mouse.x - windowFrame.origin.x,
                                y: windowFrame.height - (mouse.y - windowFrame.origin.y)
                            )
                            toggleZoom(at: location)
                        }

                    // Face rectangles overlay (between image and UI overlays)
                    if showFaceRectangles && !hideOverlays {
                        faceRectanglesOverlay(imageSize: currentImage.size, containerSize: geometry.size)
                            .scaleEffect(zoomScale)
                            .offset(offset)
                    }
                }

                let loadingState = FullScreenLoadingIndicatorState.resolve(
                    isVideo: isCurrentVideo,
                    hasFailure: loadFailure != nil,
                    hasDisplayedCurrentURL: currentImageFile.map { displayedImageURL == $0.url } ?? true,
                    isRenderingFullPreview: isRenderingFullPreview,
                    displayedImageMatchesEditMode: displayedImageMatchesEditMode,
                    editRenderMode: effectiveEditRenderMode,
                    hasEdits: currentImageFile.map { $0.hasDevelopEdits || $0.hasCropEdits } ?? false
                )

                // Load failures remain visible even when overlays are hidden so the user
                // always sees recovery actions instead of a silent stalled thumbnail.
                if isCurrentVideo {
                    if let errorMessage = videoController.loadErrorMessage,
                       let url = currentImageFile?.url {
                        videoLoadFailureOverlay(message: errorMessage, url: url)
                    }
                } else if let loadFailure {
                    loadFailureOverlay(loadFailure)
                }

                if hideOverlays {
                    // When overlays are hidden, keep a minimal corner pill only while a
                    // high-resolution or edited render is actively in progress; it vanishes
                    // as soon as the sharp image lands.
                    if let statusText = FullScreenLoadingIndicatorState.hiddenOverlayLoadingText(
                        isVideo: isCurrentVideo,
                        isVideoLoading: videoController.isLoading,
                        imageState: loadingState,
                        isLoadingHires: isLoadingHires,
                        zoomScale: zoomScale
                    ) {
                        minimalLoadingCornerPill(text: statusText)
                    }
                } else {
                    if isCurrentVideo {
                        if videoController.isLoading {
                            loadingOverlay(text: String(localized: "Loading video\u{2026}"), guidance: nil)
                        }
                    } else if let overlayText = loadingState.centerOverlayText {
                        loadingOverlay(
                            text: overlayText,
                            guidance: highResolutionLoadingGuidance
                        )
                    } else if isLoadingHires && zoomScale > 1.0 {
                        // Zoom-triggered full-resolution decode: the fit-view image is
                        // already sharp enough, so this overlay only appears when the
                        // user has zoomed in and is waiting for full detail.
                        loadingOverlay(
                            text: String(localized: "Loading hires\u{2026}"),
                            guidance: highResolutionLoadingGuidance
                        )
                    }

                    if let file = currentImageFile {
                        // Top-left: viewing-mode badge (edited / edits muted / original). Only
                        // meaningful when the image actually has edits — otherwise show a compact
                        // loading pill only while the high-resolution image is still loading.
                        if file.hasDevelopEdits || file.hasCropEdits {
                            let badgeIcon: String = switch effectiveEditRenderMode {
                            case .edited: "slider.horizontal.3"
                            case .cropOnly: "crop"
                            case .original: "photo"
                            }
                            let badgeText: String = if loadingState.showsBadgeSpinner {
                                switch effectiveEditRenderMode {
                                case .edited: String(localized: "Rendering edits\u{2026}")
                                case .cropOnly: String(localized: "Muting edits\u{2026}")
                                case .original: String(localized: "Loading original\u{2026}")
                                }
                            } else {
                                switch effectiveEditRenderMode {
                                case .edited: String(localized: "Viewing edits")
                                case .cropOnly: file.hasCropEdits ? String(localized: "Edits muted (crop)") : String(localized: "Edits muted")
                                case .original: String(localized: "Viewing original")
                                }
                            }
                            let badgeColor: Color = effectiveEditRenderMode == .edited ? .orange : .gray
                            VStack {
                                HStack {
                                    HStack(spacing: 6) {
                                        if loadingState.showsBadgeSpinner {
                                            ProgressView()
                                                .controlSize(.mini)
                                                .tint(.white)
                                        } else {
                                            Image(systemName: badgeIcon)
                                        }
                                        Text(badgeText)
                                    }
                                        .font(.caption)
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(badgeColor.opacity(0.8), in: Capsule())
                                        .padding(.leading, 20)
                                        .padding(.top, 20)
                                    Spacer()
                                }
                                Spacer()
                            }
                        } else if loadingState == .loadingHighResolution,
                                  let statusText = loadingState.compactStatusText {
                            minimalLoadingCornerPill(text: statusText)
                        }

                        // Top-right: crop / edit / C2PA badges
                        if file.hasC2PA || file.hasDevelopEdits || file.hasCropEdits
                            || file.hasPendingMetadataChanges || file.isNativeHDR || file.cameraRawSettings?.hdrEditMode == 1 {
                            VStack {
                                HStack {
                                    Spacer()
                                    VStack(alignment: .trailing, spacing: 8) {
                                        if file.hasC2PA {
                                            Label("C2PA", systemImage: "checkmark.seal.fill")
                                                .font(.caption)
                                                .foregroundStyle(.white)
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 6)
                                                .background(.blue.opacity(0.8), in: Capsule())
                                        }
                                        if file.hasDevelopEdits {
                                            Label("Edited", systemImage: "slider.horizontal.3")
                                                .font(.caption)
                                                .foregroundStyle(.white)
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 6)
                                                .background(.orange.opacity(0.8), in: Capsule())
                                        }
                                        if file.hasCropEdits {
                                            Label("Cropped", systemImage: "crop")
                                                .font(.caption)
                                                .foregroundStyle(.white)
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 6)
                                                .background(.green.opacity(0.8), in: Capsule())
                                        }
                                        if file.isNativeHDR || file.cameraRawSettings?.hdrEditMode == 1 {
                                            Label("HDR", systemImage: "sun.max.fill")
                                                .font(.caption)
                                                .foregroundStyle(.white)
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 6)
                                                .background(.purple.opacity(0.8), in: Capsule())
                                        }
                                        if file.hasPendingMetadataChanges {
                                            Label("Pending", systemImage: ThumbnailBadgeKind.pendingMetadata.systemName)
                                                .font(.caption)
                                                .foregroundStyle(.white)
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 6)
                                                .background(.yellow.opacity(0.8), in: Capsule())
                                        }
                                    }
                                    .padding(.trailing, 20)
                                    .padding(.top, 20)
                                }
                                Spacer()
                            }
                        }

                        // Bottom-left: star rating + color label
                        VStack {
                            Spacer()
                            HStack(spacing: 8) {
                                starRatingOverlay(for: file)
                                colorLabelOverlay(for: file)
                                Spacer()
                            }
                            .padding(.leading, 20)
                            .padding(.bottom, 20)
                        }

                        // Bottom-right: keyboard-shortcut tips (collapsible)
                        VStack {
                            Spacer()
                            HStack {
                                Spacer()
                                shortcutsHintCard(for: file)
                            }
                            .padding(.trailing, 20)
                            .padding(.bottom, 20)
                        }

                        // Bottom-center: video transport bar or image filename + indicators
                        VStack {
                            Spacer()
                            if isCurrentVideo {
                                FullScreenVideoTransportBar(
                                    controller: videoController,
                                    filename: file.filename
                                )
                                .padding(.bottom, 16)
                            } else {
                                VStack(spacing: 4) {
                                    HStack(spacing: 12) {
                                        Text(file.filename)
                                            .font(.caption)
                                            .foregroundStyle(.white)

                                        if isZoomedTo100 {
                                            Text("1:1")
                                                .font(.caption)
                                                .foregroundStyle(.white.opacity(0.7))
                                        } else if abs(zoomScale - 1.0) > 0.01 {
                                            Text("\(Int(zoomScale * 100))%")
                                                .font(.caption)
                                                .foregroundStyle(.white.opacity(0.7))
                                        }

                                        if showFaceRectangles {
                                            Text("Faces")
                                                .font(.caption)
                                                .foregroundStyle(.white.opacity(0.7))
                                        }
                                    }

                                    Text(scaling.useNearestNeighbor ? "Scaling: Nearest Neighbour" : "Scaling: Bilinear")
                                        .font(.caption2)
                                        .foregroundStyle(.white.opacity(0.7))
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 14))
                                .padding(.bottom, 16)
                            }
                        }
                    }
                }
            }
        }
        .ignoresSafeArea()
        .focusable()
        .focused($isFocused)
        .focusEffectDisabled()
        .onAppear {
            isFocused = true
            // Register actions with the controller
            zoomController?.toggleZoomAction = { [self] location in
                toggleZoom(at: location)
            }
            zoomController?.scrollZoomAction = { [self] delta, location in
                handleScrollZoom(delta, at: location)
            }
            zoomController?.toggleUIAction = { [self] in
                toggleUI()
            }
            zoomController?.toggleScalingAction = { [self] in
                scaling.toggle()
            }
            zoomController?.toggleFaceRectanglesAction = { [self] in
                showFaceRectangles.toggle()
            }
            zoomController?.toggleEditRenderingAction = { [self] in
                renderEdits.toggle()
            }
            zoomController?.openComparisonAction = { [self] in
                onRequestComparison(effectiveEditRenderMode == .edited)
            }
            zoomController?.isVideoActive = { [self] in
                guard let url = viewModel.fullScreenImage?.url else { return false }
                return BrowserFileVisibility.isVideo(url)
            }
            zoomController?.toggleVideoPlayPauseAction = { [videoController] in
                videoController.togglePlayPause()
            }
            zoomController?.toggleVideoMuteAction = { [videoController] in
                videoController.toggleMute()
            }
            zoomController?.stepVideoFrameAction = { [videoController] count in
                videoController.stepFrame(count)
            }
            zoomController?.seekVideoAction = { [videoController] delta in
                videoController.seek(by: delta)
            }
        }
        .onDisappear {
            zoomController?.endHoldDisableEdits()
            zoomController?.endHoldBefore()
            zoomController?.clearActions()
            renderGeneration += 1
            fullLoadTask?.cancel()
            phase05Task?.cancel()
            fullResTask?.cancel()
            settingsReloadTask?.cancel()
            manualReloadTask?.cancel()
            cancelFitViewWarmTasks()
            cachedPresentationFacts = nil
            currentImage = nil
            originalCGImage = nil
            videoController.stop()
            if zoomController?.isClosing != true {
                imageCache.cancelForegroundEditedPreview()
                imageCache.clearFullRes()
                imageCache.cancelAllPrefetch()
            }
        }
        .onChange(of: renamingFace?.id) { oldID, newID in
            if oldID != nil && newID == nil {
                DispatchQueue.main.async {
                    isFocused = true
                }
            }
        }
        // Opened on a multi-selection, the arrows step through the selected photos only and
        // keep the set; at either end they stop.
        .onKeyPress(.leftArrow) {
            viewModel.stepFullScreen(by: -1)
            return .handled
        }
        .onKeyPress(.rightArrow) {
            viewModel.stepFullScreen(by: 1)
            return .handled
        }
        .onKeyPress(.upArrow) {
            viewModel.stepFullScreen(by: -1)
            return .handled
        }
        .onKeyPress(.downArrow) {
            viewModel.stepFullScreen(by: 1)
            return .handled
        }
        .onChange(of: loadRequest) { oldRequest, newRequest in
            // Synchronously cancel superseded tasks on the same tick the navigation target
            // changes instead of waiting for the next `.task(id:)` turn to start.
            settingsReloadTask?.cancel()
            settingsReloadTask = nil
            manualReloadTask?.cancel()
            manualReloadTask = nil
            fullLoadTask?.cancel()
            fullLoadTask = nil
            phase05Task?.cancel()
            phase05Task = nil
            fullResTask?.cancel()
            fullResTask = nil
            if oldRequest.url != newRequest.url {
                cancelFitViewWarmTasks()
                isFullResLoaded = false
                isLoadingHires = false
                zoomScale = 1.0
                lastZoomScale = 1.0
                offset = .zero
                lastOffset = .zero
                isZoomedTo100 = false
                sourcePixelSize = nil
                cachedPresentationFacts = nil
                imageCache.clearFullRes(except: newRequest.url)
                if let newURL = newRequest.url {
                    imageCache.prioritizeForegroundNavigation(to: newURL)
                }
            } else if oldRequest.editRenderMode != newRequest.editRenderMode {
                // Cancel stale neighbour prefetch (wrong edit mode) while keeping both
                // screen-res caches and the active photo's zoomed hi-res variants intact.
                imageCache.cancelAllPrefetch()
                switch applySynchronousEditModeSwitchIfCached(for: newRequest) {
                case .fullHit:
                    break
                case .previewRestored:
                    // `currentImage` already flipped to the matching display preview or edited
                    // thumbnail; keep `displayedImageMatchesEditMode = true` so no center overlay
                    // obscures it while Phase 2 joins/completes full Retina rendering.
                    isFullResLoaded = false
                    isLoadingHires = false
                    isLoading = true
                    isRenderingFullPreview = true
                case .miss:
                    isFullResLoaded = false
                    isLoadingHires = false
                    isLoading = true
                    isRenderingFullPreview = true
                    displayedImageMatchesEditMode = false
                }
            }
        }
        .task(id: loadRequest) {
            guard FullScreenLoadRequest.shouldStart(
                requested: loadRequest,
                current: currentLoadRequest,
                isTaskCancelled: Task.isCancelled
            ) else { return }
            settingsReloadTask?.cancel()
            settingsReloadTask = nil
            manualReloadTask?.cancel()
            manualReloadTask = nil
            let urlChanged = loadRequest.url != lastTaskURL
            if urlChanged {
                cancelFitViewWarmTasks()
                // Reset zoom/pan only when navigating to a different image
                zoomScale = 1.0
                lastZoomScale = 1.0
                offset = .zero
                lastOffset = .zero
                isZoomedTo100 = false
                sourcePixelSize = nil
                cachedPresentationFacts = nil
                isFullResLoaded = false
                isLoadingHires = false
                imageCache.clearFullRes(except: loadRequest.url)
                lastTaskURL = loadRequest.url
            }
            fullResTask?.cancel()
            fullResTask = nil
            phase05Task?.cancel()
            phase05Task = nil
            lastOrientationURL = loadRequest.url
            await loadImage()
        }
        .onChange(of: currentImageFile?.cameraRawSettings) {
            // Reload only for an in-place edit (e.g. mask adjustments committed in the
            // edit workspace) to the image already on screen. Navigation also changes
            // cameraRawSettings, but it's handled by the .task(id:) above — reloading
            // here too discarded the prefetched image and re-decoded from scratch.
            guard effectiveRenderEdits, let url = currentImageFile?.url else { return }
            // Same image, and settings genuinely differ from what we last decoded.
            // Both guards together are robust to .task-vs-onChange ordering on nav.
            guard url == lastDecodedURL,
                  currentImageFile?.cameraRawSettings != lastDecodedSettings else { return }
            // Debounce: slider drags in the workspace fire many changes/sec; coalesce
            // into one reload after editing settles. Keep the current image on screen
            // (no blank) until the fresh render is ready.
            settingsReloadTask?.cancel()
            settingsReloadTask = Task {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, currentImageFile?.url == url else { return }
                cachedPresentationFacts = nil
                cancelFitViewWarmTasks()
                imageCache.invalidateEditedImage(for: url)
                isFullResLoaded = false
                fullResTask?.cancel()
                fullResTask = nil
                await loadImage()
            }
        }
        .onChange(of: currentImageFile?.exifOrientation) { oldValue, newValue in
            // Only apply in-place rotation when the same image was rotated,
            // not when navigating to a different image with a different orientation.
            let url = currentImageFile?.url
            guard url == lastOrientationURL else {
                lastOrientationURL = url
                return
            }
            guard let oldValue, let newValue, oldValue != newValue,
                  let current = currentImage,
                  let url else { return }
            // If the image was already decoded with this orientation (e.g. metadata
            // batch read catching up), the pixels are already correct — skip.
            guard newValue != lastLoadedOrientation else { return }
            let corrected = Self.applyOrientationCorrection(
                current.cgImage,
                fileOrientation: lastLoadedOrientation,
                targetOrientation: newValue
            )
            currentImage = makeLoadedImage(from: corrected)
            lastLoadedOrientation = newValue
            cachedPresentationFacts = nil
            cancelFitViewWarmTasks()
            imageCache.invalidateImage(for: url)
        }
        .onChange(of: scopeViewModel.showClippedGamut) {
            guard let original = originalCGImage else { return }
            let image = scopeViewModel.showClippedGamut
                ? Self.gamutClipped(original, targetGamut: scopeViewModel.targetGamut)
                : original
            currentImage = LoadedImage(cgImage: image, size: CGSize(width: original.width, height: original.height))
        }
        .onChange(of: scopeViewModel.targetGamut) {
            guard scopeViewModel.showClippedGamut, let original = originalCGImage else { return }
            let image = Self.gamutClipped(original, targetGamut: scopeViewModel.targetGamut)
            currentImage = LoadedImage(cgImage: image, size: CGSize(width: original.width, height: original.height))
        }
        .imageDeletionConfirmation(
            viewModel: viewModel,
            isFullScreenHost: true
        )
    }

    // MARK: - Gestures

    private var magnifyGesture: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                let newScale = (lastZoomScale * value.magnification).clamped(to: minZoom...maxZoom)
                zoomScale = newScale
            }
            .onEnded { value in
                lastZoomScale = zoomScale
                // Reset offset if at or above fit level (1.0) — panning only makes sense above fit
                if zoomScale <= 1.0 {
                    withAnimation(.easeOut(duration: 0.2)) {
                        offset = .zero
                        lastOffset = .zero
                    }
                }
                // Update isZoomedTo100 state
                let zoom100 = calculateZoomTo100()
                isZoomedTo100 = abs(zoomScale - zoom100) < 0.01
                loadFullResIfNeeded()
            }
    }

    private func updatePan(_ translation: CGSize) {
        guard zoomScale > 1.0 else { return }
        offset = CGSize(
            width: lastOffset.width + translation.width,
            height: lastOffset.height + translation.height
        )
    }

    private func endPan(_ translation: CGSize, in size: CGSize) {
        guard zoomScale > 1.0 else {
            offset = .zero
            lastOffset = .zero
            return
        }
        offset = CGSize(
            width: lastOffset.width + translation.width,
            height: lastOffset.height + translation.height
        )
        lastOffset = offset
        constrainOffset(in: size)
    }

    private func constrainOffset(in size: CGSize) {
        guard let image = currentImage else { return }

        // Calculate the visible image size when fitted
        let imageAspect = image.size.width / image.size.height
        let screenAspect = size.width / size.height

        let fittedSize: CGSize
        if imageAspect > screenAspect {
            // Image is wider than screen
            fittedSize = CGSize(width: size.width, height: size.width / imageAspect)
        } else {
            // Image is taller than screen
            fittedSize = CGSize(width: size.height * imageAspect, height: size.height)
        }

        let scaledWidth = fittedSize.width * zoomScale
        let scaledHeight = fittedSize.height * zoomScale

        let maxOffsetX = max(0, (scaledWidth - size.width) / 2)
        let maxOffsetY = max(0, (scaledHeight - size.height) / 2)

        withAnimation(.easeOut(duration: 0.2)) {
            offset = CGSize(
                width: offset.width.clamped(to: -maxOffsetX...maxOffsetX),
                height: offset.height.clamped(to: -maxOffsetY...maxOffsetY)
            )
            lastOffset = offset
        }
    }

    /// Apply gamut clipping to a CGImage by rendering through a target color space CGContext.
    nonisolated private static func gamutClipped(_ cgImage: CGImage, targetGamut: TargetColorGamut) -> CGImage {
        let targetCS: CGColorSpace
        switch targetGamut {
        case .sRGB:      targetCS = CGColorSpace(name: CGColorSpace.sRGB)!
        case .displayP3: targetCS = CGColorSpace(name: CGColorSpace.displayP3)!
        case .rec2020:   targetCS = CGColorSpace(name: CGColorSpace.itur_2020)!
        case .adobeRGB:  targetCS = CGColorSpace(name: CGColorSpace.adobeRGB1998)!
        }
        let w = cgImage.width, h = cgImage.height
        // Draw into target gamut (clips out-of-gamut values)
        guard let clipCtx = CGContext(
            data: nil, width: w, height: h,
            bitsPerComponent: 8, bytesPerRow: w * 4,
            space: targetCS,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return cgImage }
        clipCtx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let clipped = clipCtx.makeImage() else { return cgImage }
        // Convert back to extended linear sRGB for HDR-aware display
        let bitmapInfo = CGBitmapInfo.floatComponents.rawValue
            | CGBitmapInfo.byteOrder32Little.rawValue
            | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let finalCtx = CGContext(
            data: nil, width: w, height: h,
            bitsPerComponent: 32, bytesPerRow: w * 16,
            space: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
            bitmapInfo: bitmapInfo
        ) else { return clipped }
        finalCtx.draw(clipped, in: CGRect(x: 0, y: 0, width: w, height: h))
        return finalCtx.makeImage() ?? clipped
    }

    /// Mirror `EditWorkspaceView.autoEnableHDRIfNeeded`: a native-HDR image renders in HDR
    /// by default. The Metal edit shader only keeps super-white (>1.0) detail when the
    /// `hdrEditMode` flag is set — otherwise it gamut-clamps the output to SDR (see
    /// EditAdjustments.metal). The develop view force-enables this for native-HDR files, so
    /// the full-screen render must do the same: without it an *edited* native-HDR image gets
    /// SDR-clipped (it runs through the shader) while the *unedited* one stays HDR (it bypasses
    /// the shader entirely). Only fills an unset flag, so an explicit HDR-off (`0`) is honored.
    nonisolated private static func hdrNormalized(_ settings: CameraRawSettings?, isNativeHDR: Bool) -> CameraRawSettings? {
        FullScreenImageCache.hdrNormalized(settings, isNativeHDR: isNativeHDR)
    }

    nonisolated private static func applyCameraRawAsync(
        to cgImage: CGImage,
        settings: CameraRawSettings?,
        exifOrientation: Int = 1,
        fileOrientation: Int = 0
    ) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        guard let settings else {
            return applyOrientationCorrection(cgImage, fileOrientation: fileOrientation, targetOrientation: exifOrientation)
        }
        return await FullScreenImageCache.applyCameraRawAsync(
            to: cgImage,
            settings: settings,
            fileOrientation: fileOrientation > 0 ? fileOrientation : exifOrientation,
            displayOrientation: exifOrientation
        )
    }

    nonisolated private static func applyCameraRawAsync(
        to ciImage: CIImage,
        settings: CameraRawSettings?,
        exifOrientation: Int = 1,
        fileOrientation: Int = 0
    ) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        return await RedactionPlaceholderTracking.track {
            let processed = await FullScreenImageCache.applyEditsInDisplayFrameAsync(
                to: ciImage,
                settings: settings,
                fileOrientation: fileOrientation > 0 ? fileOrientation : exifOrientation,
                displayOrientation: exifOrientation
            )
            guard !Task.isCancelled else { return nil }
            let extent = processed.extent
            guard extent.width > 0, extent.height > 0 else { return nil }
            return CameraRawApproximation.createDisplayCGImage(processed, from: extent)
        }
    }

    /// Apply CameraRaw adjustments + crop to a CIImage source, preserving HDR float values.
    /// Edits in the display frame like the CGImage overload above.
    nonisolated private static func applyCameraRaw(to ciImage: CIImage, settings: CameraRawSettings?, exifOrientation: Int = 1, fileOrientation: Int = 0) -> CGImage? {
        // A failed-GPU placeholder is registered so the image cache never keeps it.
        RedactionPlaceholderTracking.trackSync {
            let processed = FullScreenImageCache.applyEditsInDisplayFrame(
                to: ciImage,
                settings: settings,
                fileOrientation: fileOrientation > 0 ? fileOrientation : exifOrientation,
                displayOrientation: exifOrientation
            )

            let extent = processed.extent
            guard extent.width > 0, extent.height > 0 else { return nil }
            // Stamp the rendered HDR pixels with their content headroom so the CALayer engages EDR
            // (a Metal-rendered CGImage otherwise reports unknown headroom and is excluded from
            // tone mapping → clamped to SDR). See CameraRawApproximation.createDisplayCGImage.
            return CameraRawApproximation.createDisplayCGImage(processed, from: extent)
        }
    }

    /// Correct a CGImage's orientation when the file's baked-in orientation
    /// differs from the target (in-memory) orientation.
    nonisolated private static func applyOrientationCorrection(
        _ cgImage: CGImage,
        fileOrientation: Int,
        targetOrientation: Int
    ) -> CGImage {
        let delta = ImageFile.rotationDelta(from: fileOrientation > 0 ? fileOrientation : targetOrientation, to: targetOrientation)
        guard delta > 0 else { return cgImage }
        var result = cgImage
        switch delta {
        case 1: result = rotateCGImage90(result, clockwise: true) ?? result
        case 2:
            result = rotateCGImage90(result, clockwise: true) ?? result
            result = rotateCGImage90(result, clockwise: true) ?? result
        case 3: result = rotateCGImage90(result, clockwise: false) ?? result
        default: break
        }
        return result
    }

    /// Bottom-right keyboard-shortcut tips. Collapses to a small keyboard pill
    /// (persisted in `shortcutsCollapsed`) instead of disappearing, so it can
    /// always be re-expanded. The "toggle edits" row only appears when the image
    /// actually has edits, since E is a no-op otherwise.
    @ViewBuilder
    private func shortcutsHintCard(for file: ImageFile) -> some View {
        if shortcutsCollapsed {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { shortcutsCollapsed = false }
            } label: {
                Image(systemName: "keyboard")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.8))
                    .padding(.horizontal, 11)
                    .padding(.vertical, 8)
                    .background(.black.opacity(0.55), in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("Show keyboard shortcuts")
            .accessibilityLabel("Show keyboard shortcuts")
        } else {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 12) {
                    Text("Shortcuts")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                    Spacer(minLength: 16)
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) { shortcutsCollapsed = true }
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white.opacity(0.6))
                            .padding(3)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Collapse")
                    .accessibilityLabel("Collapse shortcuts")
                }
                if BrowserFileVisibility.isVideo(file.url) {
                    shortcutRow("K", videoController.isPlaying ? "Pause" : "Play")
                    shortcutRow("J / L", "Seek \u{00B1}5 seconds")
                    shortcutRow(", / .", "Step frame")
                    shortcutRow("M", videoController.isMuted ? "Unmute" : "Mute")
                    shortcutRow("H", "Hide interface")
                } else {
                    if file.hasDevelopEdits || file.hasCropEdits {
                        shortcutRow(
                            "E",
                            renderEdits ? "Turn off edits (faster high-res)" : "Show edits"
                        )
                        if renderEdits {
                            shortcutRow("D", file.hasCropEdits ? "Hold to mute edits (keep crop)" : "Hold to mute edits")
                            shortcutRow("M", file.hasCropEdits ? "Hold for original (uncropped)" : "Hold for original")
                        }
                    }
                    if canOpenComparison {
                        shortcutRow("C", "Compare with another image")
                    }
                    shortcutRow("H", "Hide interface")
                    shortcutRow("Z", "Toggle 1:1 at cursor")
                    shortcutRow("F", "Toggle face boxes")
                    shortcutRow("\u{2325}S", "Toggle scaling filter")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 12))
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    private func shortcutRow(_ key: String, _ label: LocalizedStringKey) -> some View {
        HStack(spacing: 8) {
            Text(key)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
                .frame(minWidth: 18, alignment: .center)
                .padding(.horizontal, 3)
                .frame(height: 18)
                .background(.white.opacity(0.18), in: RoundedRectangle(cornerRadius: 4))
            Text(label)
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.75))
        }
    }

    private var highResolutionLoadingGuidance: String? {
        FullScreenLoadingGuidance.message(
            isRenderingEdits: effectiveRenderEdits,
            hasEdits: currentImageFile.map { $0.hasDevelopEdits || $0.hasCropEdits } ?? false
        )
    }

    @ViewBuilder
    private func minimalLoadingCornerPill(text: String) -> some View {
        VStack {
            HStack {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.white)
                    Text(text)
                }
                .font(.caption)
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.black.opacity(0.6), in: Capsule())
                .padding(.leading, 20)
                .padding(.top, 20)
                Spacer()
            }
            Spacer()
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(text)
    }

    @ViewBuilder
    private func loadingOverlay(text: String, guidance: String?) -> some View {
        VStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
                .tint(.white)
            Text(text)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.7))
            if let guidance {
                Text(guidance)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.7))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
            }
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private func loadFailureOverlay(_ failure: FullScreenLoadFailure) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .font(.largeTitle)
                .foregroundStyle(.white.opacity(0.7))
            Text(failure.message)
                .font(.callout.weight(.medium))
                .foregroundStyle(.white)
            if let guidance = highResolutionLoadingGuidance {
                Text(guidance)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.7))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)
            }
            HStack(spacing: 8) {
                Button("Retry") {
                    loadFailure = nil
                    isLoading = true
                    isRenderingFullPreview = true
                    manualReloadTask?.cancel()
                    manualReloadTask = Task { await loadImage() }
                }
                Button("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([failure.url])
                }
                Button("Copy Details") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(failure.details, forType: .string)
                }
            }
            .buttonStyle(.bordered)
        }
        .padding(16)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Image load failed")
    }

    @ViewBuilder
    private func videoLoadFailureOverlay(message: String, url: URL) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "film")
                .font(.largeTitle)
                .foregroundStyle(.white.opacity(0.7))
            Text(message)
                .font(.callout.weight(.medium))
                .foregroundStyle(.white)
            HStack(spacing: 8) {
                Button("Open in Default App") {
                    NSWorkspace.shared.open(url)
                }
                Button("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            }
            .buttonStyle(.bordered)
        }
        .padding(16)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Video playback unavailable")
    }

    private struct VariantSpec {
        let isSupportedPhoto: Bool
        let isNativeHDR: Bool
        let isEditedMode: Bool
        let cameraRaw: CameraRawSettings?
        let editedCameraRaw: CameraRawSettings?
        let renderToken: String?
        let fullResIsEdited: Bool
        let fullResToken: String?
        let imageOrientation: Int
        let fileOrientation: Int
        let displayPixelSize: CGSize?
    }

    private var currentScreenMaxPx: CGFloat {
        let screenScale = NSScreen.main?.backingScaleFactor ?? 2.0
        let screenLogicalPx = max(NSScreen.main?.frame.width ?? 3840, NSScreen.main?.frame.height ?? 2160)
        return screenLogicalPx * screenScale
    }

    private func resolvedVariantSpec(
        for url: URL,
        editRenderMode: FullScreenEditRenderMode,
        facts: FullScreenImagePresentationFacts?
    ) -> VariantSpec {
        let isSupportedPhoto = SupportedImageFormats.isSupported(url: url)
        let isNativeHDR = isSupportedPhoto && currentImageFile?.isNativeHDR == true
        let modelCameraRaw = currentImageFile?.cameraRawSettings
        let rawEditedSettings = isSupportedPhoto ? (modelCameraRaw ?? facts?.sidecarCameraRaw) : nil
        let editedCameraRaw = Self.hdrNormalized(rawEditedSettings, isNativeHDR: isNativeHDR)
        let cameraRaw = isSupportedPhoto
            ? editRenderMode.projectedSettings(from: rawEditedSettings, isNativeHDR: isNativeHDR)
            : nil
        let isEditedMode = isSupportedPhoto && (editRenderMode == .edited || cameraRaw != nil)
        let renderToken = FullScreenImageCache.renderToken(settings: cameraRaw, isEdited: isEditedMode)
        let fullResIsEdited = cameraRaw != nil
        let fullResToken = FullScreenImageCache.renderToken(settings: cameraRaw, isEdited: fullResIsEdited)
        let imageOrientation: Int
        if let facts {
            imageOrientation = isSupportedPhoto
                ? (facts.sidecarOrientation ?? currentImageFile?.exifOrientation ?? 1)
                : (facts.fileOrientation ?? 1)
        } else {
            imageOrientation = currentImageFile?.exifOrientation ?? 1
        }
        let fileOrientation = facts?.fileOrientation ?? imageOrientation
        let displayPixelSize = FullScreenZoomHiResPolicy.displayPixelSize(
            pixelWidth: facts?.pixelWidth,
            pixelHeight: facts?.pixelHeight,
            fileOrientation: fileOrientation,
            displayOrientation: imageOrientation,
            cameraRaw: cameraRaw,
            renderEdits: editRenderMode.keepsCrop
        )
        return VariantSpec(
            isSupportedPhoto: isSupportedPhoto,
            isNativeHDR: isNativeHDR,
            isEditedMode: isEditedMode,
            cameraRaw: cameraRaw,
            editedCameraRaw: editedCameraRaw,
            renderToken: renderToken,
            fullResIsEdited: fullResIsEdited,
            fullResToken: fullResToken,
            imageOrientation: imageOrientation,
            fileOrientation: fileOrientation,
            displayPixelSize: displayPixelSize
        )
    }

    /// Attempts an instant synchronous swap when toggling edit rendering (E / hold D / hold M)
    /// on the same photo. Prefers the zoomed full-resolution cache when zoomed in so switching
    /// between edited, muted-develop (crop), and original has zero spinner flash and never
    /// downgrades back to screen-res.
    private enum SyncEditSwitchOutcome {
        case fullHit
        case previewRestored
        case miss
    }

    @discardableResult
    private func applySynchronousEditModeSwitchIfCached(for request: FullScreenLoadRequest) -> SyncEditSwitchOutcome {
        guard let url = request.url,
              !BrowserFileVisibility.isVideo(url),
              SupportedImageFormats.isViewableImage(url: url) else { return .miss }

        let facts = cachedPresentationFacts?.imageURL == url ? cachedPresentationFacts : nil
        let spec = resolvedVariantSpec(for: url, editRenderMode: request.editRenderMode, facts: facts)
        guard facts != nil || request.editRenderMode == .original || currentImageFile?.developSettingsLoaded == true else {
            return .miss
        }

        let effectiveDisplaySize = spec.displayPixelSize ?? sourcePixelSize
        if let updatedSize = spec.displayPixelSize {
            sourcePixelSize = updatedSize
        }
        let screenMaxPx = currentScreenMaxPx
        let requiredPixelSize = min(
            screenMaxPx,
            effectiveDisplaySize.map { max($0.width, $0.height) } ?? screenMaxPx
        )

        if zoomScale > 1.0 {
            if let cachedFullRes = imageCache.cachedFullResImage(
                for: url,
                orientation: spec.imageOrientation,
                renderToken: spec.fullResToken,
                isEdited: spec.fullResIsEdited
            ) {
                if originalCGImage !== cachedFullRes {
                    currentImage = makeLoadedImage(from: cachedFullRes)
                }
                displayedImageURL = url
                displayedImageMatchesEditMode = true
                lastLoadedOrientation = spec.imageOrientation
                isFullResLoaded = true
                hiResApplied = true
                isLoading = false
                isRenderingFullPreview = false
                isLoadingHires = false
                loadFailure = nil
                return .fullHit
            }

            if request.editRenderMode == .cropOnly,
               let cropSettings = spec.cameraRaw,
               cropSettings.isPureGeometryCrop,
               let cachedOrigFullRes = imageCache.cachedFullResImage(
                for: url,
                orientation: spec.imageOrientation,
                renderToken: nil,
                isEdited: false
               ),
               let instantCropped = FullScreenImageCache.fastAxisAlignedCrop(
                cachedOrigFullRes,
                settings: cropSettings,
                displayOrientation: spec.imageOrientation
               ) {
                imageCache.storeFullRes(
                    instantCropped,
                    for: url,
                    orientation: spec.imageOrientation,
                    renderToken: spec.fullResToken,
                    isEdited: spec.fullResIsEdited
                )
                if originalCGImage !== instantCropped {
                    currentImage = makeLoadedImage(from: instantCropped)
                }
                displayedImageURL = url
                displayedImageMatchesEditMode = true
                lastLoadedOrientation = spec.imageOrientation
                isFullResLoaded = true
                hiResApplied = true
                isLoading = false
                isRenderingFullPreview = false
                isLoadingHires = false
                loadFailure = nil
                return .fullHit
            }

            if let cachedRetina = imageCache.cachedImage(
                for: url,
                orientation: spec.imageOrientation,
                renderToken: spec.renderToken,
                isEdited: spec.isEditedMode,
                minimumPixelSize: requiredPixelSize
            ) {
                if originalCGImage !== cachedRetina {
                    currentImage = makeLoadedImage(from: cachedRetina)
                }
                displayedImageURL = url
                displayedImageMatchesEditMode = true
                lastLoadedOrientation = spec.imageOrientation
                hiResApplied = true
                isLoading = false
                isRenderingFullPreview = false
                loadFailure = nil
                let needsFullRes = FullScreenZoomHiResPolicy.needsFullResolution(
                    sourcePixelSize: effectiveDisplaySize,
                    screenMaxPx: screenMaxPx
                )
                isFullResLoaded = !needsFullRes
                isLoadingHires = needsFullRes
                return .fullHit
            }
            if let cachedPreview = imageCache.cachedDisplayPreview(
                for: url,
                orientation: spec.imageOrientation,
                renderToken: spec.renderToken,
                isEdited: spec.isEditedMode
            ) {
                if originalCGImage !== cachedPreview {
                    currentImage = makeLoadedImage(from: cachedPreview)
                }
                displayedImageURL = url
                displayedImageMatchesEditMode = true
                lastLoadedOrientation = spec.imageOrientation
                hiResApplied = false
                isFullResLoaded = false
                isLoading = true
                isRenderingFullPreview = true
                loadFailure = nil
                return .previewRestored
            }

            if request.editRenderMode == .edited,
               viewModel.thumbnailService.hasEditedThumbnail(for: url),
               let thumb = viewModel.thumbnailService.thumbnail(for: url, preferOriginal: false),
               let thumbImage = makeLoadedImage(from: thumb) {
                currentImage = thumbImage
                displayedImageURL = url
                displayedImageMatchesEditMode = true
                lastLoadedOrientation = spec.imageOrientation
                hiResApplied = false
                isFullResLoaded = false
                isLoading = true
                isRenderingFullPreview = true
                loadFailure = nil
                return .previewRestored
            }

            return .miss
        }

        if let cachedRetina = imageCache.cachedImage(
            for: url,
            orientation: spec.imageOrientation,
            renderToken: spec.renderToken,
            isEdited: spec.isEditedMode,
            minimumPixelSize: requiredPixelSize
        ) {
            if originalCGImage !== cachedRetina {
                currentImage = makeLoadedImage(from: cachedRetina)
            }
            displayedImageURL = url
            displayedImageMatchesEditMode = true
            lastLoadedOrientation = spec.imageOrientation
            hiResApplied = true
            isFullResLoaded = false
            isLoading = false
            isRenderingFullPreview = false
            isLoadingHires = false
            loadFailure = nil
            return .fullHit
        }

        if request.editRenderMode == .cropOnly,
           let cropSettings = spec.cameraRaw,
           cropSettings.isPureGeometryCrop {
            let nativeSize: CGSize? = if let w = facts?.pixelWidth, let h = facts?.pixelHeight {
                CGSize(width: w, height: h)
            } else {
                nil
            }
            let sourceMaxPx = FullScreenImageCache.cropAwareSourceMaxPixelSize(
                outputMaxPixelSize: screenMaxPx,
                settings: cropSettings,
                exifOrientation: spec.fileOrientation,
                sourcePixelSize: nativeSize
            )
            let orig = imageCache.cachedFullResImage(
                for: url,
                orientation: spec.imageOrientation,
                renderToken: nil,
                isEdited: false
            ) ?? imageCache.cachedImage(
                for: url,
                orientation: spec.imageOrientation,
                renderToken: nil,
                isEdited: false,
                minimumPixelSize: sourceMaxPx
            )
            if let orig,
               let instantCropped = FullScreenImageCache.fastAxisAlignedCrop(
                orig,
                settings: cropSettings,
                displayOrientation: spec.imageOrientation
               ) {
                imageCache.store(
                    instantCropped,
                    for: url,
                    orientation: spec.imageOrientation,
                    renderToken: spec.renderToken,
                    isEdited: spec.isEditedMode
                )
                if originalCGImage !== instantCropped {
                    currentImage = makeLoadedImage(from: instantCropped)
                }
                displayedImageURL = url
                displayedImageMatchesEditMode = true
                lastLoadedOrientation = spec.imageOrientation
                hiResApplied = true
                isFullResLoaded = false
                isLoading = false
                isRenderingFullPreview = false
                isLoadingHires = false
                loadFailure = nil
                return .fullHit
            }
        }

        if let cachedFullRes = imageCache.cachedFullResImage(
            for: url,
            orientation: spec.imageOrientation,
            renderToken: spec.fullResToken,
            isEdited: spec.fullResIsEdited
        ) {
            if originalCGImage !== cachedFullRes {
                currentImage = makeLoadedImage(from: cachedFullRes)
            }
            displayedImageURL = url
            displayedImageMatchesEditMode = true
            lastLoadedOrientation = spec.imageOrientation
            hiResApplied = true
            isFullResLoaded = true
            isLoading = false
            isRenderingFullPreview = false
            isLoadingHires = false
            loadFailure = nil
            return .fullHit
        }

        if let cachedPreview = imageCache.cachedDisplayPreview(
            for: url,
            orientation: spec.imageOrientation,
            renderToken: spec.renderToken,
            isEdited: spec.isEditedMode
        ) {
            if originalCGImage !== cachedPreview {
                currentImage = makeLoadedImage(from: cachedPreview)
            }
            displayedImageURL = url
            displayedImageMatchesEditMode = true
            lastLoadedOrientation = spec.imageOrientation
            hiResApplied = false
            isFullResLoaded = false
            isLoading = true
            isRenderingFullPreview = true
            isLoadingHires = false
            loadFailure = nil
            return .previewRestored
        }

        if request.editRenderMode == .edited,
           viewModel.thumbnailService.hasEditedThumbnail(for: url),
           let thumb = viewModel.thumbnailService.thumbnail(for: url, preferOriginal: false),
           let thumbImage = makeLoadedImage(from: thumb) {
            currentImage = thumbImage
            displayedImageURL = url
            displayedImageMatchesEditMode = true
            lastLoadedOrientation = spec.imageOrientation
            hiResApplied = false
            isFullResLoaded = false
            isLoading = true
            isRenderingFullPreview = true
            isLoadingHires = false
            loadFailure = nil
            return .previewRestored
        }

        return .miss
    }

    private func loadImage() async {
        guard !Task.isCancelled else { return }

        let filename = currentImageFile?.url.lastPathComponent ?? "nil"
        imageLogger.info("loadImage called for \(filename)")

        // Bump generation so any in-flight Phase 2 detached tasks discard their results
        renderGeneration += 1
        let expectedGeneration = renderGeneration
        let requestedEditRenderMode = effectiveEditRenderMode
        // Guarantee isLoading is cleared when this load returns, without clobbering
        // a newer generation's loading state if this task was superseded.
        defer {
            if renderGeneration == expectedGeneration {
                isLoading = false
            }
        }

        // Cancel any in-flight loads from the previous image / render mode
        if fullLoadTask != nil {
            imageLogger.info("Cancelling previous full-resolution load")
        }
        fullLoadTask?.cancel()
        fullLoadTask = nil
        phase05Task?.cancel()
        phase05Task = nil

        guard let url = currentImageFile?.url else {
            videoController.stop()
            presentationFactsRequestID = nil
            cachedPresentationFacts = nil
            currentImage = nil
            displayedImageURL = nil
            sourcePixelSize = nil
            isLoading = false
            isRenderingFullPreview = false
            displayedImageMatchesEditMode = false
            isFullResLoaded = false
            isLoadingHires = false
            loadFailure = nil
            return
        }
        loadFailure = nil

        if BrowserFileVisibility.isVideo(url) {
            presentationFactsRequestID = nil
            cachedPresentationFacts = nil
            currentImage = nil
            originalCGImage = nil
            displayedImageURL = url
            sourcePixelSize = nil
            isLoading = false
            isRenderingFullPreview = false
            displayedImageMatchesEditMode = true
            isFullResLoaded = false
            isLoadingHires = false
            videoController.load(url: url)
            triggerPrefetch(for: url)
            return
        }

        videoController.stop()
        // Record the image + settings we're decoding so onChange(cameraRawSettings) can
        // tell an in-place edit from a navigation (handled by .task(id:)).
        lastDecodedURL = url
        lastDecodedSettings = currentImageFile?.cameraRawSettings
        // Navigation/toggle: check caches synchronously BEFORE awaiting disk presentation
        // facts so cache hits never flash a blurry thumbnail or downgrade a zoomed hi-res frame.
        let existingFacts = cachedPresentationFacts?.imageURL == url ? cachedPresentationFacts : nil
        let fastSpec = resolvedVariantSpec(for: url, editRenderMode: requestedEditRenderMode, facts: existingFacts)
        let isSupportedPhoto = fastSpec.isSupportedPhoto
        let isEdited = fastSpec.isEditedMode
        let hasModelEdits = currentImageFile.map { $0.hasDevelopEdits || $0.hasCropEdits } ?? false
        let isNativeHDR = fastSpec.isNativeHDR

        if displayedImageURL != url || !hiResApplied || !displayedImageMatchesEditMode || (zoomScale > 1.0 && !isFullResLoaded) {
            var fastHit: CGImage?
            let canCheckFastCache = SupportedImageFormats.isViewableImage(url: url)
                && (existingFacts != nil || requestedEditRenderMode == .original || currentImageFile?.developSettingsLoaded == true)
            if canCheckFastCache {
                if zoomScale > 1.0,
                   let cachedFullRes = imageCache.cachedFullResImage(
                    for: url,
                    orientation: fastSpec.imageOrientation,
                    renderToken: fastSpec.fullResToken,
                    isEdited: fastSpec.fullResIsEdited
                   ) {
                    fastHit = cachedFullRes
                    if originalCGImage !== cachedFullRes {
                        currentImage = makeLoadedImage(from: cachedFullRes)
                    }
                    lastLoadedOrientation = fastSpec.imageOrientation
                    displayedImageURL = url
                    displayedImageMatchesEditMode = true
                    hiResApplied = true
                    isFullResLoaded = true
                    isLoading = false
                    isRenderingFullPreview = false
                    isLoadingHires = false
                } else if let cached = imageCache.cachedImage(
                    for: url,
                    orientation: fastSpec.imageOrientation,
                    renderToken: fastSpec.renderToken,
                    isEdited: isEdited
                ) {
                    fastHit = cached
                    if originalCGImage !== cached {
                        currentImage = makeLoadedImage(from: cached)
                    }
                    lastLoadedOrientation = fastSpec.imageOrientation
                    displayedImageURL = url
                    displayedImageMatchesEditMode = true
                    hiResApplied = true
                    isLoading = false
                    isRenderingFullPreview = false
                } else if let cachedFullRes = imageCache.cachedFullResImage(
                    for: url,
                    orientation: fastSpec.imageOrientation,
                    renderToken: fastSpec.fullResToken,
                    isEdited: fastSpec.fullResIsEdited
                ) {
                    fastHit = cachedFullRes
                    if originalCGImage !== cachedFullRes {
                        currentImage = makeLoadedImage(from: cachedFullRes)
                    }
                    lastLoadedOrientation = fastSpec.imageOrientation
                    displayedImageURL = url
                    displayedImageMatchesEditMode = true
                    hiResApplied = true
                    isFullResLoaded = true
                    isLoading = false
                    isRenderingFullPreview = false
                    isLoadingHires = false
                }
            }
            if fastHit == nil {
                isRenderingFullPreview = true
                if displayedImageURL != url {
                    if let thumb = viewModel.thumbnailService.thumbnail(for: url, preferOriginal: requestedEditRenderMode != .edited),
                       let thumbImage = makeLoadedImage(from: thumb) {
                        currentImage = thumbImage
                        lastLoadedOrientation = currentImageFile?.exifOrientation ?? 1
                        displayedImageURL = url
                        displayedImageMatchesEditMode = requestedEditRenderMode == .original
                            || (requestedEditRenderMode == .edited
                                && (!hasModelEdits || viewModel.thumbnailService.hasEditedThumbnail(for: url)))
                    } else {
                        currentImage = nil
                        originalCGImage = nil
                        displayedImageMatchesEditMode = false
                    }
                }
            }
        }

        // Non-viewable files (videos, documents, etc.): show system icon and return
        guard SupportedImageFormats.isViewableImage(url: url) else {
            let icon = NSWorkspace.shared.icon(forFile: url.path)
            if let cgIcon = icon.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                currentImage = makeLoadedImage(from: cgIcon)
            }
            displayedImageURL = url
            sourcePixelSize = nil
            isLoading = false
            isRenderingFullPreview = false
            displayedImageMatchesEditMode = true
            return
        }

        let presentationFactsRequestID = UUID()
        self.presentationFactsRequestID = presentationFactsRequestID
        let presentationFactsResult = await FullScreenImagePresentationFactsService.shared.load(
            imageURL: url,
            requestID: presentationFactsRequestID
        )
        guard self.presentationFactsRequestID == presentationFactsRequestID,
              renderGeneration == expectedGeneration,
              currentImageFile?.url == url,
              effectiveEditRenderMode == requestedEditRenderMode,
              !Task.isCancelled else { return }
        guard case .loaded(let presentationFacts) = presentationFactsResult else { return }
        cachedPresentationFacts = presentationFacts

        let spec = resolvedVariantSpec(for: url, editRenderMode: requestedEditRenderMode, facts: presentationFacts)
        if requestedEditRenderMode == .edited {
            lastDecodedSettings = spec.editedCameraRaw
        }
        let cameraRaw = spec.cameraRaw
        let renderToken = spec.renderToken
        let isEditedMode = spec.isEditedMode
        let needsHDRLoad = cameraRaw != nil || isNativeHDR
        let maskCount = cameraRaw?.localAdjustments?.count ?? 0
        let enabledMaskCount = cameraRaw?.localAdjustments?.filter(\.enabled).count ?? 0
        imageLogger.info("\(filename): editRenderMode=\(String(describing: requestedEditRenderMode)), cameraRaw=\(cameraRaw != nil), nativeHDR=\(isNativeHDR), masks=\(maskCount) (enabled=\(enabledMaskCount)), exp=\(cameraRaw?.exposure2012 ?? 0)")
        let imageOrientation = spec.imageOrientation
        let fileOrientation = spec.fileOrientation
        sourcePixelSize = spec.displayPixelSize

        // File orientation = what the OS baked into the loaded pixels.
        // When it differs from imageOrientation (e.g. C2PA images where
        // the file isn't modified), applyCameraRaw applies corrective rotation.
        // An in-flight prefetch decodes this exact URL/orientation/render-token
        // variant, so reuse it instead of decoding twice during fast navigation.
        let cache = imageCache

        let screenScale = NSScreen.main?.backingScaleFactor ?? 2.0
        let screenMaxPx = currentScreenMaxPx
        let requiredPixelSize = min(screenMaxPx, sourcePixelSize.map { max($0.width, $0.height) } ?? screenMaxPx)
        let needsFullRes = FullScreenZoomHiResPolicy.needsFullResolution(
            sourcePixelSize: sourcePixelSize,
            screenMaxPx: screenMaxPx
        )

        // Phase 0 (zoomed hi-res): check the full-resolution pair cache first when zoomed in
        // so switching edit modes with E / hold D stays at full resolution instantaneously.
        if zoomScale > 1.0,
           let cachedFullRes = imageCache.cachedFullResImage(
            for: url,
            orientation: imageOrientation,
            renderToken: spec.fullResToken,
            isEdited: spec.fullResIsEdited
           ) {
            imageLogger.info("\(filename): Phase 0 full-res cache hit (edited=\(spec.fullResIsEdited))")
            if originalCGImage !== cachedFullRes {
                currentImage = makeLoadedImage(from: cachedFullRes)
            }
            displayedImageURL = url
            displayedImageMatchesEditMode = true
            lastLoadedOrientation = imageOrientation
            hiResApplied = true
            isFullResLoaded = true
            isLoading = false
            isRenderingFullPreview = false
            isLoadingHires = false
            loadFailure = nil
            triggerPrefetch(for: url)
            warmZoomCounterpartIfNeeded(for: url, facts: presentationFacts, activeEditRenderMode: requestedEditRenderMode)
            return
        }

        // Phase 0: Instant — check retina cache, then full-res cache fallback, then display preview, then thumbnail
        if let cached = imageCache.cachedImage(
            for: url,
            orientation: imageOrientation,
            renderToken: renderToken,
            isEdited: isEditedMode,
            minimumPixelSize: requiredPixelSize
        ) {
            imageLogger.info("\(filename): Phase 0 cache hit (edited=\(isEditedMode))")
            if originalCGImage !== cached {
                currentImage = makeLoadedImage(from: cached)
            }
            displayedImageURL = url
            displayedImageMatchesEditMode = true
            lastLoadedOrientation = imageOrientation
            hiResApplied = true
            isLoading = false
            isRenderingFullPreview = false
            loadFailure = nil
            if zoomScale > 1.0 && !needsFullRes {
                imageCache.storeFullRes(
                    cached,
                    for: url,
                    orientation: imageOrientation,
                    renderToken: spec.fullResToken,
                    isEdited: spec.fullResIsEdited
                )
                isFullResLoaded = true
                isLoadingHires = false
                warmZoomCounterpartIfNeeded(for: url, facts: presentationFacts, activeEditRenderMode: requestedEditRenderMode)
            } else {
                isFullResLoaded = false
                isLoadingHires = false
                loadFullResIfNeeded()
                warmFitViewCounterpartsIfNeeded(for: url, facts: presentationFacts, activeEditRenderMode: requestedEditRenderMode)
            }
            triggerPrefetch(for: url)
            return
        }

        if let cachedFullRes = imageCache.cachedFullResImage(
            for: url,
            orientation: imageOrientation,
            renderToken: spec.fullResToken,
            isEdited: spec.fullResIsEdited
        ) {
            imageLogger.info("\(filename): Phase 0 full-res fallback hit (edited=\(spec.fullResIsEdited))")
            if originalCGImage !== cachedFullRes {
                currentImage = makeLoadedImage(from: cachedFullRes)
            }
            displayedImageURL = url
            displayedImageMatchesEditMode = true
            lastLoadedOrientation = imageOrientation
            hiResApplied = true
            isFullResLoaded = true
            isLoading = false
            isRenderingFullPreview = false
            isLoadingHires = false
            loadFailure = nil
            warmFitViewCounterpartsIfNeeded(for: url, facts: presentationFacts, activeEditRenderMode: requestedEditRenderMode)
            triggerPrefetch(for: url)
            return
        }

        // Fast-path synchronous crop from an already-cached original bitmap when holding D
        // (`.cropOnly`) on a pure geometry crop: zero-copy `CGImage.cropping(to:)` runs in
        // <0.1ms on frame 0 with no spinner, matching the instant feel of M and E.
        let nativeSizeForCropFastPath: CGSize? = if let w = presentationFacts.pixelWidth, let h = presentationFacts.pixelHeight {
            CGSize(width: w, height: h)
        } else {
            nil
        }
        let cropFastPathSourceMaxPx = FullScreenImageCache.cropAwareSourceMaxPixelSize(
            outputMaxPixelSize: screenMaxPx,
            settings: cameraRaw,
            exifOrientation: fileOrientation,
            sourcePixelSize: nativeSizeForCropFastPath
        )
        if requestedEditRenderMode == .cropOnly,
           let cameraRaw,
           cameraRaw.isPureGeometryCrop {
            let fullResOrig = imageCache.cachedFullResImage(
                for: url,
                orientation: imageOrientation,
                renderToken: nil,
                isEdited: false
            )
            let sufficientOrig = fullResOrig ?? imageCache.cachedImage(
                for: url,
                orientation: imageOrientation,
                renderToken: nil,
                isEdited: false,
                minimumPixelSize: cropFastPathSourceMaxPx
            )
            if let orig = sufficientOrig,
               let instantCropped = FullScreenImageCache.fastAxisAlignedCrop(
                orig,
                settings: cameraRaw,
                displayOrientation: imageOrientation
               ) {
                imageLogger.info("\(filename): Phase 0 instant crop-only from cached original (\(instantCropped.width)x\(instantCropped.height))")
                if originalCGImage !== instantCropped {
                    currentImage = makeLoadedImage(from: instantCropped)
                }
                displayedImageURL = url
                displayedImageMatchesEditMode = true
                lastLoadedOrientation = imageOrientation
                hiResApplied = true
                isLoading = false
                isRenderingFullPreview = false
                loadFailure = nil
                if fullResOrig != nil {
                    imageCache.storeFullRes(
                        instantCropped,
                        for: url,
                        orientation: imageOrientation,
                        renderToken: spec.fullResToken,
                        isEdited: spec.fullResIsEdited
                    )
                    isFullResLoaded = true
                    isLoadingHires = false
                } else {
                    imageCache.store(
                        instantCropped,
                        for: url,
                        orientation: imageOrientation,
                        renderToken: renderToken,
                        isEdited: isEditedMode
                    )
                    if zoomScale > 1.0 && !needsFullRes {
                        imageCache.storeFullRes(
                            instantCropped,
                            for: url,
                            orientation: imageOrientation,
                            renderToken: spec.fullResToken,
                            isEdited: spec.fullResIsEdited
                        )
                        isFullResLoaded = true
                        isLoadingHires = false
                    } else {
                        isFullResLoaded = false
                        isLoadingHires = false
                        loadFullResIfNeeded()
                    }
                }
                triggerPrefetch(for: url)
                return
            }
        }

        // Already zoomed in on this photo while switching edit modes (or counterpart full-res
        // warm is already in flight): decode/await full-res directly instead of doing a wasteful
        // screen-res Phase 2 RAW decode immediately followed by a second full-res RAW decode.
        if zoomScale > 1.0,
           (needsFullRes && displayedImageURL == url)
           || imageCache.hasInFlightFullResTask(
            for: url,
            orientation: imageOrientation,
            renderToken: spec.fullResToken,
            isEdited: spec.fullResIsEdited
           ) {
            hiResApplied = false
            isFullResLoaded = false
            isLoading = true
            isRenderingFullPreview = true
            displayedImageMatchesEditMode = false
            startFullResLoad(directForZoomSwitch: true)
            if let task = fullResTask {
                await withTaskCancellationHandler {
                    await task.value
                } onCancel: {
                    task.cancel()
                }
            }
            return
        }

        // Fast-path cache hit above didn't satisfy Phase 0's exact resolution/token check, so
        // Phase 2 is required; clear `hiResApplied` so Phase 0.5 isn't suppressed when applicable.
        hiResApplied = false

        let isRAW = SupportedImageFormats.isRaw(url: url)
        var displayPreview = imageCache.cachedDisplayPreview(
            for: url,
            orientation: imageOrientation,
            renderToken: renderToken,
            isEdited: isEditedMode
        )
        // For pure crop-only (hold-D), if any lower-res cached original is in memory, derive
        // an immediate cropped preview synchronously on frame 0 so the user sees the unedited
        // crop instantaneously instead of a "Muting edits…" overlay while Phase 2 refines it.
        if displayPreview == nil,
           requestedEditRenderMode == .cropOnly,
           let cameraRaw,
           cameraRaw.isPureGeometryCrop,
           let anyCachedOriginal = imageCache.cachedImage(for: url, orientation: imageOrientation, renderToken: nil, isEdited: false)
            ?? imageCache.cachedDisplayPreview(for: url, orientation: imageOrientation, renderToken: nil, isEdited: false),
           let quickCropped = FullScreenImageCache.fastAxisAlignedCrop(
            anyCachedOriginal,
            settings: cameraRaw,
            displayOrientation: imageOrientation
           ) {
            displayPreview = quickCropped
        }
        if let displayPreview {
            currentImage = makeLoadedImage(from: displayPreview)
            displayedImageURL = url
            displayedImageMatchesEditMode = true
            lastLoadedOrientation = imageOrientation
        } else if (displayedImageURL != url
                   || (requestedEditRenderMode == .edited
                       && !displayedImageMatchesEditMode
                       && viewModel.thumbnailService.hasEditedThumbnail(for: url))),
                  let thumb = viewModel.thumbnailService.thumbnail(for: url, preferOriginal: requestedEditRenderMode != .edited),
                  let thumbImage = makeLoadedImage(from: thumb) {
            imageLogger.info("\(filename): Phase 0 thumbnail placeholder")
            currentImage = thumbImage
            displayedImageURL = url
            displayedImageMatchesEditMode = requestedEditRenderMode == .original
                || cameraRaw == nil
                || (requestedEditRenderMode == .edited && viewModel.thumbnailService.hasEditedThumbnail(for: url))
            lastLoadedOrientation = imageOrientation
        }

        isLoading = true
        isRenderingFullPreview = true
        let nativeSize: CGSize?
        if let width = presentationFacts.pixelWidth, let height = presentationFacts.pixelHeight {
            nativeSize = CGSize(width: width, height: height)
        } else {
            nativeSize = nil
        }
        let sourceDecodeMaxPx = FullScreenImageCache.cropAwareSourceMaxPixelSize(
            outputMaxPixelSize: screenMaxPx,
            settings: cameraRaw,
            exifOrientation: fileOrientation,
            sourcePixelSize: nativeSize
        )

        imageLogger.info("\(filename): isRAW=\(isRAW)")

        // Launch Phase 2 in parallel with Phase 0.5 and bind both to this task's cancellation
        // so navigating away cancels Phase 2 immediately even when Phase 0.5 is skipped (e.g. edited RAWs).
        let fullStart = CFAbsoluteTimeGetCurrent()
        imageLogger.info("\(filename): Phase 2 starting (retina resolution, parallel with Phase 0.5)")
        let phase2Task = Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled else { return }
            // Reuse an in-flight prefetch decode rather than decoding this exact
            // image a second time concurrently (fast navigation).
            var image: CGImage? = await cache.awaitPrefetchedImage(
                for: url,
                orientation: imageOrientation,
                renderToken: renderToken,
                isEdited: isEditedMode,
                minimumPixelSize: requiredPixelSize
            )
            guard !Task.isCancelled else { return }
            if image == nil, requestedEditRenderMode == .cropOnly, let cameraRaw {
                // Fast crop-only path (hold D): never run slow CIRAWFilter sensor demosaicing.
                // Reuse or decode the fast original (same path as M / E), then apply zero-copy
                // CGImage crop (or CoreImage rotate+crop / overlay-only pass when needed).
                var baseOriginal: CGImage? = cache.cachedFullResImage(
                    for: url,
                    orientation: imageOrientation,
                    renderToken: nil,
                    isEdited: false
                ) ?? cache.cachedImage(
                    for: url,
                    orientation: imageOrientation,
                    renderToken: nil,
                    isEdited: false,
                    minimumPixelSize: sourceDecodeMaxPx
                )
                if baseOriginal == nil, needsHDRLoad,
                   let result = await FullScreenImageCache.loadHDRPreviewOffPoolWithOrientation(
                    from: url, maxPixelSize: sourceDecodeMaxPx
                   ), !Task.isCancelled {
                    baseOriginal = Self.applyCameraRaw(
                        to: result.image,
                        settings: nil,
                        exifOrientation: imageOrientation,
                        fileOrientation: result.orientation
                    )
                }
                if baseOriginal == nil, !Task.isCancelled,
                   let result = await FullScreenImageCache.loadDownsampledOffPoolWithOrientation(
                    from: url, maxPixelSize: sourceDecodeMaxPx
                   ), !Task.isCancelled {
                    let correction = ImageFile.orientationCorrection(from: result.orientation, to: imageOrientation)
                    if correction != .up {
                        let rotated = CIImage(cgImage: result.image).oriented(correction)
                        baseOriginal = CameraRawApproximation.createDisplayCGImage(rotated, from: rotated.extent) ?? result.image
                    } else {
                        baseOriginal = result.image
                    }
                    if let baseOriginal {
                        cache.store(
                            baseOriginal,
                            for: url,
                            orientation: imageOrientation,
                            renderToken: nil,
                            isEdited: false
                        )
                    }
                }
                if let baseOriginal, !Task.isCancelled {
                    if cameraRaw.isPureGeometryCrop {
                        image = FullScreenImageCache.fastCropImage(
                            baseOriginal,
                            settings: cameraRaw,
                            displayOrientation: imageOrientation
                        ) ?? baseOriginal
                    } else {
                        image = await Self.applyCameraRawAsync(
                            to: baseOriginal,
                            settings: cameraRaw,
                            exifOrientation: imageOrientation,
                            fileOrientation: imageOrientation
                        )
                    }
                }
            } else if image == nil, cameraRaw != nil {
                // Coalesce the foreground edited render so momentarily holding D or M mid-render
                // doesn't cancel and restart the CIRAWFilter demosaic from scratch.
                image = await cache.loadOrAwaitForegroundEditedPreview(
                    for: url,
                    orientation: imageOrientation,
                    renderToken: renderToken,
                    minimumPixelSize: requiredPixelSize
                ) {
                    await FullScreenImageCache.decodedForegroundEditedPreview(
                        for: url,
                        settings: cameraRaw,
                        orientation: imageOrientation,
                        screenMaxPx: screenMaxPx
                    )
                }
            } else if image == nil, needsHDRLoad {
                if let result = await FullScreenImageCache.loadHDRPreviewOffPoolWithOrientation(
                    from: url, maxPixelSize: sourceDecodeMaxPx
                ), !Task.isCancelled {
                    image = Self.applyCameraRaw(to: result.image, settings: nil, exifOrientation: imageOrientation, fileOrientation: result.orientation)
                }
            }
            guard !Task.isCancelled else { return }
            if image == nil {
                if let result = await FullScreenImageCache.loadDownsampledOffPoolWithOrientation(from: url, maxPixelSize: sourceDecodeMaxPx) {
                    guard !Task.isCancelled else { return }
                    let loaded = await Self.applyCameraRawAsync(to: result.image, settings: cameraRaw, exifOrientation: imageOrientation, fileOrientation: result.orientation)
                    image = loaded
                } else if !isSupportedPhoto,
                          let qlPreview = await FullScreenImageCache.loadQuickLookPreview(
                            for: url, maxPixelSize: screenMaxPx, scale: screenScale
                          ) {
                    guard !Task.isCancelled else { return }
                    image = qlPreview
                } else {
                    imageLogger.error("\(filename, privacy: .private): Phase 2 failed — could not decode image")
                    await MainActor.run {
                        if expectedGeneration == renderGeneration,
                           currentImageFile?.url == url,
                           effectiveEditRenderMode == requestedEditRenderMode {
                            isLoading = false
                            isRenderingFullPreview = false
                            loadFailure = FullScreenLoadFailure(
                                url: url,
                                isRenderingEdits: isEditedMode
                            )
                        }
                    }
                    return
                }
            }
            guard !Task.isCancelled else { return }
            if isRAW {
                if let candidate = image,
                   FullScreenImageCache.hasEnoughPixels(candidate, for: requiredPixelSize) {
                    image = candidate
                } else if requestedEditRenderMode == .cropOnly, let cameraRaw {
                    // For hold-D crop-only on RAWs with small embedded previews, upgrade from
                    // the fast full-resolution raster decode without running CIRAWFilter.
                    if let result = await FullScreenImageCache.loadFullResolutionOffPoolWithOrientation(from: url),
                       !Task.isCancelled {
                        let correction = ImageFile.orientationCorrection(from: result.orientation, to: imageOrientation)
                        let oriented: CGImage
                        if correction != .up {
                            let rotated = CIImage(cgImage: result.image).oriented(correction)
                            oriented = CameraRawApproximation.createDisplayCGImage(rotated, from: rotated.extent) ?? result.image
                        } else {
                            oriented = result.image
                        }
                        let upgraded: CGImage?
                        if cameraRaw.isPureGeometryCrop {
                            upgraded = FullScreenImageCache.fastCropImage(
                                oriented,
                                settings: cameraRaw,
                                displayOrientation: imageOrientation
                            )
                        } else {
                            upgraded = await Self.applyCameraRawAsync(
                                to: oriented,
                                settings: cameraRaw,
                                exifOrientation: imageOrientation,
                                fileOrientation: imageOrientation
                            )
                        }
                        image = upgraded ?? image
                    }
                } else if cameraRaw != nil {
                    // Retry edited RAW once at full native sensor size. Never discard a
                    // completed full-sensor CIRAWFilter edited render if a straightened crop
                    // or active-area border trim is slightly smaller than `requiredPixelSize`.
                    let nativeRetry = await FullScreenImageCache.decodedForegroundEditedPreview(
                        for: url,
                        settings: cameraRaw,
                        orientation: imageOrientation,
                        screenMaxPx: screenMaxPx,
                        sourceMaxPixelSize: nativeSize.map { max($0.width, $0.height) } ?? sourceDecodeMaxPx
                    )
                    image = nativeRetry ?? image
                } else {
                    image = await FullScreenImageCache.resolvedRAWPreviewAsync(
                        candidate: image, requiredSize: requiredPixelSize
                    ) {
                        await FullScreenImageCache.decodedForegroundEditedPreview(
                            for: url,
                            settings: nil,
                            orientation: imageOrientation,
                            screenMaxPx: screenMaxPx,
                            sourceMaxPixelSize: nativeSize.map { max($0.width, $0.height) } ?? sourceDecodeMaxPx
                        )
                    }
                }
            }
            guard !Task.isCancelled else { return }
            guard let image else {
                await MainActor.run {
                    guard expectedGeneration == renderGeneration,
                          currentImageFile?.url == url,
                          effectiveEditRenderMode == requestedEditRenderMode else { return }
                    isLoading = false
                    isRenderingFullPreview = false
                    loadFailure = FullScreenLoadFailure(url: url, isRenderingEdits: isEditedMode)
                }
                return
            }
            let fullElapsed = CFAbsoluteTimeGetCurrent() - fullStart
            guard !Task.isCancelled else {
                imageLogger.info("\(filename): Phase 2 cancelled after \(String(format: "%.1f", fullElapsed * 1000))ms")
                return
            }
            await MainActor.run {
                guard expectedGeneration == renderGeneration else {
                    imageLogger.info("\(filename): Phase 2 done but generation stale, discarding")
                    return
                }
                if currentImageFile?.url == url, effectiveEditRenderMode == requestedEditRenderMode {
                    imageLogger.info("\(filename): Phase 2 done in \(String(format: "%.1f", fullElapsed * 1000))ms (\(image.width)x\(image.height))")
                    // A zoom decode can finish first; never replace it with fewer pixels.
                    if !isFullResLoaded {
                        currentImage = makeLoadedImage(from: image)
                    }
                    displayedImageURL = url
                    displayedImageMatchesEditMode = true
                    hiResApplied = true
                    lastLoadedOrientation = imageOrientation
                    isLoading = false
                    isRenderingFullPreview = false
                    loadFailure = nil
                    imageCache.store(
                        image,
                        for: url,
                        orientation: imageOrientation,
                        renderToken: renderToken,
                        isEdited: isEditedMode
                    )
                    triggerPrefetch(for: url)
                    loadFullResIfNeeded()
                    warmFitViewCounterpartsIfNeeded(
                        for: url,
                        facts: presentationFacts,
                        activeEditRenderMode: requestedEditRenderMode
                    )
                } else {
                    imageLogger.info("\(filename): Phase 2 done but image changed, discarding")
                }
            }
        }
        fullLoadTask = phase2Task

        // A cached quick preview already fills this role; avoid rendering it twice.
        // View-only documents (e.g. PSD/PSB) AND unedited SDR photos (JPEG/HEIC/PNG/TIFF)
        // have no RAW/HDR/edit split, so Phase 2 is already the exact same single downsampled
        // decode. For edited RAWs (`isRAW && .edited && cameraRaw != nil`), run a fast 1280px
        // bilinear CIRAWFilter draft pass (~150ms) with real RAW Kelvin WB so a crisp, accurate
        // edited preview appears immediately and stays cached across D/M holds while Phase 2
        // renders full Retina resolution.
        let previewStart = CFAbsoluteTimeGetCurrent()
        let p05: Task<CGImage?, Never>?
        if displayPreview == nil && isSupportedPhoto && (isRAW || needsHDRLoad || requestedEditRenderMode == .cropOnly) {
            // Phase 0.5: Screen-sized preview, independent of speculative/HDR work.
            let task = Task.detached(priority: .medium) { () -> CGImage? in
                guard !Task.isCancelled else { return nil }
                if isRAW && requestedEditRenderMode == .edited, let cameraRaw {
                    return await FullScreenImageCache.decodedDraftEditedRAWPreview(
                        for: url,
                        settings: cameraRaw,
                        orientation: imageOrientation,
                        maxPixelSize: 1280
                    )
                }
                if requestedEditRenderMode == .cropOnly, let cameraRaw {
                    // Derive an instant cropped preview from an already-cached original bitmap in
                    // memory when available so holding D never blocks on a full sensor decode.
                    if let cachedOriginal = cache.cachedFullResImage(for: url, orientation: imageOrientation, renderToken: nil, isEdited: false)
                        ?? cache.cachedImage(for: url, orientation: imageOrientation, renderToken: nil, isEdited: false)
                        ?? cache.cachedDisplayPreview(for: url, orientation: imageOrientation, renderToken: nil, isEdited: false) {
                        if cameraRaw.isPureGeometryCrop {
                            return FullScreenImageCache.fastCropImage(
                                cachedOriginal,
                                settings: cameraRaw,
                                displayOrientation: imageOrientation
                            )
                        }
                        return await Self.applyCameraRawAsync(
                            to: cachedOriginal,
                            settings: cameraRaw,
                            exifOrientation: imageOrientation,
                            fileOrientation: imageOrientation
                        )
                    }
                }
                if isRAW {
                    // Sidecar-rotated RAWs can have embedded camera previews whose pixel
                    // orientation does not match the full CIRAWFilter decode. Showing/caching
                    // that fast JPEG causes the loupe to flash, or get stuck after rapid
                    // navigation, at 90 degrees while Phase 2 later renders the correct 180.
                    // Keep the thumbnail placeholder up and let Phase 2 be the first RAW
                    // bitmap for these files.
                    guard fileOrientation == imageOrientation else {
                        imageLogger.info("\(filename): Phase 0.5 skipped for sidecar-rotated RAW (fileOrientation=\(fileOrientation), displayOrientation=\(imageOrientation))")
                        return nil
                    }
                    guard let raw = await FullScreenImageCache.extractEmbeddedPreviewOffPoolWithOrientation(from: url) else { return nil }
                    guard !Task.isCancelled else { return nil }
                    if let cameraRaw, cameraRaw.isPureGeometryCrop {
                        let correction = ImageFile.orientationCorrection(from: raw.orientation, to: imageOrientation)
                        let oriented: CGImage
                        if correction != .up {
                            let rotated = CIImage(cgImage: raw.image).oriented(correction)
                            oriented = CameraRawApproximation.createDisplayCGImage(rotated, from: rotated.extent) ?? raw.image
                        } else {
                            oriented = raw.image
                        }
                        return FullScreenImageCache.fastCropImage(
                            oriented,
                            settings: cameraRaw,
                            displayOrientation: imageOrientation
                        )
                    }
                    return await Self.applyCameraRawAsync(to: raw.image, settings: cameraRaw, exifOrientation: imageOrientation, fileOrientation: raw.orientation)
                }
                // ImageIO can downsample JPEGs before applying edits. Opening them through
                // Core Image first leaves a full source/gain-map decode in the render graph.
                // Use the fast SDR bitmap here; Phase 2 preserves HDR for the final image.
                guard !Task.isCancelled else { return nil }
                guard let raw = await FullScreenImageCache.loadDownsampledOffPoolWithOrientation(from: url, maxPixelSize: sourceDecodeMaxPx) else { return nil }
                guard !Task.isCancelled else { return nil }
                return await Self.applyCameraRawAsync(to: raw.image, settings: cameraRaw, exifOrientation: imageOrientation, fileOrientation: raw.orientation)
            }
            phase05Task = task
            p05 = task
        } else {
            p05 = nil
        }

        await withTaskCancellationHandler {
            if let p05 {
                let preview = await p05.value
                let previewElapsed = CFAbsoluteTimeGetCurrent() - previewStart
                if !Task.isCancelled,
                   let preview,
                   expectedGeneration == renderGeneration,
                   currentImageFile?.url == url,
                   effectiveEditRenderMode == requestedEditRenderMode {
                    // Always cache the preview, but only show it if Phase 2 (retina) hasn't
                    // already won the race — otherwise we'd downgrade a sharp image.
                    imageCache.storeDisplayPreview(
                        preview,
                        for: url,
                        orientation: imageOrientation,
                        renderToken: renderToken,
                        isEdited: isEditedMode
                    )
                    if !hiResApplied {
                        imageLogger.info("\(filename): Phase 0.5 in \(String(format: "%.1f", previewElapsed * 1000))ms (\(preview.width)x\(preview.height))")
                        currentImage = makeLoadedImage(from: preview)
                        displayedImageURL = url
                        displayedImageMatchesEditMode = true
                        lastLoadedOrientation = imageOrientation
                    } else {
                        imageLogger.info("\(filename): Phase 0.5 ready but retina already applied — keeping hi-res")
                    }
                }
            }
            await phase2Task.value
        } onCancel: {
            p05?.cancel()
            phase2Task.cancel()
        }
        if renderGeneration == expectedGeneration {
            if fullLoadTask == phase2Task { fullLoadTask = nil }
            if phase05Task == p05 { phase05Task = nil }
        }
    }

    /// Lazily loads full source resolution when the user zooms in far enough that
    /// the retina-resolution Phase 2 image runs out of detail, caches the result in the
    /// single-photo full-res pair cache, and warms the raw/edited counterpart in the background
    /// so toggling E or holding D while zoomed is instantaneous.
    private func loadFullResIfNeeded() {
        startFullResLoad(directForZoomSwitch: false)
    }

    private func startFullResLoad(directForZoomSwitch: Bool) {
        // Trigger only when zoomed in
        guard zoomScale > 1.0 else {
            isLoadingHires = false
            return
        }
        cancelFitViewWarmTasks()
        guard let url = currentImageFile?.url,
              SupportedImageFormats.isViewableImage(url: url) else { return }

        let screenMaxPx = currentScreenMaxPx
        let knownFacts = cachedPresentationFacts?.imageURL == url ? cachedPresentationFacts : nil
        let requestedEditRenderMode = effectiveEditRenderMode

        if let knownFacts {
            let spec = resolvedVariantSpec(for: url, editRenderMode: requestedEditRenderMode, facts: knownFacts)
            let needsFullRes = FullScreenZoomHiResPolicy.needsFullResolution(
                sourcePixelSize: spec.displayPixelSize,
                screenMaxPx: screenMaxPx
            )

            if isFullResLoaded {
                warmZoomCounterpartIfNeeded(
                    for: url,
                    facts: knownFacts,
                    activeEditRenderMode: requestedEditRenderMode
                )
                return
            }

            if let cachedFullRes = imageCache.cachedFullResImage(
                for: url,
                orientation: spec.imageOrientation,
                renderToken: spec.fullResToken,
                isEdited: spec.fullResIsEdited
            ) {
                if originalCGImage !== cachedFullRes {
                    currentImage = makeLoadedImage(from: cachedFullRes)
                }
                displayedImageURL = url
                displayedImageMatchesEditMode = true
                lastLoadedOrientation = spec.imageOrientation
                isFullResLoaded = true
                hiResApplied = true
                isLoading = false
                isRenderingFullPreview = false
                isLoadingHires = false
                loadFailure = nil
                warmZoomCounterpartIfNeeded(
                    for: url,
                    facts: knownFacts,
                    activeEditRenderMode: requestedEditRenderMode
                )
                return
            }

            // Instant zoomed hold-D when full-res original is already cached and crop is axis-aligned.
            if requestedEditRenderMode == .cropOnly,
               let cropSettings = spec.cameraRaw,
               cropSettings.isPureGeometryCrop,
               let cachedOriginalFullRes = imageCache.cachedFullResImage(
                for: url,
                orientation: spec.imageOrientation,
                renderToken: nil,
                isEdited: false
               ),
               let instantCropped = FullScreenImageCache.fastAxisAlignedCrop(
                cachedOriginalFullRes,
                settings: cropSettings,
                displayOrientation: spec.imageOrientation
               ) {
                imageCache.storeFullRes(
                    instantCropped,
                    for: url,
                    orientation: spec.imageOrientation,
                    renderToken: spec.fullResToken,
                    isEdited: spec.fullResIsEdited
                )
                if originalCGImage !== instantCropped {
                    currentImage = makeLoadedImage(from: instantCropped)
                }
                displayedImageURL = url
                displayedImageMatchesEditMode = true
                lastLoadedOrientation = spec.imageOrientation
                isFullResLoaded = true
                hiResApplied = true
                isLoading = false
                isRenderingFullPreview = false
                isLoadingHires = false
                loadFailure = nil
                warmZoomCounterpartIfNeeded(
                    for: url,
                    facts: knownFacts,
                    activeEditRenderMode: requestedEditRenderMode
                )
                return
            }

            let hasInFlightFullRes = imageCache.hasInFlightFullResTask(
                for: url,
                orientation: spec.imageOrientation,
                renderToken: spec.fullResToken,
                isEdited: spec.fullResIsEdited
            )

            // Only skip decoding on `!needsFullRes` when the matching fit-view image is already
            // displayed (non-direct zoom upgrade). During a direct zoom edit-mode switch, if a
            // warm task finished or failed between the caller's check and here without populating
            // the cache, fall through to decode so `isRenderingFullPreview` cannot stick.
            if !directForZoomSwitch, !needsFullRes, !hasInFlightFullRes {
                if let current = originalCGImage,
                   displayedImageURL == url,
                   displayedImageMatchesEditMode,
                   hiResApplied {
                    imageCache.storeFullRes(
                        current,
                        for: url,
                        orientation: spec.imageOrientation,
                        renderToken: spec.fullResToken,
                        isEdited: spec.fullResIsEdited
                    )
                    isFullResLoaded = true
                    isLoadingHires = false
                }
                warmZoomCounterpartIfNeeded(
                    for: url,
                    facts: knownFacts,
                    activeEditRenderMode: requestedEditRenderMode
                )
                return
            }
        } else {
            guard !isFullResLoaded else { return }
            guard FullScreenZoomHiResPolicy.needsFullResolution(
                sourcePixelSize: sourcePixelSize,
                screenMaxPx: screenMaxPx
            ) else { return }
        }

        guard fullResTask == nil else { return }

        let filename = url.lastPathComponent
        let cache = imageCache
        let isSupportedPhoto = SupportedImageFormats.isSupported(url: url)
        let isNativeHDR = isSupportedPhoto && currentImageFile?.isNativeHDR == true
        let modelCameraRaw = isSupportedPhoto && requestedEditRenderMode != .original
            ? currentImageFile?.cameraRawSettings
            : nil
        let fallbackOrientation = currentImageFile?.exifOrientation ?? 1
        let readsSidecarCameraRaw = isSupportedPhoto && requestedEditRenderMode != .original && modelCameraRaw == nil
        let expectedGeneration = renderGeneration
        let requestID = UUID()
        imageLogger.info("\(filename): Loading full resolution for zoom (mode=\(String(describing: requestedEditRenderMode)))")
        // Hi-res overlay (not the cold-load overlay): the fit-view image is
        // already on screen and sharp enough; this only signals the zoom upgrade.
        if !directForZoomSwitch {
            isLoadingHires = true
        }
        fullResTask = Task.detached(priority: .userInitiated) {
            let facts: FullScreenImagePresentationFacts
            if let knownFacts {
                facts = knownFacts
            } else {
                let factsResult = await FullScreenImagePresentationFactsService.shared.load(
                    imageURL: url,
                    requestID: requestID
                )
                guard case .loaded(let loadedFacts) = factsResult,
                      loadedFacts.requestID == requestID,
                      !Task.isCancelled else {
                    await MainActor.run {
                        guard expectedGeneration == renderGeneration,
                              currentImageFile?.url == url,
                              effectiveEditRenderMode == requestedEditRenderMode else { return }
                        isLoadingHires = false
                        if directForZoomSwitch {
                            isLoading = false
                            isRenderingFullPreview = false
                        }
                        fullResTask = nil
                    }
                    return
                }
                facts = loadedFacts
            }
            let sidecarCameraRaw = readsSidecarCameraRaw ? facts.sidecarCameraRaw : nil
            let cameraRaw = isSupportedPhoto
                ? requestedEditRenderMode.projectedSettings(
                    from: modelCameraRaw ?? sidecarCameraRaw,
                    isNativeHDR: isNativeHDR
                )
                : nil
            let orientation = isSupportedPhoto
                ? (facts.sidecarOrientation ?? fallbackOrientation)
                : (facts.fileOrientation ?? 1)
            let fullResIsEdited = cameraRaw != nil
            let fullResToken = FullScreenImageCache.renderToken(settings: cameraRaw, isEdited: fullResIsEdited)
            let fullStart = CFAbsoluteTimeGetCurrent()
            let image = await cache.loadOrAwaitFullResImage(
                for: url,
                orientation: orientation,
                renderToken: fullResToken,
                isEdited: fullResIsEdited,
                priority: .userInitiated
            ) {
                if requestedEditRenderMode == .cropOnly,
                   let cameraRaw,
                   let cachedOriginal = cache.cachedFullResImage(
                    for: url,
                    orientation: orientation,
                    renderToken: nil,
                    isEdited: false
                   ) {
                    if cameraRaw.isPureGeometryCrop,
                       let cropped = FullScreenImageCache.fastCropImage(
                        cachedOriginal,
                        settings: cameraRaw,
                        displayOrientation: orientation
                       ) {
                        return cropped
                    }
                    if let rendered = await Self.applyCameraRawAsync(
                        to: cachedOriginal,
                        settings: cameraRaw,
                        exifOrientation: orientation,
                        fileOrientation: orientation
                    ) {
                        return rendered
                    }
                }
                return await FullScreenImageCache.decodedFullResolution(
                    for: url,
                    settings: cameraRaw,
                    isNativeHDR: isNativeHDR,
                    orientation: orientation
                )
            }
            let elapsed = CFAbsoluteTimeGetCurrent() - fullStart
            let wasCancelled = Task.isCancelled
            // Always hop to main to clear the overlay, even on cancel/failure, so
            // "Loading hires…" can never get stuck.
            await MainActor.run {
                guard expectedGeneration == renderGeneration,
                      currentImageFile?.url == url,
                      effectiveEditRenderMode == requestedEditRenderMode else { return }
                isLoadingHires = false
                fullResTask = nil
                guard let image else {
                    if directForZoomSwitch, !wasCancelled {
                        isLoading = false
                        isRenderingFullPreview = false
                        loadFailure = FullScreenLoadFailure(
                            url: url,
                            isRenderingEdits: isSupportedPhoto && requestedEditRenderMode != .original
                        )
                    }
                    return
                }
                imageLogger.info("\(filename): Full resolution loaded in \(String(format: "%.1f", elapsed * 1000))ms (\(image.width)x\(image.height))")
                cachedPresentationFacts = facts
                if originalCGImage !== image {
                    currentImage = makeLoadedImage(from: image)
                }
                displayedImageURL = url
                displayedImageMatchesEditMode = true
                lastLoadedOrientation = orientation
                isFullResLoaded = true
                hiResApplied = true
                isLoading = false
                isRenderingFullPreview = false
                loadFailure = nil
                if directForZoomSwitch {
                    triggerPrefetch(for: url)
                }
                warmZoomCounterpartIfNeeded(
                    for: url,
                    facts: facts,
                    activeEditRenderMode: requestedEditRenderMode
                )
            }
        }
    }

    /// Warms counterpart full-resolution variants (original, crop-only mute, and/or edited)
    /// in the background once the active zoomed view is ready, assuming the user zoomed in to
    /// compare raw vs edited details with E, hold-D, or hold-M.
    private func warmZoomCounterpartIfNeeded(
        for url: URL,
        facts: FullScreenImagePresentationFacts,
        activeEditRenderMode: FullScreenEditRenderMode
    ) {
        guard zoomScale > 1.0 else { return }
        let isSupportedPhoto = SupportedImageFormats.isSupported(url: url)
        let isNativeHDR = isSupportedPhoto && currentImageFile?.isNativeHDR == true
        let rawEditedSettings = isSupportedPhoto ? (currentImageFile?.cameraRawSettings ?? facts.sidecarCameraRaw) : nil
        let counterpartModes = FullScreenZoomHiResPolicy.counterpartEditModes(
            currentMode: activeEditRenderMode,
            isSupportedPhoto: isSupportedPhoto,
            rawEditedSettings: rawEditedSettings,
            isNativeHDR: isNativeHDR
        )
        guard !counterpartModes.isEmpty else { return }

        let screenMaxPx = currentScreenMaxPx
        // Warm `.original` before `.cropOnly` so `.cropOnly` can derive directly from the
        // cached full-res original in <1-5ms without decoding the file twice.
        let orderedCounterpartModes = counterpartModes.sorted { lhs, rhs in
            if lhs == .original && rhs == .cropOnly { return true }
            if lhs == .cropOnly && rhs == .original { return false }
            return false
        }
        let cache = imageCache
        for counterpartMode in orderedCounterpartModes {
            let spec = resolvedVariantSpec(for: url, editRenderMode: counterpartMode, facts: facts)
            if cache.cachedFullResImage(
                for: url,
                orientation: spec.imageOrientation,
                renderToken: spec.fullResToken,
                isEdited: spec.fullResIsEdited
            ) != nil {
                continue
            }

            let counterpartNeedsFullRes = FullScreenZoomHiResPolicy.needsFullResolution(
                sourcePixelSize: spec.displayPixelSize,
                screenMaxPx: screenMaxPx
            )

            if !counterpartNeedsFullRes {
                let requiredPx = min(
                    screenMaxPx,
                    spec.displayPixelSize.map { max($0.width, $0.height) } ?? screenMaxPx
                )
                if let existingRetina = cache.cachedImage(
                    for: url,
                    orientation: spec.imageOrientation,
                    renderToken: spec.renderToken,
                    isEdited: spec.isEditedMode,
                    minimumPixelSize: requiredPx
                ) {
                    cache.storeFullRes(
                        existingRetina,
                        for: url,
                        orientation: spec.imageOrientation,
                        renderToken: spec.fullResToken,
                        isEdited: spec.fullResIsEdited
                    )
                    continue
                }
            }

            imageLogger.info("\(url.lastPathComponent): Warming counterpart full-res for zoom (mode=\(String(describing: counterpartMode)))")
            let counterpartCameraRaw = spec.cameraRaw
            let imageOrientation = spec.imageOrientation
            let warmWorker = cache.fullResWarmWorker
            cache.warmFullResImage(
                for: url,
                orientation: imageOrientation,
                renderToken: spec.fullResToken,
                isEdited: spec.fullResIsEdited
            ) {
                if counterpartMode == .cropOnly,
                   let cropSettings = counterpartCameraRaw,
                   let orig = cache.cachedFullResImage(
                    for: url,
                    orientation: imageOrientation,
                    renderToken: nil,
                    isEdited: false
                   ) {
                    if cropSettings.isPureGeometryCrop,
                       let cropped = FullScreenImageCache.fastCropImage(
                        orig,
                        settings: cropSettings,
                        displayOrientation: imageOrientation
                       ) {
                        return cropped
                    }
                    if let rendered = await Self.applyCameraRawAsync(
                        to: orig,
                        settings: cropSettings,
                        exifOrientation: imageOrientation,
                        fileOrientation: imageOrientation
                    ) {
                        return rendered
                    }
                }
                return await FullScreenImageCache.decodedFullResolution(
                    for: url,
                    settings: counterpartCameraRaw,
                    isNativeHDR: isNativeHDR,
                    orientation: imageOrientation,
                    isolation: warmWorker
                )
            }
        }
    }

    private func cancelFitViewWarmTasks() {
        imageCache.cancelSpeculativeFitWarm()
        fitViewWarmURL = nil
    }

    /// Pre-warms screen-resolution counterpart variants (e.g. `.cropOnly` for hold-D and
    /// `.original` for hold-M / E) sequentially in the background under memory-coordinator
    /// tracking once the active fit-view photo is on screen, so holding D or M switches
    /// instantaneously without spawning concurrent RAW decodes.
    private func warmFitViewCounterpartsIfNeeded(
        for url: URL,
        facts: FullScreenImagePresentationFacts,
        activeEditRenderMode: FullScreenEditRenderMode
    ) {
        guard zoomScale <= 1.0 else { return }
        let isSupportedPhoto = SupportedImageFormats.isSupported(url: url)
        let isNativeHDR = isSupportedPhoto && currentImageFile?.isNativeHDR == true
        let rawEditedSettings = isSupportedPhoto ? (currentImageFile?.cameraRawSettings ?? facts.sidecarCameraRaw) : nil
        let counterpartModes = FullScreenZoomHiResPolicy.counterpartEditModes(
            currentMode: activeEditRenderMode,
            isSupportedPhoto: isSupportedPhoto,
            rawEditedSettings: rawEditedSettings,
            isNativeHDR: isNativeHDR
        )
        guard !counterpartModes.isEmpty else { return }

        let screenMaxPx = currentScreenMaxPx
        let isRAW = SupportedImageFormats.isRaw(url: url)
        let nativeSize: CGSize? = if let width = facts.pixelWidth, let height = facts.pixelHeight {
            CGSize(width: width, height: height)
        } else {
            nil
        }
        let cache = imageCache
        let warmWorker = cache.fullResWarmWorker

        struct FitWarmTarget: Sendable {
            let mode: FullScreenEditRenderMode
            let cameraRaw: CameraRawSettings?
            let imageOrientation: Int
            let renderToken: String?
            let isEditedMode: Bool
            let requiredPx: CGFloat
            let sourceDecodeMaxPx: CGFloat
        }

        // Warm `.original` before `.cropOnly` so `.original` decodes fast (~15ms) and `.cropOnly`
        // can crop it directly in memory (<1-5ms) without touching CIRAWFilter.
        let orderedCounterpartModes = counterpartModes.sorted { lhs, rhs in
            if lhs == .original && rhs == .cropOnly { return true }
            if lhs == .cropOnly && rhs == .original { return false }
            return false
        }

        var targets: [FitWarmTarget] = []
        for counterpartMode in orderedCounterpartModes {
            let spec = resolvedVariantSpec(for: url, editRenderMode: counterpartMode, facts: facts)
            let requiredPx = min(
                screenMaxPx,
                spec.displayPixelSize.map { max($0.width, $0.height) } ?? screenMaxPx
            )
            if cache.cachedImage(
                for: url,
                orientation: spec.imageOrientation,
                renderToken: spec.renderToken,
                isEdited: spec.isEditedMode,
                minimumPixelSize: requiredPx
            ) != nil || cache.cachedFullResImage(
                for: url,
                orientation: spec.imageOrientation,
                renderToken: spec.fullResToken,
                isEdited: spec.fullResIsEdited
            ) != nil {
                continue
            }
            let sourceDecodeMaxPx = FullScreenImageCache.cropAwareSourceMaxPixelSize(
                outputMaxPixelSize: screenMaxPx,
                settings: spec.cameraRaw,
                exifOrientation: spec.fileOrientation,
                sourcePixelSize: nativeSize
            )
            targets.append(FitWarmTarget(
                mode: counterpartMode,
                cameraRaw: spec.cameraRaw,
                imageOrientation: spec.imageOrientation,
                renderToken: spec.renderToken,
                isEditedMode: spec.isEditedMode,
                requiredPx: requiredPx,
                sourceDecodeMaxPx: sourceDecodeMaxPx
            ))
        }
        guard !targets.isEmpty else { return }
        let warmTargets = targets
        if fitViewWarmURL != url {
            fitViewWarmURL = url
        }

        cache.startSpeculativeFitWarm {
            for target in warmTargets {
                guard !Task.isCancelled else { return }
                if cache.cachedImage(
                    for: url,
                    orientation: target.imageOrientation,
                    renderToken: target.renderToken,
                    isEdited: target.isEditedMode,
                    minimumPixelSize: target.requiredPx
                ) != nil {
                    continue
                }
                var image: CGImage?
                if target.mode == .cropOnly, let cameraRaw = target.cameraRaw {
                    // Derive `.cropOnly` from the fast original (cached or fast raster decode)
                    // instead of running slow CIRAWFilter sensor demosaicing.
                    var baseOriginal: CGImage? = cache.cachedFullResImage(
                        for: url,
                        orientation: target.imageOrientation,
                        renderToken: nil,
                        isEdited: false
                    ) ?? cache.cachedImage(
                        for: url,
                        orientation: target.imageOrientation,
                        renderToken: nil,
                        isEdited: false,
                        minimumPixelSize: target.sourceDecodeMaxPx
                    )
                    if baseOriginal == nil, !Task.isCancelled, isNativeHDR,
                       let result = await FullScreenImageCache.loadHDRPreviewOffPoolWithOrientation(
                        from: url, maxPixelSize: target.sourceDecodeMaxPx
                       ), !Task.isCancelled {
                        baseOriginal = Self.applyCameraRaw(
                            to: result.image,
                            settings: nil,
                            exifOrientation: target.imageOrientation,
                            fileOrientation: result.orientation
                        )
                    }
                    if baseOriginal == nil, !Task.isCancelled,
                       let result = await FullScreenImageCache.loadDownsampledOffPoolWithOrientation(
                        from: url, maxPixelSize: target.sourceDecodeMaxPx
                       ), !Task.isCancelled {
                        let correction = ImageFile.orientationCorrection(
                            from: result.orientation,
                            to: target.imageOrientation
                        )
                        if correction != .up {
                            let rotated = CIImage(cgImage: result.image).oriented(correction)
                            baseOriginal = CameraRawApproximation.createDisplayCGImage(rotated, from: rotated.extent) ?? result.image
                        } else {
                            baseOriginal = result.image
                        }
                        if let baseOriginal {
                            cache.store(
                                baseOriginal,
                                for: url,
                                orientation: target.imageOrientation,
                                renderToken: nil,
                                isEdited: false
                            )
                        }
                    }
                    if let baseOriginal, !Task.isCancelled {
                        if cameraRaw.isPureGeometryCrop {
                            image = FullScreenImageCache.fastCropImage(
                                baseOriginal,
                                settings: cameraRaw,
                                displayOrientation: target.imageOrientation
                            )
                        } else {
                            image = await Self.applyCameraRawAsync(
                                to: baseOriginal,
                                settings: cameraRaw,
                                exifOrientation: target.imageOrientation,
                                fileOrientation: target.imageOrientation
                            )
                        }
                    }
                } else if let cameraRaw = target.cameraRaw {
                    image = await FullScreenImageCache.decodedEditedPreview(
                        for: url,
                        settings: cameraRaw,
                        orientation: target.imageOrientation,
                        screenMaxPx: screenMaxPx,
                        isolation: warmWorker
                    )
                    if !Task.isCancelled, isRAW,
                       let candidate = image,
                       !FullScreenImageCache.hasEnoughPixels(candidate, for: target.requiredPx) {
                        let nativeRetry = await FullScreenImageCache.decodedEditedPreview(
                            for: url,
                            settings: cameraRaw,
                            orientation: target.imageOrientation,
                            screenMaxPx: screenMaxPx,
                            sourceMaxPixelSize: nativeSize.map { max($0.width, $0.height) } ?? target.sourceDecodeMaxPx,
                            isolation: warmWorker
                        )
                        image = nativeRetry ?? candidate
                    }
                } else {
                    if isNativeHDR,
                       let result = await FullScreenImageCache.loadHDRPreviewOffPoolWithOrientation(
                        from: url, maxPixelSize: target.sourceDecodeMaxPx
                       ),
                       !Task.isCancelled {
                        image = Self.applyCameraRaw(
                            to: result.image,
                            settings: nil,
                            exifOrientation: target.imageOrientation,
                            fileOrientation: result.orientation
                        )
                    }
                    if image == nil, !Task.isCancelled,
                       let result = await FullScreenImageCache.loadDownsampledOffPoolWithOrientation(
                        from: url, maxPixelSize: target.sourceDecodeMaxPx
                       ),
                       !Task.isCancelled {
                        image = await Self.applyCameraRawAsync(
                            to: result.image,
                            settings: nil,
                            exifOrientation: target.imageOrientation,
                            fileOrientation: result.orientation
                        )
                    }
                    if isRAW, !Task.isCancelled {
                        image = await FullScreenImageCache.resolvedRAWPreviewAsync(
                            candidate: image,
                            requiredSize: target.requiredPx
                        ) {
                            await FullScreenImageCache.decodedEditedPreview(
                                for: url,
                                settings: nil,
                                orientation: target.imageOrientation,
                                screenMaxPx: screenMaxPx,
                                sourceMaxPixelSize: nativeSize.map { max($0.width, $0.height) } ?? target.sourceDecodeMaxPx,
                                isolation: warmWorker
                            )
                        }
                    }
                }
                guard !Task.isCancelled, let image else { continue }
                cache.store(
                    image,
                    for: url,
                    orientation: target.imageOrientation,
                    renderToken: target.renderToken,
                    isEdited: target.isEditedMode
                )
            }
        }
    }

    private func triggerPrefetch(for url: URL) {
        guard let currentIndex = viewModel.urlToVisibleIndex[url] else { return }

        let direction: FullScreenImageCache.NavigationDirection
        if let lastIndex = lastNavigationIndex {
            if currentIndex > lastIndex {
                direction = .forward
            } else if currentIndex < lastIndex {
                direction = .backward
            } else {
                direction = .none
            }
        } else {
            direction = .none
        }
        lastNavigationIndex = currentIndex

        let screenScale = NSScreen.main?.backingScaleFactor ?? 2.0
        let screenMaxPx = max(NSScreen.main?.frame.width ?? 3840, NSScreen.main?.frame.height ?? 2160) * screenScale
        let visibleImages = viewModel.visibleImages
        guard let window = FullScreenImageCache.prefetchWindow(
            currentIndex: currentIndex, imageCount: visibleImages.count
        ) else { return }
        // Only neighbours can be prefetched. Avoid rebuilding settings dictionaries
        // for an entire large folder on every arrow-key press.
        let neighbours = visibleImages[window]
        let imageURLs = neighbours.map(\.url)
        let windowIndex = currentIndex - window.lowerBound

        // Build lookups of CameraRaw settings and orientation for prefetch processing
        let settingsLookup: [URL: CameraRawSettings] = {
            var dict: [URL: CameraRawSettings] = [:]
            for image in neighbours {
                // Match the foreground render's HDR normalization so prefetched edited
                // images aren't SDR-clipped (see hdrNormalized).
                if let settings = Self.hdrNormalized(image.cameraRawSettings, isNativeHDR: image.isNativeHDR) {
                    dict[image.url] = settings
                }
            }
            return dict
        }()
        let orientationLookup: [URL: Int] = {
            var dict: [URL: Int] = [:]
            for image in neighbours {
                dict[image.url] = image.exifOrientation
            }
            return dict
        }()

        switch effectiveEditRenderMode {
        case .edited:
            imageCache.startPrefetch(
                currentIndex: windowIndex,
                images: imageURLs,
                direction: direction,
                screenMaxPx: screenMaxPx,
                isEdited: true,
                settingsForURL: { url in settingsLookup[url] },
                orientationForURL: { url in orientationLookup[url] ?? 1 }
            )
        case .original:
            imageCache.startPrefetch(
                currentIndex: windowIndex,
                images: imageURLs,
                direction: direction,
                screenMaxPx: screenMaxPx,
                isEdited: false,
                orientationForURL: { url in orientationLookup[url] ?? 1 }
            )
        case .cropOnly:
            // Transient D-hold preview: avoid replacing neighbour prefetch with a temporary mode.
            break
        }
    }

    private func makeLoadedImage(from cgImage: CGImage) -> LoadedImage {
        originalCGImage = cgImage
        let image = scopeViewModel.showClippedGamut
            ? Self.gamutClipped(cgImage, targetGamut: scopeViewModel.targetGamut)
            : cgImage
        return LoadedImage(cgImage: image, size: CGSize(width: cgImage.width, height: cgImage.height))
    }

    private func makeLoadedImage(from nsImage: NSImage) -> LoadedImage? {
        guard let cgImage = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        return makeLoadedImage(from: cgImage)
    }

    nonisolated private static func rotateCGImage90(_ image: CGImage, clockwise: Bool) -> CGImage? {
        let width = image.width
        let height = image.height
        let colorSpace = CGColorSpaceCreateDeviceRGB()

        guard let context = CGContext(
            data: nil,
            width: height,
            height: width,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        if clockwise {
            context.translateBy(x: 0, y: CGFloat(width))
            context.rotate(by: -.pi / 2)
        } else {
            context.translateBy(x: CGFloat(height), y: 0)
            context.rotate(by: .pi / 2)
        }

        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    // MARK: - Face Rectangles Overlay

    /// Generate a distinct color for a face group based on its UUID
    private func colorForGroup(_ groupID: UUID?) -> Color {
        guard let groupID else { return Color.gray }
        let hue = Double(groupID.uuid.0 ^ groupID.uuid.1) / 256.0
        return Color(hue: hue, saturation: 0.8, brightness: 0.9)
    }

    /// Calculate where the image content is displayed within a container using aspect-fit
    private func calculateImageDisplayRect(imageSize: CGSize, in containerSize: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0,
              containerSize.width > 0, containerSize.height > 0 else {
            return .zero
        }
        let imageAspect = imageSize.width / imageSize.height
        let containerAspect = containerSize.width / containerSize.height
        if imageAspect > containerAspect {
            let displayHeight = containerSize.width / imageAspect
            let yOffset = (containerSize.height - displayHeight) / 2
            return CGRect(x: 0, y: yOffset, width: containerSize.width, height: displayHeight)
        } else {
            let displayWidth = containerSize.height * imageAspect
            let xOffset = (containerSize.width - displayWidth) / 2
            return CGRect(x: xOffset, y: 0, width: displayWidth, height: containerSize.height)
        }
    }

    /// Maps a detection rect (Vision-normalized, bottom-left origin, in the full
    /// display-oriented image frame — stored boxes are file-tag framed, so map them with
    /// `FaceDisplayOrientation.displayRect(forFileRect:)` first) into display-space corners, replicating the
    /// crop + straighten geometry that `CameraRawApproximation.applyCrop` bakes into
    /// the rendered image. Without an effective crop this reduces to a plain
    /// aspect-fit placement (the old `convertFaceRect` behaviour).
    ///
    /// Returns four corners (TL, TR, BR, BL in display space) so callers can stroke a
    /// quad that follows the straighten angle — an axis-aligned rect would drift out
    /// of alignment once the crop is rotated.
    private func detectionCorners(
        _ rect: CGRect,
        crop: CameraRawCrop?,
        imageSize: CGSize,
        in imageDisplayRect: CGRect
    ) -> [CGPoint] {
        // Corners in normalized full-image space, y-up (Vision convention):
        // TL, TR, BR, BL as they appear upright in the displayed image.
        let normCorners = [
            CGPoint(x: rect.minX, y: rect.maxY),
            CGPoint(x: rect.maxX, y: rect.maxY),
            CGPoint(x: rect.maxX, y: rect.minY),
            CGPoint(x: rect.minX, y: rect.minY),
        ]

        // Plain aspect-fit placement when there is no crop to follow.
        func placedDirectly() -> [CGPoint] {
            normCorners.map { p in
                CGPoint(
                    x: imageDisplayRect.minX + p.x * imageDisplayRect.width,
                    y: imageDisplayRect.minY + (1.0 - p.y) * imageDisplayRect.height
                )
            }
        }

        guard let crop, crop.isEffectiveCrop,
              imageSize.width > 0, imageSize.height > 0 else {
            return placedDirectly()
        }

        // Express the crop in the same display-oriented frame the face boxes live in,
        // exactly as applyCrop does before rendering.
        let dc = crop.transformedForDisplay(orientation: currentImageFile?.exifOrientation ?? 1)
        let left = min(dc.left ?? 0, dc.right ?? 1)
        let right = max(dc.left ?? 0, dc.right ?? 1)
        let top = min(dc.top ?? 0, dc.bottom ?? 1)
        let bottom = max(dc.top ?? 0, dc.bottom ?? 1)
        let fracW = right - left
        let fracH = bottom - top
        guard fracW > 0.0001, fracH > 0.0001 else { return placedDirectly() }

        // The renderer outputs exactly fracW·Wf × fracH·Hf pixels, so the full-image
        // pixel dimensions can be recovered from the rendered (cropped) size. Only the
        // aspect ratio matters (absolute scale cancels below), but using real pixels
        // keeps the rotation math identical to applyCrop.
        let wf = imageSize.width / fracW
        let hf = imageSize.height / fracH
        let cx = wf / 2, cy = hf / 2
        // y-up, +angle — matches applyCrop's CGAffineTransform(rotationAngle:).
        let theta = (dc.angle ?? 0) * .pi / 180.0
        let cosT = cos(theta), sinT = sin(theta)

        let cropW = imageSize.width   // == fracW · wf
        let cropH = imageSize.height  // == fracH · hf
        // Upright crop centre in full-image pixels (y-up: top edge is high y).
        let cropCenterX = (left * wf) + cropW / 2
        let cropCenterY = ((1 - bottom) * hf) + cropH / 2
        // Rotate the crop centre about the image centre, as applyCrop does.
        let rcx = cropCenterX - cx, rcy = cropCenterY - cy
        let newCenterX = cx + rcx * cosT - rcy * sinT
        let newCenterY = cy + rcx * sinT + rcy * cosT
        let cropOriginX = newCenterX - cropW / 2
        let cropOriginY = newCenterY - cropH / 2

        return normCorners.map { p in
            let px = p.x * wf, py = p.y * hf
            let dx = px - cx, dy = py - cy
            let rx = cx + dx * cosT - dy * sinT
            let ry = cy + dx * sinT + dy * cosT
            let u = (rx - cropOriginX) / cropW
            let v = (ry - cropOriginY) / cropH
            return CGPoint(
                x: imageDisplayRect.minX + u * imageDisplayRect.width,
                y: imageDisplayRect.minY + (1.0 - v) * imageDisplayRect.height
            )
        }
    }

    /// Closed quad path through four display-space corners.
    private func quadPath(_ corners: [CGPoint]) -> Path {
        var path = Path()
        guard let first = corners.first else { return path }
        path.move(to: first)
        for corner in corners.dropFirst() { path.addLine(to: corner) }
        path.closeSubpath()
        return path
    }

    @ViewBuilder
    private func faceRectanglesOverlay(imageSize: CGSize, containerSize: CGSize) -> some View {
        let faceContext = viewModel.fullScreenFaceContext
        let highlightedFaceID = faceContext?.highlightedFaceID
        let imageDisplayRect = calculateImageDisplayRect(imageSize: imageSize, in: containerSize)

        if let faceVM = faceContext?.faceRecognitionViewModel,
           let url = currentImageFile?.url {
            // Stored boxes are in the file-tag frame; a sidecar-only rotation turns the shown
            // photo. Map every box into the display frame first (detectionCorners then only
            // applies the crop) and draw nothing until that frame is known for this photo.
            let overlayKey = FaceOverlayOrientationKey(
                url: url, displayOrientation: currentImageFile?.exifOrientation ?? 1)
            let faceOrientation = faceOverlayOrientation?.key == overlayKey
                ? faceOverlayOrientation?.orientation : nil
            let shown: (CGRect) -> CGRect = { faceOrientation?.displayRect(forFileRect: $0) ?? $0 }
            let facesInImage = faceOrientation == nil ? [] : faceVM.facesForImage(url)
            let showsSportsNumbers = faceVM.activeLens == .sports
            // A number opened from its tile is marked in every lens, like an opened face.
            let shownNumbers = faceOrientation == nil ? [] : faceVM.numberDetectionsForImage(url)
                .filter { showsSportsNumbers || $0.id == highlightedFaceID }
            // Follow the crop/straighten geometry baked into the rendered image so the
            // boxes stay glued to faces and numbers after a rotated crop (including while D
            // mutes develop adjustments and keeps the crop).
            let displayCrop = effectiveEditRenderMode.keepsCrop ? currentImageFile?.cameraRawSettings?.crop : nil
            ZStack {
                Canvas { context, _ in
                    for face in facesInImage {
                        // While naming, only the face being named stands out.
                        let isHighlighted = face.id == (renamingFace?.id ?? highlightedFaceID)
                        let corners = detectionCorners(shown(face.faceRect), crop: displayCrop, imageSize: imageSize, in: imageDisplayRect)
                        let groupColor = colorForGroup(face.groupID)
                        let lineWidth: CGFloat = isHighlighted ? 4 : 2
                        let opacity: CGFloat = isHighlighted ? 1.0 : 0.5
                        context.stroke(quadPath(corners), with: .color(groupColor.opacity(opacity)), lineWidth: lineWidth)
                        // Named faces get a tag under the box, mirroring the jersey-number
                        // tags. In sports mode the player's number is prefixed: "9 Alice".
                        if let groupID = face.groupID, let name = faceVM.groupName(groupID) {
                            let label = faceVM.groupNumber(groupID).map { "#\($0) \(name)" } ?? name
                            drawTag(
                                context: context,
                                text: label,
                                box: quadPath(corners).boundingRect,
                                color: groupColor,
                                imageDisplayRect: imageDisplayRect,
                                preferBelow: true
                            )
                        }
                    }

                    if showsSportsNumbers {
                        // Jersey-number debug boxes (sports tagging): solid orange for numbers
                        // attached to a face's torso, red for standalone (back-turned) detections.
                        for face in facesInImage {
                            guard let number = face.jerseyNumber, let box = face.jerseyNumberBox else { continue }
                            drawNumberBox(
                                context: context,
                                corners: detectionCorners(shown(box), crop: displayCrop, imageSize: imageSize, in: imageDisplayRect),
                                number: number,
                                confidence: face.numberConfidence,
                                color: .orange,
                                imageDisplayRect: imageDisplayRect
                            )
                        }
                    }
                    for detection in shownNumbers {
                        let isHighlighted = detection.id == highlightedFaceID
                        drawNumberBox(
                            context: context,
                            corners: detectionCorners(shown(detection.boundingBox), crop: displayCrop, imageSize: imageSize, in: imageDisplayRect),
                            number: detection.number,
                            confidence: detection.numberConfidence,
                            color: .red,
                            imageDisplayRect: imageDisplayRect,
                            name: isHighlighted ? detection.resolvedPlayerName : nil,
                            isHighlighted: isHighlighted
                        )
                    }
                }
                .allowsHitTesting(false)

                // Click a face box to name/rename it. Only faces with a group are
                // addressable (synthetic-only faces have nothing to persist a name to).
                ForEach(facesInImage, id: \.id) { face in
                    if let groupID = face.groupID {
                        let box = quadPath(detectionCorners(shown(face.faceRect), crop: displayCrop, imageSize: imageSize, in: imageDisplayRect)).boundingRect
                        Color.clear
                            .contentShape(Rectangle())
                            .frame(width: max(box.width, 12), height: max(box.height, 12))
                            .onTapGesture {
                                // A running scan of this folder would overwrite the rename.
                                guard !faceVM.faceEditingPausedForScan() else { return }
                                renamingFace = RenamingFace(id: face.id, groupID: groupID, initialName: faceVM.groupName(groupID) ?? "")
                            }
                            .accessibilityElement()
                            .accessibilityLabel(faceVM.groupName(groupID).map { String(localized: "Face: \($0)") } ?? String(localized: "Unnamed face"))
                            .accessibilityAddTraits(.isButton)
                            .accessibilityHint("Name or rename this person")
                            .accessibilityAction {
                                guard !faceVM.faceEditingPausedForScan() else { return }
                                renamingFace = RenamingFace(id: face.id, groupID: groupID, initialName: faceVM.groupName(groupID) ?? "")
                            }
                            .popover(isPresented: Binding(
                                get: { renamingFace?.id == face.id },
                                set: { if !$0 { renamingFace = nil } }
                            ), arrowEdge: .trailing) {
                                FaceNamePopover(initialName: renamingFace?.initialName ?? "") { newName in
                                    faceVM.nameGroup(groupID, name: newName.trimmingCharacters(in: .whitespacesAndNewlines))
                                    renamingFace = nil
                                }
                            }
                            // Last: a positioned view fills the whole photo, and the popover
                            // would point at the centre of that instead of at the face.
                            .position(x: box.midX, y: box.midY)
                    }
                }
            }
            .task(id: overlayKey) {
                let resolved = await FaceDisplayOrientation.resolved(
                    for: overlayKey.url, modelDisplayOrientation: overlayKey.displayOrientation)
                guard !Task.isCancelled else { return }
                faceOverlayOrientation = .init(key: overlayKey, orientation: resolved)
            }
            .modifier(PersonShownUpdatePromptModifier(viewModel: faceVM, images: { viewModel.images }))
        }
    }

    /// Stroke a detected jersey-number box and draw a "#9 81%" tag above it (below it when
    /// the box touches the top of the image).
    private func drawNumberBox(
        context: GraphicsContext,
        corners: [CGPoint],
        number: Int,
        confidence: Float?,
        color: Color,
        imageDisplayRect: CGRect,
        name: String? = nil,
        isHighlighted: Bool = false
    ) {
        context.stroke(quadPath(corners), with: .color(color.opacity(isHighlighted ? 1 : 0.9)),
                       lineWidth: isHighlighted ? 4 : 2)
        var label = "#\(number)"
        if let name, !name.isEmpty { label += " \(name)" }
        // Vision reports only coarse confidences (≈0.3/0.5/1.0); a full-confidence tag is
        // pure noise, so only flag the uncertain ones.
        if let confidence, confidence < 0.99 {
            label += " \(Int(confidence * 100))%"
        }
        // Anchor the tag off the quad's upright bounding box so it stays legible even
        // when the box is rotated by the straighten angle.
        drawTag(
            context: context,
            text: label,
            box: quadPath(corners).boundingRect,
            color: color,
            imageDisplayRect: imageDisplayRect,
            preferBelow: false
        )
    }

    /// Draw a small filled "#9" / "Alice" tag hugging `box` (display space). Sits above
    /// the box by default and flips below when it would clip the image's top edge; pass
    /// `preferBelow: true` for name tags, which read better under the face.
    private func drawTag(
        context: GraphicsContext,
        text: String,
        box: CGRect,
        color: Color,
        imageDisplayRect: CGRect,
        preferBelow: Bool
    ) {
        let resolved = context.resolve(
            Text(text)
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(.white)
        )
        let textSize = resolved.measure(in: CGSize(width: 240, height: 40))
        let tagHeight = textSize.height + 2
        let aboveY = box.minY - tagHeight - 2
        let belowY = box.maxY + 2
        let y: CGFloat
        if preferBelow {
            y = (belowY + tagHeight <= imageDisplayRect.maxY) ? belowY : max(aboveY, imageDisplayRect.minY)
        } else {
            y = (aboveY >= imageDisplayRect.minY) ? aboveY : belowY
        }
        let tagRect = CGRect(x: box.minX, y: y, width: textSize.width + 8, height: tagHeight)
        context.fill(Path(roundedRect: tagRect, cornerRadius: 3), with: .color(color.opacity(0.85)))
        context.draw(resolved, at: CGPoint(x: tagRect.midX, y: tagRect.midY), anchor: .center)
    }

    private func colorLabelOverlay(for file: ImageFile) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if showLabelPicker {
                HStack(spacing: 6) {
                    ForEach(ColorLabel.allCases, id: \.self) { label in
                        colorLabelButton(label, for: file)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(.black.opacity(0.6), in: Capsule())
                .padding(.bottom, 6)
            }

            Button {
                showLabelPicker.toggle()
            } label: {
                HStack(spacing: 4) {
                    if let color = file.colorLabel.color {
                        Circle()
                            .fill(color)
                            .frame(width: 12, height: 12)
                        Text(file.colorLabel.displayName)
                            .font(.caption)
                            .foregroundStyle(.white)
                    } else {
                        Circle()
                            .strokeBorder(.white.opacity(0.5), lineWidth: 1)
                            .frame(width: 12, height: 12)
                        Text("Label")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.5))
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.black.opacity(0.6), in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Color label")
            .accessibilityValue(
                showLabelPicker
                    ? String(localized: "\(file.colorLabel.displayName), picker expanded")
                    : String(localized: "\(file.colorLabel.displayName), picker collapsed")
            )
            .accessibilityHint(showLabelPicker ? "Close the color label picker" : "Open the color label picker")
            .accessibilityIdentifier("fullScreen.colorLabelPicker")
        }
    }

    private func colorLabelButton(_ label: ColorLabel, for file: ImageFile) -> some View {
        Button {
            viewModel.setLabelOnFullScreenImage(label)
            showLabelPicker = false
        } label: {
            if let color = label.color {
                Circle()
                    .fill(color)
                    .frame(width: 20, height: 20)
                    .overlay(
                        Circle()
                            .strokeBorder(.white, lineWidth: file.colorLabel == label ? 2 : 0)
                    )
            } else {
                Circle()
                    .strokeBorder(.white.opacity(0.5), lineWidth: 1)
                    .frame(width: 20, height: 20)
                    .overlay(
                        file.colorLabel == .none
                            ? Image(systemName: "xmark")
                                .font(.caption2)
                                .foregroundStyle(.white)
                            : nil
                    )
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(label.displayName) color label")
        .accessibilityValue(file.colorLabel == label ? "Selected" : "Not selected")
        .accessibilityHint("Set this color label and close the picker")
        .accessibilityIdentifier("fullScreen.colorLabel.\(label.rawValue)")
        .accessibilityAddTraits(file.colorLabel == label ? .isSelected : [])
    }

    private func starRatingOverlay(for file: ImageFile) -> some View {
        HStack(spacing: 4) {
            ForEach(1...5, id: \.self) { star in
                starRatingButton(star, for: file)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.black.opacity(0.6), in: Capsule())
    }

    private func starRatingButton(_ star: Int, for file: ImageFile) -> some View {
        Button {
            let newRating: StarRating = star == file.starRating.rawValue
                ? .none
                : StarRating(rawValue: star) ?? .none
            viewModel.setRatingOnFullScreenImage(newRating)
        } label: {
            Image(systemName: star <= file.starRating.rawValue ? "star.fill" : "star")
                .font(.title3)
                .foregroundStyle(star <= file.starRating.rawValue ? .yellow : .white.opacity(0.5))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(star) star rating")
        .accessibilityValue(file.starRating.rawValue == star ? "Selected" : "Not selected")
        .accessibilityHint("Select again to clear this rating")
        .accessibilityIdentifier("fullScreen.rating.\(star)")
        .accessibilityAddTraits(file.starRating.rawValue == star ? .isSelected : [])
    }
}

// MARK: - Presenter (ViewModifier)

private final class FullScreenPresenterState {
    var window: FullScreenWindow?
    weak var hostWindow: NSWindow?
    weak var returnWindow: NSWindow?
    weak var previousFirstResponder: NSResponder?
    var previousPresentationOptions: NSApplication.PresentationOptions?
    var zoomController: ZoomController?
    nonisolated(unsafe) var keyUpMonitor: Any?
    nonisolated(unsafe) var defaultCenterObservers: [NSObjectProtocol] = []
    nonisolated(unsafe) var workspaceObservers: [NSObjectProtocol] = []
    /// Set to `false` when dismissal is triggered externally (app deactivation, Space switch,
    /// native Full Screen transition, or view teardown) so closing does not pull macOS back
    /// to another Space or fight an active transition.
    var dismissalShouldRestoreFocus: Bool = true

    deinit {
        if let keyUpMonitor {
            NSEvent.removeMonitor(keyUpMonitor)
        }
        for observer in defaultCenterObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        for observer in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }
}

private struct FullScreenHostWindowReader: NSViewRepresentable {
    let onWindowChange: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = HostWindowTrackingView()
        view.onWindowChange = onWindowChange
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let view = nsView as? HostWindowTrackingView else { return }
        view.onWindowChange = onWindowChange
        onWindowChange(view.window)
    }

    private final class HostWindowTrackingView: NSView {
        var onWindowChange: ((NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowChange?(window)
        }
    }
}

struct FullScreenPresenter: ViewModifier {
    @Bindable var viewModel: BrowserViewModel
    let scopeViewModel: ScopeViewModel
    let canOpenComparison: () -> Bool
    let onRequestComparison: (Bool) -> Void
    /// Called after the full-screen window closes. Parameter is `true` when focus was already
    /// restored to a specific live responder in the host window (or when focus restoration was
    /// intentionally skipped due to external deactivation/Space switch).
    let onDismissed: (Bool) -> Void
    @State private var presenterState = FullScreenPresenterState()

    func body(content: Content) -> some View {
        content
            .background(
                FullScreenHostWindowReader { window in
                    if let window {
                        presenterState.hostWindow = window
                    }
                }
                .allowsHitTesting(false)
            )
            .onChange(of: viewModel.isFullScreen) { _, newValue in
                if newValue {
                    openFullScreen()
                } else {
                    closeFullScreen()
                }
            }
            .onDisappear {
                if presenterState.window != nil {
                    closeFullScreen(restoreFocusOverride: false)
                    viewModel.isFullScreen = false
                }
            }
    }

    private func openFullScreen() {
        guard presenterState.window == nil else { return }

        let hostWindow = presenterState.hostWindow ?? NSApp.keyWindow ?? NSApp.mainWindow
        guard let screen = hostWindow?.screen ?? NSScreen.main ?? NSScreen.screens.first else {
            // Never leave `isFullScreen` stuck `true` without an active preview window.
            viewModel.isFullScreen = false
            return
        }

        presenterState.returnWindow = hostWindow
        presenterState.previousFirstResponder = hostWindow?.firstResponder
        presenterState.dismissalShouldRestoreFocus = true

        // Hide the macOS menu bar & dock on regular Desktop Spaces so they cannot overlap
        // the full-screen preview; leave native macOS Full Screen presentation options intact.
        let currentOptions = NSApp.presentationOptions
        if let fullScreenOptions = FullScreenWindowBehavior.presentationOptions(for: currentOptions) {
            presenterState.previousPresentationOptions = currentOptions
            NSApp.presentationOptions = fullScreenOptions
        } else {
            presenterState.previousPresentationOptions = nil
        }

        let canCompare = canOpenComparison()

        // Create zoom controller to bridge window events to the view
        let controller = ZoomController()
        presenterState.zoomController = controller

        let isHostNativeFullScreen = currentOptions.contains(.fullScreen)
            || hostWindow?.styleMask.contains(.fullScreen) == true
        let previewFrame = FullScreenWindowBehavior.windowFrame(
            forScreenFrame: screen.frame,
            safeAreaTopInset: screen.safeAreaInsets.top,
            hostWindowFrame: hostWindow?.frame,
            isHostNativeFullScreen: isHostNativeFullScreen
        )

        let window = FullScreenWindow(
            contentRect: previewFrame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.level = FullScreenWindowBehavior.windowLevel
        window.isOpaque = true
        window.backgroundColor = .black
        window.collectionBehavior = FullScreenWindowBehavior.collectionBehavior
        window.hasShadow = false
        window.animationBehavior = .none
        window.isFloatingPanel = false
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.isExcludedFromWindowsMenu = true
        window.onDismiss = { [weak viewModel] in
            // Hide the panel and restore the browser window on the exact same event tick
            // instead of waiting for SwiftUI observation + hosting-view teardown.
            closeFullScreen()
            viewModel?.isFullScreen = false
        }
        window.onStepPhoto = { [weak viewModel] delta in
            viewModel?.stepFullScreen(by: delta)
        }
        window.onOpenComparison = canCompare ? { [weak controller] in
            controller?.openComparison()
        } : nil
        window.onSetRating = { [weak viewModel] ratingValue in
            guard let rating = StarRating(rawValue: ratingValue) else { return }
            viewModel?.setRatingOnFullScreenImage(rating)
        }
        window.onSetLabel = { [weak viewModel] index in
            guard let label = ColorLabel.fromShortcutIndex(index) else { return }
            viewModel?.setLabelOnFullScreenImage(label)
        }
        window.onToggleZoom = { [weak controller] location in
            controller?.toggleZoom(at: location)
        }
        window.onScrollZoom = { [weak controller] delta, location in
            controller?.scrollZoom(delta, at: location)
        }
        window.onToggleUI = { [weak controller] in
            controller?.toggleUI()
        }
        window.onToggleScaling = { [weak controller] in
            controller?.toggleScaling()
        }
        window.onToggleFaceRectangles = { [weak controller] in
            controller?.toggleFaceRectangles()
        }
        window.onToggleEditRendering = { [weak controller] in
            controller?.toggleEditRendering()
        }
        window.onBeginHoldDisableEdits = { [weak controller] in
            controller?.beginHoldDisableEdits()
        }
        window.onEndHoldDisableEdits = { [weak controller] in
            controller?.endHoldDisableEdits()
        }
        window.onBeginHoldBefore = { [weak controller] in
            controller?.beginHoldBefore()
        }
        window.onEndHoldBefore = { [weak controller] in
            controller?.endHoldBefore()
        }
        window.isVideoActive = { [weak controller] in
            controller?.isVideoActive?() ?? false
        }
        window.onToggleVideoPlayPause = { [weak controller] in
            controller?.toggleVideoPlayPause()
        }
        window.onToggleVideoMute = { [weak controller] in
            controller?.toggleVideoMute()
        }
        window.onStepVideoFrame = { [weak controller] count in
            controller?.stepVideoFrame(count)
        }
        window.onSeekVideo = { [weak controller] delta in
            controller?.seekVideo(by: delta)
        }

        let hostingView = NSHostingView(
            rootView: FullScreenImageView(
                viewModel: viewModel,
                scopeViewModel: scopeViewModel,
                canOpenComparison: canCompare,
                onRequestComparison: onRequestComparison,
                windowFrame: previewFrame,
                backingScaleFactor: screen.backingScaleFactor,
                zoomController: controller
            )
        )
        hostingView.wantsLayer = true
        if #available(macOS 26.0, *) {
            hostingView.layer?.preferredDynamicRange = CALayer.DynamicRange.high
        } else {
            hostingView.layer?.wantsExtendedDynamicRangeContent = true
        }
        window.contentView = hostingView
        window.setFrame(previewFrame, display: true)
        window.makeKeyAndOrderFront(nil)

        presenterState.window = window

        // Process-wide local keyUp monitor while the full-screen panel is active (matching
        // Develop's transient preview monitor) so releasing D or M always ends the hold
        // preview even if macOS routes keyUp away from the borderless NSPanel.
        presenterState.keyUpMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { [weak controller] event in
            let keyChar = event.charactersIgnoringModifiers?.lowercased()
            if keyChar == "d" {
                MainActor.assumeIsolated { controller?.endHoldDisableEdits() }
            } else if keyChar == "m" {
                MainActor.assumeIsolated { controller?.endHoldBefore() }
            }
            return event
        }

        // Close full screen when app loses focus (Cmd+Tab, clicking another app)
        let resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak viewModel, weak presenterState, weak window] _ in
            MainActor.assumeIsolated {
                guard let presenterState, let window, presenterState.window === window else { return }
                presenterState.dismissalShouldRestoreFocus = false
                if let saved = presenterState.previousPresentationOptions {
                    presenterState.previousPresentationOptions = nil
                    if !NSApp.presentationOptions.contains(.fullScreen) {
                        NSApp.presentationOptions = saved
                    }
                }
                viewModel?.isFullScreen = false
            }
        }
        presenterState.defaultCenterObservers.append(resignObserver)

        // Dismiss cleanly if the host window enters or exits native macOS Full Screen
        // while the preview overlay is open so it never gets stranded during Space transitions.
        if let hostWindow {
            for name in [NSWindow.willEnterFullScreenNotification, NSWindow.willExitFullScreenNotification] {
                let observer = NotificationCenter.default.addObserver(
                    forName: name,
                    object: hostWindow,
                    queue: .main
                ) { [weak viewModel, weak presenterState, weak window] _ in
                    MainActor.assumeIsolated {
                        guard let presenterState, let window, presenterState.window === window else { return }
                        presenterState.dismissalShouldRestoreFocus = false
                        viewModel?.isFullScreen = false
                    }
                }
                presenterState.defaultCenterObservers.append(observer)
            }
        }

        // If the user switches to another Space while the overlay is open, dismiss it without
        // pulling macOS back to the host window's Space.
        let spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak viewModel, weak presenterState, weak window] _ in
            MainActor.assumeIsolated {
                guard let presenterState, let window,
                      presenterState.window === window,
                      !window.isOnActiveSpace else { return }
                presenterState.dismissalShouldRestoreFocus = false
                viewModel?.isFullScreen = false
            }
        }
        presenterState.workspaceObservers.append(spaceObserver)
    }

    private func closeFullScreen(restoreFocusOverride: Bool? = nil) {
        if let keyUpMonitor = presenterState.keyUpMonitor {
            NSEvent.removeMonitor(keyUpMonitor)
            presenterState.keyUpMonitor = nil
        }
        for observer in presenterState.defaultCenterObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        presenterState.defaultCenterObservers.removeAll()
        for observer in presenterState.workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        presenterState.workspaceObservers.removeAll()

        let windowToClose = presenterState.window
        let returnWindow = presenterState.returnWindow
        let previousResponder = presenterState.previousFirstResponder
        let savedPresentationOptions = presenterState.previousPresentationOptions
        let shouldRestoreFocus = restoreFocusOverride ?? presenterState.dismissalShouldRestoreFocus
        presenterState.window = nil
        presenterState.returnWindow = nil
        presenterState.previousFirstResponder = nil
        presenterState.previousPresentationOptions = nil
        presenterState.zoomController?.isClosing = true
        presenterState.zoomController?.clearActions()
        presenterState.zoomController = nil
        presenterState.dismissalShouldRestoreFocus = true

        if let savedPresentationOptions, !NSApp.presentationOptions.contains(.fullScreen) {
            NSApp.presentationOptions = savedPresentationOptions
        }

        guard let windowToClose else { return }

        // Cancel shared full-screen image cache work synchronously BEFORE `onDismissed` so a
        // rapid reopen or Full Screen → Compare transition starts cleanly and is never wiped
        // by the deferred `NSHostingView` teardown below.
        let imageCache = viewModel.fullScreenImageCache
        imageCache.cancelForegroundEditedPreview()
        imageCache.clearFullRes()
        imageCache.cancelAllPrefetch()
        imageCache.cancelSpeculativeFitWarm()

        // Hide the overlay immediately and restore the host window + first responder BEFORE
        // tearing down the NSHostingView/SwiftUI graph, so exit feels instantaneous (<1 frame).
        windowToClose.onDismiss = nil
        windowToClose.onStepPhoto = nil
        windowToClose.onToggleVideoPlayPause = nil
        windowToClose.onToggleVideoMute = nil
        windowToClose.onStepVideoFrame = nil
        windowToClose.onSeekVideo = nil
        windowToClose.orderOut(nil)
        viewModel.fullScreenFaceContext = nil

        var preservedResponderOrSkippedFocus = !shouldRestoreFocus
        if let returnWindow,
           FullScreenDismissalPolicy.shouldRestoreReturnWindow(
            restoreFocus: shouldRestoreFocus,
            appIsActive: NSApp.isActive,
            returnWindowVisible: returnWindow.isVisible,
            returnWindowOnActiveSpace: returnWindow.isOnActiveSpace
           ) {
            returnWindow.makeKeyAndOrderFront(nil)
            if FullScreenDismissalPolicy.shouldRestoreSpecificResponder(previousResponder, in: returnWindow),
               let responderView = previousResponder as? NSView {
                if returnWindow.makeFirstResponder(responderView) {
                    preservedResponderOrSkippedFocus = true
                }
            }
        } else {
            preservedResponderOrSkippedFocus = true
        }

        onDismissed(preservedResponderOrSkippedFocus)

        // Defer NSHostingView + SwiftUI graph teardown off the interactive dismissal turn.
        DispatchQueue.main.async {
            windowToClose.contentView = nil
            windowToClose.close()
        }
    }
}

extension View {
    func fullScreenImagePresenter(
        viewModel: BrowserViewModel,
        scopeViewModel: ScopeViewModel,
        canOpenComparison: @escaping () -> Bool = { false },
        onRequestComparison: @escaping (Bool) -> Void = { _ in },
        onDismissed: @escaping (Bool) -> Void = { _ in }
    ) -> some View {
        modifier(
            FullScreenPresenter(
                viewModel: viewModel,
                scopeViewModel: scopeViewModel,
                canOpenComparison: canOpenComparison,
                onRequestComparison: onRequestComparison,
                onDismissed: onDismissed
            )
        )
    }
}

/// Inline name/rename field shown in a popover when a face box is clicked in the
/// full-screen viewer. Commits on Return or the Save button.
private struct FaceNamePopover: View {
    let initialName: String
    let onCommit: (String) -> Void

    @State private var name: String = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Person name", text: $name)
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 220)
                .focused($focused)
                .onChange(of: name) { _, newValue in
                    // Names are single-line.
                    let filtered = newValue.replacingOccurrences(of: "\n", with: "")
                        .replacingOccurrences(of: "\r", with: "")
                    if filtered != newValue { name = filtered }
                }
                .onSubmit { onCommit(name) }
            HStack {
                Spacer()
                Button("Save") { onCommit(name) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(12)
        .onAppear {
            name = initialName
            focused = true
        }
    }
}
