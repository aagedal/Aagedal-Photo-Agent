import AppKit
import CoreGraphics
import SwiftUI

enum DetachedScopeContext: String, Hashable, Sendable {
    case develop
    case analysisFullImage
    case analysisSelection
}

struct DetachedScopeWindowID: Hashable, Sendable {
    let context: DetachedScopeContext
    let mode: ScopeViewModel.ScopeMode

    var windowTitle: String {
        switch context {
        case .develop:
            String(localized: "Develop — \(mode.fullDisplayName)")
        case .analysisFullImage:
            String(localized: "Analysis — \(mode.fullDisplayName)")
        case .analysisSelection:
            String(localized: "Analysis Selection — \(mode.fullDisplayName)")
        }
    }

    var autosaveName: String {
        "DetachedScopeWindow.\(context.rawValue).\(mode.rawValue)"
    }

    var defaultContentSize: CGSize {
        switch mode {
        case .waveform, .parade:
            CGSize(width: 720, height: 420)
        case .vectorscope, .chromaticity:
            CGSize(width: 540, height: 540)
        }
    }

    var minimumContentSize: CGSize {
        switch mode {
        case .waveform, .parade:
            CGSize(width: 320, height: 220)
        case .vectorscope, .chromaticity:
            CGSize(width: 280, height: 280)
        }
    }
}

/// Shared image source for detached Image Analysis scope windows so they continue
/// updating when the user switches inspector tabs (e.g. from Scopes to Evidence or Layers)
/// or navigates between photos in the analysis rail.
@MainActor
@Observable
final class AnalysisDetachedScopeSource {
    private(set) var fullImage: CGImage?
    private(set) var selectedImage: CGImage?
    private(set) var fullImageRevision = 0
    private(set) var selectedImageRevision = 0
    @ObservationIgnored private var lastSelectedRegion: CGRect?

    func update(fullImage: CGImage?, selectedRegion: CGRect?) {
        let fullChanged = self.fullImage !== fullImage
        if fullChanged {
            self.fullImage = fullImage
            fullImageRevision &+= 1
        }
        guard fullChanged || lastSelectedRegion != selectedRegion else { return }
        lastSelectedRegion = selectedRegion
        let nextSelected: CGImage?
        if let fullImage, let selectedRegion {
            nextSelected = AnalysisScopeSelection.croppedImage(
                from: fullImage,
                normalizedRect: selectedRegion
            )
        } else {
            nextSelected = nil
        }
        if self.selectedImage !== nextSelected {
            self.selectedImage = nextSelected
            selectedImageRevision &+= 1
        }
    }

    func clear() {
        lastSelectedRegion = nil
        if fullImage != nil {
            fullImage = nil
            fullImageRevision &+= 1
        }
        if selectedImage != nil {
            selectedImage = nil
            selectedImageRevision &+= 1
        }
    }
}

/// Manages resizable standalone scope windows so users can place large scopes on a
/// separate display while keeping the built-in sidebar scopes and closing lost windows
/// directly from the built-in controls.
@MainActor
@Observable
final class DetachedScopeWindowManager {
    static let shared = DetachedScopeWindowManager()

    private(set) var openWindowIDs: Set<DetachedScopeWindowID> = []
    @ObservationIgnored private var windows: [DetachedScopeWindowID: NSWindow] = [:]
    @ObservationIgnored private var delegates: [DetachedScopeWindowID: WindowCloseDelegate] = [:]
    @ObservationIgnored private let persistsWindowFrames: Bool

    init(persistsWindowFrames: Bool = true) {
        self.persistsWindowFrames = persistsWindowFrames
    }

    func isOpen(_ id: DetachedScopeWindowID) -> Bool {
        openWindowIDs.contains(id)
    }

    func openDevelopScope(
        mode: ScopeViewModel.ScopeMode,
        scopeViewModel: ScopeViewModel
    ) {
        let id = DetachedScopeWindowID(context: .develop, mode: mode)
        let visibility = DetachedScopeWindowVisibility()
        openWindow(
            id: id,
            visibility: visibility,
            onBecomeVisible: { [weak scopeViewModel] in
                scopeViewModel?.requestMetalScopeRedraw()
            }
        ) {
            DetachedDevelopScopeContentView(
                mode: mode,
                scopeViewModel: scopeViewModel,
                visibility: visibility
            )
        }
    }

    func openAnalysisScope(
        mode: ScopeViewModel.ScopeMode,
        isSelection: Bool,
        source: AnalysisDetachedScopeSource
    ) {
        let id = DetachedScopeWindowID(
            context: isSelection ? .analysisSelection : .analysisFullImage,
            mode: mode
        )
        let visibility = DetachedScopeWindowVisibility()
        openWindow(id: id, visibility: visibility) {
            DetachedAnalysisScopeContentView(
                mode: mode,
                isSelection: isSelection,
                source: source,
                visibility: visibility
            )
        }
    }

    func focus(_ id: DetachedScopeWindowID) {
        guard let window = windows[id] else { return }
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
    }

    func close(_ id: DetachedScopeWindowID) {
        guard let window = windows[id] else {
            openWindowIDs.remove(id)
            return
        }
        window.close()
    }

    func closeAll(in context: DetachedScopeContext) {
        let matching = openWindowIDs.filter { $0.context == context }
        for id in matching {
            close(id)
        }
    }

    func closeAll() {
        for id in Array(openWindowIDs) {
            close(id)
        }
    }

    private func openWindow<Content: View>(
        id: DetachedScopeWindowID,
        visibility: DetachedScopeWindowVisibility,
        onBecomeVisible: (@MainActor () -> Void)? = nil,
        @ViewBuilder content: () -> Content
    ) {
        if let existing = windows[id] {
            if existing.isMiniaturized {
                existing.deminiaturize(nil)
            }
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let defaultSize = id.defaultContentSize
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: defaultSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = id.windowTitle
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = .black
        window.isOpaque = true
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.contentMinSize = id.minimumContentSize

        let hostingView = NSHostingView(rootView: content())
        window.contentView = hostingView

        let delegate = WindowCloseDelegate(
            onClose: { [weak self] in
                visibility.isVisible = false
                self?.handleWindowDidClose(id)
            },
            onVisibilityChanged: { isVisible in
                visibility.isVisible = isVisible
                if isVisible {
                    onBecomeVisible?()
                }
            }
        )
        window.delegate = delegate

        let cascadeIndex = windows.count
        window.setContentSize(defaultSize)
        if !persistsWindowFrames || !window.setFrameUsingName(id.autosaveName) {
            positionInitialFrame(for: window, offsetIndex: cascadeIndex)
        }
        if persistsWindowFrames {
            window.setFrameAutosaveName(id.autosaveName)
        }

        windows[id] = window
        delegates[id] = delegate
        openWindowIDs.insert(id)

        window.makeKeyAndOrderFront(nil)
    }

    private func handleWindowDidClose(_ id: DetachedScopeWindowID) {
        if let window = windows.removeValue(forKey: id) {
            window.delegate = nil
            window.contentView = nil
        }
        delegates.removeValue(forKey: id)
        openWindowIDs.remove(id)
    }

    private func positionInitialFrame(for window: NSWindow, offsetIndex: Int) {
        let step = CGFloat(offsetIndex % 6) * 28
        if let reference = NSApp?.keyWindow ?? NSApp?.mainWindow {
            let refFrame = reference.frame
            let size = window.frame.size
            let origin = NSPoint(
                x: refFrame.midX - size.width * 0.5 + step,
                y: refFrame.midY - size.height * 0.5 - step
            )
            window.setFrameOrigin(origin)
        } else {
            window.center()
        }
    }

    private final class WindowCloseDelegate: NSObject, NSWindowDelegate {
        private let onClose: @MainActor () -> Void
        private let onVisibilityChanged: (@MainActor (Bool) -> Void)?

        init(
            onClose: @escaping @MainActor () -> Void,
            onVisibilityChanged: (@MainActor (Bool) -> Void)? = nil
        ) {
            self.onClose = onClose
            self.onVisibilityChanged = onVisibilityChanged
        }

        func windowWillClose(_ notification: Notification) {
            MainActor.assumeIsolated {
                onClose()
            }
        }

        func windowDidMiniaturize(_ notification: Notification) {
            MainActor.assumeIsolated {
                onVisibilityChanged?(false)
            }
        }

        func windowDidDeminiaturize(_ notification: Notification) {
            MainActor.assumeIsolated {
                onVisibilityChanged?(true)
            }
        }

        func windowDidChangeOcclusionState(_ notification: Notification) {
            guard let window = notification.object as? NSWindow else { return }
            let isVisible = window.isVisible
                && !window.isMiniaturized
                && window.occlusionState.contains(.visible)
            MainActor.assumeIsolated {
                onVisibilityChanged?(isVisible)
            }
        }
    }
}

@Observable
@MainActor
private final class DetachedScopeWindowVisibility {
    var isVisible: Bool = true
}

/// Header button shared by Develop and Analysis scope cards to open a scope in its own
/// resizable window or close that window if it is already open.
struct DetachedScopeWindowButton: View {
    let windowID: DetachedScopeWindowID
    let onOpen: () -> Void
    var manager: DetachedScopeWindowManager = .shared

    private var isOpen: Bool {
        manager.isOpen(windowID)
    }

    var body: some View {
        Button {
            if isOpen {
                manager.close(windowID)
            } else {
                onOpen()
            }
        } label: {
            if isOpen {
                HStack(spacing: 2) {
                    Image(systemName: "macwindow")
                        .font(.system(size: 10, weight: .medium))
                    Image(systemName: "xmark")
                        .font(.system(size: 7, weight: .bold))
                }
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 4)
                .padding(.vertical, 2)
                .background(
                    Color.accentColor.opacity(0.14),
                    in: RoundedRectangle(cornerRadius: 4)
                )
            } else {
                Image(systemName: "macwindow.badge.plus")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 2)
                    .padding(.vertical, 1)
            }
        }
        .buttonStyle(.plain)
        .help(
            isOpen
                ? String(localized: "Close \(windowID.mode.fullDisplayName) window")
                : String(localized: "Open \(windowID.mode.fullDisplayName) in separate window")
        )
        .accessibilityLabel(
            isOpen
                ? String(localized: "Close \(windowID.mode.fullDisplayName) window")
                : String(localized: "Open \(windowID.mode.fullDisplayName) window")
        )
        .accessibilityValue(isOpen ? String(localized: "Window open") : String(localized: "Window closed"))
        .contextMenu {
            if isOpen {
                Button("Bring Window to Front") {
                    manager.focus(windowID)
                }
                Button("Close Window") {
                    manager.close(windowID)
                }
            } else {
                Button("Open in Separate Window") {
                    onOpen()
                }
            }
        }
    }
}

// MARK: - Detached Window Content Views

private struct DetachedDevelopScopeContentView: View {
    let mode: ScopeViewModel.ScopeMode
    let scopeViewModel: ScopeViewModel
    let visibility: DetachedScopeWindowVisibility
    @Environment(\.displayScale) private var displayScale
    @State private var cpuFallbackModel: ScopeViewModel
    @State private var hasAppliedInitialSize = false

    init(
        mode: ScopeViewModel.ScopeMode,
        scopeViewModel: ScopeViewModel,
        visibility: DetachedScopeWindowVisibility
    ) {
        self.mode = mode
        self.scopeViewModel = scopeViewModel
        self.visibility = visibility
        _cpuFallbackModel = State(
            initialValue: ScopeViewModel(
                scopeMode: mode,
                persistsScopeMode: false
            )
        )
    }

    var body: some View {
        GeometryReader { geometry in
            let contentSize = DetachedScopeSizing.contentSize(
                mode: mode,
                availableSize: geometry.size
            )
            ZStack {
                Color.black

                scopeGraphic(contentSize: contentSize)
                    .frame(width: contentSize.width, height: contentSize.height)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .topTrailing) {
                statusBadges
                    .padding(10)
            }
        }
        .padding(8)
        .background(Color.black)
        .onChange(of: scopeViewModel.isMetalScopeActive, initial: true) {
            syncCPUFallback()
        }
        .onChange(of: scopeViewModel.sourceImageRevision) {
            syncCPUFallback()
        }
        .onChange(of: scopeViewModel.waveformScale) {
            syncCPUFallback()
        }
        .onChange(of: scopeViewModel.showClippedGamut) {
            syncCPUFallback()
        }
        .onChange(of: scopeViewModel.targetGamut) {
            syncCPUFallback()
        }
        .onChange(of: scopeViewModel.displayGamut) {
            syncCPUFallback()
        }
        .onChange(of: visibility.isVisible) { _, isVisible in
            if isVisible {
                syncCPUFallback()
            }
        }
        .onDisappear {
            cpuFallbackModel.updateImage(nil)
        }
    }

    @ViewBuilder
    private func scopeGraphic(contentSize: CGSize) -> some View {
        ZStack {
            if scopeViewModel.isMetalScopeActive,
               let scopePipeline = scopeViewModel.metalScopePipeline,
               let editPipeline = scopeViewModel.metalEditPipeline {
                MetalScopeView(
                    scopePipeline: scopePipeline,
                    editPipeline: editPipeline,
                    mode: mode,
                    waveformScale: scopeViewModel.waveformScale,
                    showClippedGamut: scopeViewModel.showClippedGamut,
                    targetGamut: scopeViewModel.targetGamut.shaderIndex,
                    displayGamut: scopeViewModel.displayGamut.shaderIndex,
                    isContinuouslyRendering: scopeViewModel.isDragMode && visibility.isVisible,
                    coordinator: nil,
                    onRegisterCoordinator: { scopeViewModel.registerMetalCoordinator($0) },
                    onUnregisterCoordinator: { scopeViewModel.unregisterMetalCoordinator($0) }
                )
                .id(mode)
            } else {
                ZStack {
                    if let image = cpuFallbackModel.scopeImage {
                        Image(nsImage: image)
                            .resizable()
                            .interpolation(.high)
                    } else if cpuFallbackModel.isComputing {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text("No image")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .task(id: DetachedScopeRenderSizeIdentity(size: contentSize, scale: displayScale)) {
                    guard let pixelSize = ScopeRenderRequest.outputPixelSize(
                        for: contentSize,
                        backingScale: displayScale
                    ) else { return }
                    if hasAppliedInitialSize {
                        do {
                            try await Task.sleep(for: .milliseconds(120))
                        } catch {
                            return
                        }
                    } else {
                        hasAppliedInitialSize = true
                    }
                    cpuFallbackModel.setOutputPixelSize(pixelSize)
                }
            }

            if mode == .waveform || mode == .parade {
                ScopeLabelsOverlay(
                    scale: scopeViewModel.waveformScale,
                    isMetal: scopeViewModel.isMetalScopeActive
                )
                .allowsHitTesting(false)
            }
        }
    }

    @ViewBuilder
    private var statusBadges: some View {
        HStack(spacing: 6) {
            if scopeViewModel.showClippedGamut {
                Text("Clipped")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 4))
            }
            if mode == .waveform || mode == .parade {
                Text(scopeViewModel.waveformScale == .nits ? "HDR" : "SDR")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(scopeViewModel.waveformScale == .nits ? Color.orange : Color.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 4))
            }
        }
        .allowsHitTesting(false)
    }

    private func syncCPUFallback() {
        if scopeViewModel.isMetalScopeActive {
            cpuFallbackModel.updateImage(nil)
            return
        }
        guard visibility.isVisible else { return }
        cpuFallbackModel.waveformScale = scopeViewModel.waveformScale
        cpuFallbackModel.showClippedGamut = scopeViewModel.showClippedGamut
        cpuFallbackModel.targetGamut = scopeViewModel.targetGamut
        cpuFallbackModel.displayGamut = scopeViewModel.displayGamut
        cpuFallbackModel.updateImage(scopeViewModel.currentSourceImage)
    }
}

private struct DetachedAnalysisScopeContentView: View {
    let mode: ScopeViewModel.ScopeMode
    let isSelection: Bool
    let source: AnalysisDetachedScopeSource
    let visibility: DetachedScopeWindowVisibility
    @Environment(\.displayScale) private var displayScale
    @State private var model: ScopeViewModel
    @State private var hasAppliedInitialSize = false

    init(
        mode: ScopeViewModel.ScopeMode,
        isSelection: Bool,
        source: AnalysisDetachedScopeSource,
        visibility: DetachedScopeWindowVisibility
    ) {
        self.mode = mode
        self.isSelection = isSelection
        self.source = source
        self.visibility = visibility
        _model = State(
            initialValue: ScopeViewModel(
                scopeMode: mode,
                persistsScopeMode: false
            )
        )
    }

    private var activeRevision: Int {
        isSelection ? source.selectedImageRevision : source.fullImageRevision
    }

    private var activeImage: CGImage? {
        isSelection ? source.selectedImage : source.fullImage
    }

    var body: some View {
        GeometryReader { geometry in
            let contentSize = DetachedScopeSizing.contentSize(
                mode: mode,
                availableSize: geometry.size
            )
            ZStack {
                Color.black

                ZStack {
                    if let image = model.scopeImage {
                        Image(nsImage: image)
                            .resizable()
                            .interpolation(.high)
                            .accessibilityLabel("\(mode.fullDisplayName) scope")
                    } else if model.isComputing {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text(isSelection ? String(localized: "No selection") : String(localized: "No image"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if mode == .waveform || mode == .parade {
                        ScopeLabelsOverlay(scale: model.waveformScale, isMetal: false)
                            .allowsHitTesting(false)
                    }
                }
                .frame(width: contentSize.width, height: contentSize.height)
                .task(id: DetachedScopeRenderSizeIdentity(size: contentSize, scale: displayScale)) {
                    guard let pixelSize = ScopeRenderRequest.outputPixelSize(
                        for: contentSize,
                        backingScale: displayScale
                    ) else { return }
                    if hasAppliedInitialSize {
                        do {
                            try await Task.sleep(for: .milliseconds(120))
                        } catch {
                            return
                        }
                    } else {
                        hasAppliedInitialSize = true
                    }
                    model.setOutputPixelSize(pixelSize)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .topTrailing) {
                if model.isComputing {
                    ProgressView()
                        .controlSize(.mini)
                        .padding(10)
                }
            }
        }
        .padding(8)
        .background(Color.black)
        .onChange(of: activeRevision, initial: true) {
            if visibility.isVisible {
                model.updateImage(activeImage)
            }
        }
        .onChange(of: visibility.isVisible) { _, isVisible in
            if isVisible {
                model.updateImage(activeImage)
            }
        }
        .onDisappear {
            model.updateImage(nil)
        }
    }
}

nonisolated enum DetachedScopeSizing {
    static func contentSize(
        mode: ScopeViewModel.ScopeMode,
        availableSize: CGSize
    ) -> CGSize {
        let width = max(availableSize.width, 0)
        let height = max(availableSize.height, 0)
        switch mode {
        case .waveform, .parade:
            return CGSize(width: width, height: height)
        case .vectorscope, .chromaticity:
            let side = min(width, height)
            return CGSize(width: side, height: side)
        }
    }
}

private struct DetachedScopeRenderSizeIdentity: Hashable {
    let width: Int
    let height: Int
    let scale: Int

    init(size: CGSize, scale: CGFloat) {
        width = Int(size.width.rounded())
        height = Int(size.height.rounded())
        self.scale = Int((scale * 100).rounded())
    }
}
