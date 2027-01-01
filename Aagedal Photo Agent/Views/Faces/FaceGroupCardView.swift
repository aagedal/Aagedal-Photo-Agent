import AppKit
import SwiftUI
import os

// MARK: - Flipped View Helper

/// NSView subclass with flipped coordinate system (y=0 at top).
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

// MARK: - Callbacks

struct FaceGroupCardCallbacks {
    var onDeleteGroup: ((FaceGroup) -> Void)?
    var onChooseListFile: (() -> Void)?
    var onToggleExpand: ((UUID) -> Void)?
    var onOpenFullScreen: ((URL, UUID?) -> Void)?
    var onPhotosDeleted: ((Set<URL>) -> Void)?
    /// Sports lens: name this group from the team roster by entering a number + team.
    var onNameFromTeamSheet: ((UUID) -> Void)?
}

// MARK: - Face Thumbnail Subview

final class FaceThumbnailSubview: NSView {

    override var isFlipped: Bool { true }

    var faceID: UUID?
    /// Set instead of `faceID` when this tile shows a confirmed jersey number.
    private(set) var number: NumberDetection?
    var onAccessibilityPress: ((UUID) -> Void)?
    var onNumberAccessibilityPress: ((NumberDetection) -> Void)?
    private var numberImageTask: Task<Void, Never>?
    private var numberCGImage: CGImage?
    private let numberTag = NSTextField(labelWithString: "")

    private let imageLayer = CALayer()
    private let placeholderLayer = CALayer()
    private let selectionBorder = CALayer()
    private let checkmarkLayer = CALayer()

    /// Small "double-check this" marker on faces the app is unsure about.
    private let doubtLayer = CALayer()
    private var doubt: FaceMatchDoubt?

    private static let checkmarkImage = badgeImage("checkmark.circle.fill", tint: nil)
    private static let doubtImage = badgeImage("questionmark.circle.fill", tint: .systemOrange)

    /// A 16 pt symbol on a white disc.
    private static func badgeImage(_ symbolName: String, tint: NSColor?) -> CGImage? {
        var config = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
        if let tint { config = config.applying(.init(paletteColors: [.white, tint])) }
        guard let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(config) else { return nil }
        let size = NSSize(width: 16, height: 16)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2),
                                         pixelsHigh: Int(size.height * 2), bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else {
            return nil
        }
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        guard let graphicsContext = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.current = graphicsContext
        // White circle background
        let ctx = graphicsContext.cgContext
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fillEllipse(in: CGRect(x: 1, y: 1, width: 14, height: 14))
        img.draw(in: CGRect(origin: .zero, size: size))
        return rep.cgImage
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityHelp(String(localized: "Press to select this face; double-click or press Space to preview photo; use arrow keys to move between faces"))
        layer?.cornerRadius = 4
        layer?.masksToBounds = true

        imageLayer.contentsGravity = .resizeAspectFill
        imageLayer.masksToBounds = true
        layer?.addSublayer(imageLayer)

        placeholderLayer.backgroundColor = NSColor.quaternaryLabelColor.cgColor
        placeholderLayer.isHidden = true
        layer?.addSublayer(placeholderLayer)

        selectionBorder.borderColor = NSColor.controlAccentColor.cgColor
        selectionBorder.borderWidth = 0
        selectionBorder.cornerRadius = 4
        selectionBorder.zPosition = 10
        layer?.addSublayer(selectionBorder)

        checkmarkLayer.contents = Self.checkmarkImage
        checkmarkLayer.contentsGravity = .resizeAspect
        checkmarkLayer.contentsScale = 2
        checkmarkLayer.zPosition = 20
        checkmarkLayer.isHidden = true
        layer?.addSublayer(checkmarkLayer)

        doubtLayer.contents = Self.doubtImage
        doubtLayer.contentsGravity = .resizeAspect
        doubtLayer.contentsScale = 2
        doubtLayer.opacity = 0.9
        doubtLayer.zPosition = 15
        doubtLayer.isHidden = true
        layer?.addSublayer(doubtLayer)

        numberTag.font = .monospacedDigitSystemFont(ofSize: 10, weight: .bold)
        numberTag.textColor = .white
        numberTag.drawsBackground = true
        numberTag.backgroundColor = NSColor.black.withAlphaComponent(0.65)
        numberTag.wantsLayer = true
        numberTag.layer?.cornerRadius = 3
        numberTag.layer?.masksToBounds = true
        numberTag.layer?.zPosition = 15
        numberTag.isHidden = true
        numberTag.setAccessibilityElement(false)
        addSubview(numberTag)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.frame = bounds
        placeholderLayer.frame = bounds
        selectionBorder.frame = bounds
        checkmarkLayer.frame = CGRect(x: bounds.width - 18, y: 2, width: 16, height: 16)
        doubtLayer.frame = CGRect(x: bounds.width - 16, y: bounds.height - 16, width: 13, height: 13)
        CATransaction.commit()
        let tagSize = numberTag.fittingSize
        numberTag.frame = CGRect(x: 4, y: bounds.height - tagSize.height - 4, width: tagSize.width, height: tagSize.height)
    }

    var numberDragImage: NSImage? {
        numberCGImage.map { NSImage(cgImage: $0, size: NSSize(width: 64, height: 64)) }
    }

    /// A shirt number read on this face's jersey (Sports lens), drawn in the number tag's spot.
    private var shirtNumber: Int?

    func setShirtNumber(_ newNumber: Int?) {
        guard number == nil, newNumber != shirtNumber else { return }
        shirtNumber = newNumber
        if let newNumber {
            numberTag.stringValue = " #\(newNumber) "
            numberTag.isHidden = false
            needsLayout = true
        } else {
            numberTag.isHidden = true
        }
    }

    private func clearNumber() {
        guard number != nil else { return }
        numberImageTask?.cancel()
        numberImageTask = nil
        number = nil
        numberCGImage = nil
        onNumberAccessibilityPress = nil
        numberTag.isHidden = true
        updateFaceHelp()
    }

    func setDoubt(_ newDoubt: FaceMatchDoubt?) {
        guard newDoubt != doubt else { return }
        doubt = newDoubt
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        doubtLayer.isHidden = newDoubt == nil
        CATransaction.commit()
        if number == nil { updateFaceHelp() }
    }

    private func updateFaceHelp() {
        // No plain "double-click to preview" tooltip: it opened over the hover loupe and hid it.
        // A doubt still explains itself, since nothing else on the thumbnail says why.
        toolTip = doubt.map { String(localized: "\($0.explanation)\nRight-click if it’s right.") }
        let help = String(localized: "Press to select this face; double-click or press Space to preview photo; use arrow keys to move between faces")
        setAccessibilityHelp(doubt.map { "\($0.explanation) \(help)" } ?? help)
    }

    /// Show a confirmed jersey number (a photo where the player's face wasn't found).
    func configure(number detection: NumberDetection) {
        setShirtNumber(nil)
        let isSame = number?.id == detection.id && number?.imageURL == detection.imageURL
        faceID = nil
        onAccessibilityPress = nil
        setDoubt(nil)
        number = detection
        numberTag.stringValue = " #\(detection.number) "
        numberTag.isHidden = false
        needsLayout = true
        toolTip = String(localized: "\(detection.imageURL.lastPathComponent): tagged by jersey number. Double-click or press Space to open the photo, right-click for more, or drag to another person.")
        setAccessibilityLabel(String(localized: "Jersey number \(detection.number), \(detection.imageURL.lastPathComponent)"))
        setAccessibilityHelp(String(localized: "Press to open the photo"))
        setAccessibilityValue(nil)
        setAccessibilityIdentifier("face.number.\(detection.id.uuidString.lowercased())")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        selectionBorder.borderWidth = 0
        checkmarkLayer.isHidden = true
        layer?.opacity = 1
        CATransaction.commit()
        guard !isSame || numberCGImage == nil else { return }

        showNumberImage(nil)
        numberImageTask?.cancel()
        numberImageTask = Task { [weak self] in
            let image = await NumberCropCache.shared.tile(imageURL: detection.imageURL, box: detection.boundingBox)
            guard !Task.isCancelled, let self, self.number?.id == detection.id, let image else { return }
            self.showNumberImage(image)
        }
    }

    private func showNumberImage(_ image: CGImage?) {
        numberCGImage = image
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = image
        imageLayer.isHidden = image == nil
        placeholderLayer.isHidden = image != nil
        CATransaction.commit()
    }

    func configure(faceID: UUID, ordinal: Int, image: NSImage?) {
        clearNumber()
        self.faceID = faceID
        setAccessibilityLabel(String(localized: "Face thumbnail \(ordinal)"))
        setAccessibilityIdentifier("face.thumbnail.\(faceID.uuidString.lowercased())")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let image {
            imageLayer.contents = image.layerContents(forContentsScale: 2.0)
            imageLayer.isHidden = false
            placeholderLayer.isHidden = true
        } else {
            imageLayer.contents = nil
            imageLayer.isHidden = true
            placeholderLayer.isHidden = false
        }
        CATransaction.commit()
    }

    func updateVisuals(isSelected: Bool, isFocused: Bool, isDragged: Bool, isDimmed: Bool) {
        setAccessibilityValue(isSelected ? String(localized: "Selected") : String(localized: "Not selected"))
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if isSelected {
            selectionBorder.borderWidth = 2
            selectionBorder.borderColor = NSColor.controlAccentColor.withAlphaComponent(isDimmed ? 0.35 : 1).cgColor
        } else if isFocused {
            selectionBorder.borderWidth = 1
            selectionBorder.borderColor = NSColor.secondaryLabelColor.cgColor
        } else {
            selectionBorder.borderWidth = 0
        }

        checkmarkLayer.isHidden = !isSelected
        checkmarkLayer.opacity = isDimmed ? 0.5 : 1
        layer?.opacity = isDragged ? 0.4 : 1.0

        CATransaction.commit()
    }

    override func prepareForReuse() {
        clearNumber()
        setShirtNumber(nil)
        setDoubt(nil)
        faceID = nil
        onAccessibilityPress = nil
        setAccessibilityLabel(nil)
        setAccessibilityValue(nil)
        setAccessibilityIdentifier(nil)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = nil
        imageLayer.isHidden = true
        placeholderLayer.isHidden = false
        selectionBorder.borderWidth = 0
        checkmarkLayer.isHidden = true
        layer?.opacity = 1.0
        CATransaction.commit()
    }

    override func accessibilityPerformPress() -> Bool {
        if let number, let onNumberAccessibilityPress {
            onNumberAccessibilityPress(number)
            return true
        }
        guard let faceID, let onAccessibilityPress else { return false }
        onAccessibilityPress(faceID)
        return true
    }
}

// MARK: - Jersey Number Quick-Assign Badge Button

/// Compact rounded pill button displaying `#<number>` in a face group card header.
/// Shows an accent highlight when clicking can quick-assign a matching roster player.
private final class NumberBadgeButton: NSButton {

    private var badgeText = ""
    private var isActionable = false
    private var isHovered = false
    private var hoverTrackingArea: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        isBordered = false
        bezelStyle = .inline
        alignment = .center
        setButtonType(.momentaryChange)
        (cell as? NSButtonCell)?.highlightsBy = []
        layer?.cornerRadius = 5
        layer?.borderWidth = 1
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError()
    }

    func configure(number: Int, actionable: Bool) {
        badgeText = "#\(number)"
        isActionable = actionable
        updateAppearance()
        invalidateIntrinsicContentSize()
    }

    func resetHoverState() {
        guard isHovered else { return }
        isHovered = false
        updateAppearance()
    }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        return NSSize(width: ceil(base.width) + 10, height: 20)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isHovered = true
        updateAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
        updateAppearance()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let textColor: NSColor
            let bgColor: NSColor
            let borderColor: NSColor

            if isActionable {
                textColor = .labelColor
                bgColor = NSColor.controlAccentColor.withAlphaComponent(isHovered ? 0.30 : 0.18)
                borderColor = NSColor.controlAccentColor.withAlphaComponent(isHovered ? 0.75 : 0.45)
            } else {
                textColor = isHovered ? .labelColor : .secondaryLabelColor
                bgColor = NSColor.secondaryLabelColor.withAlphaComponent(isHovered ? 0.22 : 0.12)
                borderColor = NSColor.secondaryLabelColor.withAlphaComponent(isHovered ? 0.38 : 0.20)
            }

            layer?.backgroundColor = bgColor.cgColor
            layer?.borderColor = borderColor.cgColor

            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            attributedTitle = NSAttributedString(
                string: badgeText,
                attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
                    .foregroundColor: textColor,
                    .paragraphStyle: paragraph,
                ]
            )
        }
    }
}

private struct NumberQuickAssignChoice {
    let number: Int
    let side: TeamSide?
}

// MARK: - Face Group Card View

final class FaceGroupCardView: NSView {

    override var isFlipped: Bool { true }

    // MARK: - State

    private(set) var groupID: UUID?
    private var viewModel: FaceRecognitionViewModel?
    private var selectionState: FaceSelectionState?
    private var settingsViewModel: SettingsViewModel?
    private var callbacks = FaceGroupCardCallbacks()

    private var currentGroup: FaceGroup?
    private var isExpanded = false
    private var maxVisibleFaces = 12

    // MARK: - Header views

    private let numberBadgeButton = NumberBadgeButton()
    private let nameLabel = NSTextField(labelWithString: "")
    private let nameEditor = FaceGroupNameTextField()
    private let countBadge = NSView()
    private let countLabel = NSTextField(labelWithString: "")
    private let menuButton = NSButton()
    private var nameLabelLeadingToCard: NSLayoutConstraint?
    private var nameLabelLeadingToNumber: NSLayoutConstraint?
    private var currentNumber: Int?

    private var isAddingToKnownPeople = false
    private var isEditingName = false
    var isCurrentlyEditingName: Bool { isEditingName }

    // MARK: - Face grid

    private var faceSubviews: [FaceThumbnailSubview] = []
    private let faceContainer = FlippedView()
    private let faceSize: CGFloat = 90
    private let faceSpacing: CGFloat = 6

    // MARK: - Key art button

    private let keyArtButton = NSButton()

    // MARK: - Expand button

    private let expandButton = NSButton()

    // MARK: - Card styling

    private let highlightBorder = CALayer()
    private let dashedBorder = CAShapeLayer()
    private var isHighlighted = false
    private(set) var isActiveGroup = false
    private var isActiveGroupDimmed = false
    /// The group a review queue's answer would put the face in (or merge or name).
    private var isReviewTarget = false
    private var reviewNote: String?
    /// What the answer does to this group ("→ Nora Mørk"), in the marking's yellow.
    private let reviewNoteBadge = NSView()
    private let reviewNoteLabel = NSTextField(labelWithString: "")
    /// Keeps the name and count clear of the note while it shows.
    private var countBeforeReviewNote: NSLayoutConstraint?

    // MARK: - Mouse state

    private var mouseDownPoint: NSPoint?
    private var mouseDownFaceID: UUID?
    private var mouseDownNumberTile: FaceThumbnailSubview?
    private var mouseDownClickCount: Int = 0
    private var mouseDownInHeader = false

    // MARK: - Init

    override init(frame: NSRect) {
        super.init(frame: frame)
        setupLayers()
        setupHeader()
        setupFaceContainer()
        setupKeyArtButton()
        setupExpandButton()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError()
    }

    // MARK: - Setup

    private func setupLayers() {
        wantsLayer = true
        layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        layer?.cornerRadius = 10
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.1
        layer?.shadowRadius = 2
        layer?.shadowOffset = CGSize(width: 0, height: -1)

        highlightBorder.borderColor = NSColor.secondaryLabelColor.withAlphaComponent(0.2).cgColor
        highlightBorder.borderWidth = 1
        highlightBorder.cornerRadius = 10
        highlightBorder.zPosition = 100
        layer?.addSublayer(highlightBorder)

        // Dashed border for the unmatched faces group (hidden by default)
        dashedBorder.fillColor = nil
        dashedBorder.strokeColor = NSColor.tertiaryLabelColor.cgColor
        dashedBorder.lineWidth = 1.5
        dashedBorder.lineDashPattern = [6, 4]
        dashedBorder.zPosition = 101
        dashedBorder.isHidden = true
        layer?.addSublayer(dashedBorder)
    }

    private func setupHeader() {
        numberBadgeButton.isHidden = true
        numberBadgeButton.target = self
        numberBadgeButton.action = #selector(handleNumberBadgeClick(_:))
        numberBadgeButton.translatesAutoresizingMaskIntoConstraints = false
        numberBadgeButton.setContentHuggingPriority(.required, for: .horizontal)
        numberBadgeButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        addSubview(numberBadgeButton)

        nameLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        nameLabel.textColor = .secondaryLabelColor
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.maximumNumberOfLines = 1
        nameLabel.translatesAutoresizingMaskIntoConstraints = false
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(nameLabel)

        nameEditor.font = .systemFont(ofSize: 13, weight: .semibold)
        nameEditor.placeholderString = String(localized: "Name")
        nameEditor.isHidden = true
        nameEditor.translatesAutoresizingMaskIntoConstraints = false
        nameEditor.onCommit = { [weak self] name in self?.commitName(name) }
        nameEditor.onCancel = { [weak self] in self?.endEditing() }
        addSubview(nameEditor)

        countBadge.wantsLayer = true
        countBadge.layer?.backgroundColor = NSColor.secondaryLabelColor.cgColor
        countBadge.layer?.cornerRadius = 8
        countBadge.translatesAutoresizingMaskIntoConstraints = false
        addSubview(countBadge)

        countLabel.font = .systemFont(ofSize: 11, weight: .medium)
        countLabel.textColor = .white
        countLabel.translatesAutoresizingMaskIntoConstraints = false
        countBadge.addSubview(countLabel)

        menuButton.image = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: String(localized: "Menu"))
        menuButton.imageScaling = .scaleProportionallyDown
        menuButton.bezelStyle = .accessoryBarAction
        menuButton.isBordered = false
        menuButton.target = self
        menuButton.action = #selector(showMenu(_:))
        menuButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(menuButton)

        let leadingToCard = nameLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12)
        let leadingToNumber = nameLabel.leadingAnchor.constraint(equalTo: numberBadgeButton.trailingAnchor, constant: 6)
        nameLabelLeadingToCard = leadingToCard
        nameLabelLeadingToNumber = leadingToNumber

        NSLayoutConstraint.activate([
            numberBadgeButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            numberBadgeButton.centerYAnchor.constraint(equalTo: nameLabel.centerYAnchor),
            numberBadgeButton.heightAnchor.constraint(equalToConstant: 20),

            leadingToCard,
            nameLabel.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            nameLabel.heightAnchor.constraint(equalToConstant: 20),

            nameEditor.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            nameEditor.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            nameEditor.widthAnchor.constraint(equalToConstant: 170),

            countBadge.leadingAnchor.constraint(equalTo: nameLabel.trailingAnchor, constant: 6),
            countBadge.centerYAnchor.constraint(equalTo: nameLabel.centerYAnchor),
            countBadge.heightAnchor.constraint(equalToConstant: 16),

            countLabel.leadingAnchor.constraint(equalTo: countBadge.leadingAnchor, constant: 6),
            countLabel.trailingAnchor.constraint(equalTo: countBadge.trailingAnchor, constant: -6),
            countLabel.centerYAnchor.constraint(equalTo: countBadge.centerYAnchor),

            menuButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            menuButton.centerYAnchor.constraint(equalTo: nameLabel.centerYAnchor),
            menuButton.widthAnchor.constraint(equalToConstant: 24),
            menuButton.heightAnchor.constraint(equalToConstant: 24),

            countBadge.trailingAnchor.constraint(lessThanOrEqualTo: menuButton.leadingAnchor, constant: -4),
        ])

        reviewNoteBadge.wantsLayer = true
        reviewNoteBadge.layer?.backgroundColor = NSColor.systemYellow.cgColor
        reviewNoteBadge.layer?.cornerRadius = 8
        reviewNoteBadge.isHidden = true
        reviewNoteBadge.translatesAutoresizingMaskIntoConstraints = false
        addSubview(reviewNoteBadge)
        reviewNoteLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        reviewNoteLabel.textColor = .black
        reviewNoteLabel.lineBreakMode = .byTruncatingTail
        reviewNoteLabel.setContentCompressionResistancePriority(.defaultLow - 1, for: .horizontal)
        reviewNoteLabel.translatesAutoresizingMaskIntoConstraints = false
        reviewNoteBadge.addSubview(reviewNoteLabel)
        NSLayoutConstraint.activate([
            reviewNoteBadge.trailingAnchor.constraint(equalTo: menuButton.leadingAnchor, constant: -4),
            reviewNoteBadge.centerYAnchor.constraint(equalTo: nameLabel.centerYAnchor),
            reviewNoteBadge.heightAnchor.constraint(equalToConstant: 16),
            reviewNoteBadge.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 60),
            reviewNoteLabel.leadingAnchor.constraint(equalTo: reviewNoteBadge.leadingAnchor, constant: 6),
            reviewNoteLabel.trailingAnchor.constraint(equalTo: reviewNoteBadge.trailingAnchor, constant: -6),
            reviewNoteLabel.centerYAnchor.constraint(equalTo: reviewNoteBadge.centerYAnchor),
        ])
        countBeforeReviewNote = countBadge.trailingAnchor.constraint(
            lessThanOrEqualTo: reviewNoteBadge.leadingAnchor, constant: -4)
    }

    private func setupFaceContainer() {
        // Manual frame layout — no Auto Layout constraints.
        // Frame is set in layout() based on card bounds.
        // FlippedView ensures faces render top-down (y=0 at top).
        faceContainer.wantsLayer = true
        faceContainer.layer?.masksToBounds = true
        addSubview(faceContainer)
    }

    private func setupKeyArtButton() {
        keyArtButton.title = String(localized: "Set as Key Art")
        keyArtButton.image = NSImage(systemSymbolName: "star.fill", accessibilityDescription: String(localized: "Set as key art"))
        keyArtButton.imagePosition = .imageLeading
        keyArtButton.bezelStyle = .rounded
        keyArtButton.font = .systemFont(ofSize: 11)
        keyArtButton.contentTintColor = .controlAccentColor
        keyArtButton.target = self
        keyArtButton.action = #selector(setAsKeyArt)
        keyArtButton.isHidden = true
        keyArtButton.toolTip = String(localized: "Use selected face as the group thumbnail")
        addSubview(keyArtButton)
    }

    private func setupExpandButton() {
        expandButton.title = ""
        expandButton.bezelStyle = .accessoryBarAction
        expandButton.isBordered = false
        expandButton.font = .systemFont(ofSize: 11)
        expandButton.contentTintColor = .secondaryLabelColor
        expandButton.target = self
        expandButton.action = #selector(toggleExpand)
        expandButton.isHidden = true
        // Manual frame layout — positioned below faceContainer in layout().
        addSubview(expandButton)
    }

    // MARK: - Layout

    override func layout() {
        super.layout()

        let cardWidth = bounds.width
        let padding: CGFloat = 12
        let headerHeight: CGFloat = 40

        // Position faceContainer: full width minus padding, below header
        let containerWidth = cardWidth - padding * 2
        let gridHeight = computeGridHeight(containerWidth: containerWidth)
        faceContainer.frame = CGRect(x: padding, y: headerHeight, width: containerWidth, height: gridHeight)

        // Position faces within the (flipped) container
        layoutFaceSubviews(containerWidth: containerWidth)

        // Position key art button and expand button below face container
        let buttonY = headerHeight + gridHeight + 4
        if !keyArtButton.isHidden && !expandButton.isHidden {
            // Both visible: key art left, expand right
            let halfWidth = (cardWidth - padding * 2 - 8) / 2
            keyArtButton.frame = CGRect(x: padding, y: buttonY, width: halfWidth, height: 24)
            expandButton.frame = CGRect(x: padding + halfWidth + 8, y: buttonY, width: halfWidth, height: 24)
        } else if !keyArtButton.isHidden {
            let btnWidth: CGFloat = 160
            let btnX = (cardWidth - btnWidth) / 2
            keyArtButton.frame = CGRect(x: btnX, y: buttonY, width: btnWidth, height: 24)
        } else if !expandButton.isHidden {
            let btnWidth: CGFloat = 200
            let btnX = (cardWidth - btnWidth) / 2
            expandButton.frame = CGRect(x: btnX, y: buttonY, width: btnWidth, height: 24)
        }

        // Update highlight border
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        highlightBorder.frame = bounds
        dashedBorder.frame = bounds
        dashedBorder.path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 10, yRadius: 10).cgPath
        CATransaction.commit()
    }

    private func computeGridHeight(containerWidth: CGFloat) -> CGFloat {
        guard containerWidth > 0 else { return 0 }
        let columns = max(1, Int((containerWidth + faceSpacing) / (faceSize + faceSpacing)))
        let visibleCount = faceSubviews.filter { !$0.isHidden }.count
        guard visibleCount > 0 else { return 0 }
        let rows = ceil(Double(visibleCount) / Double(columns))
        return CGFloat(rows) * (faceSize + faceSpacing) - faceSpacing
    }

    private func layoutFaceSubviews(containerWidth: CGFloat) {
        guard containerWidth > 0 else { return }
        let columns = max(1, Int((containerWidth + faceSpacing) / (faceSize + faceSpacing)))

        for (index, subview) in faceSubviews.enumerated() where !subview.isHidden {
            let col = index % columns
            let row = index / columns
            let x = CGFloat(col) * (faceSize + faceSpacing)
            let y = CGFloat(row) * (faceSize + faceSpacing)
            subview.frame = CGRect(x: x, y: y, width: faceSize, height: faceSize)
        }
    }

    // MARK: - Configure

    func configure(group: FaceGroup, viewModel: FaceRecognitionViewModel, selectionState: FaceSelectionState,
                   settingsViewModel: SettingsViewModel, isExpanded: Bool, callbacks: FaceGroupCardCallbacks) {
        let isSameGroup = (self.groupID == group.id)
        self.groupID = group.id
        self.currentGroup = group
        self.viewModel = viewModel
        self.selectionState = selectionState
        self.settingsViewModel = settingsViewModel
        self.isExpanded = isExpanded
        self.callbacks = callbacks

        // Header
        let isUnmatched = group.id == FaceRecognitionViewModel.unmatchedGroupID
        let name = isUnmatched
            ? String(localized: "Unmatched Faces")
            : (group.name ?? String(localized: "Unnamed", comment: "Face group without a name"))
        // Show the player's jersey number as a clickable quick-assign pill in sports mode
        // (display only — the number is never folded into group.name, so it can't leak into Person Shown).
        let number = isUnmatched ? nil : viewModel.groupNumber(group.id)
        currentNumber = number
        updateNumberBadge(number: number, group: group, viewModel: viewModel)
        nameLabel.stringValue = name
        nameLabel.textColor = isUnmatched ? .tertiaryLabelColor : (group.name != nil ? .labelColor : .secondaryLabelColor)
        nameLabel.font = .systemFont(ofSize: 13, weight: .semibold)

        // Dashed border for unmatched group, solid for normal groups
        dashedBorder.isHidden = !isUnmatched
        highlightBorder.isHidden = isUnmatched
        if isUnmatched {
            layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.5).cgColor
        } else {
            layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        }

        let allFaces = viewModel.faces(in: group)
        // Photos tagged by jersey number only, listed after the faces.
        let allNumbers = viewModel.confirmedNumbers(in: group)
        let totalCount = allFaces.count + allNumbers.count
        countLabel.stringValue = "\(totalCount)"
        countBadge.toolTip = allNumbers.isEmpty
            ? nil
            : (allFaces.count == 1
                ? String(localized: "1 face and \(allNumbers.count) by jersey number only")
                : String(localized: "\(allFaces.count) faces and \(allNumbers.count) by jersey number only"))

        // Faces
        let visibleFaces = isExpanded ? allFaces : Array(allFaces.prefix(maxVisibleFaces))
        let visibleNumbers = isExpanded
            ? allNumbers
            : Array(allNumbers.prefix(max(0, maxVisibleFaces - visibleFaces.count)))
        reconcileFaceSubviews(faces: visibleFaces, numbers: visibleNumbers, viewModel: viewModel)

        // Expand button (hidden for the always-expanded unmatched group)
        let hiddenCount = totalCount - visibleFaces.count - visibleNumbers.count
        if isUnmatched {
            expandButton.isHidden = true
        } else if hiddenCount > 0 {
            expandButton.title = String(localized: "Show \(hiddenCount) more ▾")
            expandButton.isHidden = false
        } else if isExpanded && totalCount > maxVisibleFaces {
            expandButton.title = String(localized: "Show less ▴")
            expandButton.isHidden = false
        } else {
            expandButton.isHidden = true
        }

        // Update selection visuals
        let ss: FaceSelectionState? = selectionState
        if let state = ss {
            updateFaceVisuals(state)
        }

        // Only cancel inline editing when this view is recycled for a different group.
        // Keep active typing intact when new faces stream into the same group during a live scan.
        if isEditingName && !isSameGroup {
            endEditing()
        }
    }

    private func reconcileFaceSubviews(faces: [DetectedFace], numbers: [NumberDetection], viewModel: FaceRecognitionViewModel) {
        let tileCount = faces.count + numbers.count
        // Reuse or create subviews
        while faceSubviews.count < tileCount {
            let sub = FaceThumbnailSubview(frame: NSRect(x: 0, y: 0, width: faceSize, height: faceSize))
            faceSubviews.append(sub)
            faceContainer.addSubview(sub)
        }

        for (i, face) in faces.enumerated() {
            let sub = faceSubviews[i]
            sub.isHidden = false
            let thumbnail = viewModel.thumbnailImage(for: face.id)
            sub.configure(faceID: face.id, ordinal: i + 1, image: thumbnail)
            sub.setDoubt(viewModel.matchDoubts[face.id])
            sub.setShirtNumber(viewModel.shirtNumberByFaceID[face.id])
            sub.onAccessibilityPress = { [weak self] faceID in
                self?.selectFace(faceID, modifiers: [])
            }
        }

        for (i, number) in numbers.enumerated() {
            let sub = faceSubviews[faces.count + i]
            sub.isHidden = false
            sub.configure(number: number)
            sub.onNumberAccessibilityPress = { [weak self] number in
                self?.callbacks.onOpenFullScreen?(number.imageURL, number.id)
            }
        }

        // Hide excess
        for i in tileCount..<faceSubviews.count {
            faceSubviews[i].prepareForReuse()
            faceSubviews[i].isHidden = true
        }

        needsLayout = true
    }

    func refreshMatchDoubts() {
        guard let viewModel else { return }
        for sub in faceSubviews {
            guard let faceID = sub.faceID else { continue }
            sub.setDoubt(viewModel.matchDoubts[faceID])
            sub.setShirtNumber(viewModel.shirtNumberByFaceID[faceID])
        }
    }

    // MARK: - Selection Visuals

    func updateFaceVisuals(_ state: FaceSelectionState) {
        let selectedIDs = state.selectedFaceIDs
        // Dimmed only while the review queue has the keyboard, so the two never look active at once.
        let isDimmed = state.keyboardArea == .queue
        updateActiveGroup(state, isDimmed: isDimmed)
        updateReviewTarget(state)
        for sub in faceSubviews {
            if let number = sub.number {
                sub.updateVisuals(isSelected: number.id == state.selectedNumberID, isFocused: false,
                                  isDragged: false, isDimmed: isDimmed)
                continue
            }
            guard let fid = sub.faceID else { continue }
            sub.updateVisuals(
                isSelected: selectedIDs.contains(fid),
                isFocused: fid == state.focusedFaceID,
                isDragged: state.draggedFaceIDs.contains(fid),
                isDimmed: isDimmed
            )
        }

        // Show "Set as Key Art" when exactly one face in this group is selected
        // and it's not already the representative (not applicable to unmatched group)
        let visibleFaceIDs = Set(faceSubviews.compactMap { $0.isHidden ? nil : $0.faceID })
        let selectedInGroup = selectedIDs.intersection(visibleFaceIDs)
        let isUnmatchedGroup = groupID == FaceRecognitionViewModel.unmatchedGroupID
        let shouldShow = !isUnmatchedGroup
            && selectedInGroup.count == 1
            && selectedIDs.count == 1
            && selectedInGroup.first != currentGroup?.representativeFaceID
        if keyArtButton.isHidden != !shouldShow {
            keyArtButton.isHidden = !shouldShow
            needsLayout = true
        }
    }

    // MARK: - Card border (drop target, active group)

    func setHighlighted(_ highlighted: Bool) {
        guard highlighted != isHighlighted else { return }
        isHighlighted = highlighted
        updateHighlightBorder()
    }

    /// Marks the group holding the selected face or number: the one a prioritized name goes to.
    private func updateActiveGroup(_ state: FaceSelectionState, isDimmed: Bool) {
        let isActive: Bool = if let faceID = state.previewTargetFaceID {
            viewModel?.face(byID: faceID)?.groupID == groupID && groupID != nil
        } else if let numberID = state.selectedNumberID, let group = currentGroup {
            viewModel?.confirmedNumbers(in: group).contains { $0.id == numberID } ?? false
        } else {
            false
        }
        guard isActive != isActiveGroup || isDimmed != isActiveGroupDimmed else { return }
        isActiveGroup = isActive
        isActiveGroupDimmed = isDimmed
        updateHighlightBorder()
    }

    /// Marks the group the review queue's question points to, in the yellow that outlines the
    /// face in the queue's photo. A face in a group of its own is shown in Unmatched, so that
    /// card is marked for it.
    private func updateReviewTarget(_ state: FaceSelectionState) {
        let isTarget: Bool = {
            guard let target = state.reviewTargetGroupID, let groupID else { return false }
            if groupID == target { return true }
            guard groupID == FaceRecognitionViewModel.unmatchedGroupID,
                  let faceID = viewModel?.group(byID: target)?.faceIDs.first else { return false }
            return currentGroup?.faceIDs.contains(faceID) ?? false
        }()
        let note = isTarget ? state.reviewTargetNote : nil
        if note != reviewNote {
            reviewNote = note
            reviewNoteLabel.stringValue = note ?? ""
            reviewNoteBadge.isHidden = note == nil
            countBeforeReviewNote?.isActive = note != nil
            reviewNoteBadge.toolTip = note.map { _ in String(localized: "What a Yes in the review queue does to this group") }
        }
        guard isTarget != isReviewTarget else { return }
        isReviewTarget = isTarget
        updateHighlightBorder()
    }

    private func updateHighlightBorder() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dashedBorder.strokeColor = (isReviewTarget ? NSColor.systemYellow : NSColor.tertiaryLabelColor).cgColor
        dashedBorder.lineWidth = isReviewTarget ? 3 : 1.5
        if isHighlighted {
            highlightBorder.borderColor = NSColor.controlAccentColor.cgColor
            highlightBorder.borderWidth = 2
        } else if isReviewTarget {
            highlightBorder.borderColor = NSColor.systemYellow.cgColor
            highlightBorder.borderWidth = 3
        } else if isActiveGroup {
            highlightBorder.borderColor = NSColor.controlAccentColor
                .withAlphaComponent(isActiveGroupDimmed ? 0.35 : 0.8).cgColor
            highlightBorder.borderWidth = 2
        } else {
            highlightBorder.borderColor = NSColor.secondaryLabelColor.withAlphaComponent(0.2).cgColor
            highlightBorder.borderWidth = 1
        }
        CATransaction.commit()
    }

    // MARK: - Height Computation

    static func computeHeight(faceCount: Int, cardWidth: CGFloat, isExpanded: Bool, maxVisibleFaces: Int) -> CGFloat {
        let faceSize: CGFloat = 90
        let faceSpacing: CGFloat = 6
        let padding: CGFloat = 12
        let headerHeight: CGFloat = 40
        let expandButtonHeight: CGFloat = 28
        let bottomPadding: CGFloat = 8

        let visibleCount = isExpanded ? faceCount : min(faceCount, maxVisibleFaces)
        let gridWidth = cardWidth - padding * 2
        let columns = max(1, Int((gridWidth + faceSpacing) / (faceSize + faceSpacing)))
        let rows = visibleCount > 0 ? ceil(Double(visibleCount) / Double(columns)) : 0
        let gridHeight = CGFloat(rows) * (faceSize + faceSpacing) - (rows > 0 ? faceSpacing : 0)

        // Reserve button row when expand needed or multiple faces (key art possible)
        let needsButtonRow = faceCount > maxVisibleFaces || faceCount > 1
        let buttonHeight: CGFloat = needsButtonRow ? expandButtonHeight : 0

        return headerHeight + gridHeight + buttonHeight + bottomPadding
    }

    // MARK: - Prepare for Reuse

    override func prepareForReuse() {
        groupID = nil
        currentGroup = nil
        currentNumber = nil
        viewModel = nil
        selectionState = nil
        isHighlighted = false
        isActiveGroup = false
        isActiveGroupDimmed = false
        isReviewTarget = false
        reviewNote = nil
        reviewNoteLabel.stringValue = ""
        reviewNoteBadge.isHidden = true
        countBeforeReviewNote?.isActive = false
        updateHighlightBorder()
        mouseDownPoint = nil
        mouseDownFaceID = nil
        mouseDownClickCount = 0

        numberBadgeButton.isHidden = true
        numberBadgeButton.resetHoverState()
        nameLabelLeadingToNumber?.isActive = false
        nameLabelLeadingToCard?.isActive = true

        for sub in faceSubviews {
            sub.prepareForReuse()
            sub.isHidden = true
        }

        keyArtButton.isHidden = true
        expandButton.isHidden = true
        endEditing(restoreCollectionFocus: false)
        endHoverPreview()

        updateHighlightBorder()
    }

    // MARK: - Hover preview

    /// Resting the pointer on a face shows it with its surroundings (hairline, shirt), for
    /// checking whether it belongs with the others without opening the photo.
    private var hoverTrackingArea: NSTrackingArea?
    private var hoverCandidate: FaceThumbnailSubview?
    private var hoverPreviewTask: Task<Void, Never>?
    private var hoverPopover: NSPopover?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        let containerPoint = faceContainer.convert(event.locationInWindow, from: nil)
        let hovered = faceSubviews.first { !$0.isHidden && $0.faceID != nil && $0.frame.contains(containerPoint) }
        guard hovered !== hoverCandidate else { return }
        // Once a preview is open, moving to the next face shows its preview straight away.
        let wasShowing = hoverPopover != nil
        endHoverPreview()
        guard let hovered, NSEvent.pressedMouseButtons == 0 else { return }
        hoverCandidate = hovered
        hoverPreviewTask = Task { @MainActor [weak self, weak hovered] in
            if !wasShowing { try? await Task.sleep(for: .milliseconds(450)) }
            guard !Task.isCancelled, let self, let hovered, self.hoverCandidate === hovered else { return }
            self.showHoverPreview(for: hovered)
        }
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        endHoverPreview()
    }

    override func scrollWheel(with event: NSEvent) {
        endHoverPreview()
        super.scrollWheel(with: event)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { endHoverPreview() }
        super.viewWillMove(toWindow: newWindow)
    }

    private func showHoverPreview(for thumbnail: FaceThumbnailSubview) {
        guard let faceID = thumbnail.faceID, let face = viewModel?.face(byID: faceID),
              window?.isKeyWindow == true, NSEvent.pressedMouseButtons == 0, !isEditingName else { return }
        let host = NSHostingController(rootView: FaceContextHoverPreview(imageURL: face.imageURL, faceRect: face.faceRect))
        host.sizingOptions = [.preferredContentSize]
        let popover = NSPopover()
        popover.behavior = .applicationDefined
        popover.animates = false
        popover.contentViewController = host
        popover.show(relativeTo: thumbnail.bounds, of: thumbnail, preferredEdge: .maxX)
        hoverPopover = popover
    }

    private func endHoverPreview() {
        hoverPreviewTask?.cancel()
        hoverPreviewTask = nil
        hoverCandidate = nil
        hoverPopover?.close()
        hoverPopover = nil
    }

    // MARK: - Mouse Handling

    override func mouseDown(with event: NSEvent) {
        endHoverPreview()
        let point = convert(event.locationInWindow, from: nil)
        mouseDownPoint = point
        mouseDownFaceID = nil
        mouseDownNumberTile = nil
        mouseDownClickCount = event.clickCount
        mouseDownInHeader = false

        // Check if click is on a face subview
        let containerPoint = faceContainer.convert(event.locationInWindow, from: nil)
        for sub in faceSubviews where !sub.isHidden {
            guard sub.frame.contains(containerPoint) else { continue }
            if let fid = sub.faceID {
                mouseDownFaceID = fid
                return
            }
            if sub.number != nil {
                mouseDownNumberTile = sub
                return
            }
        }

        // Check header area for double-click rename (flipped coordinates: y < 40 is top)
        if point.y < 40 {
            mouseDownInHeader = true
            if event.clickCount == 2 {
                startEditing()
            }
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard mouseDownPoint != nil else { return }
        let clickCount = mouseDownClickCount
        defer {
            mouseDownPoint = nil
            mouseDownFaceID = nil
            mouseDownNumberTile = nil
            mouseDownClickCount = 0
            mouseDownInHeader = false
        }

        if let number = mouseDownNumberTile?.number {
            selectNumber(number.id)
            if clickCount == 2 { callbacks.onOpenFullScreen?(number.imageURL, number.id) }
            return
        }

        // If we were dragging, the collection view handles it
        guard let faceID = mouseDownFaceID else { return }

        let modifiers = event.modifierFlags
        if clickCount == 2 && !modifiers.contains(.command) && !modifiers.contains(.shift) {
            selectFace(faceID, modifiers: [])
            openPreview(for: faceID)
            return
        }

        selectFace(faceID, modifiers: modifiers)
    }

    private func selectNumber(_ detectionID: UUID) {
        selectionState?.selectNumber(detectionID)
        if let collectionView = enclosingScrollView?.documentView as? FaceGroupCollectionView {
            window?.makeFirstResponder(collectionView)
            collectionView.refreshVisibleSelections()
        }
    }

    private func openPreview(for faceID: UUID) {
        guard let face = viewModel?.face(byID: faceID) else { return }
        callbacks.onOpenFullScreen?(face.imageURL, faceID)
    }

    private func selectFace(_ faceID: UUID, modifiers: NSEvent.ModifierFlags) {
        guard let selectionState else { return }
        if modifiers.contains(.shift) {
            // Build allFaces for this group from visible subviews
            let visibleFaceIDs = faceSubviews.compactMap { $0.isHidden ? nil : $0.faceID }
            selectionState.extendSelection(to: faceID, allFaces: visibleFaceIDs)
        } else {
            selectionState.toggleSelection(faceID, commandKey: modifiers.contains(.command))
        }

        // Select group for thumbnail replacement
        if let groupID {
            viewModel?.selectGroupForThumbnailReplacement(groupID, faceID: faceID)
        }

        // Notify collection view to refresh
        if let collectionView = enclosingScrollView?.documentView as? FaceGroupCollectionView {
            window?.makeFirstResponder(collectionView)
            collectionView.refreshVisibleSelections()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = mouseDownPoint else { return }
        let current = convert(event.locationInWindow, from: nil)
        let dx = abs(current.x - start.x)
        let dy = abs(current.y - start.y)
        guard dx >= 3 || dy >= 3 else { return }

        guard let selectionState, let viewModel, let collectionView = enclosingScrollView?.documentView as? FaceGroupCollectionView else { return }

        if let faceID = mouseDownFaceID {
            // Face drag
            let ids: Set<UUID> = selectionState.selectedFaceIDs.contains(faceID) ? selectionState.selectedFaceIDs : [faceID]
            selectionState.draggedFaceIDs = ids
            collectionView.beginFaceDrag(faceIDs: ids, event: event, sourceView: self, viewModel: viewModel)
        } else if let tile = mouseDownNumberTile, let number = tile.number {
            collectionView.beginNumberDrag(detectionID: number.id, image: tile.numberDragImage, event: event)
        } else if mouseDownInHeader, let groupID {
            // Group drag
            selectionState.draggedGroupID = groupID
            collectionView.beginGroupDrag(groupID: groupID, event: event, sourceView: self)
        }

        mouseDownPoint = nil // Prevent further drag starts
    }

    override func rightMouseDown(with event: NSEvent) {
        let containerPoint = faceContainer.convert(event.locationInWindow, from: nil)
        if let number = faceSubviews.first(where: { !$0.isHidden && $0.number != nil && $0.frame.contains(containerPoint) })?.number {
            selectNumber(number.id)
            showNumberMenu(for: number, event: event)
            return
        }
        var clickedFaceID: UUID?
        for sub in faceSubviews where !sub.isHidden {
            if sub.frame.contains(containerPoint), let fid = sub.faceID {
                clickedFaceID = fid
                break
            }
        }
        guard let faceID = clickedFaceID, let viewModel, let groupID else {
            super.rightMouseDown(with: event)
            return
        }

        let menu = NSMenu()

        // Preview Photo (full screen with this face highlighted)
        if viewModel.face(byID: faceID) != nil {
            let previewItem = NSMenuItem(title: String(localized: "Preview Photo"), action: #selector(faceMenuPreviewPhoto(_:)), keyEquivalent: "")
            previewItem.representedObject = faceID
            previewItem.target = self
            menu.addItem(previewItem)
        }

        // Uncertain match: let the user vouch for it, which clears the marker
        let doubtful = menuTargetFaceIDs(clicked: faceID).filter { viewModel.matchDoubts[$0] != nil }
        if !doubtful.isEmpty {
            let title = doubtful.count > 1
                ? String(localized: "These \(doubtful.count) Matches Are Right")
                : String(localized: "This Match Is Right")
            let confirmItem = NSMenuItem(title: title, action: #selector(faceMenuConfirmMatch(_:)), keyEquivalent: "")
            confirmItem.representedObject = doubtful
            confirmItem.target = self
            menu.addItem(confirmItem)
        }

        // Not this person: the faces leave a named group (and Known People remembers them as not
        // that person), or uncertain faces leave an unnamed one.
        let isUnmatchedGroup = groupID == FaceRecognitionViewModel.unmatchedGroupID
        if !isUnmatchedGroup, let group = currentGroup {
            let name = group.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let targets: Set<UUID> = name.isEmpty ? doubtful : menuTargetFaceIDs(clicked: faceID)
            if !targets.isEmpty {
                let title: String
                if name.isEmpty {
                    title = targets.count > 1
                        ? String(localized: "These \(targets.count) Are Someone Else")
                        : String(localized: "Not This Person")
                } else {
                    title = targets.count > 1
                        ? String(localized: "These \(targets.count) Are Not \(name)")
                        : String(localized: "Not \(name)")
                }
                let rejectItem = NSMenuItem(title: title, action: #selector(faceMenuNotThisPerson(_:)), keyEquivalent: "")
                rejectItem.representedObject = targets
                rejectItem.target = self
                menu.addItem(rejectItem)
            }
        }

        // Set as Key Art (only for real groups, not unmatched)
        let isUnmatched = groupID == FaceRecognitionViewModel.unmatchedGroupID
        if !isUnmatched, currentGroup?.representativeFaceID != faceID {
            let keyArtItem = NSMenuItem(title: String(localized: "Set as Key Art"), action: #selector(faceMenuSetKeyArt(_:)), keyEquivalent: "")
            keyArtItem.representedObject = faceID
            keyArtItem.target = self
            menu.addItem(keyArtItem)
        }

        // Move to New Group
        let targetCount = menuTargetFaceIDs(clicked: faceID).count
        if let group = currentGroup, group.faceIDs.count > 1 || isUnmatched {
            let title = targetCount > 1
                ? String(localized: "Move \(targetCount) to New Group")
                : String(localized: "Move to New Group")
            let moveItem = NSMenuItem(title: title, action: #selector(faceMenuMoveToNewGroup(_:)), keyEquivalent: "")
            moveItem.representedObject = faceID
            moveItem.target = self
            menu.addItem(moveItem)

            // In Unmatched Faces this is how a face gets its name (Return does the same).
            let nameTitle: String
            if isUnmatched {
                nameTitle = targetCount > 1
                    ? String(localized: "Name These \(targetCount) as One Person…")
                    : String(localized: "Name…")
            } else {
                nameTitle = targetCount > 1
                    ? String(localized: "Move \(targetCount) to New Group and Name…")
                    : String(localized: "Move to New Group and Name…")
            }
            let moveAndNameItem = NSMenuItem(title: nameTitle, action: #selector(faceMenuMoveToNewGroupAndName(_:)), keyEquivalent: "")
            moveAndNameItem.representedObject = faceID
            moveAndNameItem.target = self
            if isUnmatched {
                moveAndNameItem.keyEquivalent = "\r"
                moveAndNameItem.keyEquivalentModifierMask = []
            }
            menu.addItem(moveAndNameItem)
        }

        // Add each selected face to its own separate new group
        if targetCount > 1 {
            let separateItem = NSMenuItem(title: String(localized: "Add \(targetCount) to Separate Groups"), action: #selector(faceMenuSeparateGroups(_:)), keyEquivalent: "")
            separateItem.representedObject = faceID
            separateItem.target = self
            menu.addItem(separateItem)
        }

        // Ungroup (move to Unmatched Faces)
        if !isUnmatched {
            let ungroupItem = NSMenuItem(title: String(localized: "Ungroup"), action: #selector(faceMenuUngroup(_:)), keyEquivalent: "")
            ungroupItem.representedObject = faceID
            ungroupItem.target = self
            menu.addItem(ungroupItem)
        }

        menu.addItem(NSMenuItem.separator())

        // Delete Face Data
        let deleteItem = NSMenuItem(title: String(localized: "Delete Face Data"), action: #selector(faceMenuDeleteFace(_:)), keyEquivalent: "")
        deleteItem.representedObject = faceID
        deleteItem.target = self
        menu.addItem(deleteItem)

        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    private func showNumberMenu(for number: NumberDetection, event: NSEvent) {
        let menu = NSMenu()
        let previewItem = NSMenuItem(title: String(localized: "Preview Photo"), action: #selector(numberMenuPreviewPhoto(_:)), keyEquivalent: "")
        previewItem.representedObject = number
        previewItem.target = self
        menu.addItem(previewItem)
        menu.addItem(.separator())

        let correctItem = NSMenuItem(title: String(localized: "Correct Number…"), action: #selector(numberMenuCorrect(_:)), keyEquivalent: "")
        correctItem.representedObject = number
        correctItem.target = self
        menu.addItem(correctItem)

        let others = (viewModel?.namedGroups ?? []).filter { $0.id != groupID }
        if !others.isEmpty {
            let moveItem = NSMenuItem(title: String(localized: "Move to"), action: nil, keyEquivalent: "")
            let moveMenu = NSMenu()
            for other in others {
                let item = NSMenuItem(title: other.name ?? "", action: #selector(numberMenuMove(_:)), keyEquivalent: "")
                item.representedObject = [number.id, other.id]
                item.target = self
                moveMenu.addItem(item)
            }
            moveItem.submenu = moveMenu
            menu.addItem(moveItem)
        }

        let removeItem = NSMenuItem(
            title: String(localized: "Remove #\(number.number) from \(currentGroup?.name ?? String(localized: "Group", comment: "Fallback name of a face group"))"),
            action: #selector(numberMenuRemove(_:)),
            keyEquivalent: ""
        )
        removeItem.representedObject = number.id
        removeItem.target = self
        menu.addItem(removeItem)
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    @objc private func numberMenuPreviewPhoto(_ sender: NSMenuItem) {
        guard let number = sender.representedObject as? NumberDetection else { return }
        callbacks.onOpenFullScreen?(number.imageURL, number.id)
    }

    @objc private func numberMenuCorrect(_ sender: NSMenuItem) {
        guard let number = sender.representedObject as? NumberDetection, let viewModel else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Correct Number")
        alert.informativeText = String(localized: "Enter the number on the shirt in \(number.imageURL.lastPathComponent) (0–99). It goes back to the review queue with the matching player.")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        field.stringValue = "\(number.number)"
        alert.accessoryView = field
        alert.addButton(withTitle: String(localized: "Correct"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn,
              let corrected = Int(field.stringValue.trimmingCharacters(in: .whitespaces)),
              (0...99).contains(corrected) else { return }
        viewModel.correctNumber(number.id, to: corrected)
    }

    @objc private func numberMenuMove(_ sender: NSMenuItem) {
        guard let ids = sender.representedObject as? [UUID], ids.count == 2 else { return }
        viewModel?.bindNumberDetection(ids[0], toGroup: ids[1])
    }

    @objc private func numberMenuRemove(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        viewModel?.rejectNumberClaim(id)
    }

    @objc private func faceMenuPreviewPhoto(_ sender: NSMenuItem) {
        guard let faceID = sender.representedObject as? UUID else { return }
        selectFace(faceID, modifiers: [])
        openPreview(for: faceID)
    }

    @objc private func faceMenuConfirmMatch(_ sender: NSMenuItem) {
        guard let faceIDs = sender.representedObject as? Set<UUID> else { return }
        viewModel?.confirmMatches(faceIDs)
    }

    @objc private func faceMenuNotThisPerson(_ sender: NSMenuItem) {
        guard let faceIDs = sender.representedObject as? Set<UUID>, let groupID else { return }
        viewModel?.rejectFaces(faceIDs, fromGroup: groupID)
        selectionState?.selectedFaceIDs.subtract(faceIDs)
    }

    @objc private func faceMenuSetKeyArt(_ sender: NSMenuItem) {
        guard let faceID = sender.representedObject as? UUID, let groupID else { return }
        viewModel?.setRepresentativeFace(faceID, forGroup: groupID)
    }

    @objc private func faceMenuMoveToNewGroup(_ sender: NSMenuItem) {
        guard let faceID = sender.representedObject as? UUID else { return }
        viewModel?.createNewGroup(withFaces: menuTargetFaceIDs(clicked: faceID))
    }

    @objc private func faceMenuMoveToNewGroupAndName(_ sender: NSMenuItem) {
        guard let faceID = sender.representedObject as? UUID else { return }
        let faceIDs = menuTargetFaceIDs(clicked: faceID)
        guard let newGroupID = viewModel?.createNewGroup(withFaces: faceIDs) else { return }
        selectionState?.selectedFaceIDs.subtract(faceIDs)
        // The grid opens the new card's name field once the card exists.
        selectionState?.pendingNameEditGroupID = newGroupID
    }

    @objc private func faceMenuSeparateGroups(_ sender: NSMenuItem) {
        guard let faceID = sender.representedObject as? UUID else { return }
        viewModel?.createSeparateGroups(forFaces: menuTargetFaceIDs(clicked: faceID))
    }

    /// Faces a context-menu action should apply to: the whole selection when the
    /// right-clicked face is part of it, otherwise just the clicked face.
    private func menuTargetFaceIDs(clicked faceID: UUID) -> Set<UUID> {
        if let selected = selectionState?.selectedFaceIDs, selected.contains(faceID) {
            return selected
        }
        return [faceID]
    }

    @objc private func faceMenuUngroup(_ sender: NSMenuItem) {
        guard let faceID = sender.representedObject as? UUID else { return }
        viewModel?.moveToUnmatched(menuTargetFaceIDs(clicked: faceID))
    }

    @objc private func faceMenuDeleteFace(_ sender: NSMenuItem) {
        guard let faceID = sender.representedObject as? UUID else { return }
        let ids = menuTargetFaceIDs(clicked: faceID)
        viewModel?.deleteFaces(ids)
        selectionState?.selectedFaceIDs.subtract(ids)
    }

    // MARK: - Editing

    func beginNameEditing() {
        startEditing()
    }

    private func startEditing() {
        guard !isEditingName, let group = currentGroup else { return }
        isEditingName = true
        nameEditor.stringValue = group.name ?? ""
        numberBadgeButton.isHidden = true
        nameLabel.isHidden = true
        countBadge.isHidden = true
        nameEditor.isHidden = false
        window?.makeFirstResponder(nameEditor)
        let editingGroupID = group.id
        nameEditor.observeSuggestionsWithCodes(
            prioritized: { [weak self] in
                (self?.viewModel?.prioritizedPeopleSlots ?? []).map {
                    ($0.person.name, $0.slotBadge, $0.shortcutCodes)
                }
            },
            dimmed: { [weak self] in
                self?.viewModel?.assignedGroupNamesNormalized(excluding: editingGroupID) ?? []
            },
            other: { [weak self] in
                (self?.settingsViewModel?.loadPersonShownList() ?? [])
                    + StructuredKeywordService.personShown.allSearchableNames()
                    + KnownPeopleService.shared.getAllPeople().map(\.name)
            }
        )
    }

    private func endEditing(restoreCollectionFocus: Bool = true) {
        guard isEditingName else { return }
        let hadFocus = window?.firstResponder === nameEditor || window?.firstResponder === nameEditor.currentEditor()
        isEditingName = false
        nameEditor.stopObservingCandidates()
        nameEditor.dismissSuggestions()
        numberBadgeButton.isHidden = (currentNumber == nil)
        nameLabel.isHidden = false
        countBadge.isHidden = false
        nameEditor.isHidden = true
        if restoreCollectionFocus && hadFocus,
           let collectionView = enclosingScrollView?.documentView as? FaceGroupCollectionView {
            window?.makeFirstResponder(collectionView)
        }
    }

    private func commitName(_ name: String) {
        guard isEditingName else { return }
        let trimmed = name.replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\r", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // End the edit before changing the model, which can reload/reuse this card.
        endEditing()
        if let groupID, !trimmed.isEmpty {
            viewModel?.nameGroup(groupID, name: trimmed)
        }
    }

    // MARK: - Jersey Number Quick-Assign

    private func updateNumberBadge(number: Int?, group: FaceGroup, viewModel: FaceRecognitionViewModel) {
        guard let number else {
            numberBadgeButton.isHidden = true
            numberBadgeButton.resetHoverState()
            nameLabelLeadingToNumber?.isActive = false
            nameLabelLeadingToCard?.isActive = true
            return
        }

        let matches = viewModel.rosterMatches(forNumber: number)
        let isUnnamed = group.name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true
        let isActionable = isUnnamed && !matches.isEmpty
        numberBadgeButton.configure(number: number, actionable: isActionable)
        numberBadgeButton.isHidden = isEditingName
        nameLabelLeadingToCard?.isActive = false
        nameLabelLeadingToNumber?.isActive = true

        let isTeamMode = viewModel.matchRoster?.effectiveMode == .team
        if isUnnamed {
            if matches.count == 1 {
                let match = matches[0]
                let teamSuffix = isTeamMode ? " (\(match.teamName))" : ""
                numberBadgeButton.toolTip = String(localized: "Click to assign #\(number) \(match.playerName)\(teamSuffix) (Option-click for options)")
                numberBadgeButton.setAccessibilityLabel(String(localized: "Quick assign #\(number) \(match.playerName)"))
            } else if matches.count > 1 {
                numberBadgeButton.toolTip = String(localized: "Click to choose player for #\(number)")
                numberBadgeButton.setAccessibilityLabel(String(localized: "Choose player for #\(number)"))
            } else if viewModel.matchRoster?.isReady == true {
                numberBadgeButton.toolTip = String(localized: "#\(number) is not on the current team sheet — click for options")
                numberBadgeButton.setAccessibilityLabel(String(localized: "Jersey number #\(number) options"))
            } else {
                numberBadgeButton.toolTip = String(localized: "No team sheet configured — click for options")
                numberBadgeButton.setAccessibilityLabel(String(localized: "Jersey number #\(number) options"))
            }
        } else {
            if matches.isEmpty {
                numberBadgeButton.toolTip = String(localized: "Click to change or clear jersey number #\(number)")
            } else {
                numberBadgeButton.toolTip = String(localized: "Click to assign a player with #\(number) or change number")
            }
            numberBadgeButton.setAccessibilityLabel(String(localized: "Jersey number #\(number) options"))
        }
    }

    @objc private func handleNumberBadgeClick(_ sender: NSButton) {
        guard let groupID, let group = currentGroup, let viewModel, let number = currentNumber else { return }
        let matches = viewModel.rosterMatches(forNumber: number)
        let isUnnamed = group.name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true
        let optionPressed = NSApp.currentEvent?.modifierFlags.contains(.option) == true

        // Unnamed group with a single unambiguous roster match: 1-click quick assign.
        if isUnnamed, matches.count == 1, !optionPressed {
            viewModel.nameGroup(groupID, fromNumber: number, side: matches[0].side)
            return
        }

        let menu = buildNumberQuickAssignMenu(number: number, matches: matches, group: group, viewModel: viewModel)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 2), in: sender)
    }

    private func buildNumberQuickAssignMenu(
        number: Int,
        matches: [FaceRecognitionViewModel.RosterNumberMatch],
        group: FaceGroup,
        viewModel: FaceRecognitionViewModel
    ) -> NSMenu {
        let menu = NSMenu()
        let isTeamMode = viewModel.matchRoster?.effectiveMode == .team
        let currentName = group.name?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if !matches.isEmpty {
            for match in matches {
                let teamSuffix = isTeamMode ? " (\(match.teamName))" : ""
                let item = NSMenuItem(
                    title: String(localized: "Assign #\(number) \(match.playerName)\(teamSuffix)"),
                    action: #selector(menuQuickAssignNumberMatch(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = NumberQuickAssignChoice(number: number, side: match.side)
                if let currentName, currentName == match.playerName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                    item.state = .on
                }
                menu.addItem(item)
            }
        } else {
            let message = viewModel.matchRoster?.isReady == true
                ? String(localized: "#\(number) is not on the current team sheet")
                : String(localized: "No team sheet configured for this folder")
            let infoItem = NSMenuItem(title: message, action: nil, keyEquivalent: "")
            infoItem.isEnabled = false
            menu.addItem(infoItem)
        }

        menu.addItem(NSMenuItem.separator())

        if viewModel.matchRoster?.isReady == true {
            let fromSheetItem = NSMenuItem(title: String(localized: "Name from Team Sheet…"), action: #selector(menuNameFromTeamSheet), keyEquivalent: "")
            fromSheetItem.target = self
            menu.addItem(fromSheetItem)
        }

        let changeNumberItem = NSMenuItem(title: String(localized: "Change Number…"), action: #selector(menuAssignNumber), keyEquivalent: "")
        changeNumberItem.target = self
        menu.addItem(changeNumberItem)

        if group.manualNumber != nil {
            let clearItem = NSMenuItem(title: String(localized: "Clear Manual Number"), action: #selector(menuClearManualNumber), keyEquivalent: "")
            clearItem.target = self
            menu.addItem(clearItem)
        }

        return menu
    }

    @objc private func menuQuickAssignNumberMatch(_ sender: NSMenuItem) {
        guard let groupID,
              let choice = sender.representedObject as? NumberQuickAssignChoice else { return }
        viewModel?.nameGroup(groupID, fromNumber: choice.number, side: choice.side)
    }

    @objc private func menuClearManualNumber() {
        guard let groupID else { return }
        viewModel?.setManualNumber(nil, forGroup: groupID)
    }

    // MARK: - Key Art

    @objc private func setAsKeyArt() {
        guard let groupID,
              let selectionState,
              selectionState.selectedFaceIDs.count == 1,
              let faceID = selectionState.selectedFaceIDs.first else { return }
        viewModel?.setRepresentativeFace(faceID, forGroup: groupID)
    }

    // MARK: - Expand

    @objc private func toggleExpand() {
        guard let groupID else { return }
        callbacks.onToggleExpand?(groupID)
    }

    // MARK: - Context Menu

    @objc private func showMenu(_ sender: NSButton) {
        let menu = buildContextMenu()
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height), in: sender)
    }

    func buildContextMenu() -> NSMenu {
        let menu = NSMenu()
        guard let group = currentGroup else { return menu }

        // The synthetic "Unmatched Faces" pool isn't a real group — rename/merge/delete
        // don't apply. Offer the bulk split instead.
        if group.id == FaceRecognitionViewModel.unmatchedGroupID {
            let splitAllItem = NSMenuItem(title: String(localized: "Add All Faces to Separate Groups"), action: #selector(menuSplitAllUnmatched), keyEquivalent: "")
            splitAllItem.target = self
            if (viewModel?.faces(in: group).count ?? 0) == 0 {
                splitAllItem.isEnabled = false
            }
            menu.addItem(splitAllItem)
            return menu
        }

        let renameItem = NSMenuItem(title: String(localized: "Rename"), action: #selector(menuRename), keyEquivalent: "")
        renameItem.target = self
        menu.addItem(renameItem)

        if group.name != nil {
            let resetItem = NSMenuItem(title: String(localized: "Reset to Unnamed"), action: #selector(menuResetName), keyEquivalent: "")
            resetItem.target = self
            resetItem.toolTip = String(localized: "Clear this group's name and identity link. Previously applied photo metadata is unchanged.")
            menu.addItem(resetItem)
        }

        // Sports lens: name the group from the roster by jersey number + team — for when the
        // photographer can read the number but doesn't remember who wears it (or OCR missed it).
        if viewModel?.activeLens == .sports, viewModel?.matchRoster?.isReady == true {
            let fromSheetItem = NSMenuItem(title: String(localized: "Name from Team Sheet…"), action: #selector(menuNameFromTeamSheet), keyEquivalent: "")
            fromSheetItem.target = self
            menu.addItem(fromSheetItem)
        }

        // Coaches and staff wear no number, so they're picked by name from the match's teams.
        if let staff = viewModel?.matchRoster?.taggedStaff(), !staff.isEmpty {
            let staffItem = NSMenuItem(title: String(localized: "Name as Coach / Staff"), action: nil, keyEquivalent: "")
            let staffMenu = NSMenu()
            for entry in staff {
                let detail = entry.teamName.isEmpty
                    ? entry.member.displayRole
                    : "\(entry.member.displayRole), \(entry.teamName)"
                let item = NSMenuItem(
                    title: "\(entry.member.trimmedName) (\(detail))",
                    action: #selector(menuNameAsStaff(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = entry.member.trimmedName
                item.state = group.name == entry.member.trimmedName ? .on : .off
                staffMenu.addItem(item)
            }
            staffItem.submenu = staffMenu
            menu.addItem(staffItem)
        }

        // Sports lens: hand-assign the jersey number when OCR missed it and there's no
        // roster to resolve it from. Display-only; never written to Person Shown.
        if viewModel?.activeLens == .sports {
            let assignNumberItem = NSMenuItem(title: String(localized: "Assign Number…"), action: #selector(menuAssignNumber), keyEquivalent: "")
            assignNumberItem.target = self
            menu.addItem(assignNumberItem)

            let excluded = group.isExcludedFromPersonShown
            let excludeItem = NSMenuItem(
                title: excluded ? String(localized: "Include in Person Shown") : String(localized: "Exclude Referee / Non-player"),
                action: #selector(menuTogglePersonShownExclusion),
                keyEquivalent: ""
            )
            excludeItem.target = self
            menu.addItem(excludeItem)

            if group.name != nil, viewModel?.rosterLinkTarget(forGroup: group.id) != nil {
                let rememberItem = NSMenuItem(
                    title: String(localized: "Remember Player for Future Matches"),
                    action: #selector(menuRememberPlayer),
                    keyEquivalent: ""
                )
                rememberItem.target = self
                menu.addItem(rememberItem)
            }
        }

        let scanningDisplayedFolder = viewModel?.isScanning(folderURL: viewModel?.displayedFolderURL) ?? false

        if group.name != nil {
            let applyItem = NSMenuItem(title: String(localized: "Apply Name to Metadata"), action: #selector(menuApplyName), keyEquivalent: "")
            applyItem.target = self
            applyItem.isEnabled = !scanningDisplayedFolder
            menu.addItem(applyItem)

            let addKnownItem = NSMenuItem(title: String(localized: "Add to Known People"), action: #selector(menuAddToKnownPeople), keyEquivalent: "")
            addKnownItem.target = self
            menu.addItem(addKnownItem)
        }

        menu.addItem(NSMenuItem.separator())

        let ungroupItem = NSMenuItem(title: String(localized: "Ungroup All"), action: #selector(menuUngroup), keyEquivalent: "")
        ungroupItem.target = self
        if viewModel?.faces(in: group).count ?? 0 <= 1 {
            ungroupItem.isEnabled = false
        }
        menu.addItem(ungroupItem)

        let deleteFacesItem = NSMenuItem(title: String(localized: "Delete Group Faces"), action: #selector(menuDeleteFaces), keyEquivalent: "")
        deleteFacesItem.target = self
        menu.addItem(deleteFacesItem)

        let deleteGroupItem = NSMenuItem(title: String(localized: "Delete Group & Photos"), action: #selector(menuDeleteGroup), keyEquivalent: "")
        deleteGroupItem.target = self
        deleteGroupItem.isEnabled = !scanningDisplayedFolder
        menu.addItem(deleteGroupItem)

        return menu
    }

    @objc private func menuRename() {
        startEditing()
    }

    @objc private func menuResetName() {
        guard let groupID else { return }
        endEditing()
        viewModel?.resetGroupName(groupID)
    }

    @objc private func menuNameAsStaff(_ sender: NSMenuItem) {
        guard let groupID, let name = sender.representedObject as? String else { return }
        viewModel?.nameGroup(groupID, name: name)
    }

    @objc private func menuNameFromTeamSheet() {
        guard let groupID else { return }
        callbacks.onNameFromTeamSheet?(groupID)
    }

    @objc private func menuAssignNumber() {
        guard let groupID, let viewModel else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Assign Jersey Number")
        alert.informativeText = String(localized: "Enter a number (0–99), or leave blank to clear. This labels the group only — it isn't written to Person Shown.")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        field.placeholderString = String(localized: "Number")
        // Pre-fill with the current manual number, falling back to the resolved one so an
        // OCR'd/roster number can be corrected in place.
        if let current = currentGroup?.manualNumber ?? viewModel.groupNumber(groupID) {
            field.stringValue = "\(current)"
        }
        alert.accessoryView = field
        alert.addButton(withTitle: String(localized: "Assign"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.window.initialFirstResponder = field

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let trimmed = field.stringValue.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            viewModel.setManualNumber(nil, forGroup: groupID)
        } else if let number = Int(trimmed), (0...99).contains(number) {
            viewModel.setManualNumber(number, forGroup: groupID)
        }
    }

    @objc private func menuTogglePersonShownExclusion() {
        guard let group = currentGroup, let viewModel else { return }
        viewModel.setExcludedFromPersonShown(!group.isExcludedFromPersonShown, forGroup: group.id)
    }

    @objc private func menuRememberPlayer() {
        guard let groupID,
              let viewModel,
              let target = viewModel.rosterLinkTarget(forGroup: groupID) else { return }
        Task {
            _ = await viewModel.linkPlayerToKnownPeople(
                groupID: groupID,
                playerNumber: target.number,
                teamID: target.teamID
            )
        }
    }

    @objc private func menuSplitAllUnmatched() {
        viewModel?.splitAllUnmatchedIntoGroups()
    }

    @objc private func menuApplyName() {
        guard let groupID else { return }
        viewModel?.applyNameToMetadata(groupID: groupID)
    }

    @objc private func menuAddToKnownPeople() {
        guard !isAddingToKnownPeople, let group = currentGroup, let name = group.name, !name.isEmpty, let viewModel else { return }
        isAddingToKnownPeople = true
        Task {
            defer { isAddingToKnownPeople = false }
            do {
                _ = try await viewModel.addGroupToKnownPeople(groupID: group.id, name: name)
            } catch is CancellationError {
                // Navigation or changed source data invalidated this request.
            } catch {
                Logger(subsystem: "com.aagedal.photo-agent", category: "FaceGroupCard")
                    .error("Failed to add to Known People: \(error.localizedDescription)")
            }
        }
    }

    @objc private func menuUngroup() {
        guard let groupID else { return }
        viewModel?.ungroupMultiple([groupID])
    }

    @objc private func menuDeleteFaces() {
        guard let group = currentGroup else { return }
        viewModel?.deleteFaces(Set(group.faceIDs))
    }

    @objc private func menuDeleteGroup() {
        guard let group = currentGroup else { return }
        callbacks.onDeleteGroup?(group)
    }
}
