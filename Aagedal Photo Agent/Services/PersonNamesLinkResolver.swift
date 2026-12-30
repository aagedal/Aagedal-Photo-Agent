import Foundation

// Links Known People and team players to Person Names entries by name, with the category a
// person was last found in as the tiebreaker. Nothing is ever written into the Person Names
// text file; what a link needs to remember lives in `PersonNamesLinkNote` on the Known Person.
// Rules and examples: docs/person-names-links-plan.md, "How a link is worked out".

/// Where a Known Person was found in Person Names last time. Stored in the Known Person's JSON.
nonisolated struct PersonNamesLinkNote: Codable, Equatable, Hashable, Sendable {
    /// The entry name matched last time.
    var name: String
    /// Names of the categories above that entry, outermost first.
    var path: [String]
    /// Whether another entry had the same name when the link was last confirmed. A shared name
    /// means a move can't be followed quietly: the entry left behind may be the other person.
    var nameWasShared: Bool
}

/// One Person Names entry (a person, never a category) as the resolver sees it.
nonisolated struct PersonNamesEntry: Equatable, Hashable, Sendable {
    let name: String
    let synonyms: [String]
    let title: String?
    /// Names of the categories above the entry, outermost first.
    let path: [String]
    /// Position in tree order, so ties keep the order of the file.
    let order: Int

    /// e.g. "Sport › Fotball › Brann".
    var pathLabel: String { path.joined(separator: " › ") }
}

nonisolated enum PersonNamesLinkStatus: Equatable, Sendable {
    /// Found by name, unambiguously.
    case linked(PersonNamesEntry)
    /// Found only as a `{synonym}` of the entry, e.g. after a name change where the old name was
    /// kept. The app offers to rename the person to the entry's name.
    case linkedViaSynonym(PersonNamesEntry)
    /// The name now appears in one other place, but it was shared with someone else last time,
    /// so the one left may be the other person. Needs confirming.
    case moved(PersonNamesEntry)
    /// Several entries match and nothing tells them apart. Needs choosing.
    case ambiguous([PersonNamesEntry])
    /// Neither the name nor a synonym is in Person Names.
    case notFound

    /// The entry whose title, keywords and categories apply, when the link is certain.
    var resolvedEntry: PersonNamesEntry? {
        switch self {
        case .linked(let entry), .linkedViaSynonym(let entry): entry
        case .moved, .ambiguous, .notFound: nil
        }
    }

    var needsAttention: Bool {
        switch self {
        case .linked: false
        case .linkedViaSynonym, .moved, .ambiguous, .notFound: true
        }
    }
}

nonisolated struct PersonNamesLinkResolution: Equatable, Sendable {
    let status: PersonNamesLinkStatus
    /// The note to store when it should change; nil leaves the stored note alone.
    let updatedNote: PersonNamesLinkNote?
}

/// Lookup over one Person Names snapshot. Build it once per list revision.
nonisolated struct PersonNamesLinkResolver: Sendable {
    let entries: [PersonNamesEntry]
    private let byName: [String: [Int]]
    private let bySynonym: [String: [Int]]

    init(roots: [StructuredKeyword]) {
        var entries: [PersonNamesEntry] = []
        func walk(_ node: StructuredKeyword, path: [String]) {
            let name = node.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if node.isKeyword, !name.isEmpty {
                entries.append(PersonNamesEntry(
                    name: name,
                    synonyms: node.synonyms,
                    title: StructuredKeyword.sanitizedTitle(node.title),
                    path: path,
                    order: entries.count
                ))
            }
            for child in node.children {
                walk(child, path: path + [name])
            }
        }
        for root in roots { walk(root, path: []) }
        self.init(entries: entries)
    }

    init(entries: [PersonNamesEntry]) {
        self.entries = entries
        var byName: [String: [Int]] = [:]
        var bySynonym: [String: [Int]] = [:]
        for (index, entry) in entries.enumerated() {
            byName[Self.key(entry.name), default: []].append(index)
            for synonym in Set(entry.synonyms.map(Self.key)) where !synonym.isEmpty {
                bySynonym[synonym, default: []].append(index)
            }
        }
        self.byName = byName
        self.bySynonym = bySynonym
    }

    /// Exact-match key: case and Unicode normalization ignored, accents kept, so "Støre" and
    /// "Store" stay different people (the same rule as tagging's name lookup).
    static func key(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping
            .lowercased()
    }

    private static func samePath(_ lhs: [String], _ rhs: [String]) -> Bool {
        lhs.count == rhs.count && zip(lhs, rhs).allSatisfy { key($0) == key($1) }
    }

    // MARK: - Resolving

    /// Resolves a Known Person: its current name, plus the note from last time.
    func resolve(name: String, note: PersonNamesLinkNote?) -> PersonNamesLinkResolution {
        resolve(name: name, note: note, preferredCategory: nil, remembers: true)
    }

    /// Resolves a team player or staff member that isn't linked to a Known Person. An entry
    /// inside a category named like the team wins over the same name elsewhere.
    func resolve(name: String, teamName: String?) -> PersonNamesLinkStatus {
        resolve(name: name, note: nil, preferredCategory: teamName, remembers: false).status
    }

    private func resolve(
        name: String,
        note: PersonNamesLinkNote?,
        preferredCategory: String?,
        remembers: Bool
    ) -> PersonNamesLinkResolution {
        let needle = Self.key(name)
        guard !needle.isEmpty else { return PersonNamesLinkResolution(status: .notFound, updatedNote: nil) }

        let byNameMatches = (byName[needle] ?? []).map { entries[$0] }
        if !byNameMatches.isEmpty {
            return choose(among: byNameMatches, viaSynonym: false, note: note,
                          preferredCategory: preferredCategory, remembers: remembers)
        }
        let bySynonymMatches = (bySynonym[needle] ?? []).map { entries[$0] }
        if !bySynonymMatches.isEmpty {
            return choose(among: bySynonymMatches, viaSynonym: true, note: note,
                          preferredCategory: preferredCategory, remembers: remembers)
        }
        return PersonNamesLinkResolution(status: .notFound, updatedNote: nil)
    }

    private func choose(
        among matches: [PersonNamesEntry],
        viaSynonym: Bool,
        note: PersonNamesLinkNote?,
        preferredCategory: String?,
        remembers: Bool
    ) -> PersonNamesLinkResolution {
        let shared = matches.count > 1
        func linked(_ entry: PersonNamesEntry) -> PersonNamesLinkResolution {
            let status: PersonNamesLinkStatus = viaSynonym ? .linkedViaSynonym(entry) : .linked(entry)
            guard remembers else { return PersonNamesLinkResolution(status: status, updatedNote: nil) }
            let fresh = PersonNamesLinkNote(name: entry.name, path: entry.path, nameWasShared: shared)
            return PersonNamesLinkResolution(status: status, updatedNote: fresh == note ? nil : fresh)
        }

        // Rule 1: same name in the remembered place.
        if let note, let remembered = matches.first(where: { Self.samePath($0.path, note.path) }) {
            return linked(remembered)
        }
        // A team's own category settles namesakes for its players.
        if let preferredCategory {
            let wanted = Self.key(preferredCategory)
            let inTeam = matches.filter { $0.path.contains { Self.key($0) == wanted } }
            if inTeam.count == 1 { return linked(inTeam[0]) }
        }
        if matches.count == 1 {
            let only = matches[0]
            // Rule 2: found in one place only, not the remembered one. Follow it quietly unless
            // the name was shared last time.
            if let note, note.nameWasShared {
                return PersonNamesLinkResolution(status: .moved(only), updatedNote: nil)
            }
            return linked(only)
        }
        // Rule 3: several places and none of them is the remembered one.
        return PersonNamesLinkResolution(status: .ambiguous(matches), updatedNote: nil)
    }

    /// The note to store after the user picks `entry` for a person ("Choose entry…", "Which
    /// Ole Olsen?", "Did you mean…").
    func confirmedNote(for entry: PersonNamesEntry) -> PersonNamesLinkNote {
        let shared = (byName[Self.key(entry.name)]?.count ?? 0) > 1
        return PersonNamesLinkNote(name: entry.name, path: entry.path, nameWasShared: shared)
    }

    // MARK: - Suggestions

    /// "Did you mean…" for a person whose name isn't found: up to `limit` entries ranked by being
    /// in the remembered category, similar spelling (accents ignored), a shared first name or
    /// surname, and the same title. Costs a pass over every entry, so call it for one person at
    /// a time (the selected one), not for a whole list.
    func suggestions(
        for name: String,
        note: PersonNamesLinkNote?,
        title: String? = nil,
        limit: Int = 3
    ) -> [PersonNamesEntry] {
        let folded = InlineMentionService.normalized(name)
        guard !folded.isEmpty else { return [] }
        let tokens = Self.tokens(folded)
        let rememberedName = note.map { InlineMentionService.normalized($0.name) }
        let wantedTitle = title.map(InlineMentionService.normalized).flatMap { $0.isEmpty ? nil : $0 }

        var scored: [(entry: PersonNamesEntry, score: Double)] = []
        for entry in entries {
            let entryName = InlineMentionService.normalized(entry.name)
            var score = 0.0
            var hasNameSignal = false

            if let rememberedName, entryName == rememberedName {
                // The entry the person matched last time, under the same name.
                score += 4
                hasNameSignal = true
            }
            let similarity = max(
                Self.nameSimilarity(folded, entryName),
                entry.synonyms.map { Self.nameSimilarity(folded, InlineMentionService.normalized($0)) }.max() ?? 0
            )
            // Only near spellings count (a typo, an accent). Shared first names and surnames are
            // scored separately below.
            if similarity >= 0.75 {
                score += 3 * similarity
                hasNameSignal = true
            }
            let entryTokens = Self.tokens(entryName)
            if let first = tokens.first, entryTokens.first == first {
                score += 1
                hasNameSignal = true
            }
            if tokens.count > 1, let last = tokens.last, entryTokens.count > 1, entryTokens.last == last {
                score += 1
                hasNameSignal = true
            }
            // Category and title only rank entries that already look like the name.
            guard hasNameSignal else { continue }
            if let note {
                if Self.samePath(entry.path, note.path) {
                    score += 2
                } else if let parent = note.path.last, let entryParent = entry.path.last,
                          Self.key(parent) == Self.key(entryParent) {
                    score += 1
                }
            }
            if let wantedTitle, let entryTitle = entry.title,
               InlineMentionService.normalized(entryTitle) == wantedTitle {
                score += 1
            }
            if score >= 2 { scored.append((entry, score)) }
        }
        return scored
            .sorted { $0.score != $1.score ? $0.score > $1.score : $0.entry.order < $1.entry.order }
            .prefix(limit)
            .map(\.entry)
    }

    private static func tokens(_ folded: String) -> [String] {
        folded.split(whereSeparator: { $0.isWhitespace || $0 == "-" }).map(String.init)
    }

    /// Spelling similarity of two folded names. With the same number of words, every word must
    /// be close ("Kari Hansen" ~ "Kari Hanssen", but not "Kari Nordmann" ~ "Per Nordmann",
    /// which only share a surname). Otherwise the whole strings are compared, which allows a
    /// middle name or initial that one side lacks.
    static func nameSimilarity(_ lhs: String, _ rhs: String) -> Double {
        let left = tokens(lhs), right = tokens(rhs)
        guard left.count == right.count, left.count > 1 else { return similarity(lhs, rhs) }
        return zip(left, right).map { similarity($0, $1) }.min() ?? 0
    }

    /// 1 − (edit distance ÷ longer length), over already folded strings.
    static func similarity(_ lhs: String, _ rhs: String) -> Double {
        let a = Array(lhs), b = Array(rhs)
        let longest = max(a.count, b.count)
        guard longest > 0 else { return 1 }
        if a.isEmpty || b.isEmpty { return 0 }
        var previous = Array(0...b.count)
        var current = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            current[0] = i
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + cost)
            }
            swap(&previous, &current)
        }
        return 1 - Double(previous[b.count]) / Double(longest)
    }
}
