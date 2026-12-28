import Foundation

/// Serialises a `[StructuredKeyword]` tree back into the PhotoMechanic-style
/// tab-indented text format consumed by `StructuredKeywordParser`. Round-trip
/// (`parse → serialize → parse`) preserves names, kinds, synonyms, and order.
enum StructuredKeywordSerializer {
    /// Emits the tree as a `\n`-joined text file. A trailing newline is included
    /// when the tree is non-empty so editors that strip-trailing-newline don't
    /// disturb the last line on save.
    static func serialize(_ roots: [StructuredKeyword]) -> String {
        var lines: [String] = []
        for root in roots {
            emit(root, depth: 0, into: &lines)
        }
        return lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
    }

    private static func sanitizedSingleLine(_ value: String) -> String {
        value.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func emit(_ node: StructuredKeyword, depth: Int, into lines: inout [String]) {
        let trimmedName = sanitizedSingleLine(node.name)
        guard !trimmedName.isEmpty else {
            // Never emit a bare `[]` (which parses back as a literal keyword named "[]")
            // or a blank line (which silently reparents children under the previous sibling).
            for child in node.children {
                emit(child, depth: depth, into: &lines)
            }
            return
        }
        let indent = String(repeating: "\t", count: depth)
        let header: String
        switch node.kind {
        case .keyword:
            header = escapedKeywordName(trimmedName)
        case .container:
            header = "[\(trimmedName)]"
        }
        lines.append(indent + header)

        let childIndent = String(repeating: "\t", count: depth + 1)
        if node.isKeyword, let title = StructuredKeyword.sanitizedTitle(node.title) {
            lines.append(childIndent + "@\(title)")
        }
        for synonym in node.synonyms {
            let clean = sanitizedSingleLine(synonym)
            guard !clean.isEmpty else { continue }
            lines.append(childIndent + "{\(clean)}")
        }
        for relatedKeyword in node.relatedKeywords {
            let clean = sanitizedSingleLine(relatedKeyword)
            guard !clean.isEmpty else { continue }
            lines.append(childIndent + "#\(clean)")
        }
        for child in node.children {
            emit(child, depth: depth + 1, into: &lines)
        }
    }

    /// A keyword whose name starts with a line marker (`#` related keyword, `{` synonym,
    /// `[` container, `@` title) or the escape itself is written with a leading backslash,
    /// so a node such as `#MeToo` or `@handle` reloads as a keyword.
    static func escapedKeywordName(_ name: String) -> String {
        guard let first = name.first, StructuredKeywordParser.escapableLeadingCharacters.contains(first) else {
            return name
        }
        return "\\" + name
    }
}
