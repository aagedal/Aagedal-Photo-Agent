import Foundation

/// Active `{…` variable autocomplete trigger at the caret inside a template value field.
nonisolated struct TemplateVariableAutocompleteContext: Equatable, Sendable {
    /// UTF-16 range covering the opening `{`, the typed query, and any immediately-following `}`.
    let replacementRange: NSRange
    /// Text typed after `{` up to the caret.
    let query: String
    /// UTF-16 location of the opening `{` (used to track Escape dismissals for this trigger).
    let triggerLocation: Int
}

/// Pure trigger detection, ranking, and insertion logic for live `{` variable autocomplete
/// in `TemplateEditorView`.
enum TemplateVariableAutocomplete {
    /// Detects an active `{query` trigger immediately before a collapsed caret (`selection.length == 0`).
    /// Returns `nil` for non-collapsed selections, JSON-structured values, or when whitespace / `}`
    /// appears between the caret and any preceding `{`.
    static func context(in text: String, selection: NSRange) -> TemplateVariableAutocompleteContext? {
        guard selection.length == 0 else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("[{") || trimmed.hasPrefix("{\"") {
            return nil
        }

        let nsText = text as NSString
        let length = nsText.length
        guard selection.location >= 0, selection.location <= length else { return nil }

        let openBrace: unichar = 0x7B   // '{'
        let closeBrace: unichar = 0x7D  // '}'

        var scan = selection.location
        while scan > 0 {
            scan -= 1
            let ch = nsText.character(at: scan)
            if ch == closeBrace {
                return nil
            }
            if let scalar = UnicodeScalar(ch), CharacterSet.whitespacesAndNewlines.contains(scalar) {
                return nil
            }
            if ch == openBrace {
                let queryRange = NSRange(location: scan + 1, length: selection.location - (scan + 1))
                let query = nsText.substring(with: queryRange)
                var replaceEnd = selection.location
                // If the caret sits inside an already-closed `{variable}`, scan forward to its
                // closing `}` (stopping before whitespace or another `{`) so accepting replaces
                // the full token cleanly instead of leaving trailing characters behind.
                var forward = selection.location
                while forward < length {
                    let fch = nsText.character(at: forward)
                    if fch == closeBrace {
                        replaceEnd = forward + 1
                        break
                    }
                    if fch == openBrace {
                        break
                    }
                    if let scalar = UnicodeScalar(fch), CharacterSet.whitespacesAndNewlines.contains(scalar) {
                        break
                    }
                    forward += 1
                }
                return TemplateVariableAutocompleteContext(
                    replacementRange: NSRange(location: scan, length: replaceEnd - scan),
                    query: query,
                    triggerLocation: scan
                )
            }
        }
        return nil
    }

    /// Returns ranked variable suggestions from `VariableCatalog.all` matching `query`
    /// and compatible with `fieldKey`.
    static func suggestions(for query: String, fieldKey: String) -> [VariableDefinition] {
        let compatible = VariableCatalog.all.filter { item in
            if item.variable == VoiceMemoTranscriptVariablePolicy.token {
                return VoiceMemoTranscriptVariablePolicy.isCompatible(templateFieldKey: fieldKey)
            }
            return true
        }

        let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedQuery.isEmpty else {
            return compatible
        }

        var ranked: [(rank: Int, order: Int, item: VariableDefinition)] = []
        ranked.reserveCapacity(compatible.count)

        for (order, item) in compatible.enumerated() {
            guard let rank = matchRank(item: item, query: normalizedQuery) else { continue }
            ranked.append((rank, order, item))
        }

        ranked.sort { lhs, rhs in
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            return lhs.order < rhs.order
        }
        return ranked.map(\.item)
    }

    /// Replaces `context.replacementRange` in `text` with `variable` and returns the updated text
    /// plus the ideal next selection (selecting `FORMAT` inside `{date:FORMAT}`, or placing the
    /// caret immediately after the inserted token).
    static func applying(
        _ variable: String,
        to text: String,
        context: TemplateVariableAutocompleteContext
    ) -> (text: String, newSelection: NSRange) {
        let nsText = text as NSString
        let clampedStart = min(max(0, context.replacementRange.location), nsText.length)
        let clampedLength = min(max(0, context.replacementRange.length), nsText.length - clampedStart)
        let safeRange = NSRange(location: clampedStart, length: clampedLength)

        let updated = nsText.replacingCharacters(in: safeRange, with: variable)
        if variable == "{date:FORMAT}" {
            // Highlight FORMAT so the user can immediately type a custom date pattern.
            let formatOffset = clampedStart + ("{date:" as NSString).length
            let formatLength = ("FORMAT" as NSString).length
            return (updated, NSRange(location: formatOffset, length: formatLength))
        }
        let caret = clampedStart + (variable as NSString).length
        return (updated, NSRange(location: caret, length: 0))
    }

    private static func matchRank(item: VariableDefinition, query: String) -> Int? {
        let tokenLower = item.variable.lowercased()
        let innerToken = tokenLower.trimmingCharacters(in: CharacterSet(charactersIn: "{}()"))

        // 0: exact inner match (e.g. "persons" -> "{persons}")
        if innerToken == query {
            return 0
        }
        // 1: inner token prefix (e.g. "per" -> "{persons}", "{persons:titleFirst}")
        if innerToken.hasPrefix(query) {
            return 1
        }
        // 2: segment after ':' prefix (e.g. "city" -> "{field:city}", "{gps:city}"; "titlef" -> "{persons:titleFirst}")
        if let colonIndex = innerToken.firstIndex(of: ":") {
            let suffix = String(innerToken[innerToken.index(after: colonIndex)...])
            if suffix == query {
                return 2
            }
            if suffix.hasPrefix(query) {
                return 3
            }
        }
        // 4: inner token substring (e.g. "title" -> "{persons:titleFirst}", "{field:title}")
        if innerToken.contains(query) {
            return 4
        }
        // 5: description or category match (e.g. "headline" -> "{field:title}", "voice" -> "{voiceMemoTranscript}")
        if item.description.lowercased().contains(query) || item.category.lowercased().contains(query) {
            return 5
        }
        return nil
    }
}
