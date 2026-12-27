import Foundation

/// A node in a PhotoMechanic-style structured keywords tree.
///
/// - `keyword` nodes are real IPTC keywords; their `name` is written verbatim.
/// - `container` nodes (`[Bracketed]` in the source file) are organizational
///   headers and are never applied as keywords. They group their children.
/// - `synonyms` are extra strings attached to this node; in PhotoMechanic these
///   appear as `{synonym}` lines under the parent keyword.
/// - `relatedKeywords` are extra IPTC keywords attached to this node; these
///   appear as `#keyword` lines under the parent keyword.
/// - `title` is an optional role/job title attached to a Person Shown node;
///   this appears as an `@title` line under the parent node.
nonisolated struct StructuredKeyword: Identifiable, Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case keyword
        case container
    }

    let id: UUID
    let name: String
    let kind: Kind
    let title: String?
    let synonyms: [String]
    let relatedKeywords: [String]
    let children: [StructuredKeyword]

    init(
        id: UUID = UUID(),
        name: String,
        kind: Kind,
        title: String? = nil,
        synonyms: [String] = [],
        relatedKeywords: [String] = [],
        children: [StructuredKeyword] = []
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.title = Self.sanitizedTitle(title)
        self.synonyms = synonyms
        self.relatedKeywords = relatedKeywords
        self.children = children
    }

    /// Normalizes an optional person title to a single trimmed line so embedded line breaks
    /// cannot break the line-oriented PhotoMechanic structured-list format.
    static func sanitizedTitle(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let singleLine = raw
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return singleLine.isEmpty ? nil : singleLine
    }

    var isContainer: Bool { kind == .container }
    var isKeyword: Bool { kind == .keyword }
    var hasChildren: Bool { !children.isEmpty }
}
