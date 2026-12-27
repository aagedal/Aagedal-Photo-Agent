import Foundation

nonisolated enum InlineMentionTriggerKind: String, Codable, Hashable, Sendable {
    case person
    case keyword

    var triggerCharacter: Character {
        switch self {
        case .person: return "@"
        case .keyword: return "#"
        }
    }
}

nonisolated struct InlineMentionQuery: Equatable, Hashable, Sendable {
    let kind: InlineMentionTriggerKind
    /// UTF-16 range covering the trigger character (`@` or `#`) through the caret.
    let triggerRange: NSRange
    /// Text typed after the trigger character (never contains whitespace).
    let query: String
}

nonisolated struct InlineMentionCandidate: Hashable, Sendable {
    let kind: InlineMentionTriggerKind
    let canonicalValue: String
    let title: String?
    let synonyms: [String]
    /// Lower values rank higher when match quality and memory scores tie.
    let sourcePriority: Int
    let sourceLabel: String
    let originalOrder: Int

    init(
        kind: InlineMentionTriggerKind,
        canonicalValue: String,
        title: String? = nil,
        synonyms: [String] = [],
        sourcePriority: Int,
        sourceLabel: String,
        originalOrder: Int = 0
    ) {
        self.kind = kind
        self.canonicalValue = canonicalValue
        let trimmedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.title = (trimmedTitle?.isEmpty == false) ? trimmedTitle : nil
        self.synonyms = synonyms
        self.sourcePriority = sourcePriority
        self.sourceLabel = sourceLabel
        self.originalOrder = originalOrder
    }
}

nonisolated enum InlineMentionConfirmAction: Equatable, Sendable {
    /// Space: replace inline with name/keyword + trailing space; do NOT mutate Person Shown / Keywords.
    case space
    /// Return / Click: deliberate confirm — replace inline (title-first for people) AND add to metadata.
    case enter
    /// Tab: for people, insert title only (falling back to name if untitled); for keywords, insert keyword without trailing space; do NOT mutate metadata.
    case tab
}

nonisolated struct InlineMentionMatch: Identifiable, Hashable, Sendable {
    let id: String
    let kind: InlineMentionTriggerKind
    let canonicalValue: String
    let title: String?
    let sourceLabel: String
    let matchedByTitle: Bool

    func insertionText(for action: InlineMentionConfirmAction) -> String {
        switch (kind, action) {
        case (.person, .space):
            return "\(canonicalValue) "
        case (.person, .enter):
            if let title, !title.isEmpty {
                return "\(title) \(canonicalValue)"
            }
            return canonicalValue
        case (.person, .tab):
            if let title, !title.isEmpty {
                return title
            }
            return canonicalValue
        case (.keyword, .space):
            return "\(canonicalValue) "
        case (.keyword, .enter), (.keyword, .tab):
            return canonicalValue
        }
    }

    func addsToMetadata(for action: InlineMentionConfirmAction) -> Bool {
        action == .enter
    }
}

nonisolated struct InlineMentionMemoryScore: Codable, Equatable, Hashable, Sendable {
    var count: Int
    var lastUsed: Date
}

/// Pure, deterministic inline `@person` and `#keyword` query parsing and candidate ranking
/// for Description and Extended Description editing.
nonisolated enum InlineMentionService {
    private static let allowedPrecedingPunctuation: Set<Character> = [
        "(", "[", "{", "\"", "'", "“", "‘", "«", "-", "—", "–", "/", ":"
    ]

    /// Detects an active single-word `@query` or `#query` immediately before `caretUTF16`.
    /// Returns `nil` when the caret is after whitespace, inside an email/word (like `a@b.com`
    /// or `C#`), or out of bounds.
    static func activeQuery(in text: String, caretUTF16: Int) -> InlineMentionQuery? {
        let nsText = text as NSString
        guard caretUTF16 > 0, caretUTF16 <= nsText.length else { return nil }

        let prefixString = nsText.substring(with: NSRange(location: 0, length: caretUTF16))
        guard !prefixString.isEmpty else { return nil }

        // Walk backwards until whitespace or newline.
        var tokenStartIndex = prefixString.endIndex
        while tokenStartIndex > prefixString.startIndex {
            let prev = prefixString.index(before: tokenStartIndex)
            let ch = prefixString[prev]
            if ch.isWhitespace || ch.isNewline {
                break
            }
            tokenStartIndex = prev
        }

        // Allow leading opening punctuation directly before `@` or `#` (e.g. `(@jonas` or `"#oslo`).
        while tokenStartIndex < prefixString.endIndex {
            let ch = prefixString[tokenStartIndex]
            if ch == "@" || ch == "#" {
                break
            }
            if allowedPrecedingPunctuation.contains(ch) {
                tokenStartIndex = prefixString.index(after: tokenStartIndex)
            } else {
                // Non-punctuation character before `@`/`#` (e.g. `user@example.com` or `C#`): do not trigger.
                return nil
            }
        }

        guard tokenStartIndex < prefixString.endIndex else { return nil }
        let triggerChar = prefixString[tokenStartIndex]
        let kind: InlineMentionTriggerKind
        switch triggerChar {
        case "@": kind = .person
        case "#": kind = .keyword
        default: return nil
        }

        // Verify character immediately before trigger is absent, whitespace, newline, or opening punctuation.
        if tokenStartIndex > prefixString.startIndex {
            let beforeTrigger = prefixString[prefixString.index(before: tokenStartIndex)]
            let validBoundary = beforeTrigger.isWhitespace
                || beforeTrigger.isNewline
                || allowedPrecedingPunctuation.contains(beforeTrigger)
            guard validBoundary else { return nil }
        }

        let queryStart = prefixString.index(after: tokenStartIndex)
        let query = String(prefixString[queryStart..<prefixString.endIndex])
        let tokenUTF16Location = prefixString.utf16.distance(from: prefixString.startIndex, to: tokenStartIndex)
        let triggerRange = NSRange(location: tokenUTF16Location, length: caretUTF16 - tokenUTF16Location)

        return InlineMentionQuery(kind: kind, triggerRange: triggerRange, query: query)
    }

    static func normalized(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    /// Merges candidates across sources, filters by `query` (names/keywords always ahead of
    /// person title-only matches), boosts previously selected choices from `memoryScores`,
    /// and returns up to `limit` matches.
    static func rank(
        kind: InlineMentionTriggerKind,
        query: String,
        candidates: [InlineMentionCandidate],
        memoryScores: [String: InlineMentionMemoryScore] = [:],
        limit: Int = 8
    ) -> [InlineMentionMatch] {
        guard limit > 0 else { return [] }

        // 1) Deduplicate & merge across sources so higher-priority sources (like "On photo")
        // inherit optional title and synonyms from Structured Person Shown.
        struct Merged {
            var canonicalValue: String
            var title: String?
            var synonyms: [String]
            var sourcePriority: Int
            var sourceLabel: String
            var originalOrder: Int
        }

        var mergedByKey: [String: Merged] = [:]
        var keysInOrder: [String] = []

        for (index, candidate) in candidates.enumerated() where candidate.kind == kind {
            let display = candidate.canonicalValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !display.isEmpty else { continue }
            let key = normalized(display)
            guard !key.isEmpty else { continue }

            if var existing = mergedByKey[key] {
                if candidate.sourcePriority < existing.sourcePriority {
                    existing.sourcePriority = candidate.sourcePriority
                    existing.sourceLabel = candidate.sourceLabel
                    existing.canonicalValue = display
                    existing.originalOrder = min(existing.originalOrder, candidate.originalOrder)
                }
                if existing.title == nil, let title = candidate.title {
                    existing.title = title
                }
                for synonym in candidate.synonyms {
                    if !existing.synonyms.contains(where: { normalized($0) == normalized(synonym) }) {
                        existing.synonyms.append(synonym)
                    }
                }
                mergedByKey[key] = existing
            } else {
                mergedByKey[key] = Merged(
                    canonicalValue: display,
                    title: candidate.title,
                    synonyms: candidate.synonyms,
                    sourcePriority: candidate.sourcePriority,
                    sourceLabel: candidate.sourceLabel,
                    originalOrder: candidate.originalOrder == 0 ? index : candidate.originalOrder
                )
                keysInOrder.append(key)
            }
        }

        let needle = normalized(query)

        struct Scored {
            let key: String
            let merged: Merged
            /// 0 = name/keyword match (or unfiltered), 1 = title-only match.
            let matchClass: Int
            /// Finer tier within matchClass: 0 = full prefix, 1 = word prefix, 2 = substring/synonym.
            let matchTier: Int
            let memoryCount: Int
            let memoryLastUsed: Date
        }

        var scored: [Scored] = []
        scored.reserveCapacity(keysInOrder.count)

        for key in keysInOrder {
            guard let item = mergedByKey[key] else { continue }
            let memory = needle.isEmpty ? nil : memoryScores[key]

            if needle.isEmpty {
                scored.append(Scored(
                    key: key,
                    merged: item,
                    matchClass: 0,
                    matchTier: 0,
                    memoryCount: 0,
                    memoryLastUsed: .distantPast
                ))
                continue
            }

            let words = key.split(whereSeparator: { $0.isWhitespace || $0 == "-" || $0 == "/" })
            if key.hasPrefix(needle) {
                scored.append(Scored(
                    key: key,
                    merged: item,
                    matchClass: 0,
                    matchTier: 0,
                    memoryCount: memory?.count ?? 0,
                    memoryLastUsed: memory?.lastUsed ?? .distantPast
                ))
            } else if words.contains(where: { $0.hasPrefix(needle) }) {
                scored.append(Scored(
                    key: key,
                    merged: item,
                    matchClass: 0,
                    matchTier: 1,
                    memoryCount: memory?.count ?? 0,
                    memoryLastUsed: memory?.lastUsed ?? .distantPast
                ))
            } else if key.contains(needle) || item.synonyms.contains(where: { normalized($0).contains(needle) }) {
                scored.append(Scored(
                    key: key,
                    merged: item,
                    matchClass: 0,
                    matchTier: 2,
                    memoryCount: memory?.count ?? 0,
                    memoryLastUsed: memory?.lastUsed ?? .distantPast
                ))
            } else if kind == .person, let title = item.title {
                let normalizedTitle = normalized(title)
                let titleWords = normalizedTitle.split(whereSeparator: { $0.isWhitespace || $0 == "-" || $0 == "/" })
                if normalizedTitle.hasPrefix(needle) || titleWords.contains(where: { $0.hasPrefix(needle) }) {
                    scored.append(Scored(
                        key: key,
                        merged: item,
                        matchClass: 1,
                        matchTier: 0,
                        memoryCount: memory?.count ?? 0,
                        memoryLastUsed: memory?.lastUsed ?? .distantPast
                    ))
                } else if normalizedTitle.contains(needle) {
                    scored.append(Scored(
                        key: key,
                        merged: item,
                        matchClass: 1,
                        matchTier: 1,
                        memoryCount: memory?.count ?? 0,
                        memoryLastUsed: memory?.lastUsed ?? .distantPast
                    ))
                }
            }
        }

        scored.sort { lhs, rhs in
            // 1. Names/keywords always precede title-only matches.
            if lhs.matchClass != rhs.matchClass { return lhs.matchClass < rhs.matchClass }
            // 2. Learned prefix memory boosts preferred picks within the same match class.
            if lhs.memoryCount != rhs.memoryCount { return lhs.memoryCount > rhs.memoryCount }
            if lhs.memoryCount > 0, lhs.memoryLastUsed != rhs.memoryLastUsed {
                return lhs.memoryLastUsed > rhs.memoryLastUsed
            }
            // 3. Tighter textual match (full prefix → word prefix → substring/synonym).
            if lhs.matchTier != rhs.matchTier { return lhs.matchTier < rhs.matchTier }
            // 4. Source priority (On photo → Mission → Structured → Quick list → Known People / Folder).
            if lhs.merged.sourcePriority != rhs.merged.sourcePriority {
                return lhs.merged.sourcePriority < rhs.merged.sourcePriority
            }
            // 5. Deterministic source order / alphabetical tie break.
            if lhs.merged.originalOrder != rhs.merged.originalOrder {
                return lhs.merged.originalOrder < rhs.merged.originalOrder
            }
            return lhs.key < rhs.key
        }

        return scored.prefix(limit).map { entry in
            InlineMentionMatch(
                id: "\(kind.rawValue):\(entry.key)",
                kind: kind,
                canonicalValue: entry.merged.canonicalValue,
                title: entry.merged.title,
                sourceLabel: entry.merged.sourceLabel,
                matchedByTitle: entry.matchClass == 1
            )
        }
    }
}
