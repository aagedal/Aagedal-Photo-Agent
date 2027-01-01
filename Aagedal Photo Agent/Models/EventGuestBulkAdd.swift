import Foundation

/// One incoming guest, before it is matched against an event's list. Paste import, drag/copy
/// between events and the MCP `add_guests` tool all produce these.
nonisolated struct EventGuestCandidate: Hashable, Sendable {
    var name: String
    var role: String?
    var affiliation: String?
    var category: String?
    var note: String?
    /// Only carried when copying between the user's own events. MCP input never sets it.
    var knownPersonID: UUID?

    init(
        name: String,
        role: String? = nil,
        affiliation: String? = nil,
        category: String? = nil,
        note: String? = nil,
        knownPersonID: UUID? = nil
    ) {
        self.name = EventGuest.cleanedName(name)
        self.role = EventGuest.cleanedField(role)
        self.affiliation = EventGuest.cleanedField(affiliation)
        self.category = EventGuest.cleanedField(category)
        self.note = EventGuest.cleanedField(note)
        self.knownPersonID = knownPersonID
    }

    init(copying guest: EventGuest) {
        self.init(
            name: guest.name,
            role: guest.role,
            affiliation: guest.affiliation,
            category: guest.category,
            note: guest.note,
            knownPersonID: guest.knownPersonID
        )
    }
}

/// Name identity and the "possible duplicate" rule shared by every guest path.
nonisolated enum EventGuestNameMatching {
    /// Identity: the same normalization as the priority-people merge (trimmed, case- and
    /// diacritic-insensitive), after collapsing inner whitespace. Equal keys are the same guest.
    static func identityKey(_ name: String) -> String {
        FolderPrioritizedPeopleMerger.normalizedKey(EventGuest.cleanedName(name))
    }

    /// Looser key for possible duplicates: identity key with letters that don't decompose folded
    /// too (ø→o, æ→ae, ß→ss…), and spaces, hyphens and punctuation dropped.
    /// "Bjørn Ødegård" ≈ "Bjorn Odegard", "Anne-Marie Lund" ≈ "Annemarie Lund", "J.K. Rowling" ≈ "JK Rowling".
    static func looseKey(_ name: String) -> String {
        var result = ""
        for scalar in identityKey(name).unicodeScalars {
            if let replacement = foldedLetters[scalar] {
                result += replacement
            } else if CharacterSet.alphanumerics.contains(scalar) {
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    private static let foldedLetters: [Unicode.Scalar: String] = [
        "ø": "o", "æ": "ae", "œ": "oe", "ß": "ss", "đ": "d", "ð": "d", "ł": "l", "þ": "th", "ı": "i",
    ]

    /// Minimum length (in characters, spaces excluded) for the edit-distance rule. Shorter names
    /// differ by one letter too often to flag ("Ola Li" / "Ola Lie").
    static let editDistanceMinimumLength = 6

    /// Not the same guest, but close enough that a person should decide: equal loose keys, or an
    /// edit distance of at most 1 between names of 6+ characters.
    static func isPossibleDuplicate(_ lhs: String, _ rhs: String) -> Bool {
        let a = identityKey(lhs)
        let b = identityKey(rhs)
        guard !a.isEmpty, !b.isEmpty, a != b else { return false }
        let looseA = looseKey(lhs)
        let looseB = looseKey(rhs)
        if !looseA.isEmpty, looseA == looseB { return true }
        let lengthA = a.filter { !$0.isWhitespace }.count
        let lengthB = b.filter { !$0.isWhitespace }.count
        guard lengthA >= editDistanceMinimumLength, lengthB >= editDistanceMinimumLength else { return false }
        return editDistance(Array(a), Array(b), limit: 1) <= 1
    }

    /// Levenshtein distance, stopping early once every path exceeds `limit`.
    static func editDistance(_ a: [Character], _ b: [Character], limit: Int = .max) -> Int {
        if abs(a.count - b.count) > limit { return limit + 1 }
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var previous = Array(0...b.count)
        var current = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            current[0] = i
            var rowMinimum = current[0]
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + cost)
                rowMinimum = min(rowMinimum, current[j])
            }
            if rowMinimum > limit { return limit + 1 }
            swap(&previous, &current)
        }
        return previous[b.count]
    }
}

/// The one bulk-add / dedupe code path for guests. UI-independent and pure:
/// - `plan` classifies every incoming row against the existing list (used for previews);
/// - `apply` re-plans against the list as it is *now* and commits, so a preview that went stale
///   while open can't merge into a guest that no longer exists.
///
/// Rules:
/// - Same identity key as an existing guest (or an earlier row) → merged: empty fields on the
///   existing guest are filled from the row; existing values and spelling are never overwritten.
///   A match that adds nothing is skipped, so re-sending a batch adds nothing.
/// - A possible duplicate is flagged and never merged silently. The caller decides per row
///   (add as a separate guest, merge, or skip); the default is to add it, flagged.
/// - A row without a name is skipped.
nonisolated enum EventGuestBulkAdd {
    enum Field: String, Hashable, Sendable, CaseIterable {
        case role, affiliation, category, note, knownPerson
    }

    /// The guest a row matched: one already on the list, or an earlier row of the same batch.
    enum Target: Hashable, Sendable {
        case existing(UUID)
        case row(Int)
    }

    enum SkipReason: Hashable, Sendable {
        case emptyName
        /// Identical to this guest and brings nothing new.
        case alreadyPresent(Target)
    }

    enum Outcome: Hashable, Sendable {
        case add
        case merge(into: Target, filling: Set<Field>)
        case possibleDuplicate(of: Target)
        case skip(SkipReason)
    }

    enum Resolution: Hashable, Sendable {
        /// Add as a separate guest (the default for possible duplicates).
        case add
        /// The user confirmed it is the same person: fill empty fields of the matched guest.
        case merge
        case skip
    }

    struct Row: Identifiable, Hashable, Sendable {
        /// Index in the incoming list; stable between `plan` and `apply`.
        let id: Int
        let candidate: EventGuestCandidate
        let outcome: Outcome
    }

    struct Plan: Hashable, Sendable {
        let rows: [Row]

        var addCount: Int { rows.filter { $0.outcome == .add }.count }
        var mergeCount: Int { rows.filter { if case .merge = $0.outcome { true } else { false } }.count }
        var possibleDuplicateCount: Int {
            rows.filter { if case .possibleDuplicate = $0.outcome { true } else { false } }.count
        }
        var skipCount: Int { rows.filter { if case .skip = $0.outcome { true } else { false } }.count }
    }

    struct PossibleDuplicate: Hashable, Sendable {
        let row: Int
        let name: String
        /// The existing or newly added guest it resembles.
        let similarGuestID: UUID
        let resolution: Resolution
        /// The guest it became when added or merged; nil when skipped.
        let resultingGuestID: UUID?
    }

    struct Result: Hashable, Sendable {
        /// The complete updated guest list: existing guests in order, then additions.
        let guests: [EventGuest]
        let addedGuestIDs: [UUID]
        let mergedGuestIDs: [UUID]
        let possibleDuplicates: [PossibleDuplicate]
        let skippedRows: [Int]
        let batchID: UUID?

        var changed: Bool { !addedGuestIDs.isEmpty || !mergedGuestIDs.isEmpty }
    }

    // MARK: Plan

    /// Classifies every row. Pass the same resolutions `apply` will get, so later rows are
    /// classified against the list as those choices leave it.
    static func plan(
        _ candidates: [EventGuestCandidate],
        existing: [EventGuest],
        resolutions: [Int: Resolution] = [:],
        defaultResolution: Resolution = .add
    ) -> Plan {
        var state = MatchState(existing: existing)
        var rows: [Row] = []
        rows.reserveCapacity(candidates.count)
        for (index, candidate) in candidates.enumerated() {
            let outcome = state.classify(candidate, index: index)
            switch outcome {
            case .add:
                state.registerNew(candidate, index: index)
            case .merge(let target, let fields):
                state.fill(target, from: candidate, fields: fields)
            case .possibleDuplicate(let target):
                switch resolutions[index] ?? defaultResolution {
                case .add: state.registerNew(candidate, index: index)
                case .merge: state.fill(target, from: candidate, fields: state.fillableFields(of: target, from: candidate))
                case .skip: break
                }
            case .skip:
                break
            }
            rows.append(Row(id: index, candidate: candidate, outcome: outcome))
        }
        return Plan(rows: rows)
    }

    // MARK: Apply

    /// Commits `candidates` into `existing`. `resolutions` is keyed by row index and only consulted
    /// for possible duplicates; rows without one use `defaultResolution`.
    static func apply(
        _ candidates: [EventGuestCandidate],
        to existing: [EventGuest],
        provenance: GuestProvenance,
        needsReview: Bool,
        resolutions: [Int: Resolution] = [:],
        defaultResolution: Resolution = .add,
        now: Date = Date()
    ) -> Result {
        var guests = existing
        var indexByID: [UUID: Int] = [:]
        for (offset, guest) in guests.enumerated() { indexByID[guest.id] = offset }
        var rowGuestIDs: [Int: UUID] = [:]
        var state = MatchState(existing: existing)
        var added: [UUID] = []
        var merged: [UUID] = []
        var mergedSet = Set<UUID>()
        var possibleDuplicates: [PossibleDuplicate] = []
        var skipped: [Int] = []

        func guestID(for target: Target) -> UUID? {
            switch target {
            case .existing(let id): id
            case .row(let row): rowGuestIDs[row]
            }
        }

        func add(_ candidate: EventGuestCandidate, index: Int) -> UUID {
            let guest = EventGuest(
                name: candidate.name,
                role: candidate.role,
                affiliation: candidate.affiliation,
                category: candidate.category,
                knownPersonID: candidate.knownPersonID,
                note: candidate.note,
                provenance: provenance,
                needsReview: needsReview,
                addedAt: now
            )
            indexByID[guest.id] = guests.count
            guests.append(guest)
            rowGuestIDs[index] = guest.id
            state.registerNew(candidate, index: index)
            added.append(guest.id)
            return guest.id
        }

        func merge(_ candidate: EventGuestCandidate, into target: Target, fields: Set<Field>) -> UUID? {
            guard let id = guestID(for: target), let offset = indexByID[id] else { return nil }
            // An explicit merge that brings nothing new leaves the guest as it is.
            guard !fields.isEmpty else { return id }
            var guest = guests[offset]
            Self.fill(&guest, from: candidate, fields: fields)
            guests[offset] = guest
            state.fill(target, from: candidate, fields: fields)
            // A row merged into a guest this same batch added is still reported as added.
            if !added.contains(id), mergedSet.insert(id).inserted { merged.append(id) }
            return id
        }

        for (index, candidate) in candidates.enumerated() {
            switch state.classify(candidate, index: index) {
            case .add:
                _ = add(candidate, index: index)
            case .merge(let target, let fields):
                if merge(candidate, into: target, fields: fields) == nil { skipped.append(index) }
            case .skip:
                skipped.append(index)
            case .possibleDuplicate(let target):
                let similarID = guestID(for: target)
                let resolution = resolutions[index] ?? defaultResolution
                var resulting: UUID?
                switch resolution {
                case .add:
                    resulting = add(candidate, index: index)
                case .merge:
                    let fields = state.fillableFields(of: target, from: candidate)
                    resulting = merge(candidate, into: target, fields: fields)
                    if let resulting { rowGuestIDs[index] = resulting } else { skipped.append(index) }
                case .skip:
                    skipped.append(index)
                }
                if let similarID {
                    possibleDuplicates.append(PossibleDuplicate(
                        row: index,
                        name: candidate.name,
                        similarGuestID: similarID,
                        resolution: resolution,
                        resultingGuestID: resulting
                    ))
                }
            }
        }

        return Result(
            guests: guests,
            addedGuestIDs: added,
            mergedGuestIDs: merged,
            possibleDuplicates: possibleDuplicates,
            skippedRows: skipped,
            batchID: provenance.batchID
        )
    }

    static func fill(_ guest: inout EventGuest, from candidate: EventGuestCandidate, fields: Set<Field>) {
        if fields.contains(.role) { guest.role = candidate.role }
        if fields.contains(.affiliation) { guest.affiliation = candidate.affiliation }
        if fields.contains(.category) { guest.category = candidate.category }
        if fields.contains(.note) { guest.note = candidate.note }
        if fields.contains(.knownPerson) { guest.knownPersonID = candidate.knownPersonID }
    }

    // MARK: Matching state

    /// The list as it would look after the rows seen so far: what each known guest already has
    /// filled in, indexed by identity key and kept in order for possible-duplicate lookups.
    private struct MatchState {
        struct Entry {
            let target: Target
            let name: String
            var role: String?
            var affiliation: String?
            var category: String?
            var note: String?
            var knownPersonID: UUID?
        }

        private var entries: [Entry] = []
        private var indexByKey: [String: Int] = [:]
        private var indexByTarget: [Target: Int] = [:]

        init(existing: [EventGuest]) {
            for guest in existing {
                insert(Entry(
                    target: .existing(guest.id),
                    name: guest.name,
                    role: guest.role,
                    affiliation: guest.affiliation,
                    category: guest.category,
                    note: guest.note,
                    knownPersonID: guest.knownPersonID
                ))
            }
        }

        private mutating func insert(_ entry: Entry) {
            let key = EventGuestNameMatching.identityKey(entry.name)
            indexByTarget[entry.target] = entries.count
            // The first guest with a key wins; later identical existing entries are legacy duplicates.
            if indexByKey[key] == nil { indexByKey[key] = entries.count }
            entries.append(entry)
        }

        mutating func registerNew(_ candidate: EventGuestCandidate, index: Int) {
            insert(Entry(
                target: .row(index),
                name: candidate.name,
                role: candidate.role,
                affiliation: candidate.affiliation,
                category: candidate.category,
                note: candidate.note,
                knownPersonID: candidate.knownPersonID
            ))
        }

        func classify(_ candidate: EventGuestCandidate, index: Int) -> Outcome {
            let key = EventGuestNameMatching.identityKey(candidate.name)
            guard !key.isEmpty else { return .skip(.emptyName) }
            if let entryIndex = indexByKey[key] {
                let entry = entries[entryIndex]
                let fields = fillableFields(of: entry, from: candidate)
                return fields.isEmpty
                    ? .skip(.alreadyPresent(entry.target))
                    : .merge(into: entry.target, filling: fields)
            }
            if let similar = entries.first(where: {
                EventGuestNameMatching.isPossibleDuplicate($0.name, candidate.name)
            }) {
                return .possibleDuplicate(of: similar.target)
            }
            return .add
        }

        func fillableFields(of target: Target, from candidate: EventGuestCandidate) -> Set<Field> {
            guard let index = indexByTarget[target] else { return [] }
            return fillableFields(of: entries[index], from: candidate)
        }

        private func fillableFields(of entry: Entry, from candidate: EventGuestCandidate) -> Set<Field> {
            var fields = Set<Field>()
            if entry.role == nil, candidate.role != nil { fields.insert(.role) }
            if entry.affiliation == nil, candidate.affiliation != nil { fields.insert(.affiliation) }
            if entry.category == nil, candidate.category != nil { fields.insert(.category) }
            if entry.note == nil, candidate.note != nil { fields.insert(.note) }
            if entry.knownPersonID == nil, candidate.knownPersonID != nil { fields.insert(.knownPerson) }
            return fields
        }

        mutating func fill(_ target: Target, from candidate: EventGuestCandidate, fields: Set<Field>) {
            guard let index = indexByTarget[target] else { return }
            if fields.contains(.role) { entries[index].role = candidate.role }
            if fields.contains(.affiliation) { entries[index].affiliation = candidate.affiliation }
            if fields.contains(.category) { entries[index].category = candidate.category }
            if fields.contains(.note) { entries[index].note = candidate.note }
            if fields.contains(.knownPerson) { entries[index].knownPersonID = candidate.knownPersonID }
        }
    }
}

// MARK: - Paste parsing

/// Turns pasted text into candidates: one guest per line, `Name — Role — Affiliation`.
/// Fields may also be separated by `–`, ` - `, tab, `;` or (when nothing else is used) `,`.
/// Blank lines and `#` comments are ignored; list bullets and numbering ("1.", "•") are dropped.
nonisolated enum EventGuestListParser {
    static func parse(_ text: String) -> [EventGuestCandidate] {
        let cleaned = text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
        var result: [EventGuestCandidate] = []
        for rawLine in cleaned.split(whereSeparator: \.isNewline) {
            var line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            line = strippingListMarker(line)
            guard !line.isEmpty else { continue }
            let fields = splitFields(line)
            result.append(EventGuestCandidate(
                name: fields[0],
                role: fields.count > 1 ? fields[1] : nil,
                affiliation: fields.count > 2 ? fields[2...].joined(separator: ", ") : nil
            ))
        }
        return result
    }

    static func splitFields(_ line: String) -> [String] {
        // Em and en dashes split anywhere; a plain hyphen only with spaces around it, so
        // hyphenated names ("Anne-Marie") stay whole.
        for separator in ["—", "–", " - ", "\t", ";", ","] where line.contains(separator) {
            let parts = line.components(separatedBy: separator)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            // "Name —  — Affiliation" keeps its empty middle field in place.
            var trimmedParts = parts
            while let last = trimmedParts.last, last.isEmpty, trimmedParts.count > 1 { trimmedParts.removeLast() }
            return trimmedParts
        }
        return [line]
    }

    private static func strippingListMarker(_ line: String) -> String {
        var rest = Substring(line)
        for bullet in ["•", "·", "◦", "▪", "*", "- ", "– ", "— "] where rest.hasPrefix(bullet) {
            rest = rest.dropFirst(bullet.count)
            return rest.trimmingCharacters(in: .whitespaces)
        }
        // "12. Name" / "12) Name"
        let digits = rest.prefix(while: \.isNumber)
        if !digits.isEmpty, digits.count <= 4 {
            let after = rest.dropFirst(digits.count)
            if let marker = after.first, marker == "." || marker == ")", after.dropFirst().first?.isWhitespace == true {
                return after.dropFirst().trimmingCharacters(in: .whitespaces)
            }
        }
        return String(rest)
    }
}
