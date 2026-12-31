import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Stacked, collapsible, drag-reorderable scopes for Image Analysis matching the
/// Develop sidebar design. All four full-image scopes are expanded by default.
/// When a region is selected on the image, compact Waveform and Vectorscope
/// mini-scopes for the selection appear automatically above the full-image scopes
/// and disappear as soon as the selection is cleared.
struct AnalysisScopeWorkspace: View {
    let sourceImage: CGImage?
    @Binding var selectedRegion: CGRect?
    let detachedSource: AnalysisDetachedScopeSource

    @AppStorage(UserDefaultsKeys.analysisSidebarScopes)
    private var storedScopeModes = "waveform,vectorscope,parade,chromaticity"
    @AppStorage(UserDefaultsKeys.analysisSidebarScopeOrder)
    private var storedScopeOrder = "waveform,vectorscope,parade,chromaticity"

    @State private var draggingMode: ScopeViewModel.ScopeMode?
    @State private var waveform = ScopeViewModel(
        scopeMode: .waveform,
        persistsScopeMode: false
    )
    @State private var parade = ScopeViewModel(
        scopeMode: .parade,
        persistsScopeMode: false
    )
    @State private var vectorscope = ScopeViewModel(
        scopeMode: .vectorscope,
        persistsScopeMode: false
    )
    @State private var chromaticity = ScopeViewModel(
        scopeMode: .chromaticity,
        persistsScopeMode: false
    )
    @State private var selectionWaveform = ScopeViewModel(
        scopeMode: .waveform,
        persistsScopeMode: false
    )
    @State private var selectionVectorscope = ScopeViewModel(
        scopeMode: .vectorscope,
        persistsScopeMode: false
    )

    private var expandedModes: Set<ScopeViewModel.ScopeMode> {
        Set(Self.decodeModes(storedScopeModes))
    }

    private var orderedModes: [ScopeViewModel.ScopeMode] {
        Self.decodeOrder(storedScopeOrder)
    }

    var body: some View {
        let expanded = expandedModes
        let ordered = orderedModes

        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 8) {
                if selectedRegion != nil {
                    selectionMiniScopesCard
                }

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
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            updateFullImageModels()
            updateSelectionModels()
        }
        .onChange(of: sourceIdentity, initial: true) {
            updateFullImageModels()
        }
        .onChange(of: storedScopeModes) {
            updateFullImageModels()
        }
        .onChange(of: detachedSource.selectedImageRevision, initial: true) {
            updateSelectionModels()
        }
        .onChange(of: selectedRegion) {
            updateSelectionModels()
        }
        .onDisappear {
            draggingMode = nil
            clearCardModels()
        }
        .onContinuousHover { phase in
            if case .active = phase, NSEvent.pressedMouseButtons == 0, draggingMode != nil {
                draggingMode = nil
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Analysis scopes")
    }

    // MARK: - Selection Mini-Scopes

    private var selectionMiniScopesCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "rectangle.dashed")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)

                Text("Selection")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)

                if let crop = detachedSource.selectedImage {
                    Text("\(crop.width)×\(crop.height)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 4)

                Button {
                    selectedRegion = nil
                } label: {
                    Label("Clear Selection", systemImage: "xmark.circle.fill")
                        .labelStyle(.iconOnly)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Clear the selected scope region (Esc)")
                .accessibilityLabel("Clear scope selection")
            }
            .padding(.horizontal, 8)
            .padding(.top, 6)

            HStack(spacing: 6) {
                AnalysisMiniScopeTile(
                    model: selectionWaveform,
                    detachedSource: detachedSource,
                    height: Self.miniScopeHeight,
                    fixedWidth: nil
                )
                AnalysisMiniScopeTile(
                    model: selectionVectorscope,
                    detachedSource: detachedSource,
                    height: Self.miniScopeHeight,
                    fixedWidth: Self.miniScopeHeight
                )
            }
            .padding(.horizontal, 6)
            .padding(.bottom, 6)
        }
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 7))
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(Color.accentColor.opacity(0.28), lineWidth: 0.75)
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Selection waveform and vectorscope")
    }

    // MARK: - Full-Image Scope Cards

    private func scopeCard(for mode: ScopeViewModel.ScopeMode, isExpanded: Bool) -> some View {
        let model = model(for: mode)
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
                        Text(mode.fullDisplayName)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(isExpanded ? .primary : .secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(mode.fullDisplayName) scope")
                .accessibilityValue(isExpanded ? String(localized: "Expanded") : String(localized: "Collapsed"))
                .accessibilityAddTraits(isExpanded ? .isSelected : [])

                Spacer(minLength: 4)

                if isExpanded, model.isComputing {
                    ProgressView()
                        .controlSize(.mini)
                        .accessibilityLabel("Rendering \(mode.fullDisplayName)")
                }

                DetachedScopeWindowButton(
                    windowID: DetachedScopeWindowID(context: .analysisFullImage, mode: mode),
                    onOpen: {
                        DetachedScopeWindowManager.shared.openAnalysisScope(
                            mode: mode,
                            isSelection: false,
                            source: detachedSource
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
                AnalysisCPUScopeViewport(model: model, height: height)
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

    // MARK: - Model Synchronization

    private var sourceIdentity: ObjectIdentifier? {
        sourceImage.map { ObjectIdentifier($0) }
    }

    private func model(for mode: ScopeViewModel.ScopeMode) -> ScopeViewModel {
        switch mode {
        case .waveform: waveform
        case .parade: parade
        case .vectorscope: vectorscope
        case .chromaticity: chromaticity
        }
    }

    private func updateFullImageModels() {
        let expanded = expandedModes
        for mode in ScopeViewModel.ScopeMode.allCases {
            model(for: mode).updateImage(expanded.contains(mode) ? sourceImage : nil)
        }
    }

    private func updateSelectionModels() {
        let crop = selectedRegion != nil ? detachedSource.selectedImage : nil
        selectionWaveform.updateImage(crop)
        selectionVectorscope.updateImage(crop)
    }

    private func clearCardModels() {
        for mode in ScopeViewModel.ScopeMode.allCases {
            model(for: mode).updateImage(nil)
        }
        selectionWaveform.updateImage(nil)
        selectionVectorscope.updateImage(nil)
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

    private func reorder(
        moving source: ScopeViewModel.ScopeMode,
        to destination: ScopeViewModel.ScopeMode
    ) {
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

    // MARK: - Persistence Helpers

    private static let miniScopeHeight: CGFloat = 128

    static let defaultExpandedModes: [ScopeViewModel.ScopeMode] = [
        .waveform, .vectorscope, .parade, .chromaticity,
    ]

    static func decodeModes(_ raw: String) -> [ScopeViewModel.ScopeMode] {
        DevelopMultiScopeView.decodeModes(raw, defaultExpanded: defaultExpandedModes)
    }

    static func encodeModes(_ modes: Set<ScopeViewModel.ScopeMode>) -> String {
        DevelopMultiScopeView.encodeModes(modes)
    }

    static func decodeOrder(_ raw: String) -> [ScopeViewModel.ScopeMode] {
        DevelopMultiScopeView.decodeOrder(raw)
    }

    static func encodeOrder(_ modes: [ScopeViewModel.ScopeMode]) -> String {
        DevelopMultiScopeView.encodeOrder(modes)
    }

    static func reordered(
        _ order: [ScopeViewModel.ScopeMode],
        moving source: ScopeViewModel.ScopeMode,
        to destination: ScopeViewModel.ScopeMode
    ) -> [ScopeViewModel.ScopeMode] {
        DevelopMultiScopeView.reordered(order, moving: source, to: destination)
    }
}

private struct AnalysisMiniScopeTile: View {
    @Bindable var model: ScopeViewModel
    let detachedSource: AnalysisDetachedScopeSource
    let height: CGFloat
    let fixedWidth: CGFloat?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text(model.scopeMode.fullDisplayName)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer(minLength: 2)

                if model.isComputing {
                    ProgressView()
                        .controlSize(.mini)
                }

                DetachedScopeWindowButton(
                    windowID: DetachedScopeWindowID(
                        context: .analysisSelection,
                        mode: model.scopeMode
                    ),
                    onOpen: {
                        DetachedScopeWindowManager.shared.openAnalysisScope(
                            mode: model.scopeMode,
                            isSelection: true,
                            source: detachedSource
                        )
                    }
                )
            }
            .padding(.horizontal, 2)

            AnalysisCPUScopeViewport(model: model, height: height)
                .clipShape(RoundedRectangle(cornerRadius: 5))
        }
        .frame(width: fixedWidth)
        .frame(maxWidth: fixedWidth == nil ? .infinity : nil)
    }
}

private struct AnalysisCPUScopeViewport: View {
    @Bindable var model: ScopeViewModel
    let height: CGFloat
    @Environment(\.displayScale) private var displayScale
    @State private var hasAppliedInitialSize = false

    var body: some View {
        GeometryReader { geo in
            let content = ScopePresentationSizing.contentSize(
                mode: model.scopeMode,
                availableSize: CGSize(width: geo.size.width, height: height)
            )
            ZStack {
                Color.black

                ZStack {
                    if let image = model.scopeImage {
                        Image(nsImage: image)
                            .resizable()
                            .interpolation(.high)
                            .accessibilityLabel("\(model.scopeMode.fullDisplayName) scope")
                    } else if model.isComputing {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text("No image")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if model.scopeMode == .waveform || model.scopeMode == .parade {
                        ScopeLabelsOverlay(scale: model.waveformScale, isMetal: false)
                            .allowsHitTesting(false)
                    }
                }
                .frame(width: content.width, height: content.height)
                .task(id: RenderSizeIdentity(size: content, scale: displayScale)) {
                    guard let pixelSize = ScopeRenderRequest.outputPixelSize(
                        for: content,
                        backingScale: displayScale
                    ) else { return }
                    // Apply the initial viewport size immediately so the first render uses the
                    // real aspect ratio instead of wasting a 720×720 pass; debounce later resizes.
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
            .frame(width: geo.size.width, height: height)
        }
        .frame(height: height)
    }
}

private struct RenderSizeIdentity: Hashable {
    let width: Int
    let height: Int
    let scale: Int

    init(size: CGSize, scale: CGFloat) {
        width = Int(size.width.rounded())
        height = Int(size.height.rounded())
        self.scale = Int((scale * 100).rounded())
    }
}
