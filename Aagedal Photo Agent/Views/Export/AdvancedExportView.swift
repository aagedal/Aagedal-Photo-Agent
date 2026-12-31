import AppKit
import SwiftUI

struct AdvancedExportView: View {
    let session: AdvancedExportSession
    let onExport: ([AdvancedExportConfiguration]) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var configurations: [AdvancedExportConfiguration]
    @State private var selectedConfigurationIndex = 0
    @State private var previewService = AdvancedExportPreviewService()
    @State private var layout = AdvancedExportLayout(visibleSize: nil)
    @State private var specificFolderPath = EditedImageRenderer.specificExportFolderURL?.path ?? ""

    init(
        session: AdvancedExportSession,
        initialConfiguration: AdvancedExportConfiguration,
        onExport: @escaping ([AdvancedExportConfiguration]) -> Void
    ) {
        self.session = session
        self.onExport = onExport
        _configurations = State(initialValue: [initialConfiguration])
    }

    private var hasSDRItems: Bool {
        session.items.contains { !$0.isHDR }
    }

    private var hasHDRItems: Bool {
        session.items.contains { $0.isHDR }
    }

    private var configuration: Binding<AdvancedExportConfiguration> {
        Binding(
            get: {
                configurations[
                    min(selectedConfigurationIndex, configurations.count - 1)
                ]
            },
            set: { value in
                configurations[
                    min(selectedConfigurationIndex, configurations.count - 1)
                ] = value
            }
        )
    }

    var body: some View {
        HStack(spacing: 0) {
            ScrollView(.horizontal) {
                comparisonList
                    .frame(width: layout.comparisonWidth)
            }
            Divider()
            settingsInspector
        }
        .frame(width: layout.size.width, height: layout.size.height)
        .background(AdvancedExportDisplayReader { visibleSize in
            let nextLayout = AdvancedExportLayout(visibleSize: visibleSize)
            if layout != nextLayout { layout = nextLayout }
        })
    }

    private var comparisonList: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Advanced Export")
                        .font(.title2.weight(.semibold))
                    Text(session.items.count == 1
                        ? String(localized: "1 image queued")
                        : String(localized: "\(session.items.count) images queued"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider()

            HStack(spacing: 12) {
                comparisonHeading(String(localized: "Developed"))
                comparisonHeading(String(localized: "Export 1"))
                if configurations.count > 1 {
                    comparisonHeading(String(localized: "Export 2"))
                }
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 34)
            .padding(.vertical, 9)

            Divider()

            ScrollView(.vertical) {
                LazyVStack(spacing: 18) {
                    ForEach(session.items) { item in
                        AdvancedExportComparisonRow(
                            item: item,
                            configurations: configurations,
                            previewService: previewService
                        )
                    }
                }
                .padding(20)
            }
        }
    }

    private var settingsInspector: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(configurations.count == 1
                    ? String(localized: "Export 1 Settings")
                    : String(localized: "\(selectedConfigurationName) Settings"))
                    .font(.headline)
                Spacer()
                if configurations.count > 1 {
                    Button {
                        configurations.removeLast()
                        selectedConfigurationIndex = 0
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.plain)
                    .help("Remove Export 2")
                    .accessibilityLabel("Remove Export 2")
                }
            }

            if configurations.count > 1 {
                Picker("Export", selection: $selectedConfigurationIndex) {
                    Text("Export 1").tag(0)
                    Text("Export 2").tag(1)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            } else {
                Button {
                    configurations.append(configurations[0])
                    selectedConfigurationIndex = 1
                } label: {
                    Label("Add Export 2", systemImage: "plus")
                        .frame(maxWidth: .infinity)
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if hasSDRItems {
                        sdrSettings
                    }
                    if hasHDRItems {
                        hdrSettings
                    }
                    resolutionSettings
                    if (hasSDRItems && configuration.wrappedValue.sdrFormat == .tiff)
                        || (hasHDRItems && configuration.wrappedValue.hdrFormat == .tiff16bit) {
                        tiffSettings
                    }
                    destinationSettings
                }
            }

            Divider()

            Text("Previews are encoded at full output resolution. Only the display copy is reduced.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button(exportButtonTitle) {
                    onExport(configurations)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 300)
    }

    private var selectedConfigurationName: String {
        selectedConfigurationIndex == 0 ? String(localized: "Export 1") : String(localized: "Export 2")
    }

    private var exportButtonTitle: String {
        // "Export 1" alone would read as the "Export 1" settings tab, so name the unit.
        if configurations.count == 1 {
            return session.items.count == 1
                ? String(localized: "Export 1 Image")
                : String(localized: "Export \(session.items.count) Images")
        }
        return String(localized: "Export \(session.items.count * configurations.count) Files")
    }

    private var sdrSettings: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                LabeledContent("Format") {
                    Picker("Format", selection: configuration.sdrFormat) {
                        ForEach(ExportFormatSDR.allCases) { format in
                            Text(format.displayName).tag(format)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 145)
                }

                if configuration.wrappedValue.sdrFormat.supportsQuality {
                    qualityControl(
                        title: String(localized: "Quality"),
                        value: configuration.sdrQuality
                    )
                }

                LabeledContent("Gamut") {
                    Picker("Gamut", selection: configuration.sdrGamut) {
                        ForEach(TargetColorGamut.allCases) { gamut in
                            Text(gamut.displayName).tag(gamut)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 145)
                }
            }
            .padding(.vertical, 4)
        } label: {
            AdvancedExportRangeBadge(isHDR: false)
        }
    }

    private var hdrSettings: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                LabeledContent("Format") {
                    Picker("Format", selection: configuration.hdrFormat) {
                        ForEach(ExportFormatHDR.allCases) { format in
                            Text(format.displayName).tag(format)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 145)
                }

                if configuration.wrappedValue.hdrFormat.supportsQuality {
                    qualityControl(
                        title: String(localized: "Quality"),
                        value: configuration.hdrQuality
                    )
                }

                LabeledContent("Gamut") {
                    Picker("Gamut", selection: configuration.hdrGamut) {
                        ForEach(TargetColorGamut.allCases) { gamut in
                            Text(gamut.displayName).tag(gamut)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 145)
                }

                if let note = configuration.wrappedValue.hdrFormat.gamutFallbackNote(
                    for: configuration.wrappedValue.hdrGamut
                ) {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.vertical, 4)
        } label: {
            AdvancedExportRangeBadge(isHDR: true)
        }
    }

    private var tiffSettings: some View {
        GroupBox("TIFF") {
            LabeledContent("Compression") {
                Picker("Compression", selection: configuration.tiffCompression) {
                    ForEach(TIFFCompression.allCases) { compression in
                        Text(compression.displayName).tag(compression)
                    }
                }
                .labelsHidden()
                .frame(width: 145)
            }
            .padding(.vertical, 4)
        }
    }

    private var resolutionSettings: some View {
        GroupBox("Resolution") {
            VStack(alignment: .leading, spacing: 8) {
                LabeledContent("Long edge") {
                    Picker("Long edge", selection: configuration.resolutionLimit) {
                        ForEach(ExportResolutionLimit.allCases) { limit in
                            Text(limit.displayName).tag(limit)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 145)
                }

                Text("Smaller images are never enlarged.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
        }
    }

    private var destinationSettings: some View {
        GroupBox("Destination") {
            VStack(alignment: .leading, spacing: 10) {
                Picker("Save exported files", selection: configuration.locationMode) {
                    ForEach(ExportLocationMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: .infinity)

                if configuration.wrappedValue.locationMode == .specificFolder {
                    HStack {
                        Text(specificFolderPath.isEmpty ? String(localized: "No folder selected") : specificFolderPath)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(specificFolderPath.isEmpty ? .red : .secondary)
                            .help(specificFolderPath)
                        Spacer(minLength: 4)
                        Button("Choose…") {
                            guard let url = ExportDestinationPrompt.chooseFolder(
                                startingAt: EditedImageRenderer.specificExportFolderURL,
                                message: String(localized: "Choose the folder all exports are saved to.")
                            ) else { return }
                            ExportDestinationPrompt.saveSpecificFolder(url)
                            specificFolderPath = url.path
                        }
                    }
                    .font(.caption)
                }

                if configuration.wrappedValue.locationMode == .customSubfolder {
                    TextField(
                        "Sub-folder name",
                        text: configuration.customSubfolderName
                    )
                    if !EditedImageRenderer.isUsableSubfolderName(
                        configuration.wrappedValue.customSubfolderName
                    ) {
                        Label(
                            "Enter a folder name inside the photo’s folder. Until then, exports go to “Exports”.",
                            systemImage: "exclamationmark.triangle"
                        )
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Text(configuration.wrappedValue.locationMode.description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 4)
        }
    }

    private func qualityControl(
        title: String,
        value: Binding<Double>
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text("\(Int((value.wrappedValue * 100).rounded()))%")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Slider(
                value: value,
                in: AdvancedExportConfiguration.minimumQuality...1,
                step: 0.01
            )
            .accessibilityLabel(title)
            .accessibilityValue("\(Int((value.wrappedValue * 100).rounded())) percent")
        }
    }

    private func comparisonHeading(_ title: String) -> some View {
        Text(title)
            .frame(maxWidth: .infinity)
    }
}

private struct AdvancedExportComparisonRow: View {
    let item: AdvancedExportItem
    let configurations: [AdvancedExportConfiguration]
    let previewService: AdvancedExportPreviewService

    @State private var previews: [Int: AdvancedExportPreview] = [:]
    @State private var errorMessages: [Int: String] = [:]
    @State private var loadingIndexes: Set<Int> = []

    private var taskID: String {
        configurations
            .map { $0.previewSignature(isHDR: item.isHDR) }
            .joined(separator: "||")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(item.filename)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)

                AdvancedExportRangeBadge(isHDR: item.isHDR)

                Spacer()
            }

            HStack(alignment: .top, spacing: 12) {
                AdvancedExportImagePane(
                    title: String(localized: "Developed reference"),
                    detail: sourceSummary,
                    image: referencePreview?.referenceImage,
                    isLoading: isReferenceLoading,
                    showsLoadingOverlay: isReferenceLoading,
                    item: item,
                    preview: referencePreview,
                    comparisonConfigurations: configurations,
                    comparisonPreviews: comparisonPreviews,
                    comparisonLoadingIndexes: comparisonLoadingIndexes,
                    previewService: previewService
                )

                ForEach(configurations.indices, id: \.self) { index in
                    let preview = previews[index]
                    AdvancedExportImagePane(
                        title: exportPaneTitle(at: index),
                        detail: outputSummary(at: index),
                        image: preview?.exportImage,
                        isLoading: isPreviewLoading(at: index),
                        showsLoadingOverlay: true,
                        item: item,
                        preview: preview,
                        comparisonConfigurations: configurations,
                        comparisonPreviews: comparisonPreviews,
                        comparisonLoadingIndexes: comparisonLoadingIndexes,
                        previewService: previewService
                    )
                }
            }

            ForEach(errorMessages.keys.sorted(), id: \.self) { index in
                if let errorMessage = errorMessages[index] {
                    Label(
                        "Export \(index + 1): \(errorMessage)",
                        systemImage: "exclamationmark.triangle"
                    )
                    .font(.caption)
                    .foregroundStyle(.orange)
                }
            }
        }
        .padding(14)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
        .task(id: taskID) {
            await refreshPreviews()
        }
    }

    private var referencePreview: AdvancedExportPreview? {
        previews[0] ?? previews.values.first
    }

    private var comparisonPreviews: [AdvancedExportPreview?] {
        configurations.indices.map { previews[$0] }
    }

    private var comparisonLoadingIndexes: Set<Int> {
        Set(configurations.indices.filter { isPreviewLoading(at: $0) })
    }

    private func exportPaneTitle(at index: Int) -> String {
        let configuration = configurations[index]
        var components = [configuration.formatName(isHDR: item.isHDR)]
        if let quality = configuration.quality(isHDR: item.isHDR) {
            components.append("\(Int((quality * 100).rounded()))%")
        }
        return components.joined(separator: " · ")
    }

    private var isReferenceLoading: Bool {
        guard let primaryConfiguration = configurations.first else { return false }
        guard let referencePreview else { return true }
        return isPreviewLoading(at: 0)
            && referencePreview.configuration.referenceSignature(isHDR: item.isHDR)
                != primaryConfiguration.referenceSignature(isHDR: item.isHDR)
    }

    private var sourceSummary: String {
        summary(
            pixelWidth: item.sourcePixelWidth,
            pixelHeight: item.sourcePixelHeight,
            fileSize: item.sourceFileSize
        )
    }

    private func outputSummary(at index: Int) -> String {
        guard let preview = previews[index] else {
            return isPreviewLoading(at: index) ? String(localized: "Generating…") : String(localized: "Unavailable")
        }
        return summary(
            pixelWidth: preview.pixelWidth,
            pixelHeight: preview.pixelHeight,
            fileSize: preview.encodedFileSize
        )
    }

    private func isPreviewLoading(at index: Int) -> Bool {
        loadingIndexes.contains(index)
            || (previews[index] == nil && errorMessages[index] == nil)
    }

    private func summary(
        pixelWidth: Int?,
        pixelHeight: Int?,
        fileSize: Int64?
    ) -> String {
        var components: [String] = []
        if let pixelWidth, let pixelHeight {
            components.append("\(pixelWidth) × \(pixelHeight)")
        }
        if let fileSize {
            components.append(ByteCountFormatter.string(
                fromByteCount: fileSize,
                countStyle: .file
            ))
        }
        return components.isEmpty ? String(localized: "Unavailable") : components.joined(separator: " · ")
    }

    @MainActor
    private func refreshPreviews() async {
        let validIndexes = Set(configurations.indices)
        previews = previews.filter { validIndexes.contains($0.key) }
        errorMessages = errorMessages.filter { validIndexes.contains($0.key) }

        let pending = configurations.indices.filter { index in
            previews[index]?.configuration.previewSignature(isHDR: item.isHDR)
                != configurations[index].previewSignature(isHDR: item.isHDR)
        }
        loadingIndexes = Set(pending)
        guard !pending.isEmpty else { return }

        for index in pending {
            errorMessages[index] = nil
        }

        do {
            try await Task.sleep(for: .milliseconds(250))
        } catch {
            return
        }

        for index in pending {
            do {
                try Task.checkCancellation()
                let preview = try await previewService.makePreview(
                    item: item,
                    configuration: configurations[index]
                )
                try Task.checkCancellation()
                previews[index] = preview
                loadingIndexes.remove(index)
            } catch is CancellationError {
                return
            } catch {
                errorMessages[index] = error.localizedDescription
                loadingIndexes.remove(index)
            }
        }
    }
}

private struct AdvancedExportRangeBadge: View {
    let isHDR: Bool

    var body: some View {
        Text(isHDR ? "HDR" : "SDR")
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                isHDR ? Color.orange.opacity(0.18) : Color.blue.opacity(0.16),
                in: Capsule()
            )
    }
}

private struct AdvancedExportImagePane: View {
    let title: String
    let detail: String
    let image: CGImage?
    let isLoading: Bool
    let showsLoadingOverlay: Bool
    let item: AdvancedExportItem
    let preview: AdvancedExportPreview?
    let comparisonConfigurations: [AdvancedExportConfiguration]
    let comparisonPreviews: [AdvancedExportPreview?]
    let comparisonLoadingIndexes: Set<Int>
    let previewService: AdvancedExportPreviewService

    @State private var isHovered = false
    @State private var hoverPoint = CGPoint(x: 0.5, y: 0.5)
    @State private var hoverLocation = CGPoint.zero
    @State private var loupePoint = CGPoint(x: 0.5, y: 0.5)
    @State private var isShowingLoupe = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)

            Text(detail)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .monospacedDigit()
                .lineLimit(1)

            GeometryReader { geometry in
                ZStack {
                    Color.gray.opacity(0.22)

                    if let image {
                        Image(
                            nsImage: NSImage(
                                cgImage: image,
                                size: NSSize(width: image.width, height: image.height)
                            )
                        )
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .overlay {
                            Rectangle()
                                .strokeBorder(.primary.opacity(0.22), lineWidth: 1)
                        }
                        .padding(8)
                    } else if isLoading {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }

                    if image != nil, isLoading, showsLoadingOverlay {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                            .padding(9)
                            .background(.black.opacity(0.72), in: Circle())
                            .padding(10)
                            .frame(
                                maxWidth: .infinity,
                                maxHeight: .infinity,
                                alignment: .topTrailing
                            )
                    }

                    if image != nil, preview != nil, isHovered {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 30, height: 30)
                            .background(.black.opacity(0.72), in: Circle())
                            .position(loupeIndicatorPosition(in: geometry.size))
                            .allowsHitTesting(false)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    guard isHovered else { return }
                    loupePoint = hoverPoint
                    isShowingLoupe = true
                }
                .onContinuousHover(coordinateSpace: .local) { phase in
                    switch phase {
                    case .active(let location):
                        if let image,
                           let point = normalizedImagePoint(
                               location: location,
                               containerSize: geometry.size,
                               imageSize: CGSize(width: image.width, height: image.height)
                           ) {
                            isHovered = true
                            hoverPoint = point
                            hoverLocation = location
                        } else {
                            isHovered = false
                        }
                    case .ended:
                        isHovered = false
                    }
                }
                .accessibilityLabel("Inspect \(title) pixels")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction {
                    loupePoint = hoverPoint
                    isShowingLoupe = true
                }
                .help(isHovered ? String(localized: "Click to compare this area at 100% and 300%") : "")
                .popover(isPresented: $isShowingLoupe, arrowEdge: .trailing) {
                    if preview != nil {
                        AdvancedExportLoupeView(
                            item: item,
                            configurations: comparisonConfigurations,
                            previews: comparisonPreviews,
                            previewService: previewService,
                            normalizedPoint: loupePoint,
                            previewLoadingIndexes: comparisonLoadingIndexes
                        )
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 300)
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .frame(maxWidth: .infinity)
    }

    private func normalizedImagePoint(
        location: CGPoint,
        containerSize: CGSize,
        imageSize: CGSize
    ) -> CGPoint? {
        let contentRect = CGRect(
            x: 8,
            y: 8,
            width: max(0, containerSize.width - 16),
            height: max(0, containerSize.height - 16)
        )
        guard let inspectionGeometry = try? ImageInspectionGeometry(
            imagePixelSize: imageSize,
            containerRect: contentRect
        ) else {
            return nil
        }
        return inspectionGeometry.normalizedDisplayPoint(fromViewPoint: location)
    }

    private func loupeIndicatorPosition(in containerSize: CGSize) -> CGPoint {
        CGPoint(
            x: min(containerSize.width - 18, max(18, hoverLocation.x + 22)),
            y: min(containerSize.height - 18, max(18, hoverLocation.y - 22))
        )
    }
}

private struct AdvancedExportLoupeView: View {
    let item: AdvancedExportItem
    let configurations: [AdvancedExportConfiguration]
    let previews: [AdvancedExportPreview?]
    let previewService: AdvancedExportPreviewService
    let normalizedPoint: CGPoint
    let previewLoadingIndexes: Set<Int>

    @Environment(\.displayScale) private var backingScale
    @State private var loadedPixelSize: Int?
    @State private var loupes: [Int: AdvancedExportLoupe] = [:]
    @State private var loadedOutputURLs: [Int: URL] = [:]
    @State private var errorMessages: [Int: String] = [:]
    @State private var loadingIndexes: Set<Int> = []

    private var displaySize: CGFloat {
        configurations.count > 1 ? 230 : 280
    }

    private var pixelSize: Int {
        Int((displaySize * backingScale).rounded())
    }

    private var taskID: String {
        configurations.indices.map { index in
            let signature = configurations[index].previewSignature(isHDR: item.isHDR)
            let outputURL = preview(at: index)?.storage.outputURL.path ?? "pending"
            return "\(signature)|\(outputURL)"
        }
        .joined(separator: "||") + "|pixels=\(pixelSize)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Pixel Comparison")
                    .font(.headline)
                Spacer()
                Text("Same image area")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }

            Text("100%")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            comparisonRow(magnification: 1)

            Text("300%")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.top, 2)

            comparisonRow(magnification: 3)

            if errorMessages.isEmpty {
                Text(loupeDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(errorMessages.keys.sorted(), id: \.self) { index in
                    if let errorMessage = errorMessages[index] {
                        Label(
                            "Export \(index + 1): \(errorMessage)",
                            systemImage: "exclamationmark.triangle"
                        )
                        .font(.caption)
                        .foregroundStyle(.orange)
                    }
                }
            }
        }
        .padding(14)
        .task(id: taskID) {
            await refreshLoupes()
        }
    }

    private func comparisonRow(magnification: CGFloat) -> some View {
        HStack(alignment: .top, spacing: 10) {
            loupePane(
                title: String(localized: "Developed"),
                image: referenceLoupe?.referenceImage,
                magnification: magnification,
                showsLoading: isReferenceLoading,
                showsError: referenceLoupe == nil && !errorMessages.isEmpty
            )

            ForEach(configurations.indices, id: \.self) { index in
                loupePane(
                    title: exportTitle(at: index),
                    image: loupes[index]?.exportImage,
                    magnification: magnification,
                    showsLoading: isLoading(at: index),
                    showsError: errorMessages[index] != nil
                )
            }
        }
    }

    @MainActor
    private func refreshLoupes() async {
        if loadedPixelSize != pixelSize {
            loupes.removeAll()
            loadedOutputURLs.removeAll()
            loadedPixelSize = pixelSize
        }
        let validIndexes = Set(configurations.indices)
        loupes = loupes.filter { validIndexes.contains($0.key) }
        loadedOutputURLs = loadedOutputURLs.filter { validIndexes.contains($0.key) }
        errorMessages = errorMessages.filter { validIndexes.contains($0.key) }
        loadingIndexes = loadingIndexes.intersection(validIndexes)

        let pending = configurations.indices.filter { index in
            guard let preview = preview(at: index),
                  preview.configuration.previewSignature(isHDR: item.isHDR)
                    == configurations[index].previewSignature(isHDR: item.isHDR) else {
                return false
            }
            return loadedOutputURLs[index] != preview.storage.outputURL
        }
        loadingIndexes = Set(pending)

        for index in pending {
            errorMessages[index] = nil
        }

        for index in pending {
            guard let preview = preview(at: index) else { continue }
            do {
                let nextLoupe = try await previewService.makeLoupe(
                    item: item,
                    configuration: preview.configuration,
                    preview: preview,
                    normalizedPoint: normalizedPoint,
                    pixelSize: pixelSize
                )
                try Task.checkCancellation()
                loupes[index] = nextLoupe
                loadedOutputURLs[index] = preview.storage.outputURL
                loadingIndexes.remove(index)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                errorMessages[index] = error.localizedDescription
                loadingIndexes.remove(index)
            }
        }
    }

    private func loupePane(
        title: String,
        image: CGImage?,
        magnification: CGFloat,
        showsLoading: Bool,
        showsError: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)

            ZStack {
                Color.black.opacity(0.94)

                if let image {
                    Image(decorative: image, scale: backingScale, orientation: .up)
                        .interpolation(.none)
                        .scaleEffect(magnification)
                } else if showsError {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                } else {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                }

                if image != nil, showsLoading {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                        .padding(9)
                        .background(.black.opacity(0.72), in: Circle())
                }
            }
            .frame(width: displaySize, height: displaySize)
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }

    private var loupeDescription: String {
        guard let referenceLoupe else {
            return String(localized: "Rendering matching true-pixel crops…")
        }
        let width = referenceLoupe.referenceImage.width
        let height = referenceLoupe.referenceImage.height
        return String(localized: "\(width) × \(height) pixel crops · no display interpolation")
    }

    private var referenceLoupe: AdvancedExportLoupe? {
        loupes[0] ?? loupes.values.first
    }

    private var isReferenceLoading: Bool {
        guard let referenceLoupe else { return true }
        guard let primaryConfiguration = configurations.first else { return false }
        return (previewLoadingIndexes.contains(0) || loadingIndexes.contains(0))
            && referenceLoupe.configuration.referenceSignature(isHDR: item.isHDR)
                != primaryConfiguration.referenceSignature(isHDR: item.isHDR)
    }

    private func isLoading(at index: Int) -> Bool {
        previewLoadingIndexes.contains(index)
            || loadingIndexes.contains(index)
            || (loupes[index] == nil && errorMessages[index] == nil)
    }

    private func exportTitle(at index: Int) -> String {
        let configuration = configurations[index]
        var components = [
            String(localized: "Export \(index + 1)"),
            configuration.formatName(isHDR: item.isHDR)
        ]
        if let quality = configuration.quality(isHDR: item.isHDR) {
            components.append("\(Int((quality * 100).rounded()))%")
        }
        return components.joined(separator: " · ")
    }

    private func preview(at index: Int) -> AdvancedExportPreview? {
        guard previews.indices.contains(index) else { return nil }
        return previews[index]
    }
}
