import AppKit
import SwiftUI

/// Display-only AppKit text editor backed by TextKit 1 (`NSLayoutManager`) that keeps
/// `NSTextStorage` 100% pure metadata text while optionally drawing variable provenance overlays:
/// - Dashed underlines under tracked non-empty variable spans (accent when fresh, amber when stale)
/// - Option 2 empty variable anchors: tiny floating dot above the baseline paired with a 6 pt
///   dashed underline tick on the baseline (spaced cleanly if multiple empty anchors share an offset)
/// - Hover popover showing which variable produced the span, its conditional prefix/suffix,
///   fresh/stale diff, and quick Update / Detach actions.
struct ProvenanceTextView: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let accessibilityIdentifier: String
    let focusedField: FocusState<String?>.Binding
    let focusKey: String
    let showsProvenanceOverlay: Bool
    let spans: [VariableProvenanceSpan]
    let stalenessBySpanID: [UUID: VariableSpanStaleness]
    var onTrackedEdit: ((String, NSRange, String, String, Int?) -> Void)?
    var onUpdateSpan: ((UUID) -> Void)?
    var onDetachSpan: ((UUID) -> Void)?
    /// Relocates an empty variable anchor (`targetLocation` for drag / Move to Caret, or
    /// `nudgeDirection` -1/+1 to swap/step left or right).
    var onMoveSpan: ((UUID, Int?, Int?) -> Void)? = nil
    var onCommit: () -> Void
    var onFocusLost: () -> Void
    var onTabTraversalRequested: ((Bool) -> Void)?
    /// Optional provider for inline `@person` and `#keyword` suggestions in Description / Extended Description.
    var inlineMentionProvider: ((InlineMentionTriggerKind, String) -> InlineMentionLookupResult)? = nil
    /// Called after an inline mention suggestion is confirmed (e.g. to record prefix memory and tag metadata on Enter).
    var onInlineMentionAccepted: ((InlineMentionMatch, InlineMentionConfirmAction, String) -> Void)? = nil
    /// Optional action invoked when the user clicks the Settings link in the missing-list hint popover.
    var onOpenMissingMentionListSettings: ((InlineMentionMissingListKind) -> Void)? = nil
    /// Called whenever an inline mention query (`@` / `#`) becomes active, updates, or clears.
    var onInlineMentionQueryChanged: ((InlineMentionQuery?) -> Void)? = nil
    /// When true, configures the editor as a compact single-line field (used for Headline).
    var isSingleLine: Bool = false

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = !isSingleLine
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        // Explicitly construct with TextKit 1 so `layoutManager` is guaranteed available for
        // deterministic glyph rect enumeration and zero-width anchor placement.
        let textView = ProvenanceDrawingNSTextView(usingTextLayoutManager: false)
        textView.delegate = context.coordinator
        textView.provenanceCoordinator = context.coordinator
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.font = NSFont.preferredFont(forTextStyle: .body)
        textView.textColor = .labelColor
        textView.insertionPointColor = .labelColor
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        if isSingleLine {
            textView.isVerticallyResizable = false
            textView.isHorizontallyResizable = true
            textView.autoresizingMask = [.height]
            textView.minSize = NSSize(width: 0, height: 22)
            textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: 28)
            textView.textContainerInset = NSSize(width: 3, height: 3)
            textView.textContainer?.lineFragmentPadding = 5
            textView.textContainer?.widthTracksTextView = false
            textView.textContainer?.containerSize = NSSize(
                width: CGFloat.greatestFiniteMagnitude,
                height: CGFloat.greatestFiniteMagnitude
            )
            textView.textContainer?.maximumNumberOfLines = 1
        } else {
            textView.isVerticallyResizable = true
            textView.isHorizontallyResizable = false
            textView.autoresizingMask = [.width]
            textView.minSize = NSSize(width: 0, height: 0)
            textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            textView.textContainerInset = NSSize(width: 3, height: 8)
            textView.textContainer?.lineFragmentPadding = 5
            textView.textContainer?.widthTracksTextView = true
            textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        }
        textView.setAccessibilityLabel(placeholder)
        textView.setAccessibilityIdentifier(accessibilityIdentifier)
        textView.string = text
        context.coordinator.lastCommittedText = text
        textView.updateOverlay(
            showsOverlay: showsProvenanceOverlay,
            spans: spans,
            stalenessBySpanID: stalenessBySpanID
        )

        scrollView.documentView = textView
        context.coordinator.textView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scrollView.documentView as? ProvenanceDrawingNSTextView else { return }

        if textView.accessibilityLabel() != placeholder {
            textView.setAccessibilityLabel(placeholder)
        }
        if textView.accessibilityIdentifier() != accessibilityIdentifier {
            textView.setAccessibilityIdentifier(accessibilityIdentifier)
        }

        // Sync external text changes (load, template apply, variable re-process) without clobbering
        // active IME composition or moving the caret unnecessarily.
        var didUpdateText = false
        if !textView.hasMarkedText(), textView.string != text {
            context.coordinator.closeMentionPopover(clearDismissedAnchor: true)
            context.coordinator.isApplyingProgrammaticText = true
            let previousSelection = textView.selectedRange()
            textView.breakUndoCoalescing()
            textView.undoManager?.removeAllActions()
            textView.string = text
            context.coordinator.lastCommittedText = text
            let nsText = text as NSString
            let maxLen = nsText.length
            var clampedLoc = min(previousSelection.location, maxLen)
            if clampedLoc > 0, clampedLoc < maxLen {
                let composed = nsText.rangeOfComposedCharacterSequence(at: clampedLoc)
                if composed.location < clampedLoc {
                    clampedLoc = composed.location
                }
            }
            var clampedEnd = min(previousSelection.location + previousSelection.length, maxLen)
            if clampedEnd > clampedLoc, clampedEnd < maxLen {
                let composed = nsText.rangeOfComposedCharacterSequence(at: clampedEnd)
                if composed.location < clampedEnd {
                    clampedEnd = composed.location + composed.length
                }
            }
            textView.setSelectedRange(NSRange(location: clampedLoc, length: max(0, clampedEnd - clampedLoc)))
            context.coordinator.isApplyingProgrammaticText = false
            didUpdateText = true
        }

        textView.updateOverlay(
            showsOverlay: showsProvenanceOverlay,
            spans: spans,
            stalenessBySpanID: stalenessBySpanID,
            forceRedraw: didUpdateText
        )

        // Sync programmatic SwiftUI focus request into AppKit firstResponder.
        let wantsFocus = focusedField.wrappedValue == focusKey
        if wantsFocus, let window = textView.window, window.firstResponder !== textView {
            DispatchQueue.main.async {
                guard let currentWindow = textView.window,
                      currentWindow.firstResponder !== textView,
                      context.coordinator.parent.focusedField.wrappedValue == context.coordinator.parent.focusKey else {
                    return
                }
                currentWindow.makeFirstResponder(textView)
            }
        }
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        coordinator.tearDown()
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate, NSPopoverDelegate {
        var parent: ProvenanceTextView
        weak var textView: ProvenanceDrawingNSTextView?
        var isApplyingProgrammaticText = false
        var lastCommittedText: String

        private struct PendingEdit {
            let oldText: String
            let range: NSRange
            let replacement: String
            let emptyAnchorInsertionIndex: Int?
            let postDeleteAnchorSlot: Int?
        }

        private enum PendingAnchorSlotSide {
            case before
            case after
        }

        private var pendingEdit: PendingEdit?
        private var pendingAnchorSlotSide: PendingAnchorSlotSide?
        private var lastCaretOffset: Int?
        private var hoverTask: Task<Void, Never>?
        private var closeTask: Task<Void, Never>?
        private var hoveredSpanID: UUID?
        private var popover: NSPopover?
        private var popoverSpanID: UUID?
        private var isPointerInsidePopover = false

        private enum MentionPopoverMode: Equatable {
            case suggestions
            case missingListHint(InlineMentionMissingListKind)
        }

        private static let missingListHintAutoDismissDelay: Duration = .seconds(5)
        private static let missingListHintHoverExitDismissDelay: Duration = .milliseconds(1500)

        private var mentionPopover: NSPopover?
        private var mentionPopoverMode: MentionPopoverMode?
        private var mentionHintDismissTask: Task<Void, Never>?
        private var isPointerInsideMentionHint = false
        nonisolated(unsafe) private var mentionPopoverWindowObserver: NSObjectProtocol?
        nonisolated(unsafe) private var mentionHostWindowObserver: NSObjectProtocol?
        private let mentionState = InlineMentionPopoverState()
        private var activeMentionQuery: InlineMentionQuery?
        private var lastReportedMentionQuery: InlineMentionQuery?
        private var dismissedMentionAnchor: (location: Int, kind: InlineMentionTriggerKind)?
        private var isConfirmingMention = false

        private func publishMentionQuery(_ query: InlineMentionQuery?) {
            guard lastReportedMentionQuery != query else { return }
            lastReportedMentionQuery = query
            parent.onInlineMentionQueryChanged?(query)
        }

        private var isMentionPopoverActive: Bool {
            mentionPopover?.isShown == true
                && mentionPopoverMode == .suggestions
                && activeMentionQuery != nil
                && !mentionState.matches.isEmpty
        }

        private var isMissingListHintActive: Bool {
            if case .missingListHint = mentionPopoverMode {
                return mentionPopover?.isShown == true && activeMentionQuery != nil
            }
            return false
        }

        init(parent: ProvenanceTextView) {
            self.parent = parent
            self.lastCommittedText = parent.text
        }

        deinit {
            hoverTask?.cancel()
            closeTask?.cancel()
            mentionHintDismissTask?.cancel()
            if let mentionPopoverWindowObserver {
                NotificationCenter.default.removeObserver(mentionPopoverWindowObserver)
            }
            if let mentionHostWindowObserver {
                NotificationCenter.default.removeObserver(mentionHostWindowObserver)
            }
        }

        // MARK: NSTextViewDelegate

        func textView(
            _ textView: NSTextView,
            shouldChangeTextIn affectedCharRange: NSRange,
            replacementString: String?
        ) -> Bool {
            if !isApplyingProgrammaticText,
               !isConfirmingMention,
               !textView.hasMarkedText(),
               replacementString == " ",
               affectedCharRange.length == 0,
               isMentionPopoverActive,
               let match = mentionState.highlightedMatch,
               let drawingView = textView as? ProvenanceDrawingNSTextView {
                confirmMention(match, action: .space, in: drawingView)
                return false
            }
            if parent.isSingleLine,
               !isApplyingProgrammaticText,
               !textView.hasMarkedText(),
               let replacementString,
               replacementString.contains(where: \.isNewline) {
                let sanitized = replacementString
                    .components(separatedBy: .newlines)
                    .joined(separator: " ")
                if let drawingView = textView as? ProvenanceDrawingNSTextView {
                    let insertionSlot = affectedCharRange.length == 0 ? drawingView.caretAnchorSlot : nil
                    let postDeleteSlot: Int? = affectedCharRange.length > 0
                        ? drawingView.emptyAnchorCount(at: affectedCharRange.location)
                        : nil
                    pendingEdit = PendingEdit(
                        oldText: textView.string,
                        range: affectedCharRange,
                        replacement: sanitized,
                        emptyAnchorInsertionIndex: insertionSlot,
                        postDeleteAnchorSlot: postDeleteSlot
                    )
                    isApplyingProgrammaticText = true
                    drawingView.replaceCharacters(in: affectedCharRange, with: sanitized)
                    let newCaret = affectedCharRange.location + (sanitized as NSString).length
                    drawingView.setSelectedRange(NSRange(location: newCaret, length: 0))
                    isApplyingProgrammaticText = false
                    drawingView.didChangeText()
                }
                return false
            }
            if !isApplyingProgrammaticText, !textView.hasMarkedText(), let replacementString {
                let drawingView = textView as? ProvenanceDrawingNSTextView
                let insertionSlot = affectedCharRange.length == 0 ? drawingView?.caretAnchorSlot : nil
                let postDeleteSlot: Int? = affectedCharRange.length > 0
                    ? drawingView?.emptyAnchorCount(at: affectedCharRange.location)
                    : nil
                pendingEdit = PendingEdit(
                    oldText: textView.string,
                    range: affectedCharRange,
                    replacement: replacementString,
                    emptyAnchorInsertionIndex: insertionSlot,
                    postDeleteAnchorSlot: postDeleteSlot
                )
            } else {
                pendingEdit = nil
            }
            return true
        }

        func textDidChange(_ notification: Notification) {
            guard !isApplyingProgrammaticText,
                  let textView = notification.object as? ProvenanceDrawingNSTextView else {
                pendingEdit = nil
                return
            }
            let newText = textView.string
            let edit = pendingEdit
            pendingEdit = nil

            if parent.text != newText {
                parent.text = newText
            }
            if !textView.hasMarkedText() {
                if let edit {
                    parent.onTrackedEdit?(
                        edit.oldText,
                        edit.range,
                        edit.replacement,
                        newText,
                        edit.emptyAnchorInsertionIndex
                    )
                    if edit.range.length > 0 && edit.replacement.isEmpty {
                        // Preserve which side of boundary empty anchors the deleted text was on,
                        // so deleting & retyping keeps anchors in their original relative order.
                        textView.caretAnchorSlot = edit.postDeleteAnchorSlot
                    } else if edit.range.length == 0 && !edit.replacement.isEmpty {
                        // Any anchors that shifted right now sit at the new caret starting at slot 0.
                        textView.caretAnchorSlot = 0
                    }
                } else if newText != lastCommittedText {
                    let diff = Self.minimalUTF16Edit(from: lastCommittedText, to: newText)
                    parent.onTrackedEdit?(lastCommittedText, diff.range, diff.replacement, newText, nil)
                }
                lastCommittedText = newText
            }
            textView.needsDisplay = true
            if !isConfirmingMention {
                refreshInlineMentionPopover(in: textView)
            }
        }

        private static func minimalUTF16Edit(from oldText: String, to newText: String) -> (range: NSRange, replacement: String) {
            let oldNS = oldText as NSString
            let newNS = newText as NSString
            let oldLen = oldNS.length
            let newLen = newNS.length

            var prefix = 0
            let minLen = min(oldLen, newLen)
            while prefix < minLen && oldNS.character(at: prefix) == newNS.character(at: prefix) {
                prefix += 1
            }
            // Never split a UTF-16 surrogate pair at the prefix boundary.
            if prefix > 0 {
                if (prefix < oldLen && UTF16.isTrailSurrogate(oldNS.character(at: prefix)))
                    || (prefix < newLen && UTF16.isTrailSurrogate(newNS.character(at: prefix))) {
                    prefix -= 1
                }
            }

            var suffix = 0
            let maxSuffix = min(oldLen - prefix, newLen - prefix)
            while suffix < maxSuffix && oldNS.character(at: oldLen - 1 - suffix) == newNS.character(at: newLen - 1 - suffix) {
                suffix += 1
            }
            // Never split a UTF-16 surrogate pair at the suffix boundary.
            if suffix > 0 {
                let oldSuffixStart = oldLen - suffix
                let newSuffixStart = newLen - suffix
                if (oldSuffixStart < oldLen && UTF16.isTrailSurrogate(oldNS.character(at: oldSuffixStart)))
                    || (newSuffixStart < newLen && UTF16.isTrailSurrogate(newNS.character(at: newSuffixStart))) {
                    suffix -= 1
                }
            }

            let range = NSRange(location: prefix, length: oldLen - prefix - suffix)
            let replacement = newNS.substring(with: NSRange(location: prefix, length: newLen - prefix - suffix))
            return (range, replacement)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard !isApplyingProgrammaticText,
                  !isConfirmingMention,
                  let textView = notification.object as? ProvenanceDrawingNSTextView else { return }
            let selection = textView.selectedRange()
            if selection.length > 0 {
                textView.caretAnchorSlot = nil
                pendingAnchorSlotSide = nil
                lastCaretOffset = selection.location
            } else {
                let offset = selection.location
                let anchorCount = textView.emptyAnchorCount(at: offset)
                if let side = pendingAnchorSlotSide {
                    pendingAnchorSlotSide = nil
                    textView.caretAnchorSlot = (anchorCount > 0) ? (side == .before ? 0 : anchorCount) : nil
                } else if lastCaretOffset != offset {
                    textView.caretAnchorSlot = nil
                } else if let existing = textView.caretAnchorSlot {
                    textView.caretAnchorSlot = anchorCount > 0 ? min(max(0, existing), anchorCount) : nil
                }
                lastCaretOffset = offset
            }
            if parent.showsProvenanceOverlay {
                textView.needsDisplay = true
            }
            refreshInlineMentionPopover(in: textView)
        }

        func textDidBeginEditing(_ notification: Notification) {
            if parent.focusedField.wrappedValue != parent.focusKey {
                parent.focusedField.wrappedValue = parent.focusKey
            }
        }

        func textDidEndEditing(_ notification: Notification) {
            if mentionPopover?.isShown == true {
                scheduleCloseMentionPopoverIfFocusLeft(notifyFocusLost: true)
                return
            }
            parent.onFocusLost()
            if parent.focusedField.wrappedValue == parent.focusKey {
                parent.focusedField.wrappedValue = nil
            }
        }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if textView.hasMarkedText() {
                return false
            }
            if isMentionPopoverActive,
               let drawingView = textView as? ProvenanceDrawingNSTextView {
                if commandSelector == #selector(NSResponder.moveUp(_:)) {
                    let count = mentionState.matches.count
                    if count > 0 {
                        mentionState.highlightedIndex = (mentionState.highlightedIndex - 1 + count) % count
                        mentionState.hasManuallyMovedSelection = true
                    }
                    return true
                }
                if commandSelector == #selector(NSResponder.moveDown(_:)) {
                    let count = mentionState.matches.count
                    if count > 0 {
                        mentionState.highlightedIndex = (mentionState.highlightedIndex + 1) % count
                        mentionState.hasManuallyMovedSelection = true
                    }
                    return true
                }
                if commandSelector == #selector(NSResponder.moveRight(_:))
                    || commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                    if let active = activeMentionQuery {
                        dismissedMentionAnchor = (active.triggerRange.location, active.kind)
                    }
                    closeMentionPopover(clearDismissedAnchor: false)
                    return true
                }
                if commandSelector == #selector(NSResponder.insertNewline(_:)),
                   let match = mentionState.highlightedMatch {
                    confirmMention(match, action: .enter, in: drawingView)
                    return true
                }
                if commandSelector == #selector(NSResponder.insertTab(_:)),
                   let match = mentionState.highlightedMatch {
                    confirmMention(match, action: .tab, in: drawingView)
                    return true
                }
            }
            if isMissingListHintActive,
               commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                if let active = activeMentionQuery {
                    dismissedMentionAnchor = (active.triggerRange.location, active.kind)
                }
                closeMentionPopover(clearDismissedAnchor: false)
                return true
            }
            // Arrow-key stepping across empty provenance anchors so the user can deliberately
            // position the caret before, between, or after co-located empty anchors.
            if parent.showsProvenanceOverlay,
               !isMentionPopoverActive,
               let drawingView = textView as? ProvenanceDrawingNSTextView {
                let selection = drawingView.selectedRange()
                if selection.length == 0 {
                    let offset = selection.location
                    let anchorCount = drawingView.emptyAnchorCount(at: offset)
                    if commandSelector == #selector(NSResponder.moveRight(_:)) {
                        if anchorCount > 0 {
                            let currentSlot = min(max(0, drawingView.caretAnchorSlot ?? 0), anchorCount)
                            if currentSlot < anchorCount {
                                drawingView.caretAnchorSlot = currentSlot + 1
                                drawingView.needsDisplay = true
                                return true
                            }
                        }
                        pendingAnchorSlotSide = .before
                        return false
                    }
                    if commandSelector == #selector(NSResponder.moveLeft(_:)) {
                        if anchorCount > 0 {
                            let currentSlot = min(max(0, drawingView.caretAnchorSlot ?? 0), anchorCount)
                            if currentSlot > 0 {
                                drawingView.caretAnchorSlot = currentSlot - 1
                                drawingView.needsDisplay = true
                                return true
                            }
                        }
                        pendingAnchorSlotSide = .after
                        return false
                    }
                }
            }
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                if !parent.isSingleLine && NSEvent.modifierFlags.contains(.shift) {
                    textView.insertNewlineIgnoringFieldEditor(nil)
                    return true
                }
                parent.onFocusLost()
                parent.onCommit()
                return true
            }
            if commandSelector == #selector(NSResponder.insertTab(_:)) {
                if let onTab = parent.onTabTraversalRequested {
                    parent.onFocusLost()
                    onTab(false)
                    return true
                }
                return false
            }
            if commandSelector == #selector(NSResponder.insertBacktab(_:)) {
                if let onTab = parent.onTabTraversalRequested {
                    parent.onFocusLost()
                    onTab(true)
                    return true
                }
                return false
            }
            return false
        }

        func handleFirstResponderChanged(isFirstResponder: Bool) {
            if isFirstResponder {
                if parent.focusedField.wrappedValue != parent.focusKey {
                    parent.focusedField.wrappedValue = parent.focusKey
                }
            } else {
                if mentionPopover?.isShown == true {
                    scheduleCloseMentionPopoverIfFocusLeft(notifyFocusLost: true)
                    return
                }
                parent.onFocusLost()
                if parent.focusedField.wrappedValue == parent.focusKey {
                    parent.focusedField.wrappedValue = nil
                }
            }
        }

        func tearDown() {
            hoverTask?.cancel()
            hoverTask = nil
            closeTask?.cancel()
            closeTask = nil
            closePopover()
            closeMentionPopover(clearDismissedAnchor: true)
        }

        private func scheduleCloseMentionPopoverIfFocusLeft(notifyFocusLost: Bool = false) {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if let textView = self.textView,
                   let window = textView.window,
                   window.isKeyWindow,
                   window.firstResponder === textView {
                    return
                }
                if let popoverWindow = self.mentionPopover?.contentViewController?.view.window,
                   NSApp.keyWindow === popoverWindow {
                    return
                }
                self.closeMentionPopover(clearDismissedAnchor: true)
                if notifyFocusLost {
                    self.parent.onFocusLost()
                    if self.parent.focusedField.wrappedValue == self.parent.focusKey {
                        self.parent.focusedField.wrappedValue = nil
                    }
                }
            }
        }

        // MARK: Inline Mention Popover

        private func refreshInlineMentionPopover(in textView: ProvenanceDrawingNSTextView) {
            guard let provider = parent.inlineMentionProvider,
                  let window = textView.window,
                  window.isKeyWindow,
                  window.firstResponder === textView,
                  !textView.hasMarkedText() else {
                closeMentionPopover(clearDismissedAnchor: true)
                return
            }

            let selection = textView.selectedRange()
            guard selection.length == 0,
                  let query = InlineMentionService.activeQuery(in: textView.string, caretUTF16: selection.location) else {
                closeMentionPopover(clearDismissedAnchor: true)
                return
            }

            if let dismissed = dismissedMentionAnchor,
               dismissed.location == query.triggerRange.location,
               dismissed.kind == query.kind {
                closeMentionPopover(clearDismissedAnchor: false)
                return
            } else if dismissedMentionAnchor != nil {
                dismissedMentionAnchor = nil
            }

            switch provider(query.kind, query.query) {
            case .matches(let matches):
                guard !matches.isEmpty else {
                    closeMentionPopover(clearDismissedAnchor: false)
                    return
                }

                let previousSelectedID = mentionState.highlightedMatch?.id
                let anchorChanged = activeMentionQuery?.triggerRange.location != query.triggerRange.location
                    || activeMentionQuery?.kind != query.kind

                activeMentionQuery = query
                publishMentionQuery(query)
                mentionState.kind = query.kind
                mentionState.query = query.query
                mentionState.matches = matches

                if anchorChanged {
                    mentionState.highlightedIndex = 0
                    mentionState.hasManuallyMovedSelection = false
                } else if let previousSelectedID,
                          let preserved = matches.firstIndex(where: { $0.id == previousSelectedID }) {
                    mentionState.highlightedIndex = preserved
                } else {
                    mentionState.highlightedIndex = 0
                    mentionState.hasManuallyMovedSelection = false
                }

                closePopover()
                showMentionPopover(atUTF16Location: query.triggerRange.location, in: textView)

            case .missingList(let missingKind):
                let isSameHintAnchor = mentionPopover?.isShown == true
                    && mentionPopoverMode == .missingListHint(missingKind)
                    && activeMentionQuery?.triggerRange.location == query.triggerRange.location
                    && activeMentionQuery?.kind == query.kind

                activeMentionQuery = query
                publishMentionQuery(query)
                mentionState.kind = query.kind
                mentionState.query = query.query
                mentionState.matches = []
                mentionState.highlightedIndex = 0
                mentionState.hasManuallyMovedSelection = false

                closePopover()
                showMissingListHintPopover(
                    missingKind,
                    atUTF16Location: query.triggerRange.location,
                    in: textView,
                    restartTimer: !isSameHintAnchor
                )

            case .noMatches:
                closeMentionPopover(clearDismissedAnchor: false)
            }
        }

        private func showMentionPopover(atUTF16Location location: Int, in textView: ProvenanceDrawingNSTextView) {
            let anchorRect = textView.characterBoundingRect(atUTF16Location: location)
            let clamped = anchorRect.intersection(textView.visibleRect)
            let targetRect = clamped.isNull ? anchorRect : clamped

            if let existing = mentionPopover, existing.isShown, mentionPopoverMode == .suggestions {
                existing.positioningRect = targetRect
                return
            }
            dismissPresentedMentionPopoverWindow()

            let view = InlineMentionPopoverView(state: mentionState) { [weak self, weak textView] match, action in
                guard let self, let textView else { return }
                self.confirmMention(match, action: action, in: textView)
            }
            let hosting = NSHostingController(rootView: view)
            hosting.sizingOptions = [.preferredContentSize]

            let pop = NSPopover()
            pop.behavior = .applicationDefined
            pop.animates = false
            pop.delegate = self
            pop.contentViewController = hosting
            mentionPopover = pop
            mentionPopoverMode = .suggestions
            pop.show(relativeTo: targetRect, of: textView, preferredEdge: .maxY)
            attachMentionPopoverWindowObservers(for: pop, hostWindow: textView.window)
        }

        private func showMissingListHintPopover(
            _ missingKind: InlineMentionMissingListKind,
            atUTF16Location location: Int,
            in textView: ProvenanceDrawingNSTextView,
            restartTimer: Bool
        ) {
            let anchorRect = textView.characterBoundingRect(atUTF16Location: location)
            let clamped = anchorRect.intersection(textView.visibleRect)
            let targetRect = clamped.isNull ? anchorRect : clamped

            if let existing = mentionPopover,
               existing.isShown,
               mentionPopoverMode == .missingListHint(missingKind) {
                existing.positioningRect = targetRect
                if restartTimer, !isPointerInsideMentionHint {
                    scheduleMissingListHintDismiss(after: Self.missingListHintAutoDismissDelay)
                }
                return
            }
            dismissPresentedMentionPopoverWindow()

            let openSettingsAction: (() -> Void)? = parent.onOpenMissingMentionListSettings.map { handler in
                { [weak self] in
                    self?.closeMentionPopover(clearDismissedAnchor: true)
                    handler(missingKind)
                }
            }
            let view = InlineMentionMissingListHintView(
                kind: missingKind,
                onHoverChanged: { [weak self] inside in
                    guard let self else { return }
                    self.isPointerInsideMentionHint = inside
                    if inside {
                        self.mentionHintDismissTask?.cancel()
                        self.mentionHintDismissTask = nil
                    } else if self.isMissingListHintActive {
                        self.scheduleMissingListHintDismiss(after: Self.missingListHintHoverExitDismissDelay)
                    }
                },
                onOpenSettings: openSettingsAction
            )
            let hosting = NSHostingController(rootView: view)
            hosting.sizingOptions = [.preferredContentSize]

            let pop = NSPopover()
            pop.behavior = .applicationDefined
            pop.animates = true
            pop.delegate = self
            pop.contentViewController = hosting
            mentionPopover = pop
            mentionPopoverMode = .missingListHint(missingKind)
            isPointerInsideMentionHint = false
            pop.show(relativeTo: targetRect, of: textView, preferredEdge: .maxY)
            attachMentionPopoverWindowObservers(for: pop, hostWindow: textView.window)
            scheduleMissingListHintDismiss(after: Self.missingListHintAutoDismissDelay)
        }

        private func scheduleMissingListHintDismiss(after delay: Duration) {
            mentionHintDismissTask?.cancel()
            mentionHintDismissTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled,
                      let self,
                      !self.isPointerInsideMentionHint,
                      self.isMissingListHintActive else { return }
                if let active = self.activeMentionQuery {
                    self.dismissedMentionAnchor = (active.triggerRange.location, active.kind)
                }
                self.closeMentionPopover(clearDismissedAnchor: false)
            }
        }

        private func attachMentionPopoverWindowObservers(for pop: NSPopover, hostWindow: NSWindow?) {
            if let popoverWindow = pop.contentViewController?.view.window {
                if let existingObserver = mentionPopoverWindowObserver {
                    NotificationCenter.default.removeObserver(existingObserver)
                }
                mentionPopoverWindowObserver = NotificationCenter.default.addObserver(
                    forName: NSWindow.didResignKeyNotification,
                    object: popoverWindow,
                    queue: .main
                ) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.scheduleCloseMentionPopoverIfFocusLeft(notifyFocusLost: true)
                    }
                }
            }

            if let hostWindow {
                if let existingObserver = mentionHostWindowObserver {
                    NotificationCenter.default.removeObserver(existingObserver)
                }
                mentionHostWindowObserver = NotificationCenter.default.addObserver(
                    forName: NSWindow.didResignKeyNotification,
                    object: hostWindow,
                    queue: .main
                ) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.scheduleCloseMentionPopoverIfFocusLeft(notifyFocusLost: false)
                    }
                }
            }
        }

        private func dismissPresentedMentionPopoverWindow() {
            mentionHintDismissTask?.cancel()
            mentionHintDismissTask = nil
            isPointerInsideMentionHint = false
            mentionPopoverMode = nil
            if let observer = mentionPopoverWindowObserver {
                NotificationCenter.default.removeObserver(observer)
                mentionPopoverWindowObserver = nil
            }
            if let observer = mentionHostWindowObserver {
                NotificationCenter.default.removeObserver(observer)
                mentionHostWindowObserver = nil
            }
            if let pop = mentionPopover {
                mentionPopover = nil
                pop.delegate = nil
                pop.performClose(nil)
            }
        }

        func closeMentionPopover(clearDismissedAnchor: Bool) {
            activeMentionQuery = nil
            publishMentionQuery(nil)
            mentionState.hasManuallyMovedSelection = false
            if clearDismissedAnchor {
                dismissedMentionAnchor = nil
            }
            dismissPresentedMentionPopoverWindow()
        }

        private func confirmMention(
            _ match: InlineMentionMatch,
            action: InlineMentionConfirmAction,
            in textView: ProvenanceDrawingNSTextView
        ) {
            guard let active = activeMentionQuery else { return }
            let range = active.triggerRange
            let typedQuery = active.query
            let replacement = match.insertionText(for: action)

            closeMentionPopover(clearDismissedAnchor: true)

            let nsLen = (textView.string as NSString).length
            guard range.location >= 0, range.location + range.length <= nsLen else { return }

            isConfirmingMention = true
            defer { isConfirmingMention = false }

            if textView.shouldChangeText(in: range, replacementString: replacement) {
                textView.replaceCharacters(in: range, with: replacement)
                let newCaret = range.location + (replacement as NSString).length
                textView.setSelectedRange(NSRange(location: newCaret, length: 0))
                textView.didChangeText()
            }

            if let window = textView.window {
                if !window.isKeyWindow {
                    window.makeKey()
                }
                if window.firstResponder !== textView {
                    window.makeFirstResponder(textView)
                }
            }

            parent.onInlineMentionAccepted?(match, action, typedQuery)
        }

        // MARK: Hover Popover Management

        func handleHoverSpan(_ span: VariableProvenanceSpan?, anchorRect: NSRect?, in textView: ProvenanceDrawingNSTextView) {
            let newID = span?.id
            if newID == hoveredSpanID {
                if newID != nil {
                    closeTask?.cancel()
                    closeTask = nil
                }
                return
            }
            hoveredSpanID = newID
            textView.setHoveredSpanID(newID)

            hoverTask?.cancel()
            hoverTask = nil

            guard let span, let anchorRect else {
                scheduleClosePopover()
                return
            }

            closeTask?.cancel()
            closeTask = nil

            // If a popover is already open, switch immediately; otherwise wait briefly so rapid
            // cursor sweeps don't flash popovers.
            let delayMs: Int = (popover?.isShown == true) ? 40 : 180
            hoverTask = Task { @MainActor [weak self, weak textView] in
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard !Task.isCancelled, let self, let textView, self.hoveredSpanID == span.id else { return }
                self.showPopover(for: span, at: anchorRect, in: textView)
            }
        }

        func handleMouseExited(in textView: ProvenanceDrawingNSTextView) {
            hoverTask?.cancel()
            hoverTask = nil
            hoveredSpanID = nil
            textView.setHoveredSpanID(nil)
            scheduleClosePopover()
        }

        private func scheduleClosePopover() {
            closeTask?.cancel()
            closeTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(220))
                guard !Task.isCancelled, let self, !self.isPointerInsidePopover, self.hoveredSpanID == nil else { return }
                self.closePopover()
            }
        }

        func closePopover() {
            hoverTask?.cancel()
            hoverTask = nil
            closeTask?.cancel()
            closeTask = nil
            popover?.performClose(nil)
            popover = nil
            popoverSpanID = nil
            isPointerInsidePopover = false
        }

        var canMoveSpans: Bool { parent.onMoveSpan != nil }

        func handleMoveSpan(_ spanID: UUID, toLocation location: Int) {
            closePopover()
            parent.onMoveSpan?(spanID, location, nil)
        }

        private func showPopover(
            for span: VariableProvenanceSpan,
            at rect: NSRect,
            in textView: ProvenanceDrawingNSTextView
        ) {
            guard textView.window != nil, parent.showsProvenanceOverlay else { return }
            let staleness = parent.stalenessBySpanID[span.id] ?? .fresh
            let caretLocation = textView.selectedRange().location
            let canMoveToCaret = span.isEmptyAnchor && parent.onMoveSpan != nil && caretLocation != span.location
            let canNudge = span.isEmptyAnchor && parent.onMoveSpan != nil

            let content = VariableProvenanceHoverCard(
                span: span,
                staleness: staleness,
                canMoveToCaret: canMoveToCaret,
                onHoverChanged: { [weak self] inside in
                    self?.isPointerInsidePopover = inside
                    if inside {
                        self?.closeTask?.cancel()
                        self?.closeTask = nil
                    } else if self?.hoveredSpanID == nil {
                        self?.scheduleClosePopover()
                    }
                },
                onUpdate: { [weak self] in
                    self?.closePopover()
                    self?.parent.onUpdateSpan?(span.id)
                },
                onDetach: { [weak self] in
                    self?.closePopover()
                    self?.parent.onDetachSpan?(span.id)
                },
                onMoveToCaret: canMoveToCaret ? { [weak self] in
                    self?.closePopover()
                    self?.parent.onMoveSpan?(span.id, caretLocation, nil)
                } : nil,
                onNudgeLeft: canNudge ? { [weak self] in
                    self?.closePopover()
                    self?.parent.onMoveSpan?(span.id, nil, -1)
                } : nil,
                onNudgeRight: canNudge ? { [weak self] in
                    self?.closePopover()
                    self?.parent.onMoveSpan?(span.id, nil, 1)
                } : nil
            )

            let hosting = NSHostingController(rootView: content)
            hosting.sizingOptions = [.preferredContentSize]

            let pop: NSPopover
            if let existing = popover, existing.isShown {
                pop = existing
                pop.contentViewController = hosting
            } else {
                pop = NSPopover()
                pop.behavior = .semitransient
                pop.animates = true
                pop.delegate = self
                pop.contentViewController = hosting
                popover = pop
            }
            popoverSpanID = span.id

            // Clamp rect into visible area so the popover stays anchored inside the scroll viewport.
            let clamped = rect.intersection(textView.visibleRect)
            let targetRect = clamped.isNull ? rect : clamped
            pop.show(relativeTo: targetRect, of: textView, preferredEdge: .maxY)
        }

        func popoverDidClose(_ notification: Notification) {
            guard let closing = notification.object as? NSPopover else { return }
            if closing === mentionPopover {
                mentionHintDismissTask?.cancel()
                mentionHintDismissTask = nil
                isPointerInsideMentionHint = false
                mentionPopoverMode = nil
                if let observer = mentionPopoverWindowObserver {
                    NotificationCenter.default.removeObserver(observer)
                    mentionPopoverWindowObserver = nil
                }
                if let observer = mentionHostWindowObserver {
                    NotificationCenter.default.removeObserver(observer)
                    mentionHostWindowObserver = nil
                }
                mentionPopover = nil
                activeMentionQuery = nil
                mentionState.hasManuallyMovedSelection = false
            } else if closing === popover {
                popover = nil
                popoverSpanID = nil
                isPointerInsidePopover = false
            }
        }
    }
}

// MARK: - Custom Drawing NSTextView

final class ProvenanceDrawingNSTextView: NSTextView {
    weak var provenanceCoordinator: ProvenanceTextView.Coordinator?

    private var showsOverlay = false
    private var provenanceSpans: [VariableProvenanceSpan] = []
    private var stalenessBySpanID: [UUID: VariableSpanStaleness] = [:]
    private var hoveredSpanID: UUID?
    private var trackingAreaRef: NSTrackingArea?
    /// Virtual caret position (`0...K`) among `K` co-located empty anchors at `selectedRange.location`.
    var caretAnchorSlot: Int?

    private struct HitTarget {
        let span: VariableProvenanceSpan
        let stackIndex: Int
        let hitRect: NSRect
        let popoverRect: NSRect
    }
    private var hitTargets: [HitTarget] = []

    private struct EmptyAnchorDragState {
        let span: VariableProvenanceSpan
        let stackIndex: Int
        let hitRect: NSRect
        let startPoint: NSPoint
        var isDragging: Bool = false
        var dropUTF16Offset: Int
    }
    private var anchorDragState: EmptyAnchorDragState?

    func emptyAnchorCount(at utf16Offset: Int) -> Int {
        provenanceSpans.reduce(into: 0) { count, span in
            if span.isEmptyAnchor && span.location == utf16Offset {
                count += 1
            }
        }
    }

    func updateOverlay(
        showsOverlay: Bool,
        spans: [VariableProvenanceSpan],
        stalenessBySpanID: [UUID: VariableSpanStaleness],
        forceRedraw: Bool = false
    ) {
        let changed = forceRedraw
            || self.showsOverlay != showsOverlay
            || self.provenanceSpans != spans
            || self.stalenessBySpanID != stalenessBySpanID
        self.showsOverlay = showsOverlay
        self.provenanceSpans = spans
        self.stalenessBySpanID = stalenessBySpanID
        if !showsOverlay {
            provenanceCoordinator?.closePopover()
            hoveredSpanID = nil
            hitTargets = []
        }
        if changed {
            needsDisplay = true
        }
    }

    func setHoveredSpanID(_ id: UUID?) {
        guard hoveredSpanID != id else { return }
        hoveredSpanID = id
        needsDisplay = true
    }

    func characterBoundingRect(atUTF16Location location: Int) -> NSRect {
        guard let layoutManager, let textContainer else {
            return NSRect(x: textContainerOrigin.x, y: textContainerOrigin.y, width: 1, height: 16)
        }
        layoutManager.ensureLayout(for: textContainer)
        let origin = textContainerOrigin
        let length = (string as NSString).length
        let clampedLocation = min(max(0, location), max(0, length - 1))
        guard length > 0 else {
            return NSRect(x: origin.x, y: origin.y, width: 1, height: 16)
        }
        let glyphRange = layoutManager.glyphRange(
            forCharacterRange: NSRange(location: clampedLocation, length: 1),
            actualCharacterRange: nil
        )
        var rect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
        rect.origin.x += origin.x
        rect.origin.y += origin.y
        if rect.height <= 0 { rect.size.height = 16 }
        if rect.width <= 0 { rect.size.width = 1 }
        return rect
    }

    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        if result {
            provenanceCoordinator?.handleFirstResponderChanged(isFirstResponder: true)
        }
        return result
    }

    override func resignFirstResponder() -> Bool {
        let result = super.resignFirstResponder()
        if result {
            provenanceCoordinator?.handleFirstResponderChanged(isFirstResponder: false)
        }
        return result
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaRef {
            removeTrackingArea(trackingAreaRef)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseDown(with event: NSEvent) {
        if showsOverlay, !hitTargets.isEmpty {
            let point = convert(event.locationInWindow, from: nil)
            if let target = hitTargets.first(where: { $0.span.isEmptyAnchor && $0.hitRect.contains(point) }) {
                if provenanceCoordinator?.canMoveSpans != true {
                    // Batch edit: anchors can't move, but a click should still place the caret.
                    window?.makeFirstResponder(self)
                    setSelectedRange(NSRange(location: target.span.location, length: 0))
                    caretAnchorSlot = point.x >= target.hitRect.midX ? target.stackIndex + 1 : target.stackIndex
                    needsDisplay = true
                    return
                }
                anchorDragState = EmptyAnchorDragState(
                    span: target.span,
                    stackIndex: target.stackIndex,
                    hitRect: target.hitRect,
                    startPoint: point,
                    isDragging: false,
                    dropUTF16Offset: target.span.location
                )
                return
            }
        }
        anchorDragState = nil
        super.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        if var drag = anchorDragState {
            let point = convert(event.locationInWindow, from: nil)
            if !drag.isDragging {
                let distance = hypot(point.x - drag.startPoint.x, point.y - drag.startPoint.y)
                if distance >= 4.0 {
                    drag.isDragging = true
                    provenanceCoordinator?.closePopover()
                    NSCursor.closedHand.set()
                }
            }
            if drag.isDragging {
                drag.dropUTF16Offset = utf16OffsetForDrop(at: point)
                anchorDragState = drag
                needsDisplay = true
                return
            }
            anchorDragState = drag
            return
        }
        super.mouseDragged(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        if let drag = anchorDragState {
            anchorDragState = nil
            let point = convert(event.locationInWindow, from: nil)
            if drag.isDragging {
                let dropOffset = utf16OffsetForDrop(at: point)
                needsDisplay = true
                provenanceCoordinator?.handleMoveSpan(drag.span.id, toLocation: dropOffset)
                (anchorCursor(at: point) ?? .iBeam).set()
                return
            }
            // Quick click on an empty anchor: place the caret immediately before (left half)
            // or after (right half) that anchor.
            window?.makeFirstResponder(self)
            setSelectedRange(NSRange(location: drag.span.location, length: 0))
            let afterAnchor = point.x >= drag.hitRect.midX
            caretAnchorSlot = afterAnchor ? (drag.stackIndex + 1) : drag.stackIndex
            needsDisplay = true
            return
        }
        super.mouseUp(with: event)
    }

    private func utf16OffsetForDrop(at point: NSPoint) -> Int {
        let textLength = (string as NSString).length
        guard textLength > 0, let layoutManager, let textContainer else { return 0 }
        layoutManager.ensureLayout(for: textContainer)
        let origin = textContainerOrigin
        let containerPoint = NSPoint(x: point.x - origin.x, y: point.y - origin.y)
        var fraction: CGFloat = 0
        let charIndex = layoutManager.characterIndex(
            for: containerPoint,
            in: textContainer,
            fractionOfDistanceBetweenInsertionPoints: &fraction
        )
        let rawOffset = min(textLength, max(0, charIndex + (fraction >= 0.5 ? 1 : 0)))
        if rawOffset > 0 && rawOffset < textLength {
            let ns = string as NSString
            let composed = ns.rangeOfComposedCharacterSequence(at: rawOffset)
            if composed.location < rawOffset {
                return fraction >= 0.5 ? composed.location + composed.length : composed.location
            }
        }
        return rawOffset
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        guard showsOverlay, !provenanceSpans.isEmpty, anchorDragState == nil else { return }
        let point = convert(event.locationInWindow, from: nil)
        if let target = hitTargets.first(where: { $0.hitRect.contains(point) }) {
            provenanceCoordinator?.handleHoverSpan(target.span, anchorRect: target.popoverRect, in: self)
        } else {
            provenanceCoordinator?.handleHoverSpan(nil, anchorRect: nil, in: self)
        }
        anchorCursor(at: point)?.set()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        guard showsOverlay else { return }
        provenanceCoordinator?.handleMouseExited(in: self)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard showsOverlay, !provenanceSpans.isEmpty,
              let layoutManager, let textContainer else {
            hitTargets = []
            return
        }

        layoutManager.ensureLayout(for: textContainer)
        let origin = textContainerOrigin
        let textLength = (string as NSString).length

        var newTargets: [HitTarget] = []
        newTargets.reserveCapacity(provenanceSpans.count)

        // Track stacked empty anchors sharing the same UTF-16 offset so each gets a clean
        // horizontal slot instead of overlapping.
        var emptyOffsetCounts: [Int: Int] = [:]

        for span in provenanceSpans {
            let staleness = stalenessBySpanID[span.id] ?? .fresh
            let isStale = staleness.isStale
            let isHovered = hoveredSpanID == span.id

            let strokeColor: NSColor = isStale
                ? NSColor.systemOrange.withAlphaComponent(isHovered ? 1.0 : 0.95)
                : NSColor.controlAccentColor.withAlphaComponent(isHovered ? 1.0 : 0.85)
            let hoverFillColor: NSColor = isStale
                ? NSColor.systemOrange.withAlphaComponent(0.16)
                : NSColor.controlAccentColor.withAlphaComponent(0.12)

            if span.isEmptyAnchor {
                guard span.location >= 0, span.location <= textLength else { continue }
                let stackIndex = emptyOffsetCounts[span.location, default: 0]
                emptyOffsetCounts[span.location] = stackIndex + 1

                guard let anchorMetrics = emptyAnchorMetrics(
                    atUTF16Offset: span.location,
                    textLength: textLength,
                    layoutManager: layoutManager,
                    textContainer: textContainer,
                    origin: origin
                ) else { continue }

                // Offset stacked empty anchors slightly to the right so each dot+tick is distinct.
                let x = anchorMetrics.x + CGFloat(stackIndex) * 9.0
                let baselineY = anchorMetrics.bottomY - 1.5
                let dotCenterY = anchorMetrics.topY + 3.0
                let isBeingDragged = anchorDragState?.isDragging == true
                    && anchorDragState?.span.id == span.id

                if isHovered || isBeingDragged {
                    // Hover: the anchor turns into a grab handle (outlined pill + 2×3 grip dots)
                    // so it reads as draggable; paired with the open/closed-hand cursor.
                    drawEmptyAnchorGrabHandle(
                        centerX: x,
                        topY: anchorMetrics.topY,
                        bottomY: anchorMetrics.bottomY,
                        strokeColor: isBeingDragged ? strokeColor.withAlphaComponent(0.45) : strokeColor,
                        fillColor: hoverFillColor
                    )
                } else {
                    // Option 2a: Tiny floating dot above the baseline.
                    let dotDiameter: CGFloat = 4.0
                    let dotRect = NSRect(
                        x: x - dotDiameter / 2.0,
                        y: dotCenterY - dotDiameter / 2.0,
                        width: dotDiameter,
                        height: dotDiameter
                    )
                    strokeColor.setFill()
                    NSBezierPath(ovalIn: dotRect).fill()

                    // Option 2b: Tiny dashed underline tick on the baseline.
                    let tickPath = NSBezierPath()
                    tickPath.move(to: NSPoint(x: x - 3.5, y: baselineY))
                    tickPath.line(to: NSPoint(x: x + 3.5, y: baselineY))
                    tickPath.lineWidth = 1.5
                    let pattern: [CGFloat] = [2.2, 1.5]
                    tickPath.setLineDash(pattern, count: pattern.count, phase: 0)
                    strokeColor.setStroke()
                    tickPath.stroke()
                }

                let popoverRect = NSRect(
                    x: x - 4.0,
                    y: anchorMetrics.topY,
                    width: 8.0,
                    height: max(12.0, anchorMetrics.bottomY - anchorMetrics.topY)
                )
                let hitRect = popoverRect.insetBy(dx: -2.0, dy: -2.0)
                newTargets.append(HitTarget(span: span, stackIndex: stackIndex, hitRect: hitRect, popoverRect: popoverRect))
            } else {
                guard span.location >= 0, span.endLocation <= textLength else { continue }
                let glyphRange = layoutManager.glyphRange(forCharacterRange: span.range, actualCharacterRange: nil)
                guard glyphRange.length > 0 else { continue }

                var lineRects: [NSRect] = []
                layoutManager.enumerateEnclosingRects(
                    forGlyphRange: glyphRange,
                    withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                    in: textContainer
                ) { rect, _ in
                    var shifted = rect
                    shifted.origin.x += origin.x
                    shifted.origin.y += origin.y
                    lineRects.append(shifted)
                }

                for rect in lineRects {
                    if isHovered {
                        hoverFillColor.setFill()
                        NSBezierPath(roundedRect: rect.insetBy(dx: -1.0, dy: 0.0), xRadius: 3, yRadius: 3).fill()
                    }
                    let y = rect.maxY - 1.5
                    let underline = NSBezierPath()
                    underline.move(to: NSPoint(x: rect.minX, y: y))
                    underline.line(to: NSPoint(x: rect.maxX, y: y))
                    underline.lineWidth = isHovered ? 2.0 : 1.5
                    let dash: [CGFloat] = [3.5, 2.0]
                    underline.setLineDash(dash, count: dash.count, phase: 0)
                    strokeColor.setStroke()
                    underline.stroke()

                    newTargets.append(
                        HitTarget(
                            span: span,
                            stackIndex: 0,
                            hitRect: rect.insetBy(dx: -1.0, dy: -2.0),
                            popoverRect: rect
                        )
                    )
                }
            }
        }

        // Visual indicator for virtual caret placement before / between / after empty anchors.
        let selection = selectedRange()
        if selection.length == 0,
           window?.firstResponder === self,
           let anchorCount = emptyOffsetCounts[selection.location],
           anchorCount > 0,
           let anchorMetrics = emptyAnchorMetrics(
                atUTF16Offset: selection.location,
                textLength: textLength,
                layoutManager: layoutManager,
                textContainer: textContainer,
                origin: origin
           ) {
            let slot = min(max(0, caretAnchorSlot ?? 0), anchorCount)
            let indicatorX: CGFloat = slot == 0
                ? anchorMetrics.x - 4.8
                : anchorMetrics.x + CGFloat(slot - 1) * 9.0 + 4.5
            let barRect = NSRect(
                x: indicatorX - 0.9,
                y: anchorMetrics.topY + 1.0,
                width: 1.8,
                height: max(10.0, anchorMetrics.bottomY - anchorMetrics.topY - 2.0)
            )
            NSColor.controlAccentColor.withAlphaComponent(0.9).setFill()
            NSBezierPath(roundedRect: barRect, xRadius: 0.9, yRadius: 0.9).fill()
        }

        // Live drop indicator while dragging an empty anchor to a new offset.
        if let drag = anchorDragState, drag.isDragging,
           let dropMetrics = emptyAnchorMetrics(
                atUTF16Offset: drag.dropUTF16Offset,
                textLength: textLength,
                layoutManager: layoutManager,
                textContainer: textContainer,
                origin: origin
           ) {
            let dropLine = NSRect(
                x: dropMetrics.x - 1.25,
                y: dropMetrics.topY,
                width: 2.5,
                height: max(14.0, dropMetrics.bottomY - dropMetrics.topY)
            )
            NSColor.controlAccentColor.setFill()
            NSBezierPath(roundedRect: dropLine, xRadius: 1.25, yRadius: 1.25).fill()

            let label = drag.span.variableToken as NSString
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedSystemFont(ofSize: 10, weight: .semibold),
                .foregroundColor: NSColor.white,
            ]
            let size = label.size(withAttributes: attrs)
            let pillWidth = size.width + 8
            let pillHeight = size.height + 4
            let pillX = min(max(4, dropMetrics.x - pillWidth / 2), max(4, bounds.width - pillWidth - 4))
            let pillY = max(2, dropMetrics.topY - pillHeight - 2)
            let pillRect = NSRect(x: pillX, y: pillY, width: pillWidth, height: pillHeight)
            NSColor.controlAccentColor.setFill()
            NSBezierPath(roundedRect: pillRect, xRadius: 4, yRadius: 4).fill()
            label.draw(at: NSPoint(x: pillRect.minX + 4, y: pillRect.minY + 2), withAttributes: attrs)
        }

        hitTargets = newTargets
    }

    private func drawEmptyAnchorGrabHandle(
        centerX x: CGFloat,
        topY: CGFloat,
        bottomY: CGFloat,
        strokeColor: NSColor,
        fillColor: NSColor
    ) {
        let height = max(12.0, bottomY - topY)
        let pillRect = NSRect(x: x - 4.5, y: topY + 0.5, width: 9.0, height: height - 1.0)
        let pill = NSBezierPath(roundedRect: pillRect, xRadius: 3, yRadius: 3)
        fillColor.setFill()
        pill.fill()
        pill.lineWidth = 1.0
        strokeColor.withAlphaComponent(strokeColor.alphaComponent * 0.7).setStroke()
        pill.stroke()

        let dotDiameter: CGFloat = 1.7
        let rowSpacing: CGFloat = 3.2
        let columnOffset: CGFloat = 1.6
        let midY = pillRect.midY
        strokeColor.setFill()
        for row in -1...1 {
            let cy = midY + CGFloat(row) * rowSpacing
            for cx in [x - columnOffset, x + columnOffset] {
                NSBezierPath(ovalIn: NSRect(
                    x: cx - dotDiameter / 2,
                    y: cy - dotDiameter / 2,
                    width: dotDiameter,
                    height: dotDiameter
                )).fill()
            }
        }
    }

    /// Open hand over a draggable empty anchor, closed hand while dragging one; `nil` leaves the
    /// text view's normal I-beam handling alone.
    private func anchorCursor(at point: NSPoint) -> NSCursor? {
        guard showsOverlay else { return nil }
        if anchorDragState?.isDragging == true { return .closedHand }
        guard provenanceCoordinator?.canMoveSpans == true,
              hitTargets.contains(where: { $0.span.isEmptyAnchor && $0.hitRect.contains(point) }) else {
            return nil
        }
        return .openHand
    }

    override func cursorUpdate(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let cursor = anchorCursor(at: point) {
            cursor.set()
        } else {
            super.cursorUpdate(with: event)
        }
    }

    private struct AnchorMetrics {
        let x: CGFloat
        let topY: CGFloat
        let bottomY: CGFloat
    }

    private func emptyAnchorMetrics(
        atUTF16Offset offset: Int,
        textLength: Int,
        layoutManager: NSLayoutManager,
        textContainer: NSTextContainer,
        origin: NSPoint
    ) -> AnchorMetrics? {
        let defaultLineHeight = layoutManager.defaultLineHeight(for: font ?? NSFont.preferredFont(forTextStyle: .body))
        let padding = textContainer.lineFragmentPadding

        if textLength == 0 {
            let extra = layoutManager.extraLineFragmentRect
            if extra.height > 0 {
                return AnchorMetrics(
                    x: origin.x + extra.minX + padding + 3.0,
                    topY: origin.y + extra.minY,
                    bottomY: origin.y + extra.maxY
                )
            }
            return AnchorMetrics(
                x: origin.x + padding + 3.0,
                topY: origin.y,
                bottomY: origin.y + defaultLineHeight
            )
        }

        let glyphCount = layoutManager.numberOfGlyphs
        guard glyphCount > 0 else {
            let extra = layoutManager.extraLineFragmentRect
            if extra.height > 0 {
                return AnchorMetrics(
                    x: origin.x + extra.minX + padding + 3.0,
                    topY: origin.y + extra.minY,
                    bottomY: origin.y + extra.maxY
                )
            }
            return AnchorMetrics(
                x: origin.x + padding + 3.0,
                topY: origin.y,
                bottomY: origin.y + defaultLineHeight
            )
        }

        if offset < textLength {
            let glyphIndex = layoutManager.glyphIndexForCharacter(at: offset)
            if glyphIndex < glyphCount {
                let lineRect = layoutManager.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: nil)
                let glyphLoc = layoutManager.location(forGlyphAt: glyphIndex)
                return AnchorMetrics(
                    x: origin.x + lineRect.minX + glyphLoc.x,
                    topY: origin.y + lineRect.minY,
                    bottomY: origin.y + lineRect.maxY
                )
            }
        }

        // Offset is at end of text (or past the last drawable glyph).
        let ns = string as NSString
        if ns.character(at: textLength - 1) == 0x0A { // '\n'
            let extra = layoutManager.extraLineFragmentRect
            if extra.height > 0 {
                return AnchorMetrics(
                    x: origin.x + extra.minX + padding + 3.0,
                    topY: origin.y + extra.minY,
                    bottomY: origin.y + extra.maxY
                )
            }
        }

        let lastGlyphIndex = layoutManager.glyphIndexForCharacter(at: textLength - 1)
        guard lastGlyphIndex < glyphCount else {
            return AnchorMetrics(
                x: origin.x + padding + 3.0,
                topY: origin.y,
                bottomY: origin.y + defaultLineHeight
            )
        }
        let lineRect = layoutManager.lineFragmentRect(forGlyphAt: lastGlyphIndex, effectiveRange: nil)
        let glyphRect = layoutManager.boundingRect(
            forGlyphRange: NSRange(location: lastGlyphIndex, length: 1),
            in: textContainer
        )
        return AnchorMetrics(
            x: origin.x + max(lineRect.minX + padding, glyphRect.maxX) + 1.5,
            topY: origin.y + lineRect.minY,
            bottomY: origin.y + lineRect.maxY
        )
    }
}

// MARK: - Hover Popover Card

private struct VariableProvenanceHoverCard: View {
    static let cardWidth: CGFloat = 300

    let span: VariableProvenanceSpan
    let staleness: VariableSpanStaleness
    var canMoveToCaret: Bool = false
    let onHoverChanged: (Bool) -> Void
    let onUpdate: () -> Void
    let onDetach: () -> Void
    var onMoveToCaret: (() -> Void)? = nil
    var onNudgeLeft: (() -> Void)? = nil
    var onNudgeRight: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(span.variableToken)
                    .font(.system(.caption, design: .monospaced).weight(.semibold))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(
                        (staleness.isStale ? Color.orange : Color.accentColor).opacity(0.14),
                        in: RoundedRectangle(cornerRadius: 4)
                    )

                if staleness.isStale {
                    Label("Stale", systemImage: "arrow.triangle.2.circlepath")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.orange)
                } else if span.isEmptyAnchor {
                    Text("Empty anchor")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Up to date")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)
            }

            if let templateName = span.templateName, !templateName.isEmpty {
                Text("From template “\(templateName)”")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if !span.prefix.isEmpty || !span.suffix.isEmpty {
                FlowLayout(spacing: 4) {
                    if !span.prefix.isEmpty {
                        Text("Prefix: “\(span.prefix)”")
                    }
                    if !span.suffix.isEmpty {
                        Text("Suffix: “\(span.suffix)”")
                    }
                }
                .font(.caption2)
                .foregroundStyle(.tertiary)
            }

            switch staleness {
            case .fresh:
                if span.isEmptyAnchor {
                    Text("Will expand here automatically when re-processed with data. Drag the anchor dot or use ←/→ arrow keys to type before or after it.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            case .stale(_, let newRenderedText):
                VStack(alignment: .leading, spacing: 2) {
                    if !span.renderedText.isEmpty {
                        Text(span.renderedText)
                            .font(.caption)
                            .strikethrough()
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text(newRenderedText.isEmpty ? String(localized: "(will clear)") : newRenderedText)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
            case .staleNeedsAsyncLookup:
                Text("GPS coordinates changed — update to reverse-geocode the new location.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            case .staleUpstreamField:
                Text("A referenced field has stale variables — update to refresh both.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Wraps so long localized titles ("An Textcursor verschieben", …) move to a second
            // row instead of overflowing the fixed card width.
            FlowLayout(spacing: 6) {
                if staleness.isStale {
                    Button("Update") {
                        onUpdate()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }

                if span.isEmptyAnchor, let onNudgeLeft, let onNudgeRight {
                    Button {
                        onNudgeLeft()
                    } label: {
                        Image(systemName: "arrow.left")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Move anchor left (or swap order with previous anchor)")
                    .accessibilityLabel("Move anchor left")

                    Button {
                        onNudgeRight()
                    } label: {
                        Image(systemName: "arrow.right")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Move anchor right (or swap order with next anchor)")
                    .accessibilityLabel("Move anchor right")
                }

                if canMoveToCaret, let onMoveToCaret {
                    Button("Move to Caret") {
                        onMoveToCaret()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Move this empty anchor to the current text cursor position")
                }

                Button(span.isEmptyAnchor ? "Remove Anchor" : "Detach") {
                    onDetach()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(span.isEmptyAnchor
                      ? "Remove this empty variable anchor"
                      : "Keep the text as manual text and stop tracking this variable")
            }
        }
        .padding(10)
        // A fixed width (not min/max) matters: NSHostingController sizes the popover from the
        // ideal size, and under an unconstrained proposal wrapping Text reports its one-line
        // height — a max-width frame then clamps the width without re-measuring the height,
        // so multi-line content was clipped at the bottom.
        .frame(width: Self.cardWidth, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .onHover(perform: onHoverChanged)
    }
}
