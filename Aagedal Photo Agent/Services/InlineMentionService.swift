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
    /// Optional ancestor breadcrumb in the structured tree (e.g. `"sport › fotball"` or `"ulykke › brann"`).
    let contextPath: String?
    /// Exact structured expansion values for this node's tree path (used on Enter to tag the right branch).
    let expansionValues: [String]?
    let relatedKeywords: [String]
    let categoryKeywords: [String]
    /// Explicit `@` shortcut codes that match this candidate (e.g. `"1"` for Folder Priority slot 1,
    /// `"f1"` for confirmed face #1, `"vg7"` / `"h7"` for jersey #7, `"lr"` / `"all"` for all faces).
    let shortcutCodes: [String]
    /// Compact badge shown on the mention row (e.g. `"1"`, `"F1"`, `"vg7"`, `"L→R"`).
    let slotBadge: String?
    /// When non-nil, confirming with Enter tags all of these names in Person Shown instead of
    /// treating `canonicalValue` as a single person name (used by `@lr` / `@all`).
    let metadataPersonNames: [String]?
    /// When true, this candidate only surfaces when a non-empty query matches one of its `shortcutCodes`
    /// (used by `@lr` / `@all` so empty `@` stays focused on individual people).
    let isCodeTriggeredOnly: Bool
    /// Also listed for an empty query, although typed text only matches its codes (the "everyone
    /// in the photo" row).
    let isListedWithoutQuery: Bool
    /// Lower values rank higher when match quality and memory scores tie.
    let sourcePriority: Int
    let sourceLabel: String
    let originalOrder: Int

    init(
        kind: InlineMentionTriggerKind,
        canonicalValue: String,
        title: String? = nil,
        synonyms: [String] = [],
        contextPath: String? = nil,
        expansionValues: [String]? = nil,
        relatedKeywords: [String] = [],
        categoryKeywords: [String] = [],
        shortcutCodes: [String] = [],
        slotBadge: String? = nil,
        metadataPersonNames: [String]? = nil,
        isCodeTriggeredOnly: Bool = false,
        isListedWithoutQuery: Bool = false,
        sourcePriority: Int,
        sourceLabel: String,
        originalOrder: Int = 0
    ) {
        self.kind = kind
        self.canonicalValue = canonicalValue
        let trimmedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.title = (trimmedTitle?.isEmpty == false) ? trimmedTitle : nil
        self.synonyms = synonyms
        let trimmedPath = contextPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.contextPath = (trimmedPath?.isEmpty == false) ? trimmedPath : nil
        self.expansionValues = expansionValues
        self.relatedKeywords = relatedKeywords
        self.categoryKeywords = categoryKeywords
        self.shortcutCodes = shortcutCodes.compactMap {
            let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return trimmed.isEmpty ? nil : trimmed
        }
        let trimmedBadge = slotBadge?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.slotBadge = (trimmedBadge?.isEmpty == false) ? trimmedBadge : nil
        self.metadataPersonNames = metadataPersonNames
        self.isCodeTriggeredOnly = isCodeTriggeredOnly
        self.isListedWithoutQuery = isListedWithoutQuery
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
    let contextPath: String?
    let expansionValues: [String]?
    let relatedKeywords: [String]
    let categoryKeywords: [String]
    let slotBadge: String?
    let shortcutCodes: [String]
    let metadataPersonNames: [String]?
    let sourceLabel: String
    let matchedByTitle: Bool
    let matchedByCode: Bool

    init(
        id: String,
        kind: InlineMentionTriggerKind,
        canonicalValue: String,
        title: String? = nil,
        contextPath: String? = nil,
        expansionValues: [String]? = nil,
        relatedKeywords: [String] = [],
        categoryKeywords: [String] = [],
        slotBadge: String? = nil,
        shortcutCodes: [String] = [],
        metadataPersonNames: [String]? = nil,
        sourceLabel: String,
        matchedByTitle: Bool,
        matchedByCode: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.canonicalValue = canonicalValue
        self.title = title
        self.contextPath = contextPath
        self.expansionValues = expansionValues
        self.relatedKeywords = relatedKeywords
        self.categoryKeywords = categoryKeywords
        self.slotBadge = slotBadge
        self.shortcutCodes = shortcutCodes
        self.metadataPersonNames = metadataPersonNames
        self.sourceLabel = sourceLabel
        self.matchedByTitle = matchedByTitle
        self.matchedByCode = matchedByCode
    }

    /// Stable key for prefix-pick memory so homonymous keywords in different tree branches
    /// (e.g. "Brann" under sport vs "brann" under ulykke) are learned independently, while
    /// people (which deduplicate by normalized name across sources) match their rank key.
    var memoryKey: String {
        let base = InlineMentionService.canonicalKey(canonicalValue)
        if kind == .keyword {
            if let contextPath, !contextPath.isEmpty {
                return "\(base)|\(InlineMentionService.canonicalKey(contextPath))"
            }
            if expansionValues != nil {
                return "\(base)|<root>"
            }
        }
        return base
    }

    func insertionText(for action: InlineMentionConfirmAction) -> String {
        switch (kind, action) {
        case (.person, .space):
            return "\(canonicalValue) "
        case (.person, .enter):
            if metadataPersonNames != nil {
                return canonicalValue
            }
            if let title, !title.isEmpty {
                return "\(title) \(canonicalValue)"
            }
            return canonicalValue
        case (.person, .tab):
            if metadataPersonNames != nil {
                return canonicalValue
            }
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

nonisolated enum InlineMentionMissingListKind: Equatable, Hashable, Sendable {
    /// No person names / autocomplete sources exist for `@` mentions.
    case personNames
    /// No keyword lists / autocomplete sources exist for `#` mentions.
    case keywords
    /// Approved Keywords is active in strict mode without structured bypass, and the list is empty.
    case approvedKeywords
}

nonisolated enum InlineMentionLookupResult: Equatable, Sendable {
    case matches([InlineMentionMatch])
    case noMatches
    case missingList(InlineMentionMissingListKind)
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
    private static let allowedFollowingPunctuation: Set<Character> = [
        ".", ",", "!", "?", ";", ":", ")", "]", "}", "\"", "'", "”", "’", "»", "-", "—", "–", "/"
    ]

    /// Detects an active single-word `@query` or `#query` immediately before `caretUTF16`.
    /// Returns `nil` when the caret is after whitespace, inside an email/word (like `a@b.com`
    /// or `C#`), mid-token before trailing word characters, or out of bounds.
    static func activeQuery(in text: String, caretUTF16: Int) -> InlineMentionQuery? {
        let nsText = text as NSString
        guard caretUTF16 > 0, caretUTF16 <= nsText.length else { return nil }

        if caretUTF16 < nsText.length {
            let suffix = nsText.substring(from: caretUTF16)
            if let nextChar = suffix.first {
                let validFollowing = nextChar.isWhitespace
                    || nextChar.isNewline
                    || allowedFollowingPunctuation.contains(nextChar)
                guard validFollowing else { return nil }
            }
        }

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

    /// Diacritic-preserving canonical identity key (matching `StructuredKeywordService.canonicalKey`)
    /// so distinct words like `"mål"` / `"mal"` or `"Pål"` / `"Pal"` never merge during deduplication.
    static func canonicalKey(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping
            .lowercased()
    }

    /// Diacritic-insensitive search key used when matching typed queries against names, titles,
    /// and synonyms (e.g. typing `@store` still matches `"Jonas Gahr Støre"`).
    /// Also folds non-decomposing Latin characters (`ø`, `æ`, `œ`, `ß`, `đ`/`ð`, `ł`) that
    /// Unicode NFD diacritic folding leaves intact.
    static func normalized(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .replacingOccurrences(of: "ø", with: "o")
            .replacingOccurrences(of: "æ", with: "ae")
            .replacingOccurrences(of: "œ", with: "oe")
            .replacingOccurrences(of: "ß", with: "ss")
            .replacingOccurrences(of: "đ", with: "d")
            .replacingOccurrences(of: "ð", with: "d")
            .replacingOccurrences(of: "ł", with: "l")
    }

    /// Evaluates inline mention candidates for `query`, distinguishing between matching suggestions,
    /// a non-matching query against an existing list, and an empty/missing list source.
    static func lookup(
        kind: InlineMentionTriggerKind,
        query: String,
        candidates: [InlineMentionCandidate],
        memoryScores: [String: InlineMentionMemoryScore] = [:],
        limit: Int = 8,
        missingListKindIfEmpty: InlineMentionMissingListKind? = nil
    ) -> InlineMentionLookupResult {
        guard !candidates.isEmpty else {
            if let missingListKindIfEmpty {
                return .missingList(missingListKindIfEmpty)
            }
            return .noMatches
        }
        let ranked = rank(
            kind: kind,
            query: query,
            candidates: candidates,
            memoryScores: memoryScores,
            limit: limit
        )
        return ranked.isEmpty ? .noMatches : .matches(ranked)
    }

    /// The `@all` row: everyone in the photo as one text, and all of them tagged on Enter.
    /// Confirmed people with a known position come first, left to right, then others in Person Shown.
    static func everyoneInPhotoCandidate(
        faceNames: [String],
        personShown: [String],
        style: CaptionNameListStyle = .current(),
        originalOrder: Int
    ) -> InlineMentionCandidate? {
        var seen = Set<String>()
        let names = (faceNames + personShown)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert(canonicalKey($0)).inserted }
        // A single name is already its own row; `@all` still finds it when it is a face.
        guard names.count > 1 || !faceNames.isEmpty,
              let text = CaptionConfirmedPersonFormatter.joined(names, style: style) else { return nil }
        return InlineMentionCandidate(
            kind: .person,
            canonicalValue: text,
            shortcutCodes: ["all"],
            slotBadge: String(localized: "All", comment: "Badge on the mention row that inserts every person in the photo"),
            metadataPersonNames: names,
            isCodeTriggeredOnly: true,
            isListedWithoutQuery: names.count > 1,
            sourcePriority: 1,
            sourceLabel: String(localized: "\(names.count) in photo", comment: "Mention source: number of people in the photo"),
            originalOrder: originalOrder
        )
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

        // 1) Deduplicate & merge across sources.
        // For keywords with distinct structured tree paths (e.g. "Brann" under "sport › fotball"
        // vs "brann" under "ulykke"), keep each branch separate so the user sees the tree context
        // and Enter applies the exact branch's ancestors. Non-structured candidates (nil path)
        // merge into existing entries for the same normalized name instead of duplicating them.
        struct Merged {
            let dedupKey: String
            let canonicalNameKey: String
            let searchNameKey: String
            var canonicalValue: String
            var title: String?
            var synonyms: [String]
            var normalizedSynonyms: Set<String>
            var contextPath: String?
            var expansionValues: [String]?
            var relatedKeywords: [String]
            var categoryKeywords: [String]
            var shortcutCodes: [String]
            var normalizedShortcutCodes: Set<String>
            var slotBadge: String?
            var metadataPersonNames: [String]?
            var isCodeTriggeredOnly: Bool
            var isListedWithoutQuery: Bool
            var sourcePriority: Int
            var sourceLabel: String
            var originalOrder: Int
        }

        var mergedByKey: [String: Merged] = [:]
        var structuredKeysByName: [String: [String]] = [:]
        var nonStructuredKeywordCandidatesByName: [String: [(InlineMentionCandidate, String)]] = [:]
        var keysInOrder: [String] = []

        func mergeCandidate(_ candidate: InlineMentionCandidate, display: String, into existing: inout Merged) {
            if candidate.sourcePriority < existing.sourcePriority {
                existing.sourcePriority = candidate.sourcePriority
                existing.sourceLabel = candidate.sourceLabel
                existing.canonicalValue = display
                existing.originalOrder = min(existing.originalOrder, candidate.originalOrder)
                if let badge = candidate.slotBadge {
                    existing.slotBadge = badge
                }
            } else if existing.slotBadge == nil, let badge = candidate.slotBadge {
                existing.slotBadge = badge
            }
            if existing.title == nil, let title = candidate.title {
                existing.title = title
            }
            if existing.contextPath == nil, let contextPath = candidate.contextPath {
                existing.contextPath = contextPath
            }
            if existing.expansionValues == nil, let expansionValues = candidate.expansionValues {
                existing.expansionValues = expansionValues
            }
            if existing.relatedKeywords.isEmpty, !candidate.relatedKeywords.isEmpty {
                existing.relatedKeywords = candidate.relatedKeywords
            }
            if existing.categoryKeywords.isEmpty, !candidate.categoryKeywords.isEmpty {
                existing.categoryKeywords = candidate.categoryKeywords
            }
            if existing.metadataPersonNames == nil, let names = candidate.metadataPersonNames {
                existing.metadataPersonNames = names
            }
            existing.isCodeTriggeredOnly = existing.isCodeTriggeredOnly && candidate.isCodeTriggeredOnly
            for code in candidate.shortcutCodes {
                let normCode = normalized(code)
                if !normCode.isEmpty, existing.normalizedShortcutCodes.insert(normCode).inserted {
                    existing.shortcutCodes.append(normCode)
                }
            }
            for synonym in candidate.synonyms {
                let normSyn = normalized(synonym)
                if !normSyn.isEmpty, existing.normalizedSynonyms.insert(normSyn).inserted {
                    existing.synonyms.append(synonym)
                }
            }
        }

        func makeMerged(
            dedupKey: String,
            nameKey: String,
            searchKey: String,
            display: String,
            candidate: InlineMentionCandidate,
            index: Int
        ) -> Merged {
            var uniqueSynonyms: [String] = []
            var normSynonyms = Set<String>()
            for synonym in candidate.synonyms {
                let normSyn = normalized(synonym)
                if !normSyn.isEmpty, normSynonyms.insert(normSyn).inserted {
                    uniqueSynonyms.append(synonym)
                }
            }
            var uniqueCodes: [String] = []
            var normCodes = Set<String>()
            for code in candidate.shortcutCodes {
                let normCode = normalized(code)
                if !normCode.isEmpty, normCodes.insert(normCode).inserted {
                    uniqueCodes.append(normCode)
                }
            }
            return Merged(
                dedupKey: dedupKey,
                canonicalNameKey: nameKey,
                searchNameKey: searchKey,
                canonicalValue: display,
                title: candidate.title,
                synonyms: uniqueSynonyms,
                normalizedSynonyms: normSynonyms,
                contextPath: candidate.contextPath,
                expansionValues: candidate.expansionValues,
                relatedKeywords: candidate.relatedKeywords,
                categoryKeywords: candidate.categoryKeywords,
                shortcutCodes: uniqueCodes,
                normalizedShortcutCodes: normCodes,
                slotBadge: candidate.slotBadge,
                metadataPersonNames: candidate.metadataPersonNames,
                isCodeTriggeredOnly: candidate.isCodeTriggeredOnly,
                isListedWithoutQuery: candidate.isListedWithoutQuery,
                sourcePriority: candidate.sourcePriority,
                sourceLabel: candidate.sourceLabel,
                originalOrder: candidate.originalOrder == 0 ? index : candidate.originalOrder
            )
        }

        for (index, candidate) in candidates.enumerated() where candidate.kind == kind {
            let display = candidate.canonicalValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !display.isEmpty else { continue }
            let nameKey = canonicalKey(display)
            let searchKey = normalized(display)
            guard !nameKey.isEmpty, !searchKey.isEmpty else { continue }

            let canonicalPath = candidate.contextPath.map(canonicalKey)
            let hasPath = (canonicalPath?.isEmpty == false)
            let isStructuredKeyword = (kind == .keyword) && (hasPath || candidate.expansionValues != nil)
            let isMacroCandidate = candidate.metadataPersonNames != nil
            let desiredKey: String
            if isMacroCandidate {
                let codeTag = candidate.shortcutCodes.first ?? nameKey
                desiredKey = "<macro>|\(codeTag)"
            } else if isStructuredKeyword {
                if let canonicalPath, !canonicalPath.isEmpty {
                    desiredKey = "\(nameKey)|\(canonicalPath)"
                } else {
                    desiredKey = "\(nameKey)|<root>"
                }
            } else {
                desiredKey = nameKey
            }

            if kind == .keyword, !isStructuredKeyword {
                nonStructuredKeywordCandidatesByName[nameKey, default: []].append((candidate, display))
            }

            if var existing = mergedByKey[desiredKey] {
                mergeCandidate(candidate, display: display, into: &existing)
                mergedByKey[desiredKey] = existing
            } else if kind == .keyword, !isStructuredKeyword,
                      let existingKeys = structuredKeysByName[nameKey], !existingKeys.isEmpty {
                // Non-structured keyword candidate (e.g. Folder, Quick list, or Approved) matching
                // one or more structured entries: enrich existing structured entries rather than
                // adding a duplicate flat row.
                for key in existingKeys {
                    if var existing = mergedByKey[key] {
                        mergeCandidate(candidate, display: display, into: &existing)
                        mergedByKey[key] = existing
                    }
                }
            } else if isStructuredKeyword {
                // Create this structured entry (either nested or top-level) and enrich it with
                // every earlier non-structured candidate (e.g. Approved) so all homonymous branches
                // — including top-level structured keywords — stay independent and inherit flat metadata.
                var entry = makeMerged(
                    dedupKey: desiredKey,
                    nameKey: nameKey,
                    searchKey: searchKey,
                    display: display,
                    candidate: candidate,
                    index: index
                )
                if let earlierFlat = nonStructuredKeywordCandidatesByName[nameKey] {
                    for (flatCandidate, flatDisplay) in earlierFlat {
                        mergeCandidate(flatCandidate, display: flatDisplay, into: &entry)
                    }
                }
                mergedByKey[desiredKey] = entry
                if mergedByKey.removeValue(forKey: nameKey) != nil {
                    if let pos = keysInOrder.firstIndex(of: nameKey) {
                        keysInOrder[pos] = desiredKey
                    } else {
                        keysInOrder.append(desiredKey)
                    }
                } else {
                    keysInOrder.append(desiredKey)
                }
                structuredKeysByName[nameKey, default: []].append(desiredKey)
            } else {
                mergedByKey[desiredKey] = makeMerged(
                    dedupKey: desiredKey,
                    nameKey: nameKey,
                    searchKey: searchKey,
                    display: display,
                    candidate: candidate,
                    index: index
                )
                keysInOrder.append(desiredKey)
            }
        }

        let needle = normalized(query)

        struct Scored {
            let key: String
            let merged: Merged
            /// -1 = exact shortcut code match, 0 = code prefix / name / keyword match (or unfiltered), 1 = title-only match.
            let matchClass: Int
            /// Finer tier within matchClass: 0 = full prefix / code prefix, 1 = word prefix / macro prefix, 2 = substring/synonym.
            let matchTier: Int
            let matchedByCode: Bool
            /// Numeric sort key when matched via a shortcut code with a numeric suffix (e.g. `1` < `10` < `12`, `f1` < `f2`, `vg7` < `vg11`).
            let codeNumericSort: Int
            let matchedCodeLength: Int
            let memoryCount: Int
            let memoryLastUsed: Date
        }

        func trailingNumericSortKey(of code: String) -> Int {
            var digits = ""
            for ch in code.reversed() {
                if ch.isASCII, ch.isNumber {
                    digits.insert(ch, at: digits.startIndex)
                } else {
                    break
                }
            }
            return Int(digits) ?? Int.max
        }

        var scored: [Scored] = []
        scored.reserveCapacity(keysInOrder.count)

        for dedupKey in keysInOrder {
            guard let item = mergedByKey[dedupKey] else { continue }
            let key = item.searchNameKey
            let memory: InlineMentionMemoryScore? = {
                guard !needle.isEmpty else { return nil }
                if let exact = memoryScores[dedupKey] { return exact }
                if let contextPath = item.contextPath, !contextPath.isEmpty,
                   let legacyPathed = memoryScores["\(item.searchNameKey)|\(normalized(contextPath))"] {
                    return legacyPathed
                }
                if let canonical = memoryScores[item.canonicalNameKey] { return canonical }
                return memoryScores[item.searchNameKey]
            }()

            if needle.isEmpty {
                guard !item.isCodeTriggeredOnly || item.isListedWithoutQuery else { continue }
                scored.append(Scored(
                    key: key,
                    merged: item,
                    matchClass: 0,
                    matchTier: 0,
                    matchedByCode: false,
                    codeNumericSort: Int.max,
                    matchedCodeLength: Int.max,
                    memoryCount: 0,
                    memoryLastUsed: .distantPast
                ))
                continue
            }

            // Shortcut code matching (`@1`, `@12`, `@f1`, `@h7`, `@vg7`, `@lr`, `@all`)
            if let exactCode = item.shortcutCodes.first(where: { $0 == needle }) {
                scored.append(Scored(
                    key: key,
                    merged: item,
                    matchClass: -1,
                    matchTier: 0,
                    matchedByCode: true,
                    codeNumericSort: trailingNumericSortKey(of: exactCode),
                    matchedCodeLength: exactCode.count,
                    memoryCount: 0,
                    memoryLastUsed: .distantPast
                ))
                continue
            }
            if let prefixCode = item.shortcutCodes.first(where: { $0.hasPrefix(needle) }) {
                // Macro codes (`@lr`, `@all`) wait at tier 1 on partial prefix so `@a` doesn't
                // crowd out a person named "Anders", then jump to -1 on exact `@all` / `@lr`.
                // Numeric / roster / face prefixes (`@1`, `@f`, `@vg`, `@h`) rank cleanly by number.
                let isMacroPrefix = item.isCodeTriggeredOnly
                let isNumericOrStructuredCode = prefixCode.last?.isNumber == true
                let tier = isMacroPrefix ? 1 : (isNumericOrStructuredCode ? 0 : 1)
                scored.append(Scored(
                    key: key,
                    merged: item,
                    matchClass: 0,
                    matchTier: tier,
                    matchedByCode: true,
                    codeNumericSort: trailingNumericSortKey(of: prefixCode),
                    matchedCodeLength: prefixCode.count,
                    memoryCount: 0,
                    memoryLastUsed: .distantPast
                ))
                continue
            }

            guard !item.isCodeTriggeredOnly else { continue }

            let words = key.split(whereSeparator: { $0.isWhitespace || $0 == "-" || $0 == "/" })
            if key.hasPrefix(needle) {
                scored.append(Scored(
                    key: key,
                    merged: item,
                    matchClass: 0,
                    matchTier: 0,
                    matchedByCode: false,
                    codeNumericSort: Int.max,
                    matchedCodeLength: Int.max,
                    memoryCount: memory?.count ?? 0,
                    memoryLastUsed: memory?.lastUsed ?? .distantPast
                ))
            } else if words.contains(where: { $0.hasPrefix(needle) }) {
                scored.append(Scored(
                    key: key,
                    merged: item,
                    matchClass: 0,
                    matchTier: 1,
                    matchedByCode: false,
                    codeNumericSort: Int.max,
                    matchedCodeLength: Int.max,
                    memoryCount: memory?.count ?? 0,
                    memoryLastUsed: memory?.lastUsed ?? .distantPast
                ))
            } else if key.contains(needle) || item.normalizedSynonyms.contains(where: { $0.contains(needle) }) {
                scored.append(Scored(
                    key: key,
                    merged: item,
                    matchClass: 0,
                    matchTier: 2,
                    matchedByCode: false,
                    codeNumericSort: Int.max,
                    matchedCodeLength: Int.max,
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
                        matchedByCode: false,
                        codeNumericSort: Int.max,
                        matchedCodeLength: Int.max,
                        memoryCount: memory?.count ?? 0,
                        memoryLastUsed: memory?.lastUsed ?? .distantPast
                    ))
                } else if normalizedTitle.contains(needle) {
                    scored.append(Scored(
                        key: key,
                        merged: item,
                        matchClass: 1,
                        matchTier: 1,
                        matchedByCode: false,
                        codeNumericSort: Int.max,
                        matchedCodeLength: Int.max,
                        memoryCount: memory?.count ?? 0,
                        memoryLastUsed: memory?.lastUsed ?? .distantPast
                    ))
                }
            }
        }

        scored.sort { lhs, rhs in
            // 1. Exact code match (-1) → names/code prefixes (0) → title-only matches (1).
            if lhs.matchClass != rhs.matchClass { return lhs.matchClass < rhs.matchClass }
            // 2. When both matched via a shortcut code in the same class, sort numerically (`1` < `10`, `f1` < `f2`, `vg7` < `vg11`).
            if lhs.matchedByCode && rhs.matchedByCode {
                if lhs.matchTier != rhs.matchTier { return lhs.matchTier < rhs.matchTier }
                if lhs.codeNumericSort != rhs.codeNumericSort { return lhs.codeNumericSort < rhs.codeNumericSort }
                if lhs.matchedCodeLength != rhs.matchedCodeLength { return lhs.matchedCodeLength < rhs.matchedCodeLength }
                if lhs.merged.sourcePriority != rhs.merged.sourcePriority {
                    return lhs.merged.sourcePriority < rhs.merged.sourcePriority
                }
                return lhs.merged.originalOrder < rhs.merged.originalOrder
            }
            // 3. Learned prefix memory boosts preferred picks within the same match class.
            if lhs.memoryCount != rhs.memoryCount { return lhs.memoryCount > rhs.memoryCount }
            if lhs.memoryCount > 0, lhs.memoryLastUsed != rhs.memoryLastUsed {
                return lhs.memoryLastUsed > rhs.memoryLastUsed
            }
            // 4. Tighter textual match (full prefix → word prefix → substring/synonym).
            if lhs.matchTier != rhs.matchTier { return lhs.matchTier < rhs.matchTier }
            // 5. Source priority (Face / In photo → Mission → Structured → Quick list → Known People / Folder).
            if lhs.merged.sourcePriority != rhs.merged.sourcePriority {
                return lhs.merged.sourcePriority < rhs.merged.sourcePriority
            }
            // 6. Deterministic source order / alphabetical tie break.
            if lhs.merged.originalOrder != rhs.merged.originalOrder {
                return lhs.merged.originalOrder < rhs.merged.originalOrder
            }
            return lhs.key < rhs.key
        }

        // Many people in the photo must not push the row that inserts them all out of the list.
        if needle.isEmpty,
           let index = scored.firstIndex(where: { $0.merged.isListedWithoutQuery }), index >= limit {
            scored.insert(scored.remove(at: index), at: limit - 1)
        }

        return scored.prefix(limit).map { entry in
            InlineMentionMatch(
                id: "\(kind.rawValue):\(entry.merged.dedupKey)",
                kind: kind,
                canonicalValue: entry.merged.canonicalValue,
                title: entry.merged.title,
                contextPath: entry.merged.contextPath,
                expansionValues: entry.merged.expansionValues,
                relatedKeywords: entry.merged.relatedKeywords,
                categoryKeywords: entry.merged.categoryKeywords,
                slotBadge: entry.merged.slotBadge,
                shortcutCodes: entry.merged.shortcutCodes,
                metadataPersonNames: entry.merged.metadataPersonNames,
                sourceLabel: entry.merged.sourceLabel,
                matchedByTitle: entry.matchClass == 1,
                matchedByCode: entry.matchedByCode
            )
        }
    }
}
