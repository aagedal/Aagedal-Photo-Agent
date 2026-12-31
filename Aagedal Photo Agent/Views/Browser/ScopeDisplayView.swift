import SwiftUI
import UniformTypeIdentifiers

struct ScopeDisplayView: View {
    let scopeViewModel: ScopeViewModel
    @Binding var isExpanded: Bool
    @State private var hoveredMode: ScopeViewModel.ScopeMode?

    /// Fixed height of the scope area — independent of the sidebar width.
    private let scopeHeight = ScopePresentationSizing.sidebarHeight

    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: 6) {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        isExpanded.toggle()
                    }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
                .buttonStyle(.plain)
                .help(isExpanded ? "Collapse scopes" : "Expand scopes")
                .accessibilityLabel(isExpanded ? "Collapse scopes" : "Expand scopes")
                .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")

                if isExpanded {
                    ForEach(ScopeViewModel.ScopeMode.allCases, id: \.self) { mode in
                        Button {
                            scopeViewModel.scopeMode = mode
                        } label: {
                            Text(label(for: mode))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(
                                    scopeViewModel.scopeMode == mode
                                        ? Color.primary
                                        : Color.secondary.opacity(0.5)
                                )
                                .underline(hoveredMode == mode)
                        }
                        .buttonStyle(.plain)
                        .onHover { hovering in
                            hoveredMode = hovering ? mode : nil
                        }
                        .accessibilityLabel("\(label(for: mode)) scope")
                        .accessibilityValue(
                            scopeViewModel.scopeMode == mode ? "Selected" : "Not selected"
                        )
                        .accessibilityAddTraits(
                            scopeViewModel.scopeMode == mode ? .isSelected : []
                        )
                    }
                } else {
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            isExpanded = true
                        }
                    } label: {
                        Text("Scopes")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Expand scope controls")
                    Spacer()
                    Text(label(for: scopeViewModel.scopeMode))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if isExpanded {
                // GeometryReader sizes from its parent (not its children), so the
                // background tracks the sidebar width and shrinks back correctly
                // when the sidebar narrows again.
                GeometryReader { geo in
                    let content = scopeContentSize(forWidth: geo.size.width)
                    ZStack {
                        // Background always fills the full available width. Black so
                        // it's seamless with the scopes' own black backgrounds
                        // (e.g. the centered vectorscope square).
                        Color.black

                        // The scope graphic, sized per-mode and centered.
                        scopeGraphic
                            .frame(width: content.width, height: content.height)
                    }
                    .frame(width: geo.size.width, height: scopeHeight)
                }
                .frame(height: scopeHeight)
                .clipShape(RoundedRectangle(cornerRadius: 4))
            }
        }
    }

    @ViewBuilder
    private var scopeGraphic: some View {
        ZStack {
            if scopeViewModel.isMetalScopeActive,
               let scopePipeline = scopeViewModel.metalScopePipeline,
               let editPipeline = scopeViewModel.metalEditPipeline {
                MetalScopeView(
                    scopePipeline: scopePipeline,
                    editPipeline: editPipeline,
                    mode: scopeViewModel.scopeMode,
                    waveformScale: scopeViewModel.waveformScale,
                    showClippedGamut: scopeViewModel.showClippedGamut,
                    targetGamut: scopeViewModel.targetGamut.shaderIndex,
                    displayGamut: scopeViewModel.displayGamut.shaderIndex,
                    isContinuouslyRendering: scopeViewModel.isDragMode,
                    coordinator: scopeViewModel.metalScopeCoordinator
                )
            } else if let image = scopeViewModel.scopeImage {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
            } else if scopeViewModel.isComputing {
                ProgressView()
                    .controlSize(.small)
            }

            // Unified label overlay for both Metal and CPU scope paths
            if scopeViewModel.scopeMode != .vectorscope && scopeViewModel.scopeMode != .chromaticity {
                ScopeLabelsOverlay(
                    scale: scopeViewModel.waveformScale,
                    isMetal: scopeViewModel.isMetalScopeActive
                )
                .allowsHitTesting(false)
            }
        }
    }

    /// Size the scope graphic occupies (centered on the background) for a given
    /// available width. Height stays fixed; only the width adapts per-mode.
    private func scopeContentSize(forWidth width: CGFloat) -> CGSize {
        ScopePresentationSizing.contentSize(
            mode: scopeViewModel.scopeMode,
            availableSize: CGSize(width: width, height: scopeHeight)
        )
    }

    private func label(for mode: ScopeViewModel.ScopeMode) -> String {
        switch mode {
        case .waveform: String(localized: "Wave")
        case .parade: String(localized: "Parade")
        case .vectorscope: String(localized: "Vector")
        case .chromaticity: String(localized: "Gamut")
        }
    }
}

// MARK: - Scope Labels Overlay

/// SwiftUI overlay that renders text labels for waveform/parade guide lines.
/// Positioned to match either the Metal shader's 720×720 stretched layout or the CPU
/// `ScopeRenderService` backing-pixel metrics.
struct ScopeLabelsOverlay: View {
    let scale: WaveformScale
    var isMetal: Bool = true
    @Environment(\.displayScale) private var displayScale

    nonisolated struct LayoutMetrics: Equatable {
        let labelMargin: CGFloat
        let verticalMargin: CGFloat
        let fontSize: CGFloat
    }

    nonisolated static func layoutMetrics(
        for size: CGSize,
        displayScale: CGFloat,
        isMetal: Bool
    ) -> LayoutMetrics {
        guard size.width > 0, size.height > 0 else {
            return LayoutMetrics(labelMargin: 0, verticalMargin: 0, fontSize: 8)
        }
        let widthScale = size.width / 720
        let fontSize = max(20 * widthScale, 8)
        if isMetal {
            // MetalScopePipeline renders into a fixed 720×720 texture (labelMargin=68,
            // verticalMargin=16) and blits it stretched to fill the drawable.
            return LayoutMetrics(
                labelMargin: (68.0 / 720.0) * size.width,
                verticalMargin: (16.0 / 720.0) * size.height,
                fontSize: fontSize
            )
        }
        // CPU ScopeRenderService computes pixel margins against the clamped output pixel size.
        let pixelSize = ScopeRenderRequest.outputPixelSize(
            for: size,
            backingScale: max(displayScale, 1)
        ) ?? CGSize(width: 720, height: 720)
        let pixelWidth = max(Int(pixelSize.width), 1)
        let pixelHeight = max(Int(pixelSize.height), 1)
        let pxScale = CGFloat(pixelWidth) / 720
        let pxLabelMargin = CGFloat(max(Int(68 * pxScale), 24))
        let pxVerticalMargin = CGFloat(max(Int(16 * pxScale), 4))
        return LayoutMetrics(
            labelMargin: pxLabelMargin * (size.width / CGFloat(pixelWidth)),
            verticalMargin: pxVerticalMargin * (size.height / CGFloat(pixelHeight)),
            fontSize: fontSize
        )
    }

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let metrics = Self.layoutMetrics(
                for: size,
                displayScale: displayScale,
                isMetal: isMetal
            )
            let dataHeight = max(0, size.height - metrics.verticalMargin * 2)

            ForEach(guideLabels, id: \.label) { guide in
                let yFromBottom = metrics.verticalMargin + guide.fraction * dataHeight
                let y = size.height - yFromBottom
                Text(guide.label)
                    .font(.system(size: metrics.fontSize, weight: .bold))
                    .foregroundColor(guide.color)
                    .position(x: metrics.labelMargin * 0.45, y: y)
            }
        }
    }

    private var guideLabels: [(fraction: CGFloat, label: String, color: Color)] {
        let labelGray = Color(white: 0.55)
        switch scale {
        case .percentage:
            return [
                (0.0, "0", labelGray),
                (0.25, "25", labelGray),
                (0.5, "50", labelGray),
                (0.75, "75", labelGray),
                (1.0, "100", labelGray),
            ]
        case .nits:
            let hdrColor = Color(red: 0.9, green: 0.65, blue: 0.2)
            return [
                (CGFloat(WaveformScale.nitsFraction(0)), "0", labelGray),
                (CGFloat(WaveformScale.nitsFraction(100)), "100", labelGray),
                (CGFloat(WaveformScale.nitsFraction(500)), "500", labelGray),
                (CGFloat(WaveformScale.nitsFraction(1000)), "1k", labelGray),
                (CGFloat(WaveformScale.nitsFraction(2000)), "2k", labelGray),
                (CGFloat(WaveformScale.nitsFraction(165)), "SDR", .white),
                (CGFloat(WaveformScale.nitsFraction(260)), "HDR", hdrColor),
            ]
        }
    }
}

// MARK: - Multi-Scope Develop Sidebar

/// Displays collapsible, drag-reorderable live scopes in the Develop left sidebar
/// (Waveform and Vectorscope expanded by default; RGB Parade and Chromaticity collapsed).
struct DevelopMultiScopeView: View {
    let scopeViewModel: ScopeViewModel
    @AppStorage(UserDefaultsKeys.developSidebarScopes) private var storedScopeModes = "waveform,vectorscope"
    @AppStorage(UserDefaultsKeys.developSidebarScopeOrder) private var storedScopeOrder = "waveform,vectorscope,parade,chromaticity"
    @State private var draggingMode: ScopeViewModel.ScopeMode?

    private var expandedModes: Set<ScopeViewModel.ScopeMode> {
        Set(Self.decodeModes(storedScopeModes))
    }

    private var orderedModes: [ScopeViewModel.ScopeMode] {
        Self.decodeOrder(storedScopeOrder)
    }

    var body: some View {
        let expanded = expandedModes
        let ordered = orderedModes
        VStack(alignment: .leading, spacing: 8) {
            ForEach(ordered, id: \.self) { mode in
                scopeCard(for: mode, isExpanded: expanded.contains(mode))
                    .opacity(draggingMode == mode ? 0.45 : 1)
                    .onDrag {
                        draggingMode = mode
                        return NSItemProvider(object: mode.rawValue as NSString)
                    }
                    .onDrop(
                        of: [.plainText],
                        delegate: ScopeReorderDropDelegate(
                            targetMode: mode,
                            draggingMode: $draggingMode,
                            onMove: { source, destination in
                                reorder(moving: source, to: destination)
                            }
                        )
                    )
            }
        }
        .onAppear {
            scopeViewModel.isMultiScopeLayoutActive = true
            scopeViewModel.activeMultiScopeModes = expandedModes
        }
        .onChange(of: storedScopeModes) { _, newValue in
            scopeViewModel.activeMultiScopeModes = Set(Self.decodeModes(newValue))
        }
        .onDisappear {
            draggingMode = nil
            scopeViewModel.activeMultiScopeModes = []
            scopeViewModel.isMultiScopeLayoutActive = false
        }
        .onContinuousHover { phase in
            if case .active = phase, NSEvent.pressedMouseButtons == 0, draggingMode != nil {
                draggingMode = nil
            }
        }
    }

    private func scopeCard(for mode: ScopeViewModel.ScopeMode, isExpanded: Bool) -> some View {
        let height = cardHeight(for: mode)
        return VStack(alignment: .leading, spacing: isExpanded ? 6 : 0) {
            HStack(spacing: 6) {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        toggleMode(mode)
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                            .frame(width: 10)
                        Text(fullLabel(for: mode))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(isExpanded ? .primary : .secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(fullLabel(for: mode)) scope")
                .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
                .accessibilityAddTraits(isExpanded ? .isSelected : [])

                Spacer(minLength: 4)

                if isExpanded && scopeViewModel.showClippedGamut {
                    Text("Clipped")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }

                if isExpanded && (mode == .waveform || mode == .parade) {
                    Text(scopeViewModel.waveformScale == .nits ? "HDR" : "SDR")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(scopeViewModel.waveformScale == .nits ? Color.orange : Color.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4))
                }

                DetachedScopeWindowButton(
                    windowID: DetachedScopeWindowID(context: .develop, mode: mode),
                    onOpen: {
                        DetachedScopeWindowManager.shared.openDevelopScope(
                            mode: mode,
                            scopeViewModel: scopeViewModel
                        )
                    }
                )

                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .help("Drag to reorder scopes")
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)

            if isExpanded {
                GeometryReader { geo in
                    let content = ScopePresentationSizing.contentSize(
                        mode: mode,
                        availableSize: CGSize(width: geo.size.width, height: height)
                    )
                    ZStack {
                        Color.black
                        scopeGraphic(for: mode)
                            .frame(width: content.width, height: content.height)
                    }
                    .frame(width: geo.size.width, height: height)
                }
                .frame(height: height)
                .clipShape(RoundedRectangle(cornerRadius: 5))
                .padding(.horizontal, 6)
                .padding(.bottom, 6)
            }
        }
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 7))
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
    }

    @ViewBuilder
    private func scopeGraphic(for mode: ScopeViewModel.ScopeMode) -> some View {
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
                    isContinuouslyRendering: scopeViewModel.isDragMode,
                    coordinator: nil,
                    onRegisterCoordinator: { scopeViewModel.registerMetalCoordinator($0) },
                    onUnregisterCoordinator: { scopeViewModel.unregisterMetalCoordinator($0) }
                )
                .id(mode)
            } else if let image = scopeViewModel.multiScopeImages[mode] {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
            } else if scopeViewModel.isComputing {
                ProgressView()
                    .controlSize(.small)
            }

            if mode != .vectorscope && mode != .chromaticity {
                ScopeLabelsOverlay(
                    scale: scopeViewModel.waveformScale,
                    isMetal: scopeViewModel.isMetalScopeActive
                )
                .allowsHitTesting(false)
            }
        }
    }

    private func toggleMode(_ mode: ScopeViewModel.ScopeMode) {
        var current = expandedModes
        if current.contains(mode) {
            current.remove(mode)
        } else {
            current.insert(mode)
        }
        storedScopeModes = Self.encodeModes(current)
    }

    private func reorder(moving source: ScopeViewModel.ScopeMode, to destination: ScopeViewModel.ScopeMode) {
        let updated = Self.reordered(orderedModes, moving: source, to: destination)
        guard updated != orderedModes else { return }
        withAnimation(.snappy(duration: 0.18)) {
            storedScopeOrder = Self.encodeOrder(updated)
        }
    }

    private func cardHeight(for mode: ScopeViewModel.ScopeMode) -> CGFloat {
        switch mode {
        case .waveform, .parade: 185
        case .vectorscope: 225
        case .chromaticity: 205
        }
    }

    private func fullLabel(for mode: ScopeViewModel.ScopeMode) -> String {
        mode.fullDisplayName
    }

    private static let emptyModesSentinel = "none"
    static let defaultOrder: [ScopeViewModel.ScopeMode] = [
        .waveform, .vectorscope, .parade, .chromaticity,
    ]

    static func decodeModes(
        _ raw: String,
        defaultExpanded: [ScopeViewModel.ScopeMode] = [.waveform, .vectorscope]
    ) -> [ScopeViewModel.ScopeMode] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == emptyModesSentinel {
            return []
        }
        let parsed = Set(
            trimmed.split(separator: ",").compactMap { ScopeViewModel.ScopeMode(rawValue: String($0)) }
        )
        let ordered = ScopeViewModel.ScopeMode.allCases.filter { parsed.contains($0) }
        return ordered.isEmpty ? defaultExpanded : ordered
    }

    static func encodeModes(_ modes: Set<ScopeViewModel.ScopeMode>) -> String {
        guard !modes.isEmpty else { return emptyModesSentinel }
        return ScopeViewModel.ScopeMode.allCases
            .filter { modes.contains($0) }
            .map(\.rawValue)
            .joined(separator: ",")
    }

    static func decodeOrder(_ raw: String) -> [ScopeViewModel.ScopeMode] {
        var seen = Set<ScopeViewModel.ScopeMode>()
        var result: [ScopeViewModel.ScopeMode] = []
        for token in raw.split(separator: ",") {
            guard let mode = ScopeViewModel.ScopeMode(rawValue: String(token)),
                  seen.insert(mode).inserted else { continue }
            result.append(mode)
        }
        for fallback in defaultOrder where seen.insert(fallback).inserted {
            result.append(fallback)
        }
        return result
    }

    static func encodeOrder(_ modes: [ScopeViewModel.ScopeMode]) -> String {
        var seen = Set<ScopeViewModel.ScopeMode>()
        var normalized: [ScopeViewModel.ScopeMode] = []
        for mode in modes where seen.insert(mode).inserted {
            normalized.append(mode)
        }
        for fallback in defaultOrder where seen.insert(fallback).inserted {
            normalized.append(fallback)
        }
        return normalized.map(\.rawValue).joined(separator: ",")
    }

    static func reordered(
        _ order: [ScopeViewModel.ScopeMode],
        moving source: ScopeViewModel.ScopeMode,
        to destination: ScopeViewModel.ScopeMode
    ) -> [ScopeViewModel.ScopeMode] {
        guard source != destination,
              let fromIndex = order.firstIndex(of: source),
              let toIndex = order.firstIndex(of: destination) else {
            return order
        }
        var updated = order
        let moved = updated.remove(at: fromIndex)
        updated.insert(moved, at: toIndex)
        return updated
    }
}

struct ScopeReorderDropDelegate: DropDelegate {
    let targetMode: ScopeViewModel.ScopeMode
    @Binding var draggingMode: ScopeViewModel.ScopeMode?
    let onMove: (ScopeViewModel.ScopeMode, ScopeViewModel.ScopeMode) -> Void

    func dropEntered(info: DropInfo) {
        guard let draggingMode, draggingMode != targetMode else { return }
        onMove(draggingMode, targetMode)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        draggingMode = nil
        return true
    }
}
