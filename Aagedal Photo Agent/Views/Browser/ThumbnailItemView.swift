import AppKit
import QuartzCore

/// Data needed to configure a thumbnail cell, extracted from ImageFile to avoid passing the full model.
struct ThumbnailCellData: Equatable {
    let url: URL
    let filename: String
    let starRating: StarRating
    let colorLabel: ColorLabel
    let hasC2PA: Bool
    let hasDevelopEdits: Bool
    let hasCropEdits: Bool
    let isHDR: Bool
    let isICloudDownloadPending: Bool
    let hasPendingMetadataChanges: Bool
    let pendingFieldNames: [String]

    init(from image: ImageFile) {
        self.url = image.url
        self.filename = image.filename
        self.starRating = image.starRating
        self.colorLabel = image.colorLabel
        self.hasC2PA = image.hasC2PA
        self.hasDevelopEdits = image.hasDevelopEdits
        self.hasCropEdits = image.hasCropEdits
        self.isHDR = image.cameraRawSettings?.hdrEditMode == 1
        self.isICloudDownloadPending = image.isICloudDownloadPending
        self.hasPendingMetadataChanges = image.hasPendingMetadataChanges
        self.pendingFieldNames = image.pendingFieldNames
    }
}

/// Layer-backed NSView that renders a single thumbnail cell.
final class ThumbnailItemView: NSView {
    var onAccessibilityPress: (() -> Void)?
    // MARK: - Layers

    private let imageLayer = CALayer()
    private let placeholderLayer = CALayer()

    // Badge layers (top-right)
    private let c2paBadge = CALayer()
    private let editedBadge = CALayer()
    private let pendingBadge = CALayer()
    private let cropBadge = CALayer()
    private let hdrBadge = CALayer()
    private let voiceMemoBadge = CALayer()
    private var voiceMemoStatus: CaptionVoiceMemoTranscriptionStatus = .none



    // Text fields
    private let downloadStatusField = NSTextField(labelWithString: "Downloading from iCloud")
    private let filenameField = NSTextField(labelWithString: "")
    private let starsField = NSTextField(labelWithString: "")
    private let labelDot = NSView()
    private let labelDotLayer = CALayer()
    private let labelNameField = NSTextField(labelWithString: "")
    private let ratingLabelRow = NSStackView()

    // MARK: - State

    private var currentData: ThumbnailCellData?
    private var currentScale: Double = 1.0
    private var accessibilitySelectedState = false
    private var isSelectedState = false
    private var isActiveState = false
    private var isActivePaneState = true
    private var hasAppliedSelection = false
    /// Height reserved below the image for the filename + rating/label row. Must match the
    /// controller's cell-height math (CollectionViewGridController.textAreaHeight).
    static let textAreaHeight: CGFloat = 44

    // MARK: - Badge images (rendered once at 2x for Retina, shared)

    nonisolated(unsafe) private static var badgeImageCache: [String: CGImage] = [:]
    nonisolated(unsafe) private static var placeholderImage: CGImage?
    private static let retinaScale: CGFloat = 2.0

    /// Renders a complete badge: colored circle + white SF Symbol, at 2x resolution.
    private static func badgeImage(systemName: String, color: NSColor) -> CGImage? {
        let key = "\(systemName)_\(color.description)"
        if let cached = badgeImageCache[key] { return cached }

        let pointSize: CGFloat = 20
        let pixelSize = Int(pointSize * retinaScale)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: pixelSize,
            height: pixelSize,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx

        // Scale for Retina
        ctx.scaleBy(x: retinaScale, y: retinaScale)

        // Draw colored circle
        let circleRect = NSRect(x: 0, y: 0, width: pointSize, height: pointSize)
        color.setFill()
        NSBezierPath(ovalIn: circleRect).fill()

        // Draw white symbol centered
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
        if let symbol = NSImage(systemSymbolName: systemName, accessibilityDescription: nil)?
            .withSymbolConfiguration(symbolConfig),
           let tinted = symbol.copy() as? NSImage {
            tinted.lockFocus()
            NSColor.white.set()
            NSRect(origin: .zero, size: tinted.size).fill(using: .sourceAtop)
            tinted.unlockFocus()

            let symbolSize = tinted.size
            let symbolX = (pointSize - symbolSize.width) / 2
            let symbolY = (pointSize - symbolSize.height) / 2
            tinted.draw(in: NSRect(x: symbolX, y: symbolY, width: symbolSize.width, height: symbolSize.height))
        }

        NSGraphicsContext.restoreGraphicsState()

        guard let cgImage = ctx.makeImage() else { return nil }
        badgeImageCache[key] = cgImage
        return cgImage
    }

    private static func getPlaceholderImage() -> CGImage? {
        if let cached = placeholderImage { return cached }

        let pointSize: CGFloat = 48
        let pixelSize = Int(pointSize * retinaScale)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: pixelSize,
            height: pixelSize,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx
        ctx.scaleBy(x: retinaScale, y: retinaScale)

        let config = NSImage.SymbolConfiguration(pointSize: 32, weight: .regular)
        if let symbol = NSImage(systemSymbolName: "photo", accessibilityDescription: nil)?
            .withSymbolConfiguration(config),
           let tinted = symbol.copy() as? NSImage {
            tinted.lockFocus()
            NSColor.secondaryLabelColor.set()
            NSRect(origin: .zero, size: tinted.size).fill(using: .sourceAtop)
            tinted.unlockFocus()

            let symbolSize = tinted.size
            let symbolX = (pointSize - symbolSize.width) / 2
            let symbolY = (pointSize - symbolSize.height) / 2
            tinted.draw(in: NSRect(x: symbolX, y: symbolY, width: symbolSize.width, height: symbolSize.height))
        }

        NSGraphicsContext.restoreGraphicsState()

        guard let cgImage = ctx.makeImage() else { return nil }
        placeholderImage = cgImage
        return cgImage
    }

    // MARK: - Init

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupView()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupView()
    }

    private func setupView() {
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.masksToBounds = true
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityHelp("Press to select this image")

        // Image layer
        imageLayer.contentsGravity = .resizeAspect
        imageLayer.contentsScale = ThumbnailItemView.retinaScale
        imageLayer.cornerRadius = 4
        imageLayer.masksToBounds = true
        imageLayer.backgroundColor = NSColor.quaternaryLabelColor.cgColor
        layer?.addSublayer(imageLayer)

        // Placeholder icon
        placeholderLayer.contentsGravity = .center
        placeholderLayer.contentsScale = ThumbnailItemView.retinaScale
        placeholderLayer.contents = ThumbnailItemView.getPlaceholderImage()
        imageLayer.addSublayer(placeholderLayer)

        downloadStatusField.font = .systemFont(ofSize: 11, weight: .medium)
        downloadStatusField.textColor = .secondaryLabelColor
        downloadStatusField.alignment = .center
        downloadStatusField.maximumNumberOfLines = 2
        downloadStatusField.lineBreakMode = .byWordWrapping
        downloadStatusField.isHidden = true
        downloadStatusField.setAccessibilityElement(false)
        addSubview(downloadStatusField)

        // Badge layers — fully composited at 2x
        // Symbols and colours live in ThumbnailBadgeKind so the legend popover matches.
        configureBadge(c2paBadge, kind: .contentCredentials)
        configureBadge(editedBadge, kind: .developEdits)
        // Same yellow pencil as full screen's "Pending" badge; distinct from develop edits.
        configureBadge(pendingBadge, kind: .pendingMetadata)
        configureBadge(cropBadge, kind: .cropped)
        configureBadge(hdrBadge, kind: .hdr)
        configureBadge(voiceMemoBadge, kind: .voiceMemoUntranscribed)

        for badge in [c2paBadge, editedBadge, pendingBadge, cropBadge, hdrBadge, voiceMemoBadge] {
            badge.isHidden = true
            layer?.addSublayer(badge)
        }



        // Filename
        filenameField.font = .systemFont(ofSize: NSFont.systemFontSize(for: .small))
        filenameField.lineBreakMode = .byTruncatingMiddle
        filenameField.alignment = .center
        filenameField.maximumNumberOfLines = 1
        filenameField.textColor = .labelColor
        filenameField.setAccessibilityElement(false)
        addSubview(filenameField)

        // Stars
        starsField.font = .systemFont(ofSize: 11)
        starsField.textColor = .systemYellow
        starsField.alignment = .left
        starsField.maximumNumberOfLines = 1
        starsField.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        starsField.setAccessibilityElement(false)

        // Label color bar
        labelDot.wantsLayer = true
        labelDot.layer?.cornerRadius = 1.5
        labelDot.translatesAutoresizingMaskIntoConstraints = false
        labelDot.setAccessibilityElement(false)
        NSLayoutConstraint.activate([
            labelDot.widthAnchor.constraint(equalToConstant: 41),
            labelDot.heightAnchor.constraint(equalToConstant: 11)
        ])

        // Label name
        labelNameField.font = .systemFont(ofSize: 9)
        labelNameField.textColor = .secondaryLabelColor
        labelNameField.alignment = .right
        labelNameField.maximumNumberOfLines = 1
        labelNameField.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        labelNameField.setAccessibilityElement(false)

        // Rating + label row
        let starContainer = NSStackView(views: [starsField])
        starContainer.orientation = .horizontal
        starContainer.spacing = 0

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let labelContainer = NSStackView(views: [labelDot, labelNameField])
        labelContainer.orientation = .horizontal
        labelContainer.spacing = 3

        ratingLabelRow.orientation = .horizontal
        ratingLabelRow.spacing = 4
        ratingLabelRow.alignment = .centerY
        ratingLabelRow.setAccessibilityElement(false)
        ratingLabelRow.setViews([starContainer, spacer, labelContainer], in: .leading)
        addSubview(ratingLabelRow)
    }

    private func configureBadge(_ badge: CALayer, kind: ThumbnailBadgeKind) {
        badge.bounds = CGRect(x: 0, y: 0, width: 20, height: 20)
        badge.contentsGravity = .resizeAspect
        badge.contentsScale = ThumbnailItemView.retinaScale
        badge.contents = ThumbnailItemView.badgeImage(systemName: kind.systemName, color: kind.color)
    }

    // MARK: - Layout

    override func layout() {
        super.layout()
        layoutSublayers()
    }

    private func layoutSublayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let w = bounds.width
        let padding: CGFloat = 6
        let imageWidth = w - padding * 2
        // The image box fills the cell minus the top padding and the text area below
        // (filename + rating row). The controller sizes the cell so this height keeps the
        // image-box aspect ratio; deriving from bounds keeps fill-the-row cells proportional.
        let imageHeight = max(bounds.height - padding - Self.textAreaHeight, 1)
        let imageFrame = CGRect(x: padding, y: bounds.height - padding - imageHeight, width: imageWidth, height: imageHeight)
        imageLayer.frame = imageFrame

        // Placeholder centered in image layer, or stacked above the iCloud status label.
        if currentData?.isICloudDownloadPending == true {
            let iconBandHeight = min(imageFrame.height * 0.22, 48)
            placeholderLayer.frame = CGRect(
                x: 0,
                y: imageLayer.bounds.midY + 4,
                width: imageLayer.bounds.width,
                height: iconBandHeight
            )
        } else {
            placeholderLayer.frame = imageLayer.bounds
        }

        // Badge positions (top-right of image, clamped inside narrow portrait cells)
        let badgeX = max(imageFrame.minX + 12, imageFrame.maxX - 16)
        var badgeY = max(imageFrame.minY + 12, imageFrame.maxY - 16)
        for badge in [c2paBadge, editedBadge, pendingBadge, cropBadge, hdrBadge] where !badge.isHidden {
            badge.position = CGPoint(x: badgeX, y: badgeY)
            badgeY -= 24
        }

        // Keep the audio badge clear of the technical badge stack at small thumbnail sizes.
        voiceMemoBadge.position = CGPoint(x: imageFrame.minX + 16, y: imageFrame.minY + 16)



        // Text below image
        let textTop = imageFrame.minY - 4
        let textWidth = imageWidth
        downloadStatusField.frame = CGRect(
            x: imageFrame.minX + 8,
            y: imageFrame.midY - 44,
            width: max(0, imageFrame.width - 16),
            height: 34
        )
        let filenameHeight: CGFloat = 16
        filenameField.frame = CGRect(x: padding, y: textTop - filenameHeight, width: textWidth, height: filenameHeight)

        // Rating+label row
        let rowHeight: CGFloat = 14
        ratingLabelRow.frame = CGRect(x: padding, y: filenameField.frame.minY - rowHeight - 1, width: textWidth, height: rowHeight)

        CATransaction.commit()
    }

    // MARK: - Configure

    func configure(with data: ThumbnailCellData) {
        guard data != currentData else { return }
        currentData = data

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        // Badges
        c2paBadge.isHidden = !data.hasC2PA
        editedBadge.isHidden = !data.hasDevelopEdits
        pendingBadge.isHidden = !data.hasPendingMetadataChanges
        cropBadge.isHidden = !data.hasCropEdits
        hdrBadge.isHidden = !data.isHDR


        downloadStatusField.isHidden = !data.isICloudDownloadPending
        refreshTooltip()

        // Filename
        filenameField.stringValue = data.filename
        setAccessibilityLabel(data.filename)
        setAccessibilityIdentifier(data.url.path)

        // Star rating
        if data.starRating != .none {
            starsField.stringValue = data.starRating.displayString
            starsField.isHidden = false
        } else {
            starsField.stringValue = ""
            starsField.isHidden = true
        }

        // Color label in row
        if let nsColor = data.colorLabel.nsColor {
            labelDot.layer?.backgroundColor = nsColor.cgColor
            labelDot.isHidden = false
//            labelNameField.stringValue = data.colorLabel.displayName
//            labelNameField.isHidden = false
        } else {
            labelDot.isHidden = true
//            labelNameField.stringValue = ""
//            labelNameField.isHidden = true
        }

        // Show/hide the row if nothing to display
        ratingLabelRow.isHidden = data.starRating == .none && data.colorLabel == .none

        CATransaction.commit()
        needsLayout = true
    }

    // MARK: - Selection

    /// Resolves border and background tint colors for a selected thumbnail cell.
    /// Active panes use the system accent color; inactive split panes desaturate to neutral
    /// gray so the user can immediately tell which split pane and image is active.
    static func selectionColors(isActivePane: Bool) -> (border: NSColor, background: NSColor) {
        if isActivePane {
            return (
                border: NSColor.controlAccentColor,
                background: NSColor.controlAccentColor.withAlphaComponent(0.2)
            )
        }
        let neutralGray = NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let white: CGFloat = isDark ? 0.56 : 0.50
            return NSColor(srgbRed: white, green: white, blue: white, alpha: 1.0)
        }
        return (
            border: neutralGray.withAlphaComponent(0.85),
            background: neutralGray.withAlphaComponent(0.14)
        )
    }

    func updateSelection(isSelected: Bool, isActive: Bool, isActivePane: Bool = true) {
        guard !hasAppliedSelection
            || isSelected != isSelectedState
            || isActive != isActiveState
            || isActivePane != isActivePaneState else {
            return
        }
        hasAppliedSelection = true
        isSelectedState = isSelected
        isActiveState = isActive
        isActivePaneState = isActivePane

        applySelectionLayerAppearance()

        let selectionChanged = accessibilitySelectedState != isSelected
        accessibilitySelectedState = isSelected
        setAccessibilitySelected(isSelected)
        if selectionChanged {
            NSAccessibility.post(element: self, notification: .valueChanged)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if hasAppliedSelection {
            applySelectionLayerAppearance()
        }
    }

    private func applySelectionLayerAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)

            if isSelectedState {
                let colors = Self.selectionColors(isActivePane: isActivePaneState)
                layer?.backgroundColor = colors.background.cgColor
                layer?.borderColor = colors.border.cgColor
                layer?.borderWidth = isActiveState ? 3 : 1
            } else {
                layer?.backgroundColor = NSColor.clear.cgColor
                layer?.borderColor = NSColor.clear.cgColor
                layer?.borderWidth = 0
            }

            CATransaction.commit()
        }
    }

    func updateVoiceMemoStatus(_ status: CaptionVoiceMemoTranscriptionStatus) {
        guard status != voiceMemoStatus else { return }
        voiceMemoStatus = status
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        voiceMemoBadge.isHidden = status != .needsTranscription && status != .transcribed
        configureBadge(voiceMemoBadge, kind: status == .transcribed ? .voiceMemoTranscribed : .voiceMemoUntranscribed)
        CATransaction.commit()
        needsLayout = true
        refreshTooltip()
    }

    private func refreshTooltip() {
        guard let data = currentData else { toolTip = nil; return }
        var details: [String] = []
        if data.isICloudDownloadPending { details.append("Downloading from iCloud. The thumbnail will appear when the file is ready.") }
        if data.hasPendingMetadataChanges {
            details.append(data.pendingFieldNames.isEmpty ? "Pending metadata changes" : "Pending: " + data.pendingFieldNames.joined(separator: ", "))
        }
        if voiceMemoStatus != .none { details.append(voiceMemoStatus.accessibilityDescription) }
        toolTip = details.isEmpty ? nil : details.joined(separator: "\n")
    }

    /// Computed lazily when VoiceOver / UI testing queries the element instead of formatting
    /// and joining badge/metadata strings on every configure, selection, and status update.
    override func accessibilityValue() -> Any? {
        guard let data = currentData else { return nil }
        let selection = accessibilitySelectedState ? "Selected" : "Not selected"
        let summary = Self.accessibilitySummary(for: data)
        let memo = voiceMemoStatus == .none ? nil : voiceMemoStatus.accessibilityDescription
        return [selection, summary, memo].compactMap { $0 }.joined(separator: ", ")
    }

    // MARK: - Thumbnail

    func setThumbnail(_ image: CGImage?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if let image {
            imageLayer.contents = image
            placeholderLayer.isHidden = true
            imageLayer.backgroundColor = nil
        } else {
            imageLayer.contents = nil
            placeholderLayer.isHidden = false
            imageLayer.backgroundColor = NSColor.quaternaryLabelColor.cgColor
        }

        CATransaction.commit()
    }

    func setThumbnailNSImage(_ nsImage: NSImage?) {
        guard let nsImage else {
            setThumbnail(nil)
            return
        }
        let cgImage = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil)
        setThumbnail(cgImage)
    }

    // MARK: - Scale

    func updateScale(_ scale: Double) {
        currentScale = scale
        needsLayout = true
    }

    func reset() {
        currentData = nil
        updateVoiceMemoStatus(.none)
        onAccessibilityPress = nil
        downloadStatusField.isHidden = true
        setThumbnail(nil)
        hasAppliedSelection = false
        updateSelection(isSelected: false, isActive: false, isActivePane: true)
        toolTip = nil
        setAccessibilityLabel(nil)
        setAccessibilityIdentifier(nil)
    }

    override func accessibilityPerformPress() -> Bool {
        guard let onAccessibilityPress else { return false }
        onAccessibilityPress()
        return true
    }

    private static func accessibilitySummary(for data: ThumbnailCellData) -> String {
        var parts: [String] = []
        if data.starRating == .none {
            parts.append("Unrated")
        } else {
            let count = data.starRating.rawValue
            parts.append("\(count) star\(count == 1 ? "" : "s")")
        }
        if data.colorLabel != .none {
            parts.append("\(data.colorLabel.displayName) label")
        }
        if data.hasDevelopEdits { parts.append("Edited") }
        if data.hasCropEdits { parts.append("Cropped") }
        if data.isHDR { parts.append("HDR") }
        if data.hasC2PA { parts.append("Content credentials") }
        if data.hasPendingMetadataChanges { parts.append("Pending metadata changes") }
        if data.isICloudDownloadPending { parts.append("Downloading from iCloud") }
        return parts.joined(separator: ", ")
    }
}
