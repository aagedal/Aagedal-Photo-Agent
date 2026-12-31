import AppKit
import CoreGraphics
import Foundation

nonisolated enum AnalysisReportPageFormat: String, CaseIterable, Sendable {
    case a4
    case usLetter

    var displayName: String {
        switch self {
        case .a4: "A4"
        case .usLetter: String(localized: "US Letter")
        }
    }

    var pageSize: CGSize {
        switch self {
        case .a4: CGSize(width: 595.28, height: 841.89)
        case .usLetter: CGSize(width: 612, height: 792)
        }
    }
}

nonisolated struct AnalysisReportExportOptions: Equatable, Sendable {
    var pageFormat: AnalysisReportPageFormat = .a4
    var includeSelectedEvidenceCrop = true
    var includeAnnotationRegionCrops = true
    var includeAnalyticalScopes = true
    var includeCanonicalPath = false
    var includeCameraSerialNumber = false
    var includeLocationCoordinates = false
    var includeRawMetadata = false
    var mapBasemap: AnalysisReportMapBasemap = .schematic
}

private struct AnalysisReportScopeFigure {
    let mode: ScopeViewModel.ScopeMode
    let image: NSImage

    var title: String {
        switch mode {
        case .waveform: String(localized: "Waveform")
        case .parade: String(localized: "RGBY Parade")
        case .vectorscope: String(localized: "Vectorscope")
        case .chromaticity: String(localized: "Chromaticity")
        }
    }

    var caption: String {
        switch mode {
        case .waveform, .parade: String(localized: "Full original | percentage scale")
        case .vectorscope: String(localized: "Full original | YCbCr chroma distribution")
        case .chromaticity: String(localized: "Full original | CIE 1931 | sRGB display gamut")
        }
    }
}

nonisolated enum AnalysisReportMapBasemap: String, CaseIterable, Sendable {
    case schematic
    case openStreetMap

    var displayName: String {
        switch self {
        case .schematic: String(localized: "Coordinate schematic")
        case .openStreetMap: "OpenStreetMap"
        }
    }
}

nonisolated enum AnalysisPDFReportError: Error, LocalizedError, Sendable {
    case couldNotCreateDocument
    case cancelled

    var errorDescription: String? {
        switch self {
        case .couldNotCreateDocument:
            String(localized: "The PDF document could not be created.")
        case .cancelled:
            String(localized: "Report export was cancelled.")
        }
    }
}

/// Deterministically renders an immutable analysis snapshot without retaining live case state.
///
/// Report pages use fixed paper colors so their appearance does not depend on the app theme. Map
/// evidence is rendered as a coordinate schematic; MapKit tiles are never read or embedded.
nonisolated enum AnalysisPDFReportRenderer {
    @MainActor
    static func makePDF(
        snapshot: AnalysisReportSnapshot,
        options: AnalysisReportExportOptions = AnalysisReportExportOptions(),
        progress: @escaping (Double) -> Void = { _ in }
    ) async throws -> Data {
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data as CFMutableData) else {
            throw AnalysisPDFReportError.couldNotCreateDocument
        }
        var mediaBox = CGRect(origin: .zero, size: options.pageFormat.pageSize)
        let metadata: [CFString: Any] = [
            kCGPDFContextTitle: snapshot.caseTitle,
            kCGPDFContextAuthor: "Aagedal Photo Agent",
            kCGPDFContextCreator: "Aagedal Photo Agent \(snapshot.appVersion) (\(snapshot.appBuild))",
        ]
        guard let context = CGContext(
            consumer: consumer,
            mediaBox: &mediaBox,
            metadata as CFDictionary
        ) else {
            throw AnalysisPDFReportError.couldNotCreateDocument
        }

        let renderer = Renderer(
            context: context,
            snapshot: snapshot,
            options: options,
            pageSize: options.pageFormat.pageSize,
            progress: progress
        )
        try await renderer.render()
        context.closePDF()
        progress(1)
        return data as Data
    }
}

private final class Renderer {
    private let context: CGContext
    private let snapshot: AnalysisReportSnapshot
    private let options: AnalysisReportExportOptions
    private let pageSize: CGSize
    private let progress: (Double) -> Void

    private let margin: CGFloat = 48
    private let footerHeight: CGFloat = 30
    private var cursorY: CGFloat = 0
    private var pageTopY: CGFloat = 0
    private var pageNumber = 0
    private var pageOpen = false
    private var openStreetMapImage: NSImage?
    private var annotatedPhotoImage: NSImage?
    private var evidenceCropImage: NSImage?
    private var annotationCropImages: [UUID: NSImage] = [:]
    private var analyticalScopeFigures: [AnalysisReportScopeFigure] = []

    private let ink = NSColor(srgbRed: 0.10, green: 0.12, blue: 0.15, alpha: 1)
    private let secondary = NSColor(srgbRed: 0.36, green: 0.39, blue: 0.43, alpha: 1)
    private let accent = NSColor(srgbRed: 0.05, green: 0.42, blue: 0.62, alpha: 1)
    private let caution = NSColor(srgbRed: 0.72, green: 0.35, blue: 0.06, alpha: 1)
    private let hairline = NSColor(srgbRed: 0.82, green: 0.84, blue: 0.87, alpha: 1)
    private let panelFill = NSColor(srgbRed: 0.95, green: 0.96, blue: 0.97, alpha: 1)

    private var contentWidth: CGFloat { pageSize.width - margin * 2 }
    private var minimumY: CGFloat { margin + footerHeight }

    init(
        context: CGContext,
        snapshot: AnalysisReportSnapshot,
        options: AnalysisReportExportOptions,
        pageSize: CGSize,
        progress: @escaping (Double) -> Void
    ) {
        self.context = context
        self.snapshot = snapshot
        self.options = options
        self.pageSize = pageSize
        self.progress = progress
    }

    func render() async throws {
        annotatedPhotoImage = try? await AnalysisEvidenceJPEGRenderer.annotatedPhotoImage(
            sourceURL: snapshot.source.canonicalURL,
            annotations: snapshot.photoAnnotations
        )
        if options.includeSelectedEvidenceCrop, let crop = snapshot.evidenceCrop {
            evidenceCropImage = try? await AnalysisEvidenceJPEGRenderer.annotatedEvidenceCropImage(
                sourceURL: snapshot.source.canonicalURL,
                crop: crop,
                annotations: snapshot.photoAnnotations
            )
        }
        if options.includeAnnotationRegionCrops, !snapshot.annotationCrops.isEmpty {
            annotationCropImages = (try? await AnalysisEvidenceJPEGRenderer.annotatedRegionCropImages(
                sourceURL: snapshot.source.canonicalURL,
                crops: snapshot.annotationCrops,
                annotations: snapshot.photoAnnotations
            )) ?? [:]
        }
        if options.includeAnalyticalScopes,
           let scopeSource = try? await AnalysisEvidenceJPEGRenderer
               .displayOrientedSourceCGImage(
                   sourceURL: snapshot.source.canonicalURL,
                   maxPixelSize: 2_048
               ) {
            let requests: [(ScopeViewModel.ScopeMode, CGSize)] = [
                (.waveform, CGSize(width: 1_200, height: 720)),
                (.parade, CGSize(width: 1_200, height: 720)),
                (.vectorscope, CGSize(width: 720, height: 720)),
                (.chromaticity, CGSize(width: 720, height: 720)),
            ]
            var renderedScopes: [(ScopeViewModel.ScopeMode, CGImage)] = []
            for (mode, size) in requests {
                try Task.checkCancellation()
                let request = ScopeRenderRequest(
                    mode: mode,
                    outputSize: size,
                    waveformScale: .percentage,
                    showClippedGamut: false,
                    targetGamut: .sRGB,
                    displayGamut: .sRGB
                )
                if let image = await ScopeRenderWorker.shared.render(request, from: scopeSource) {
                    renderedScopes.append((mode, image))
                }
            }
            try Task.checkCancellation()
            analyticalScopeFigures = renderedScopes.map { mode, image in
                AnalysisReportScopeFigure(
                    mode: mode,
                    image: NSImage(
                        cgImage: image,
                        size: CGSize(width: image.width, height: image.height)
                    )
                )
            }
        }
        if options.includeLocationCoordinates,
           options.mapBasemap == .openStreetMap,
           let map = snapshot.mapEvidence {
            openStreetMapImage = try? await AnalysisOpenStreetMapSnapshotter.image(
                viewport: map.fitted(toAspect: mapFigureAspect).viewport,
                pixelSize: CGSize(width: 1_000, height: 1_000 / mapFigureAspect)
            )
        }
        try checkCancellation()
        beginPage(isCover: true)
        drawCover()
        finishPage()
        try await checkpoint(progress: 0.12)

        try await section(String(localized: "Source facts and provenance")) {
            drawSourceFacts()
        }
        try await checkpoint(progress: 0.25)

        try await section(String(localized: "Findings")) {
            drawFindings()
        }
        try await checkpoint(progress: 0.38)

        try await section(String(localized: "Pixel evidence")) {
            drawPixelEvidence()
        }
        try await checkpoint(progress: 0.47)

        if options.includeAnalyticalScopes {
            try await section(String(localized: "Full-image analytical scopes")) {
                drawAnalyticalScopes()
            }
        }
        try await checkpoint(progress: 0.56)

        try await section(String(localized: "Photo annotations")) {
            drawPhotoAnnotations()
        }
        try await checkpoint(progress: 0.64)

        try await section(String(localized: "Timeline and observations")) {
            drawTimeline()
        }
        try await checkpoint(progress: 0.73)

        try await section(String(localized: "Location evidence")) {
            drawLocationEvidence()
        }
        try await checkpoint(progress: 0.82)

        try await section(String(localized: "Methodology")) {
            drawMethodology()
        }
        try await checkpoint(progress: 0.90)

        try await section(String(localized: "Limitations")) {
            drawLimitations()
        }
        try await checkpoint(progress: 0.96)

        try await section(String(localized: "Appendix")) {
            drawAppendix()
        }
    }

    private func checkpoint(progress value: Double) async throws {
        progress(value)
        await Task.yield()
        try checkCancellation()
    }

    private func checkCancellation() throws {
        if Task<Never, Never>.isCancelled {
            throw AnalysisPDFReportError.cancelled
        }
    }

    private func beginPage(isCover: Bool = false) {
        if pageOpen { finishPage() }
        context.beginPDFPage(nil)
        pageOpen = true
        pageNumber += 1
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        NSColor.white.setFill()
        NSBezierPath(rect: CGRect(origin: .zero, size: pageSize)).fill()
        cursorY = pageSize.height - margin

        if !isCover {
            drawText(
                snapshot.caseTitle,
                font: .systemFont(ofSize: 9, weight: .medium),
                color: secondary,
                in: CGRect(x: margin, y: cursorY - 12, width: contentWidth, height: 12)
            )
            cursorY -= 22
            drawRule()
            cursorY -= 18
        }
        pageTopY = cursorY
    }

    private func finishPage() {
        guard pageOpen else { return }
        let footer = String(localized: "Aagedal Photo Agent analysis report  |  Page \(pageNumber)  |  Snapshot \(snapshot.id.uuidString.lowercased())")
        drawText(
            footer,
            font: .systemFont(ofSize: 7.5),
            color: secondary,
            align: .center,
            in: CGRect(x: margin, y: margin - 4, width: contentWidth, height: 12)
        )
        NSGraphicsContext.restoreGraphicsState()
        context.endPDFPage()
        pageOpen = false
    }

    private func drawCover() {
        let bar = NSBezierPath(
            roundedRect: CGRect(x: margin, y: pageSize.height - margin - 12, width: 72, height: 6),
            xRadius: 3,
            yRadius: 3
        )
        accent.setFill()
        bar.fill()
        cursorY -= 70

        drawFlowingText(
            String(localized: "IMAGE ANALYSIS REPORT"),
            font: .systemFont(ofSize: 12, weight: .semibold),
            color: accent,
            lineSpacing: 2
        )
        cursorY -= 8
        drawFlowingText(
            snapshot.caseTitle,
            font: .systemFont(ofSize: 30, weight: .bold),
            color: ink,
            lineSpacing: 3
        )
        cursorY -= 18
        drawFlowingText(
            snapshot.source.filenameAtCreation,
            font: .systemFont(ofSize: 16, weight: .medium),
            color: secondary,
            lineSpacing: 2
        )

        cursorY -= 34
        drawKeyValue(String(localized: "Report created"), formatted(snapshot.createdAt))
        drawKeyValue(String(localized: "Case last updated"), formatted(snapshot.caseUpdatedAt))
        drawKeyValue(String(localized: "Source SHA-256"), snapshot.source.sha256, monospaced: true)
        drawKeyValue(String(localized: "Representation"), snapshot.representation.displayName)
        drawKeyValue(String(localized: "Application"), "Aagedal Photo Agent \(snapshot.appVersion) (\(snapshot.appBuild))")
        drawKeyValue(String(localized: "Paper"), options.pageFormat.displayName)

        cursorY -= 28
        drawCallout(
            title: String(localized: "Evidence, not a verdict"),
            body: String(localized: "This report records source facts, analyzer observations, and investigator-authored case material. It does not establish that an image is authentic, manipulated, or AI-generated. Findings must be interpreted with their alternatives and limitations.")
        )

        cursorY -= 18
        drawFlowingText(
            String(localized: "The source was re-hashed immediately before this immutable report snapshot was created. The SHA-256 above identifies the exact bytes used."),
            font: .systemFont(ofSize: 10),
            color: secondary,
            lineSpacing: 2
        )
    }

    private func section(_ title: String, content: () -> Void) async throws {
        try checkCancellation()
        beginPage()
        drawSectionTitle(title)
        content()
        finishPage()
    }

    private func drawSectionTitle(_ title: String) {
        drawFlowingText(
            title,
            font: .systemFont(ofSize: 22, weight: .bold),
            color: ink,
            lineSpacing: 2
        )
        cursorY -= 8
        drawRule(color: accent, width: 2)
        cursorY -= 18
    }

    private func drawSourceFacts() {
        drawSubheading(String(localized: "Source revision"))
        drawKeyValue(String(localized: "Filename"), snapshot.source.filenameAtCreation)
        if options.includeCanonicalPath {
            drawKeyValue(String(localized: "Canonical path"), snapshot.source.canonicalURL.path)
        } else {
            drawKeyValue(String(localized: "Canonical path"), String(localized: "Omitted by export settings"))
        }
        drawKeyValue(String(localized: "Byte count"), ByteCountFormatter.string(fromByteCount: snapshot.source.byteCount, countStyle: .file))
        drawKeyValue("SHA-256", snapshot.source.sha256, monospaced: true)
        drawKeyValue(String(localized: "Source modified"), formatted(snapshot.source.contentModificationDate))
        drawKeyValue(String(localized: "Hash completed"), formatted(snapshot.source.hashCompletedAt))

        guard let facts = snapshot.sourceFacts else {
            cursorY -= 10
            drawCallout(title: String(localized: "Source facts unavailable"), body: String(localized: "The source-facts analyzer did not provide a completed result for this snapshot."))
            return
        }

        cursorY -= 18
        drawSubheading(String(localized: "Decoded facts"))
        drawOptionalKeyValue(String(localized: "Detected type"), facts.detectedMIMEType ?? facts.detectedTypeIdentifier)
        if let width = facts.pixelWidth, let height = facts.pixelHeight {
            drawKeyValue(String(localized: "Pixel dimensions"), "\(width) x \(height)")
        }
        drawOptionalKeyValue(String(localized: "Bit depth"), facts.bitDepth.map { String(localized: "\($0) bits") })
        drawOptionalKeyValue(String(localized: "Color profile"), facts.colorProfile)
        drawOptionalKeyValue(String(localized: "Camera"), facts.camera)
        drawOptionalKeyValue(String(localized: "Lens"), facts.lens)
        drawOptionalKeyValue(
            String(localized: "Capture time"),
            facts.captureDate.map {
                facts.captureTimezoneKnown ? $0 : String(localized: "\($0) (timezone not recorded)")
            }
        )
        if options.includeCameraSerialNumber {
            drawOptionalKeyValue(String(localized: "Camera serial number"), facts.serialNumber)
        } else if facts.serialNumber != nil {
            drawKeyValue(String(localized: "Camera serial number"), String(localized: "Omitted by export settings"))
        }
        if options.includeLocationCoordinates,
           let latitude = facts.latitude,
           let longitude = facts.longitude {
            drawKeyValue(String(localized: "Embedded GPS"), coordinate(latitude: latitude, longitude: longitude))
        } else if facts.latitude != nil || facts.longitude != nil {
            drawKeyValue(String(localized: "Embedded GPS"), String(localized: "Omitted by export settings"))
        }

        cursorY -= 18
        drawSubheading(String(localized: "Content credentials"))
        drawKeyValue(String(localized: "Manifest"), facts.c2pa.isPresent ? String(localized: "Present") : String(localized: "Not present"))
        drawKeyValue(String(localized: "Cryptographic validity"), facts.c2pa.validity.rawValue)
        drawKeyValue(String(localized: "Signer trust"), facts.c2pa.trust.rawValue)
        drawFlowingText(facts.c2pa.message, font: .systemFont(ofSize: 9.5), color: secondary, lineSpacing: 2)
    }

    private func drawFindings() {
        guard !snapshot.includedFindings.isEmpty else {
            drawEmptyState(String(localized: "No findings were selected for this report."))
            return
        }

        for (index, finding) in snapshot.includedFindings.enumerated() {
            ensureSpace(116)
            let severityColor = finding.severity == .caution ? caution : accent
            drawFlowingText(
                "\(index + 1). \(finding.title)",
                font: .systemFont(ofSize: 13, weight: .semibold),
                color: ink,
                lineSpacing: 2
            )
            drawFlowingText(
                "\(finding.category.rawValue.capitalized)  |  \(finding.severity.rawValue.capitalized)  |  \(finding.evidenceClass.rawValue)",
                font: .systemFont(ofSize: 8.5, weight: .medium),
                color: severityColor,
                lineSpacing: 1
            )
            cursorY -= 3
            drawFlowingText(finding.explanation, font: .systemFont(ofSize: 10), color: ink, lineSpacing: 2)
            if !finding.technicalDetail.isEmpty {
                drawFlowingText(String(localized: "Technical detail: \(finding.technicalDetail)"), font: .systemFont(ofSize: 8.5), color: secondary, lineSpacing: 2)
            }
            if !finding.alternatives.isEmpty {
                drawFlowingText(String(localized: "Alternative explanations: \(finding.alternatives.joined(separator: "; "))"), font: .systemFont(ofSize: 8.5), color: secondary, lineSpacing: 2)
            }
            cursorY -= 10
            drawRule()
            cursorY -= 12
        }
    }

    private func drawPixelEvidence() {
        drawSubheading(String(localized: "Annotated source overview"))
        if let annotatedPhotoImage {
            let imageSize = annotatedPhotoImage.size
            let figureSize = aspectFitSize(
                imageSize,
                maximum: CGSize(width: contentWidth, height: 380)
            )
            ensureSpace(figureSize.height + 32)
            let figureRect = CGRect(
                x: margin + (contentWidth - figureSize.width) / 2,
                y: cursorY - figureSize.height,
                width: figureSize.width,
                height: figureSize.height
            )
            annotatedPhotoImage.draw(
                in: figureRect,
                from: .zero,
                operation: .sourceOver,
                fraction: 1
            )
            hairline.setStroke()
            let border = NSBezierPath(rect: figureRect)
            border.lineWidth = 0.75
            border.stroke()
            cursorY = figureRect.minY - 13
            drawFlowingText(
                String(localized: "Original representation · bounded overview · high-quality page-fit interpolation · visible annotation overlays from the frozen case."),
                font: .systemFont(ofSize: 8.5),
                color: secondary,
                lineSpacing: 1
            )
            cursorY -= 12
        } else {
            drawCallout(
                title: String(localized: "Image figure unavailable"),
                body: String(localized: "The source could not be decoded for the report figure. Annotation geometry and notes are still listed below.")
            )
            cursorY -= 12
        }

        if options.includeSelectedEvidenceCrop {
            cursorY -= 10
            let evidenceCropFigureSize = evidenceCropImage.map { image in
                aspectFitSize(
                    image.size,
                    maximum: CGSize(width: contentWidth, height: 400)
                )
            }
            if snapshot.evidenceCrop != nil, let evidenceCropFigureSize {
                // Keep the crop heading with its raster. Without this reservation, a large source
                // overview can leave room for only the heading at the foot of the preceding page.
                ensureSpace(30 + evidenceCropFigureSize.height + 80)
            }
            drawSubheading(String(localized: "Selected true-pixel crop"))
            if let crop = snapshot.evidenceCrop {
                if let evidenceCropImage {
                    let figureSize = evidenceCropFigureSize ?? aspectFitSize(
                        evidenceCropImage.size,
                        maximum: CGSize(width: contentWidth, height: 400)
                    )
                    ensureSpace(figureSize.height + 80)
                    let figureRect = CGRect(
                        x: margin + (contentWidth - figureSize.width) / 2,
                        y: cursorY - figureSize.height,
                        width: figureSize.width,
                        height: figureSize.height
                    )
                    NSGraphicsContext.current?.cgContext.saveGState()
                    NSGraphicsContext.current?.cgContext.interpolationQuality = .none
                    evidenceCropImage.draw(
                        in: figureRect,
                        from: .zero,
                        operation: .sourceOver,
                        fraction: 1
                    )
                    NSGraphicsContext.current?.cgContext.restoreGState()
                    hairline.setStroke()
                    let border = NSBezierPath(rect: figureRect)
                    border.lineWidth = 0.75
                    border.stroke()
                    cursorY = figureRect.minY - 13
                    drawEvidenceCropCaption(crop)
                } else {
                    drawCallout(
                        title: String(localized: "Evidence crop unavailable"),
                        body: String(localized: "The exact crop bounds remain frozen below, but the source could not be decoded at full resolution for this figure.")
                    )
                    drawEvidenceCropCaption(crop)
                }
            } else {
                drawEmptyState(String(localized: "No source-pixel evidence crop was selected for this report."))
            }
        }

        drawAnnotationRegionCrops()
    }

    private func drawAnnotationRegionCrops() {
        guard options.includeAnnotationRegionCrops, !snapshot.annotationCrops.isEmpty else { return }

        cursorY -= 16
        let crops = snapshot.annotationCrops
        let columnGap: CGFloat = 14
        let rowGap: CGFloat = 16
        let useTwoColumns = crops.count > 1
        let cardWidth = useTwoColumns ? (contentWidth - columnGap) / 2 : contentWidth
        let maxImageHeight: CGFloat = useTwoColumns ? 180 : 280
        let cardHeaderHeight: CGFloat = 18
        let cardCaptionHeight: CGFloat = 46

        ensureSpace(34 + cardHeaderHeight + min(maxImageHeight, 120) + cardCaptionHeight)
        drawSubheading(String(localized: "Annotated region close-ups (\(crops.count))"))
        drawFlowingText(
            String(localized: "Original representation · 1:1 source-pixel extraction with no interpolation for each visible rectangle, ellipse, and polygon annotation."),
            font: .systemFont(ofSize: 8.5),
            color: secondary,
            lineSpacing: 1
        )
        cursorY -= 10

        let step = useTwoColumns ? 2 : 1
        for rowStart in stride(from: 0, to: crops.count, by: step) {
            let rowItems = Array(crops[rowStart..<min(rowStart + step, crops.count)])
            let imageSizes = rowItems.map { item -> CGSize in
                if let image = annotationCropImages[item.annotationID] {
                    return aspectFitSize(image.size, maximum: CGSize(width: cardWidth - 16, height: maxImageHeight))
                }
                return CGSize(width: cardWidth - 16, height: 72)
            }
            let rowImageHeight = imageSizes.map(\.height).max() ?? 90
            let hasNotes = rowItems.contains { $0.note != nil }
            let rowCardHeight = 10 + cardHeaderHeight + 6 + rowImageHeight + 8 + cardCaptionHeight + (hasNotes ? 20 : 0)

            ensureSpace(rowCardHeight)

            for (column, item) in rowItems.enumerated() {
                let cardX = margin + CGFloat(column) * (cardWidth + columnGap)
                let cardRect = CGRect(
                    x: cardX,
                    y: cursorY - rowCardHeight,
                    width: cardWidth,
                    height: rowCardHeight
                )
                drawAnnotationRegionCropCard(
                    item,
                    image: annotationCropImages[item.annotationID],
                    imageAreaHeight: rowImageHeight,
                    in: cardRect
                )
            }
            cursorY -= rowCardHeight + rowGap
        }
    }

    private func drawAnnotationRegionCropCard(
        _ item: AnalysisReportAnnotationCrop,
        image: NSImage?,
        imageAreaHeight: CGFloat,
        in cardRect: CGRect
    ) {
        panelFill.setFill()
        let bg = NSBezierPath(roundedRect: cardRect, xRadius: 5, yRadius: 5)
        bg.fill()
        hairline.setStroke()
        bg.lineWidth = 0.75
        bg.stroke()

        let inset: CGFloat = 8
        let innerWidth = cardRect.width - inset * 2
        let titleRect = CGRect(
            x: cardRect.minX + inset,
            y: cardRect.maxY - inset - 15,
            width: innerWidth,
            height: 15
        )
        let titleString = "\(item.title) · \(item.annotationKind.rawValue.capitalized)"
        (titleString as NSString).draw(
            in: titleRect,
            withAttributes: [
                .font: NSFont.systemFont(ofSize: 9.5, weight: .semibold),
                .foregroundColor: ink,
            ]
        )

        let imageAreaTop = titleRect.minY - 6
        let imageAreaRect = CGRect(
            x: cardRect.minX + inset,
            y: imageAreaTop - imageAreaHeight,
            width: innerWidth,
            height: imageAreaHeight
        )

        if let image {
            let fitted = aspectFitSize(image.size, maximum: imageAreaRect.size)
            let drawRect = CGRect(
                x: imageAreaRect.midX - fitted.width / 2,
                y: imageAreaRect.midY - fitted.height / 2,
                width: fitted.width,
                height: fitted.height
            )
            NSGraphicsContext.current?.cgContext.saveGState()
            NSGraphicsContext.current?.cgContext.interpolationQuality = .none
            image.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1)
            NSGraphicsContext.current?.cgContext.restoreGState()
            hairline.setStroke()
            let border = NSBezierPath(rect: drawRect)
            border.lineWidth = 0.6
            border.stroke()
        } else {
            let unavailableRect = CGRect(
                x: imageAreaRect.minX,
                y: imageAreaRect.midY - 8,
                width: imageAreaRect.width,
                height: 16
            )
            (String(localized: "Full-resolution source crop unavailable") as NSString).draw(
                in: unavailableRect,
                withAttributes: [
                    .font: NSFont.systemFont(ofSize: 8.5),
                    .foregroundColor: secondary,
                ]
            )
        }

        let bounds = item.crop.sourcePixelRect
        var caption = String(localized: "x \(bounds.x), y \(bounds.y), \(bounds.width) × \(bounds.height) px · 1:1 source pixels · No interpolation")
        if let note = item.note {
            caption += "\n" + String(localized: "Note: \(note)")
        }
        let captionRect = CGRect(
            x: cardRect.minX + inset,
            y: cardRect.minY + inset,
            width: innerWidth,
            height: max(20, imageAreaRect.minY - 6 - (cardRect.minY + inset))
        )
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 1.5
        style.lineBreakMode = .byTruncatingTail
        (caption as NSString).draw(
            in: captionRect,
            withAttributes: [
                .font: NSFont.systemFont(ofSize: 7.5),
                .foregroundColor: secondary,
                .paragraphStyle: style,
            ]
        )
    }

    private func drawEvidenceCropCaption(_ crop: AnalysisReportEvidenceCrop) {
        let bounds = crop.sourcePixelRect
        let annotationIDs = snapshot.photoAnnotations
            .filter(\.isVisible)
            .map { String($0.id.uuidString.lowercased().prefix(8)) }
            .joined(separator: ", ")
        let annotationList = annotationIDs.isEmpty ? String(localized: "none") : annotationIDs
        drawFlowingText(
            String(localized: "Original representation · true-pixel crop · source-storage bounds x \(bounds.x), y \(bounds.y), \(bounds.width) × \(bounds.height) px · \(crop.scaleLabel) · \(crop.interpolationLabel). The embedded crop raster is \(crop.displayPixelRect.width) × \(crop.displayPixelRect.height) px; the PDF viewer may scale it to fit the page. Annotation IDs in the frozen overlay set: \(annotationList)."),
            font: .systemFont(ofSize: 8.5),
            color: secondary,
            lineSpacing: 2
        )
    }

    private func aspectFitSize(_ size: CGSize, maximum: CGSize) -> CGSize {
        guard size.width > 0, size.height > 0 else { return maximum }
        let scale = min(maximum.width / size.width, maximum.height / size.height)
        return CGSize(width: size.width * scale, height: size.height * scale)
    }

    private func drawAnalyticalScopes() {
        drawFlowingText(
            String(localized: "Deterministic CPU-rendered views of the validated, display-oriented original source. The direct Image preview and selected-region scopes are intentionally excluded."),
            font: .systemFont(ofSize: 9.5),
            color: secondary,
            lineSpacing: 2
        )
        cursorY -= 14

        guard !analyticalScopeFigures.isEmpty else {
            drawCallout(
                title: String(localized: "Scope figures unavailable"),
                body: String(localized: "The source could not be decoded for analytical scope rendering. Other frozen report evidence remains available.")
            )
            return
        }

        let columnGap: CGFloat = 14
        let rowGap: CGFloat = 14
        let cardWidth = (contentWidth - columnGap) / 2
        let cardHeight: CGFloat = 232

        for rowStart in stride(from: 0, to: analyticalScopeFigures.count, by: 2) {
            ensureSpace(cardHeight)
            for column in 0..<2 {
                let index = rowStart + column
                guard index < analyticalScopeFigures.count else { continue }
                let cardRect = CGRect(
                    x: margin + CGFloat(column) * (cardWidth + columnGap),
                    y: cursorY - cardHeight,
                    width: cardWidth,
                    height: cardHeight
                )
                drawAnalyticalScopeCard(analyticalScopeFigures[index], in: cardRect)
            }
            cursorY -= cardHeight + rowGap
        }
    }

    private func drawAnalyticalScopeCard(
        _ figure: AnalysisReportScopeFigure,
        in cardRect: CGRect
    ) {
        panelFill.setFill()
        let card = NSBezierPath(roundedRect: cardRect, xRadius: 7, yRadius: 7)
        card.fill()
        hairline.setStroke()
        card.lineWidth = 0.75
        card.stroke()

        drawText(
            figure.title,
            font: .systemFont(ofSize: 10.5, weight: .semibold),
            color: ink,
            in: CGRect(
                x: cardRect.minX + 9,
                y: cardRect.maxY - 25,
                width: cardRect.width - 18,
                height: 15
            )
        )
        let imageBounds = CGRect(
            x: cardRect.minX + 9,
            y: cardRect.minY + 29,
            width: cardRect.width - 18,
            height: cardRect.height - 62
        )
        let fittedSize = aspectFitSize(figure.image.size, maximum: imageBounds.size)
        let imageRect = CGRect(
            x: imageBounds.midX - fittedSize.width / 2,
            y: imageBounds.midY - fittedSize.height / 2,
            width: fittedSize.width,
            height: fittedSize.height
        )
        NSGraphicsContext.current?.cgContext.interpolationQuality = .high
        figure.image.draw(in: imageRect, from: .zero, operation: .copy, fraction: 1)
        NSColor.black.withAlphaComponent(0.55).setStroke()
        let imageBorder = NSBezierPath(rect: imageRect)
        imageBorder.lineWidth = 0.5
        imageBorder.stroke()
        drawText(
            figure.caption,
            font: .systemFont(ofSize: 7.2),
            color: secondary,
            in: CGRect(
                x: cardRect.minX + 9,
                y: cardRect.minY + 9,
                width: cardRect.width - 18,
                height: 11
            )
        )
    }

    private func drawPhotoAnnotations() {

        drawFlowingText(
            String(localized: "Annotation geometry is stored in normalized, display-oriented coordinates tied to the source revision. Visibility below reflects the frozen case state."),
            font: .systemFont(ofSize: 9.5),
            color: secondary,
            lineSpacing: 2
        )
        cursorY -= 12

        guard !snapshot.photoAnnotations.isEmpty else {
            drawEmptyState(String(localized: "No photo annotations were present in the snapshot."))
            return
        }

        if !snapshot.counterEvidence.isEmpty {
            drawSubheading(String(localized: "Counter evidence"))
            drawFlowingText(
                String(localized: "Investigator-placed markers grouped by color. Counts include hidden markers; marker numbers follow the order within each color group."),
                font: .systemFont(ofSize: 9), color: secondary, lineSpacing: 2
            )
            for evidence in snapshot.counterEvidence {
                drawFlowingText(
                    evidence.count == 1
                        ? String(localized: "\(evidence.color.displayName): 1 counted marker")
                        : String(localized: "\(evidence.color.displayName): \(evidence.count) counted markers"),
                    font: .systemFont(ofSize: 10.5, weight: .semibold), color: ink, lineSpacing: 2
                )
            }
            cursorY -= 12
        }

        for (index, annotation) in snapshot.photoAnnotations.enumerated() {
            ensureSpace(70)
            let color = reportColor(annotation.style.color)
            let swatchRect = CGRect(x: margin, y: cursorY - 12, width: 12, height: 12)
            color.setFill()
            NSBezierPath(roundedRect: swatchRect, xRadius: 3, yRadius: 3).fill()
            let label = annotation.kind == .counter
                ? "#\(annotation.counterNumber ?? 1) — \(annotation.style.color.displayName)"
                : annotation.text?.trimmingCharacters(in: .whitespacesAndNewlines)
            drawText(
                "\(index + 1). \(annotation.kind.rawValue.capitalized)\(label.map { ": \($0)" } ?? "")",
                font: .systemFont(ofSize: 10.5, weight: .semibold),
                color: ink,
                in: CGRect(x: margin + 20, y: cursorY - 15, width: contentWidth - 20, height: 16)
            )
            cursorY -= 21
            drawFlowingText(
                "\(annotation.isVisible ? String(localized: "Visible") : String(localized: "Hidden"))  |  " + String(localized: "Source-frame geometry: \(photoGeometryDescription(annotation.geometry))"),
                font: .systemFont(ofSize: 8.5),
                color: secondary,
                lineSpacing: 2
            )
            if annotation.kind == .counter, let text = annotation.text {
                drawFlowingText(String(localized: "Label: \(text)"), font: .systemFont(ofSize: 9), color: ink, lineSpacing: 2)
            }
            if let calibration = annotation.measurementCalibration {
                drawFlowingText(
                    String(localized: "Calibration: this segment was assigned a known length of \(calibration.formattedKnownLength). Converted measurements depend on that investigator-entered calibration and are not inferred from DPI metadata."),
                    font: .systemFont(ofSize: 8.5),
                    color: caution,
                    lineSpacing: 2
                )
            }
            if let note = annotation.note {
                drawFlowingText(String(localized: "Case note: \(note)"), font: .systemFont(ofSize: 9), color: ink, lineSpacing: 2)
            }
            cursorY -= 8
        }
    }

    private func drawTimeline() {
        drawSubheading(String(localized: "Timestamp evidence"))
        if snapshot.timestampEvidence.isEmpty {
            drawEmptyState(String(localized: "No timestamp evidence was present in the snapshot."))
        } else {
            // Derived from the frozen rows, so the report shows the same conflicts the
            // workspace showed when it was created.
            let conflicts = AnalysisTimelineResolver.conflicts(in: snapshot.timestampEvidence)
            if !conflicts.isEmpty {
                ensureSpace(30)
                drawFlowingText(
                    conflicts.count == 1
                        ? String(localized: "1 timestamp conflict")
                        : String(localized: "\(conflicts.count) timestamp conflicts"),
                    font: .systemFont(ofSize: 10, weight: .semibold),
                    color: caution,
                    lineSpacing: 1
                )
                for conflict in conflicts {
                    ensureSpace(24)
                    drawFlowingText("•  \(conflict.explanation)", font: .systemFont(ofSize: 9), color: ink, lineSpacing: 2)
                }
                cursorY -= 8
            }
            for evidence in snapshot.timestampEvidence {
                ensureSpace(55)
                drawFlowingText(evidence.title, font: .systemFont(ofSize: 11, weight: .semibold), color: ink, lineSpacing: 1)
                drawFlowingText(evidence.value.formatted, font: .monospacedDigitSystemFont(ofSize: 9.5, weight: .medium), color: accent, lineSpacing: 1)
                let zone = evidence.value.timezoneKnown ? String(localized: "timezone known") : String(localized: "timezone unresolved")
                let precision = String(localized: "\(evidence.value.precision.displayName) precision")
                drawFlowingText("\(evidence.source.displayName)  |  \(precision)  |  \(zone)  |  \(evidence.sourceDetail)", font: .systemFont(ofSize: 8.5), color: secondary, lineSpacing: 2)
                cursorY -= 8
            }
        }

        cursorY -= 12
        drawSubheading(String(localized: "Observations without time"))
        if snapshot.observations.isEmpty {
            drawEmptyState(String(localized: "No untimed investigator observations were present."))
        } else {
            for observation in snapshot.observations {
                ensureSpace(50)
                drawFlowingText(observation.title, font: .systemFont(ofSize: 11, weight: .semibold), color: ink, lineSpacing: 1)
                drawFlowingText(observation.note, font: .systemFont(ofSize: 9.5), color: ink, lineSpacing: 2)
                drawFlowingText(String(localized: "Case-only observation; no timestamp asserted."), font: .systemFont(ofSize: 8), color: secondary, lineSpacing: 1)
                cursorY -= 8
            }
        }
    }

    private func drawLocationEvidence() {
        guard let map = snapshot.mapEvidence else {
            drawEmptyState(String(localized: "No valid map viewport was captured for this report."))
            return
        }

        let mapDisclosure = openStreetMapImage == nil
            ? map.disclosure
            : String(localized: "OpenStreetMap tiles captured for this report. © OpenStreetMap contributors (openstreetmap.org/copyright).")
        drawFlowingText(mapDisclosure, font: .systemFont(ofSize: 9.5, weight: .medium), color: caution, lineSpacing: 2)
        drawFlowingText(String(localized: "Coordinate system: \(map.coordinateSystem)"), font: .systemFont(ofSize: 8.5), color: secondary, lineSpacing: 1)
        cursorY -= 12
        ensureSpace(280)
        let mapRect = CGRect(x: margin, y: cursorY - mapFigureHeight, width: contentWidth, height: mapFigureHeight)
        drawMapSchematic(map, in: mapRect)
        cursorY = mapRect.minY - 16

        if let location = map.investigationLocation {
            if options.includeLocationCoordinates {
                drawKeyValue(String(localized: "Investigation location"), coordinate(latitude: location.coordinate.latitude, longitude: location.coordinate.longitude))
                drawOptionalKeyValue(String(localized: "Place name"), location.placeName)
                drawKeyValue(String(localized: "Location source"), "\(location.source.displayName): \(location.sourceDetail)")
            } else {
                drawKeyValue(String(localized: "Investigation location"), String(localized: "Coordinates omitted by export settings"))
                if location.placeName != nil {
                    drawKeyValue(String(localized: "Place name"), String(localized: "Omitted by export settings"))
                }
                drawKeyValue(String(localized: "Location source"), location.source.displayName)
            }
        }
        drawKeyValue(String(localized: "Visible map annotations"), "\(map.visibleAnnotations.count)")
        if let solar = map.solarEvidence {
            cursorY -= 16
            drawSolarEvidence(solar)
        }
        if options.includeLocationCoordinates {
            drawFlowingText(String(localized: "Live Apple Maps reference: \(map.liveMapReference.absoluteString)"), font: .systemFont(ofSize: 8), color: accent, lineSpacing: 2)
        } else {
            drawKeyValue(String(localized: "Live map reference"), String(localized: "Omitted by export settings"))
        }
    }

    private func drawMethodology() {
        var paragraphs = [
            String(localized: "Source binding. The report snapshot was created only after the current file bytes were streamed through SHA-256 and matched the revision stored by the analysis case."),
            String(localized: "Analyzer provenance. Each automated finding records its analyzer identifier, version, source representation, narrow evidence class, and computation time. Only findings explicitly included in the report appear here."),
            String(localized: "Annotations. Photo markup is stored in normalized coordinates relative to the display-oriented original. Geographic markup is stored in WGS 84 coordinates. Neither form of case evidence writes back to source metadata."),
            openStreetMapImage == nil
                ? String(localized: "Map rendering. The location figure is generated by this application from the frozen viewport and coordinates. Apple Maps tiles, labels, and imagery are not embedded.")
                : String(localized: "Map rendering. The location figure uses OpenStreetMap tiles captured at export time with required attribution. Apple Maps tiles and imagery are not embedded."),
        ]
        if options.includeAnalyticalScopes {
            paragraphs.insert(
                String(localized: "Analytical scopes. Waveform, RGBY parade, vectorscope, and CIE 1931 chromaticity figures are deterministic CPU renders of the display-oriented original source. Waveform views use a percentage scale; chromaticity uses the sRGB display gamut with gamut clipping disabled."),
                at: 3
            )
        }
        if let solar = snapshot.mapEvidence?.solarEvidence {
            paragraphs.append(
                String(localized: "Solar position. \(solar.day.method.displayName) applies the report's frozen WGS 84 coordinate, timezone-qualified instant, and fixed UTC offset using the documented Meeus/NOAA equations and standard atmospheric-refraction correction. The snapshot was accepted only after this calculation completed with the saved method version.")
            )
        }
        paragraphs.append(
            String(localized: "Reproducibility. The appendix lists analyzer runs and cache keys. Reproduction requires the exact source bytes identified by the report SHA-256 and compatible analyzer versions.")
        )
        for paragraph in paragraphs {
            drawFlowingText(paragraph, font: .systemFont(ofSize: 10), color: ink, lineSpacing: 3)
            cursorY -= 12
        }
    }

    private func drawLimitations() {
        var limitations = [
            String(localized: "This report does not provide a global authenticity, manipulation, or AI-origin verdict."),
            String(localized: "Metadata can be absent, edited, copied, or produced by normal camera and export workflows. A mismatch is an observation, not proof of intent."),
            String(localized: "Compression residuals and other derived views can be influenced by recompression, resizing, denoising, sharpening, and ordinary editing."),
            String(localized: "Analytical scopes summarize pixel distributions and color relationships; they do not identify editing intent or establish authenticity on their own."),
            String(localized: "Timezone-less timestamps are wall-clock evidence only and cannot be placed on an absolute chronology without an explicit offset."),
            String(localized: "Investigator-entered locations, labels, observations, and measurement calibrations are user assertions stored in the case; they are not source metadata."),
            openStreetMapImage == nil
                ? String(localized: "The schematic map is not survey-grade and contains no terrain, parcel, road, satellite, or provider imagery.")
                : String(localized: "The OpenStreetMap basemap is not survey-grade and may be incomplete or out of date."),
        ]
        if snapshot.mapEvidence?.solarEvidence != nil {
            limitations.append(contentsOf: [
                String(localized: "Solar directions assume a flat, unobstructed horizon and standard atmospheric refraction; actual atmosphere and weather are not reconstructed."),
                String(localized: "The solar calculation does not model terrain, buildings, vegetation, or other horizon obstructions."),
                String(localized: "The result is only as accurate as the asserted location, UTC offset, and source clock; it does not infer or validate capture time."),
                String(localized: "Solar direction rays are true-north indicators whose displayed length follows the map viewport. A listed shadow length is a level-ground estimate for the investigator-entered vertical object height, not a measured photographed shadow."),
                String(localized: "The calculation does not compare map directions with photographed shadows or account for camera orientation."),
            ])
        }
        let font = NSFont.systemFont(ofSize: 10)
        let lineSpacing: CGFloat = 3
        for limitation in limitations {
            let text = "- \(limitation)"
            let textHeight = textHeight(
                text,
                font: font,
                width: contentWidth - 10,
                lineSpacing: lineSpacing
            )
            let lineSafety = ceil(font.boundingRectForFont.height + lineSpacing + 2)
            ensureSpace(textHeight + lineSafety + 8)
            drawFlowingText(text, font: font, color: ink, lineSpacing: lineSpacing, leftInset: 10)
            cursorY -= 8
        }
    }

    private func drawAppendix() {
        drawSubheading(String(localized: "Analyzer runs"))
        if snapshot.analyzerRuns.isEmpty {
            drawEmptyState(String(localized: "No analyzer runs were frozen."))
        } else {
            for run in snapshot.analyzerRuns {
                ensureSpace(58)
                drawFlowingText("\(run.analyzerID) v\(run.analyzerVersion)", font: .systemFont(ofSize: 10.5, weight: .semibold), color: ink, lineSpacing: 1)
                drawFlowingText(String(localized: "Status: \(run.status.rawValue)  |  Input: \(run.sourceRepresentation.rawValue)"), font: .systemFont(ofSize: 8.5), color: secondary, lineSpacing: 1)
                drawFlowingText(String(localized: "Cache key: \(run.cacheKey)"), font: .monospacedSystemFont(ofSize: 7.5, weight: .regular), color: secondary, lineSpacing: 2)
                if let error = run.errorMessage {
                    drawFlowingText(String(localized: "Run error: \(error)"), font: .systemFont(ofSize: 8.5), color: caution, lineSpacing: 2)
                }
                cursorY -= 7
            }
        }

        cursorY -= 12
        drawSubheading(String(localized: "Raw metadata"))
        guard options.includeRawMetadata else {
            drawEmptyState(String(localized: "Raw metadata was omitted by export settings."))
            return
        }
        let entries = filteredRawMetadata
        if snapshot.rawMetadata.isEmpty {
            drawEmptyState(String(localized: "No raw metadata entries were frozen."))
            return
        }
        let omittedCount = snapshot.rawMetadata.count - entries.count
        if omittedCount > 0 {
            drawFlowingText(
                omittedCount == 1
                    ? String(localized: "1 sensitive raw metadata entry was omitted by export settings.")
                    : String(localized: "\(omittedCount) sensitive raw metadata entries were omitted by export settings."),
                font: .systemFont(ofSize: 8.5),
                color: caution,
                lineSpacing: 2
            )
            cursorY -= 6
        }
        if entries.isEmpty {
            drawEmptyState(String(localized: "All raw metadata entries were omitted by export settings."))
            return
        }
        for entry in entries {
            ensureSpace(36)
            drawFlowingText("[\(entry.origin.rawValue)] \(entry.namespace):\(entry.key)", font: .monospacedSystemFont(ofSize: 7.5, weight: .semibold), color: secondary, lineSpacing: 1)
            drawFlowingText(entry.value, font: .systemFont(ofSize: 8.5), color: ink, lineSpacing: 2)
            cursorY -= 5
        }
    }

    private let mapFigureHeight: CGFloat = 260
    /// Width/height of the map figure; the OSM capture and the projection share it.
    private var mapFigureAspect: CGFloat { contentWidth / mapFigureHeight }

    private func drawMapSchematic(_ map: AnalysisReportMapEvidence, in rect: CGRect) {
        // Frame the viewport to the figure's shape so directions are not stretched, and clip
        // instead of pinning off-figure points to the edge.
        let map = map.fitted(toAspect: mapFigureAspect)
        panelFill.setFill()
        let background = NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8)
        background.fill()
        hairline.setStroke()
        background.lineWidth = 1
        background.stroke()
        NSGraphicsContext.saveGraphicsState()
        background.addClip()

        if let openStreetMapImage {
            openStreetMapImage.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
        } else {
        for index in 1..<4 {
            hairline.setStroke()
            let vertical = NSBezierPath()
            vertical.move(to: CGPoint(x: rect.minX + rect.width * CGFloat(index) / 4, y: rect.minY))
            vertical.line(to: CGPoint(x: rect.minX + rect.width * CGFloat(index) / 4, y: rect.maxY))
            vertical.lineWidth = 0.5
            vertical.stroke()
            let horizontal = NSBezierPath()
            horizontal.move(to: CGPoint(x: rect.minX, y: rect.minY + rect.height * CGFloat(index) / 4))
            horizontal.line(to: CGPoint(x: rect.maxX, y: rect.minY + rect.height * CGFloat(index) / 4))
            horizontal.lineWidth = 0.5
            horizontal.stroke()
        }
        }

        if options.includeLocationCoordinates {
            if let location = map.investigationLocation {
                let point = projected(location.coordinate, viewport: map.viewport, rect: rect)
                NSColor.orange.setFill()
                NSBezierPath(ovalIn: CGRect(x: point.x - 4, y: point.y - 4, width: 8, height: 8)).fill()
            }

            for annotation in map.visibleAnnotations {
                let color = reportColor(annotation.style.color)
                color.setStroke()
                color.setFill()
                switch annotation.geometry {
                case .point(let coordinate):
                    let point = projected(coordinate, viewport: map.viewport, rect: rect)
                    NSBezierPath(ovalIn: CGRect(x: point.x - 3.5, y: point.y - 3.5, width: 7, height: 7)).fill()
                case .segment(let start, let end):
                    let path = NSBezierPath()
                    path.move(to: projected(start, viewport: map.viewport, rect: rect))
                    path.line(to: projected(end, viewport: map.viewport, rect: rect))
                    path.lineWidth = CGFloat(annotation.style.lineWidthPoints)
                    path.stroke()
                case .polygon(let coordinates):
                    guard let first = coordinates.first else { continue }
                    let path = NSBezierPath()
                    path.move(to: projected(first, viewport: map.viewport, rect: rect))
                    for coordinate in coordinates.dropFirst() {
                        path.line(to: projected(coordinate, viewport: map.viewport, rect: rect))
                    }
                    path.close()
                    color.withAlphaComponent(CGFloat(annotation.style.fillOpacity)).setFill()
                    path.fill()
                    color.setStroke()
                    path.lineWidth = CGFloat(annotation.style.lineWidthPoints)
                    path.stroke()
                }
            }

            if let solar = map.solarEvidence,
               let renderModel = AnalysisSolarMapRenderModel(
                   overlay: solar.overlay,
                   origin: solar.coordinate,
                   latitudeDelta: map.viewport.latitudeDelta,
                   longitudeDelta: map.viewport.longitudeDelta,
                   day: solar.day
               ) {
                drawSolarRays(renderModel, viewport: map.viewport, rect: rect)
                drawSolarLegend(renderModel, in: rect)
            }
        }
        NSGraphicsContext.restoreGraphicsState()

        let viewportDescription: String
        if options.includeLocationCoordinates {
            let center = coordinate(latitude: map.viewport.center.latitude, longitude: map.viewport.center.longitude)
            viewportDescription = String(localized: "Center \(center)")
        } else {
            viewportDescription = String(localized: "Coordinates omitted by export settings")
        }
        drawText(
            "\(String(localized: "North up"))  |  \(openStreetMapImage == nil ? String(localized: "Schematic WGS 84 viewport") : String(localized: "OpenStreetMap  |  © OpenStreetMap contributors"))  |  \(viewportDescription)",
            font: .systemFont(ofSize: 7.5, weight: .medium),
            color: secondary,
            in: CGRect(x: rect.minX + 8, y: rect.minY + 6, width: rect.width - 16, height: 10)
        )
    }

    private func projected(
        _ coordinate: AnalysisGeoCoordinate,
        viewport: AnalysisMapViewport,
        rect: CGRect
    ) -> CGPoint {
        var longitudeOffset = coordinate.longitude - viewport.center.longitude
        if longitudeOffset > 180 { longitudeOffset -= 360 }
        if longitudeOffset < -180 { longitudeOffset += 360 }
        let normalizedX: Double
        let normalizedY: Double
        if openStreetMapImage != nil {
            let longitudeSpan = min(360, max(0.000_001, viewport.longitudeDelta))
            normalizedX = 0.5 + longitudeOffset / longitudeSpan
            let north = min(85.051_128_78, viewport.center.latitude + viewport.latitudeDelta / 2)
            let south = max(-85.051_128_78, viewport.center.latitude - viewport.latitudeDelta / 2)
            let topY = Self.mercatorY(latitude: north)
            let bottomY = Self.mercatorY(latitude: south)
            let spanY = max(0.000_001, bottomY - topY)
            normalizedY = (bottomY - Self.mercatorY(latitude: coordinate.latitude)) / spanY
        } else {
            normalizedX = 0.5 + longitudeOffset / viewport.longitudeDelta
            normalizedY = 0.5 + (coordinate.latitude - viewport.center.latitude) / viewport.latitudeDelta
        }
        return CGPoint(
            x: rect.minX + rect.width * CGFloat(normalizedX),
            y: rect.minY + rect.height * CGFloat(normalizedY)
        )
    }

    private static func mercatorY(latitude: Double) -> Double {
        let clamped = min(85.051_128_78, max(-85.051_128_78, latitude))
        let radians = clamped * .pi / 180
        return (1 - log(tan(radians) + 1 / cos(radians)) / .pi) / 2
    }

    private func drawSolarEvidence(_ solar: AnalysisReportSolarEvidence) {
        drawSubheading(String(localized: "Solar position calculation"))
        drawKeyValue(String(localized: "Input time"), solar.overlay.timestamp.formatted)
        if options.includeLocationCoordinates {
            drawKeyValue(
                String(localized: "Input coordinate"),
                coordinate(
                    latitude: solar.coordinate.latitude,
                    longitude: solar.coordinate.longitude
                )
            )
            let place = solar.locationPlaceName.map { " · \($0)" } ?? ""
            drawKeyValue(
                String(localized: "Coordinate provenance"),
                "\(solar.locationSource.displayName)\(place): \(solar.locationSourceDetail)"
            )
        } else {
            drawKeyValue(String(localized: "Input coordinate"), String(localized: "Omitted by export settings"))
            drawKeyValue(String(localized: "Coordinate provenance"), solar.locationSource.displayName)
        }
        if let linked = solar.linkedTimestampEvidence {
            drawKeyValue(
                String(localized: "Time provenance"),
                "\(linked.title) · \(linked.source.displayName): \(linked.sourceDetail)"
            )
        } else if solar.overlay.linkedTimestampEvidenceID != nil {
            drawKeyValue(
                String(localized: "Time provenance"),
                String(localized: "Linked timeline evidence unavailable; frozen timestamp retained")
            )
        } else {
            drawKeyValue(String(localized: "Time provenance"), String(localized: "Manual case-only date and fixed UTC offset"))
        }
        drawKeyValue(String(localized: "Calculation method"), solar.day.method.displayName)
        drawKeyValue(String(localized: "Sun azimuth"), solarDegrees(solar.day.position.azimuthDegrees))
        drawKeyValue(
            String(localized: "Expected shadow direction"),
            solarDegrees(solar.day.position.expectedShadowAzimuthDegrees)
        )
        if let height = solar.overlay.shadowObjectHeightMeters {
            drawKeyValue(String(localized: "Shadow reference height"), solarDistance(height))
            drawKeyValue(
                String(localized: "Expected shadow length"),
                solar.day.position.expectedShadowLengthMeters(objectHeightMeters: height)
                    .map(solarDistance) ?? String(localized: "Unavailable")
            )
        }
        drawKeyValue(
            String(localized: "Geometric elevation"),
            solarSignedDegrees(solar.day.position.geometricElevationDegrees)
        )
        drawKeyValue(
            String(localized: "Apparent elevation"),
            solarSignedDegrees(solar.day.position.apparentElevationDegrees)
        )
        drawKeyValue(String(localized: "Sunrise"), solarEvent(solar.day.sunrise, solar: solar))
        drawKeyValue(String(localized: "Solar noon"), solarEvent(solar.day.solarNoon, solar: solar))
        drawKeyValue(String(localized: "Sunset"), solarEvent(solar.day.sunset, solar: solar))
        if let condition = solar.day.polarCondition {
            drawKeyValue(String(localized: "Polar condition"), condition == .polarDay ? String(localized: "Polar day") : String(localized: "Polar night"))
        } else if solar.day.position.isBelowHorizon {
            drawKeyValue(String(localized: "Sun state"), String(localized: "Below the apparent horizon"))
        }
        let selectedRays = AnalysisSolarMapRayKind.allCases.compactMap { kind -> String? in
            switch kind {
            case .sun where solar.overlay.showsSunDirection: kind.displayName
            case .shadow where solar.overlay.showsShadowDirection: kind.displayName
            case .sunrise where solar.overlay.showsSunriseDirection: kind.displayName
            case .sunset where solar.overlay.showsSunsetDirection: kind.displayName
            default: nil
            }
        }
        drawKeyValue(String(localized: "Overlay"), solar.overlay.isVisible ? String(localized: "Visible") : String(localized: "Hidden"))
        drawKeyValue(String(localized: "Selected rays"), selectedRays.isEmpty ? String(localized: "None") : selectedRays.joined(separator: ", "))
        let rayExplanation = solar.overlay.shadowObjectHeightMeters == nil
            ? String(localized: "Direction-ray length is derived from this frozen viewport for legibility and represents direction only.")
            : String(localized: "Direction-ray length is derived from this frozen viewport for legibility. The numeric shadow-length estimate assumes a vertical object on level ground.")
        drawFlowingText(
            rayExplanation,
            font: .systemFont(ofSize: 8.5),
            color: caution,
            lineSpacing: 2
        )
        cursorY -= 8
    }

    private func drawSolarRays(
        _ renderModel: AnalysisSolarMapRenderModel,
        viewport: AnalysisMapViewport,
        rect: CGRect
    ) {
        for ray in renderModel.rays {
            let path = NSBezierPath()
            path.move(to: projected(ray.origin, viewport: viewport, rect: rect))
            path.line(to: projected(ray.destination, viewport: viewport, rect: rect))
            let style = solarRayStyle(ray.kind)
            style.color.setStroke()
            path.lineWidth = style.lineWidth
            if !style.dash.isEmpty {
                path.setLineDash(style.dash, count: style.dash.count, phase: 0)
            }
            path.stroke()
        }
    }

    private func drawSolarLegend(
        _ renderModel: AnalysisSolarMapRenderModel,
        in rect: CGRect
    ) {
        guard !renderModel.rays.isEmpty else { return }
        let rowHeight: CGFloat = 14
        let legendWidth: CGFloat = 174
        let legendHeight = CGFloat(renderModel.rays.count) * rowHeight + 12
        let legendRect = CGRect(
            x: rect.minX + 8,
            y: rect.maxY - legendHeight - 8,
            width: legendWidth,
            height: legendHeight
        )
        NSColor.white.withAlphaComponent(0.88).setFill()
        NSBezierPath(roundedRect: legendRect, xRadius: 5, yRadius: 5).fill()
        for (index, ray) in renderModel.rays.enumerated() {
            let y = legendRect.maxY - 11 - CGFloat(index) * rowHeight
            let style = solarRayStyle(ray.kind)
            let sample = NSBezierPath()
            sample.move(to: CGPoint(x: legendRect.minX + 8, y: y))
            sample.line(to: CGPoint(x: legendRect.minX + 30, y: y))
            style.color.setStroke()
            sample.lineWidth = style.lineWidth
            if !style.dash.isEmpty {
                sample.setLineDash(style.dash, count: style.dash.count, phase: 0)
            }
            sample.stroke()
            drawText(
                "\(ray.kind.displayName) \(solarDegrees(ray.bearingDegrees))",
                font: .systemFont(ofSize: 7.5, weight: .medium),
                color: ink,
                in: CGRect(
                    x: legendRect.minX + 36,
                    y: y - 5,
                    width: legendRect.width - 42,
                    height: 10
                )
            )
        }
    }

    private func solarRayStyle(
        _ kind: AnalysisSolarMapRayKind
    ) -> (color: NSColor, lineWidth: CGFloat, dash: [CGFloat]) {
        switch kind {
        case .sun:
            (NSColor(srgbRed: 0.95, green: 0.72, blue: 0.04, alpha: 1), 3, [])
        case .shadow:
            (NSColor(srgbRed: 0.48, green: 0.24, blue: 0.68, alpha: 1), 2.4, [7, 5])
        case .sunrise:
            (NSColor(srgbRed: 0.90, green: 0.42, blue: 0.10, alpha: 0.82), 1.6, [])
        case .sunset:
            // Matches the on-screen sunset ray (red).
            (NSColor(srgbRed: 0.84, green: 0.20, blue: 0.18, alpha: 0.82), 1.6, [])
        }
    }

    private func solarDistance(_ meters: Double) -> String {
        if meters >= 1_000 {
            return (meters / 1_000).formatted(
                .number.precision(.fractionLength(0...2))
            ) + " km"
        }
        return meters.formatted(.number.precision(.fractionLength(0...2))) + " m"
    }

    private func solarDegrees(_ value: Double) -> String {
        String(format: "%.2f°", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    private func solarSignedDegrees(_ value: Double) -> String {
        String(format: "%+.2f°", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    private func solarEvent(
        _ event: AnalysisSolarEvent?,
        solar: AnalysisReportSolarEvidence
    ) -> String {
        guard let event else { return String(localized: "Does not occur") }
        let offset = solar.overlay.timestamp.utcOffsetMinutes ?? 0
        let timeZone = TimeZone(secondsFromGMT: offset * 60) ?? .gmt
        let timestamp = AnalysisTimestampValue(
            date: event.instant,
            precision: .minute,
            timeZone: timeZone
        )
        return "\(timestamp.formatted) · \(solarDegrees(event.azimuthDegrees))"
    }

    private func drawCallout(title: String, body: String) {
        let font = NSFont.systemFont(ofSize: 10)
        let titleFont = NSFont.systemFont(ofSize: 11, weight: .semibold)
        let bodyHeight = textHeight(body, font: font, width: contentWidth - 28, lineSpacing: 2)
        let height = max(64, bodyHeight + 45)
        ensureSpace(height)
        let rect = CGRect(x: margin, y: cursorY - height, width: contentWidth, height: height)
        panelFill.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8).fill()
        drawText(title, font: titleFont, color: ink, in: CGRect(x: rect.minX + 14, y: rect.maxY - 27, width: rect.width - 28, height: 16))
        drawText(body, font: font, color: secondary, in: CGRect(x: rect.minX + 14, y: rect.minY + 12, width: rect.width - 28, height: bodyHeight + 4), lineSpacing: 2)
        cursorY = rect.minY
    }

    private func drawSubheading(_ text: String) {
        ensureSpace(30)
        drawFlowingText(text, font: .systemFont(ofSize: 13, weight: .semibold), color: ink, lineSpacing: 2)
        cursorY -= 6
    }

    private func drawEmptyState(_ text: String) {
        drawFlowingText(text, font: .systemFont(ofSize: 10), color: secondary, lineSpacing: 2)
    }

    private func drawKeyValue(_ key: String, _ value: String, monospaced: Bool = false) {
        let keyWidth: CGFloat = 128
        let valueWidth = contentWidth - keyWidth - 12
        let valueFont = monospaced
            ? NSFont.monospacedSystemFont(ofSize: 8.5, weight: .regular)
            : NSFont.systemFont(ofSize: 9.5)
        let valueHeight = textHeight(value, font: valueFont, width: valueWidth, lineSpacing: 2)
        let rowHeight = max(17, valueHeight)
        ensureSpace(rowHeight + 5)
        drawText(key, font: .systemFont(ofSize: 9, weight: .medium), color: secondary, in: CGRect(x: margin, y: cursorY - rowHeight, width: keyWidth, height: rowHeight), lineSpacing: 2)
        drawText(value, font: valueFont, color: ink, in: CGRect(x: margin + keyWidth + 12, y: cursorY - rowHeight, width: valueWidth, height: rowHeight), lineSpacing: 2)
        cursorY -= rowHeight + 5
    }

    private func drawOptionalKeyValue(_ key: String, _ value: String?) {
        if let value, !value.isEmpty { drawKeyValue(key, value) }
    }

    private func drawFlowingText(
        _ text: String,
        font: NSFont,
        color: NSColor,
        lineSpacing: CGFloat,
        leftInset: CGFloat = 0
    ) {
        let width = contentWidth - leftInset
        var remaining = text
        while !remaining.isEmpty {
            let available = max(0, cursorY - minimumY)
            if available < font.pointSize * 1.8 {
                beginPage()
            }
            let pageAvailable = max(font.pointSize * 1.8, cursorY - minimumY)
            // AppKit's attributed-string bounding rectangle can be fractionally shorter than
            // the final line fragment when a paragraph nearly fills a PDF page. Reserve one
            // physical line so the renderer never clips a measured final line at the footer.
            let lineSafety = ceil(font.boundingRectForFont.height + lineSpacing + 2)
            let safePageAvailable = max(font.pointSize * 1.8, pageAvailable - lineSafety)
            let fullHeight = textHeight(remaining, font: font, width: width, lineSpacing: lineSpacing)
            if fullHeight <= safePageAvailable {
                let reservedHeight = min(pageAvailable, fullHeight + lineSafety)
                drawText(remaining, font: font, color: color, in: CGRect(x: margin + leftInset, y: cursorY - reservedHeight, width: width, height: reservedHeight), lineSpacing: lineSpacing)
                cursorY -= reservedHeight
                return
            }

            var split = fittingPrefix(in: remaining, font: font, width: width, height: safePageAvailable, lineSpacing: lineSpacing)
            if split == remaining.startIndex {
                if cursorY < pageTopY - 0.5 {
                    beginPage()
                    continue
                }
                split = fittingCharacterPrefix(
                    in: remaining,
                    font: font,
                    width: width,
                    height: safePageAvailable,
                    lineSpacing: lineSpacing
                )
            }
            let chunk = String(remaining[..<split]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !chunk.isEmpty {
                let height = textHeight(chunk, font: font, width: width, lineSpacing: lineSpacing)
                let reservedHeight = min(pageAvailable, height + lineSafety)
                drawText(chunk, font: font, color: color, in: CGRect(x: margin + leftInset, y: cursorY - reservedHeight, width: width, height: reservedHeight), lineSpacing: lineSpacing)
                cursorY -= reservedHeight
            }
            remaining = String(remaining[split...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !remaining.isEmpty {
                beginPage()
            }
        }
    }

    private func fittingPrefix(
        in string: String,
        font: NSFont,
        width: CGFloat,
        height: CGFloat,
        lineSpacing: CGFloat
    ) -> String.Index {
        let words = string.indices.filter { index in
            string[index].isWhitespace
        } + [string.endIndex]
        var low = 0
        var high = words.count - 1
        var best = string.startIndex
        while low <= high {
            let middle = (low + high) / 2
            let index = words[middle]
            let candidate = String(string[..<index])
            if textHeight(candidate, font: font, width: width, lineSpacing: lineSpacing) <= height {
                best = index
                low = middle + 1
            } else {
                high = middle - 1
            }
        }
        return best
    }

    private func fittingCharacterPrefix(
        in string: String,
        font: NSFont,
        width: CGFloat,
        height: CGFloat,
        lineSpacing: CGFloat
    ) -> String.Index {
        let indices = Array(string.indices) + [string.endIndex]
        guard indices.count > 1 else { return string.endIndex }
        var low = 1
        var high = indices.count - 1
        var best = indices[1]
        while low <= high {
            let middle = (low + high) / 2
            let index = indices[middle]
            let candidate = String(string[..<index])
            if textHeight(candidate, font: font, width: width, lineSpacing: lineSpacing) <= height {
                best = index
                low = middle + 1
            } else {
                high = middle - 1
            }
        }
        return best
    }

    private func ensureSpace(_ height: CGFloat) {
        if cursorY - height < minimumY { beginPage() }
    }

    private func drawRule(color: NSColor? = nil, width: CGFloat = 0.6) {
        (color ?? hairline).setStroke()
        let path = NSBezierPath()
        path.move(to: CGPoint(x: margin, y: cursorY))
        path.line(to: CGPoint(x: margin + contentWidth, y: cursorY))
        path.lineWidth = width
        path.stroke()
    }

    private func drawText(
        _ string: String,
        font: NSFont,
        color: NSColor,
        align: NSTextAlignment = .left,
        in rect: CGRect,
        lineSpacing: CGFloat = 0
    ) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = align
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.lineSpacing = lineSpacing
        (string as NSString).draw(
            with: rect,
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]
        )
    }

    private func textHeight(
        _ string: String,
        font: NSFont,
        width: CGFloat,
        lineSpacing: CGFloat
    ) -> CGFloat {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.lineSpacing = lineSpacing
        let storage = NSTextStorage(attributedString: NSAttributedString(
            string: string,
            attributes: [.font: font, .paragraphStyle: paragraph]
        ))
        let layoutManager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(
            width: width,
            height: .greatestFiniteMagnitude
        ))
        container.lineFragmentPadding = 0
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        layoutManager.ensureLayout(for: container)
        return ceil(layoutManager.usedRect(for: container).height) + 1
    }

    private func formatted(_ date: Date) -> String {
        date.formatted(
            Date.FormatStyle(date: .long, time: .standard, locale: Locale(identifier: "en_US_POSIX"), timeZone: .gmt)
        ) + " UTC"
    }

    private func coordinate(latitude: Double, longitude: Double) -> String {
        String(format: "%.6f, %.6f", locale: Locale(identifier: "en_US_POSIX"), latitude, longitude)
    }

    private func photoGeometryDescription(_ geometry: AnalysisAnnotationGeometry) -> String {
        switch geometry {
        case .segment(let start, let end):
            return String(localized: "segment (\(normalized(start))) to (\(normalized(end)))")
        case .bounds(let bounds):
            return String(localized: "bounds (\(normalized(bounds.minimum))) to (\(normalized(bounds.maximum)))")
        case .polygon(let points):
            return String(localized: "polygon with \(points.count) vertices: ")
                + points.map { "(\(normalized($0)))" }.joined(separator: ", ")
        case .anchor(let point):
            return String(localized: "anchor (\(normalized(point)))")
        }
    }

    private func normalized(_ point: AnalysisNormalizedPoint) -> String {
        String(format: "%.4f, %.4f", locale: Locale(identifier: "en_US_POSIX"), point.x, point.y)
    }

    private func reportColor(_ color: AnalysisAnnotationColor) -> NSColor {
        switch color {
        case .custom(let custom):
            NSColor(srgbRed: custom.red, green: custom.green, blue: custom.blue, alpha: max(0.35, custom.opacity))
        case .palette(let palette):
            switch palette {
            case .yellow: NSColor(srgbRed: 0.88, green: 0.68, blue: 0.02, alpha: 1)
            case .red: NSColor(srgbRed: 0.78, green: 0.12, blue: 0.16, alpha: 1)
            case .green: NSColor(srgbRed: 0.10, green: 0.56, blue: 0.28, alpha: 1)
            case .cyan: NSColor(srgbRed: 0.03, green: 0.56, blue: 0.68, alpha: 1)
            case .blue: NSColor(srgbRed: 0.10, green: 0.34, blue: 0.78, alpha: 1)
            case .orange: NSColor(srgbRed: 0.88, green: 0.38, blue: 0.04, alpha: 1)
            case .purple: NSColor(srgbRed: 0.50, green: 0.22, blue: 0.70, alpha: 1)
            case .white: NSColor(srgbRed: 0.92, green: 0.92, blue: 0.92, alpha: 1)
            case .black: NSColor(srgbRed: 0.10, green: 0.10, blue: 0.10, alpha: 1)
            }
        }
    }

    private var filteredRawMetadata: [AnalysisRawMetadataEntry] {
        snapshot.rawMetadata.filter { entry in
            let field = "\(entry.namespace) \(entry.key)".lowercased()
            if !options.includeCanonicalPath,
               ["path", "directory", "folder"].contains(where: field.contains) {
                return false
            }
            if !options.includeCameraSerialNumber,
               ["serial", "ownername", "owner name"].contains(where: field.contains) {
                return false
            }
            if !options.includeLocationCoordinates,
               ["gps", "latitude", "longitude", "location"].contains(where: field.contains) {
                return false
            }
            return true
        }
    }
}
