import SwiftUI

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
                ScopeLabelsOverlay(scale: scopeViewModel.waveformScale)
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
        case .waveform: "Wave"
        case .parade: "Parade"
        case .vectorscope: "Vector"
        case .chromaticity: "Gamut"
        }
    }
}

// MARK: - Scope Labels Overlay

/// SwiftUI overlay that renders text labels for waveform/parade guide lines.
/// Positioned to match the Metal shader's guide line locations.
struct ScopeLabelsOverlay: View {
    let scale: WaveformScale

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let scaleF = size.width / 720
            let labelMargin = max(68 * scaleF, 24)
            let vm = max(16 * scaleF, 4)
            let dataHeight = size.height - vm * 2
            let fontSize = max(20 * scaleF, 8)

            ForEach(guideLabels, id: \.label) { guide in
                let yFromBottom = vm + guide.fraction * dataHeight
                let y = size.height - yFromBottom
                Text(guide.label)
                    .font(.system(size: fontSize, weight: .bold))
                    .foregroundColor(guide.color)
                    .position(x: labelMargin * 0.45, y: y)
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

/// Displays multiple live scopes simultaneously in the Develop left sidebar
/// (Waveform and Vectorscope enabled by default; Parade and Gamut toggleable alongside them).
struct DevelopMultiScopeView: View {
    let scopeViewModel: ScopeViewModel
    @AppStorage(UserDefaultsKeys.developSidebarScopes) private var storedScopeModes = "waveform,vectorscope"

    private var enabledModes: [ScopeViewModel.ScopeMode] {
        Self.decodeModes(storedScopeModes)
    }

    var body: some View {
        let modes = enabledModes
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 4) {
                ForEach(ScopeViewModel.ScopeMode.allCases, id: \.self) { mode in
                    let isEnabled = modes.contains(mode)
                    Button {
                        toggleMode(mode)
                    } label: {
                        Text(shortLabel(for: mode))
                            .font(.caption.weight(isEnabled ? .semibold : .regular))
                            .foregroundStyle(isEnabled ? Color.white : Color.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                isEnabled ? Color.accentColor : Color.primary.opacity(0.08),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(fullLabel(for: mode)) scope")
                    .accessibilityValue(isEnabled ? "Shown" : "Hidden")
                    .accessibilityAddTraits(isEnabled ? .isSelected : [])
                }

                Spacer(minLength: 4)

                Text(scopeViewModel.waveformScale == .nits ? "HDR" : "SDR")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(scopeViewModel.waveformScale == .nits ? Color.orange : Color.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4))
            }

            ForEach(modes, id: \.self) { mode in
                scopeCard(for: mode)
            }
        }
        .onAppear {
            scopeViewModel.activeMultiScopeModes = Set(enabledModes)
        }
        .onChange(of: storedScopeModes) { _, newValue in
            scopeViewModel.activeMultiScopeModes = Set(Self.decodeModes(newValue))
        }
        .onDisappear {
            scopeViewModel.activeMultiScopeModes = []
        }
    }

    private func scopeCard(for mode: ScopeViewModel.ScopeMode) -> some View {
        let height = cardHeight(for: mode)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(fullLabel(for: mode))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if scopeViewModel.showClippedGamut {
                    Text("Clipped")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            }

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
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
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
                ScopeLabelsOverlay(scale: scopeViewModel.waveformScale)
                    .allowsHitTesting(false)
            }
        }
    }

    private func toggleMode(_ mode: ScopeViewModel.ScopeMode) {
        var current = Set(enabledModes)
        if current.contains(mode) {
            guard current.count > 1 else { return }
            current.remove(mode)
        } else {
            current.insert(mode)
        }
        storedScopeModes = Self.encodeModes(current)
    }

    private func cardHeight(for mode: ScopeViewModel.ScopeMode) -> CGFloat {
        switch mode {
        case .waveform, .parade: 185
        case .vectorscope: 225
        case .chromaticity: 205
        }
    }

    private func shortLabel(for mode: ScopeViewModel.ScopeMode) -> String {
        switch mode {
        case .waveform: "Wave"
        case .parade: "Parade"
        case .vectorscope: "Vector"
        case .chromaticity: "Gamut"
        }
    }

    private func fullLabel(for mode: ScopeViewModel.ScopeMode) -> String {
        switch mode {
        case .waveform: "Waveform"
        case .parade: "RGB Parade"
        case .vectorscope: "Vectorscope"
        case .chromaticity: "Chromaticity"
        }
    }

    static func decodeModes(_ raw: String) -> [ScopeViewModel.ScopeMode] {
        let parsed = Set(
            raw.split(separator: ",").compactMap { ScopeViewModel.ScopeMode(rawValue: String($0)) }
        )
        let ordered = ScopeViewModel.ScopeMode.allCases.filter { parsed.contains($0) }
        return ordered.isEmpty ? [.waveform, .vectorscope] : ordered
    }

    static func encodeModes(_ modes: Set<ScopeViewModel.ScopeMode>) -> String {
        ScopeViewModel.ScopeMode.allCases
            .filter { modes.contains($0) }
            .map(\.rawValue)
            .joined(separator: ",")
    }
}
