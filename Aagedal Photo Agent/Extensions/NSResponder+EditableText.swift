import AppKit

extension NSResponder {
    /// Returns true only for editable text input responders, excluding read-only selectable
    /// `NSTextView` instances (such as `.textSelection(.enabled)` labels).
    @MainActor
    static func isEditableTextInput(_ responder: NSResponder?) -> Bool {
        (responder as? NSText)?.isEditable == true
            || (responder as? NSTextField)?.isEditable == true
    }
}
