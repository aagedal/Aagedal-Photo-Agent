import Foundation

/// How dictated text joins the text around the cursor.
nonisolated enum DictationInsertion {
    /// `dictated`, trimmed, with a space before it when it would otherwise run into the previous
    /// word, and a space after it when it would run into the next one (not before punctuation).
    static func spaced(_ dictated: String, into text: String, at selection: NSRange) -> String {
        let trimmed = dictated.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let utf16 = text.utf16
        let start = max(0, min(selection.location, utf16.count))
        let end = max(start, min(selection.location + selection.length, utf16.count))
        let before = start > 0 ? character(in: text, endingAt: start) : nil
        let after = end < utf16.count ? character(in: text, startingAt: end) : nil

        var result = trimmed
        if let before, !before.isWhitespace, !before.isNewline { result = " " + result }
        if let after, !after.isWhitespace, !after.isNewline, !trailingPunctuation.contains(after) {
            result += " "
        }
        return result
    }

    /// Characters that attach to the word before them, so no space goes in front of them.
    private static let trailingPunctuation: Set<Character> = [".", ",", ";", ":", "!", "?", ")", "]", "}", "»", "”", "’"]

    private static func character(in text: String, endingAt utf16Offset: Int) -> Character? {
        guard let index = String.Index(utf16Offset: utf16Offset, in: text).samePosition(in: text),
              index > text.startIndex else { return nil }
        return text[text.index(before: index)]
    }

    private static func character(in text: String, startingAt utf16Offset: Int) -> Character? {
        guard let index = String.Index(utf16Offset: utf16Offset, in: text).samePosition(in: text),
              index < text.endIndex else { return nil }
        return text[index]
    }
}
