import AppKit

/// Custom NSCollectionView for face group cards — handles keyboard, drag source, and drop destination.
final class FaceGroupCollectionView: NSCollectionView {

    weak var controller: FaceGroupCollectionController?

    private var draggedFaceIDs: Set<UUID> = []
    private var draggedGroupID: UUID?

    // "New Group" overlay shown when dragging faces over empty space
    private lazy var newGroupOverlay: NSView = {
        let overlay = NSView()
        overlay.wantsLayer = true
        overlay.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.08).cgColor
        overlay.layer?.cornerRadius = 10
        overlay.layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.4).cgColor
        overlay.layer?.borderWidth = 2

        let label = NSTextField(labelWithString: String(localized: "+ New Group"))
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .controlAccentColor
        label.translatesAutoresizingMaskIntoConstraints = false
        overlay.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: overlay.centerYAnchor),
        ])

        overlay.isHidden = true
        return overlay
    }()

    // MARK: - First Responder

    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { controller?.selectionState.keyboardAreaDidChange(.faces, isActive: true) }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted { controller?.selectionState.keyboardAreaDidChange(.faces, isActive: false) }
        return accepted
    }

    // MARK: - Immediate Selection Refresh

    func refreshVisibleSelections() {
        guard let controller else { return }
        for item in visibleItems() {
            if let cardItem = item as? FaceGroupCardItem {
                cardItem.cardView.updateFaceVisuals(controller.selectionState)
            }
        }
    }

    // MARK: - Keyboard Handling

    override func keyDown(with event: NSEvent) {
        // Skip if text field is focused
        if let responder = window?.firstResponder, responder is NSText || responder is NSTextView {
            super.keyDown(with: event)
            return
        }

        guard let controller else {
            super.keyDown(with: event)
            return
        }

        let shift = event.modifierFlags.contains(.shift)
        let cmd = event.modifierFlags.contains(.command)
        let bareModifiers = event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty

        switch Int(event.keyCode) {
        case 123: // Left
            controller.navigateFace(direction: .left, shift: shift)
        case 124: // Right
            controller.navigateFace(direction: .right, shift: shift)
        case 125: // Down
            controller.navigateFace(direction: .down, shift: shift)
        case 126: // Up
            controller.navigateFace(direction: .up, shift: shift)
        case 49: // Space
            controller.openFullscreenForSelectedFace()
        case 36, 76: // Return / Enter
            if bareModifiers && controller.beginEditingFocusedGroupName() {
                return
            }
            super.keyDown(with: event)
        case 51, 117: // Delete / Forward Delete
            controller.deleteSelectedFaces()
        case 5: // G key
            if cmd {
                controller.createGroupFromSelection(andName: shift)
            } else {
                super.keyDown(with: event)
            }
        default:
            if bareModifiers,
               !event.isARepeat,
               let chars = event.charactersIgnoringModifiers,
               chars.count == 1,
               let digit = Int(chars),
               (1...9).contains(digit),
               controller.assignPrioritySlotToFocusedUnnamedGroup(digit) {
                return
            }
            super.keyDown(with: event)
        }
    }

    // MARK: - Face Drag

    func beginFaceDrag(faceIDs: Set<UUID>, event: NSEvent, sourceView: NSView, viewModel: FaceRecognitionViewModel) {
        draggedFaceIDs = faceIDs
        draggedGroupID = nil

        let payload = faceIDs.map(\.uuidString).joined(separator: ",")
        let pasteboardItem = NSPasteboardItem()
        pasteboardItem.setString(payload, forType: .string)

        let draggingItem = NSDraggingItem(pasteboardWriter: pasteboardItem)

        // Center the 64×64 drag preview on the cursor in FaceGroupCollectionView coordinates.
        let iconSize = NSSize(width: 64, height: 64)
        let cursorPoint = convert(event.locationInWindow, from: nil)
        let dragFrame = NSRect(
            x: cursorPoint.x - iconSize.width / 2,
            y: cursorPoint.y - iconSize.height / 2,
            width: iconSize.width,
            height: iconSize.height
        )
        if let firstID = faceIDs.first,
           let thumb = viewModel.thumbnailImage(for: firstID)?.copy() as? NSImage {
            thumb.size = iconSize
            draggingItem.setDraggingFrame(dragFrame, contents: thumb)
        } else {
            let placeholder = NSImage(systemSymbolName: "person.fill", accessibilityDescription: nil) ?? NSImage()
            placeholder.size = iconSize
            draggingItem.setDraggingFrame(dragFrame, contents: placeholder)
        }

        beginDraggingSession(with: [draggingItem], event: event, source: self)
    }

    // MARK: - Number Drag

    /// Drag a confirmed jersey number onto another person's group to reassign it.
    func beginNumberDrag(detectionID: UUID, image: NSImage?, event: NSEvent) {
        draggedFaceIDs = []
        draggedGroupID = nil

        let pasteboardItem = NSPasteboardItem()
        pasteboardItem.setString("number:\(detectionID.uuidString)", forType: .string)
        let draggingItem = NSDraggingItem(pasteboardWriter: pasteboardItem)
        let iconSize = NSSize(width: 64, height: 64)
        let cursorPoint = convert(event.locationInWindow, from: nil)
        let icon = image ?? NSImage(systemSymbolName: "number", accessibilityDescription: nil) ?? NSImage()
        icon.size = iconSize
        draggingItem.setDraggingFrame(
            NSRect(x: cursorPoint.x - 32, y: cursorPoint.y - 32, width: 64, height: 64),
            contents: icon
        )
        beginDraggingSession(with: [draggingItem], event: event, source: self)
    }

    // MARK: - Group Drag

    func beginGroupDrag(groupID: UUID, event: NSEvent, sourceView: NSView) {
        draggedFaceIDs = []
        draggedGroupID = groupID

        let payload = "group:\(groupID.uuidString)"
        let pasteboardItem = NSPasteboardItem()
        pasteboardItem.setString(payload, forType: .string)

        let draggingItem = NSDraggingItem(pasteboardWriter: pasteboardItem)
        let iconSize = NSSize(width: 64, height: 64)
        let cursorPoint = convert(event.locationInWindow, from: nil)
        let dragFrame = NSRect(
            x: cursorPoint.x - iconSize.width / 2,
            y: cursorPoint.y - iconSize.height / 2,
            width: iconSize.width,
            height: iconSize.height
        )
        let icon = NSImage(systemSymbolName: "person.3.fill", accessibilityDescription: nil) ?? NSImage()
        icon.size = iconSize
        draggingItem.setDraggingFrame(dragFrame, contents: icon)

        beginDraggingSession(with: [draggingItem], event: event, source: self)
    }

    // MARK: - NSDraggingSource

    override func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? [] : .move
    }

    override func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        // Clear drag state
        controller?.selectionState.draggedFaceIDs.removeAll()
        controller?.selectionState.draggedGroupID = nil
        draggedFaceIDs = []
        draggedGroupID = nil
        refreshVisibleSelections()

        // Clear all highlights
        for item in visibleItems() {
            if let cardItem = item as? FaceGroupCardItem {
                cardItem.cardView.setHighlighted(false)
            }
        }
        hideNewGroupOverlay()
    }

    // MARK: - NSDraggingDestination

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        return .move
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let location = convert(sender.draggingLocation, from: nil)
        // A number drag (from the Sports review queue) only makes sense dropped on a group card,
        // never on empty space — so don't offer the "New Group" affordance for it.
        let payload = sender.draggingPasteboard.string(forType: .string) ?? ""
        let isNumberDrag = payload.hasPrefix("number:")
        // A review card's picture: a single face can start a new group, a whole group can't.
        let isReviewDrag = FaceRecognitionViewModel.faceReviewItemID(fromDragPayload: payload) != nil
        let isReviewFaceDrag = isReviewDrag && controller?.viewModel.faceReviewDragIsFace(payload) == true
        let isDraggingFaces = draggedGroupID == nil && !isNumberDrag && (!isReviewDrag || isReviewFaceDrag)

        // Clear all highlights first
        for item in visibleItems() {
            if let cardItem = item as? FaceGroupCardItem {
                cardItem.cardView.setHighlighted(false)
            }
        }

        // Find item under cursor
        guard let indexPath = indexPathForItem(at: location),
              let item = self.item(at: indexPath) else {
            // Over empty space — show "New Group" overlay for face drags
            if isDraggingFaces {
                showNewGroupOverlay(at: location)
            } else {
                hideNewGroupOverlay()
            }
            return .move
        }

        hideNewGroupOverlay()

        if let cardItem = item as? FaceGroupCardItem {
            // Don't highlight if dragging faces to their own group or dragging group onto itself
            if let draggedGroupID, cardItem.cardView.groupID == draggedGroupID {
                return []
            }
            cardItem.cardView.setHighlighted(true)
            return .move
        }

        return .move
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        for item in visibleItems() {
            if let cardItem = item as? FaceGroupCardItem {
                cardItem.cardView.setHighlighted(false)
            }
        }
        hideNewGroupOverlay()
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        hideNewGroupOverlay()
        guard let controller else { return false }

        let location = convert(sender.draggingLocation, from: nil)
        guard let pasteboard = sender.draggingPasteboard.string(forType: .string) else { return false }

        // Determine target
        let indexPath = indexPathForItem(at: location)
        let targetItem = indexPath.flatMap { self.item(at: $0) }

        if let reviewItemID = FaceRecognitionViewModel.faceReviewItemID(fromDragPayload: pasteboard) {
            // A face or group dragged from a review-queue card: answers that card.
            if let cardItem = targetItem as? FaceGroupCardItem, let targetGroupID = cardItem.cardView.groupID {
                return controller.viewModel.dropFaceReviewItem(id: reviewItemID, onGroup: targetGroupID)
            }
            return targetItem == nil && controller.viewModel.dropFaceReviewItemOnEmptySpace(id: reviewItemID)
        } else if pasteboard.hasPrefix("number:") {
            // A jersey/bib number dragged from the Sports review queue or unmatched strip onto a
            // person's group — bind the number claim to that person.
            guard let detectionID = UUID(uuidString: String(pasteboard.dropFirst(7))) else { return false }
            if let cardItem = targetItem as? FaceGroupCardItem,
               let targetGroupID = cardItem.cardView.groupID,
               targetGroupID != FaceRecognitionViewModel.unmatchedGroupID {
                controller.viewModel.bindNumberDetection(detectionID, toGroup: targetGroupID)
                return true
            }
            return false
        } else if pasteboard.hasPrefix("group:") {
            // Group merge
            let groupIDString = String(pasteboard.dropFirst(6))
            guard let sourceGroupID = UUID(uuidString: groupIDString) else { return false }

            if let cardItem = targetItem as? FaceGroupCardItem,
               let targetGroupID = cardItem.cardView.groupID,
               sourceGroupID != targetGroupID {
                controller.viewModel.mergeGroups(sourceID: sourceGroupID, into: targetGroupID)
                controller.selectionState.draggedGroupID = nil
                return true
            }
        } else {
            // Face IDs
            let ids = Set(pasteboard.split(separator: ",").compactMap { UUID(uuidString: String($0)) })
            guard !ids.isEmpty else { return false }

            if let cardItem = targetItem as? FaceGroupCardItem, let targetGroupID = cardItem.cardView.groupID {
                if targetGroupID == FaceRecognitionViewModel.unmatchedGroupID {
                    // Dropping onto unmatched group: ungroup each face into singletons
                    controller.viewModel.moveToUnmatched(ids)
                } else {
                    // Move faces to existing group, filtering out faces already in target (O(1) lookup per face)
                    let facesToMove = ids.filter { faceID in
                        controller.viewModel.face(byID: faceID)?.groupID != targetGroupID
                    }
                    controller.viewModel.moveFaces(Set(facesToMove), toGroup: targetGroupID)
                }
            } else {
                // Dropped on empty space: create a new group from these faces
                controller.viewModel.createNewGroup(withFaces: ids)
            }

            controller.selectionState.selectedFaceIDs.removeAll()
            controller.selectionState.draggedFaceIDs.removeAll()
            return true
        }

        return false
    }

    // MARK: - New Group Overlay

    private func showNewGroupOverlay(at point: NSPoint) {
        if newGroupOverlay.superview == nil {
            addSubview(newGroupOverlay)
        }
        let size = NSSize(width: 160, height: 44)
        newGroupOverlay.frame = NSRect(
            x: point.x - size.width / 2,
            y: point.y - size.height / 2,
            width: size.width,
            height: size.height
        )
        newGroupOverlay.isHidden = false
    }

    private func hideNewGroupOverlay() {
        newGroupOverlay.isHidden = true
    }

    // MARK: - Mouse Click on Empty Area

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let location = convert(event.locationInWindow, from: nil)
        // If clicking empty space (no item), deselect
        if indexPathForItem(at: location) == nil {
            controller?.selectionState.selectedFaceIDs.removeAll()
            controller?.selectionState.focusedFaceID = nil
            controller?.selectionState.selectNumber(nil)
            refreshVisibleSelections()
        }
        // Don't call super — let card views handle their own mouse events
    }
}
