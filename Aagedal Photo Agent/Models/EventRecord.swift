import Foundation

// MARK: - Event kind

/// The kind of event. A label only: it never changes behaviour.
///
/// Built-in kinds encode as their stable raw value (`"redCarpet"`, `"gala"`…). Anything else,
/// including text typed by the user or an agent, encodes as that plain string and decodes as
/// `.custom`, so a newer build's kind never fails to load in an older one.
nonisolated enum EventKind: Hashable, Sendable, Codable {
    case redCarpet
    case premiere
    case awards
    case gala
    case festival
    case political
    case other
    case custom(String)

    static let builtIns: [EventKind] = [.redCarpet, .premiere, .awards, .gala, .festival, .political, .other]

    /// The persisted string: a built-in raw value, or the custom text.
    var rawValue: String {
        switch self {
        case .redCarpet: "redCarpet"
        case .premiere: "premiere"
        case .awards: "awards"
        case .gala: "gala"
        case .festival: "festival"
        case .political: "political"
        case .other: "other"
        case .custom(let text): text
        }
    }

    /// Codec init: exact built-in raw values map to built-ins, blank means `.other`, and
    /// everything else is kept verbatim (trimmed) as `.custom`.
    init(rawValue: String) {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            self = .other
        } else if let builtIn = Self.builtIns.first(where: { $0.rawValue == trimmed }) {
            self = builtIn
        } else {
            self = .custom(trimmed)
        }
    }

    /// For text the user types as a custom kind: "Gala", "gala" or the localized name of a
    /// built-in kind picks that built-in instead of creating a look-alike custom kind.
    init(userText: String) {
        let trimmed = userText.trimmingCharacters(in: .whitespacesAndNewlines)
        let folded = trimmed.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        if let builtIn = Self.builtIns.first(where: { kind in
            [kind.rawValue, kind.englishName, kind.displayName].contains {
                $0.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current) == folded
            }
        }) {
            self = builtIn
        } else {
            self.init(rawValue: trimmed)
        }
    }

    var isCustom: Bool {
        if case .custom = self { return true }
        return false
    }

    /// English names, used only to recognise typed text (never shown).
    private var englishName: String {
        switch self {
        case .redCarpet: "Red Carpet"
        case .premiere: "Premiere"
        case .awards: "Awards"
        case .gala: "Gala"
        case .festival: "Festival"
        case .political: "Political"
        case .other: "Other"
        case .custom(let text): text
        }
    }

    var displayName: String {
        switch self {
        case .redCarpet: String(localized: "Red Carpet", comment: "Event type")
        case .premiere: String(localized: "Premiere", comment: "Event type")
        case .awards: String(localized: "Awards", comment: "Event type")
        case .gala: String(localized: "Gala", comment: "Event type")
        case .festival: String(localized: "Festival", comment: "Event type")
        case .political: String(localized: "Political", comment: "Event type")
        case .other: String(localized: "Other", comment: "Event type")
        case .custom(let text): text
        }
    }

    var symbolName: String {
        switch self {
        case .redCarpet: "camera.aperture"
        case .premiere: "film"
        case .awards: "trophy"
        case .gala: "sparkles"
        case .festival: "music.note.list"
        case .political: "building.columns"
        case .other, .custom: "calendar"
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(rawValue: try container.decode(String.self))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

// MARK: - Guest provenance

/// Where a guest came from. Batch IDs let a whole paste or agent batch be accepted or removed.
nonisolated enum GuestProvenance: Hashable, Sendable, Codable {
    case user
    case paste(batchID: UUID)
    case agent(batchID: UUID)
    case copied(fromEventID: UUID)

    var batchID: UUID? {
        switch self {
        case .paste(let id), .agent(let id): id
        case .user, .copied: nil
        }
    }

    private enum CodingKeys: String, CodingKey { case kind, batchID, eventID }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decodeIfPresent(String.self, forKey: .kind) ?? "user"
        switch kind {
        case "paste":
            if let id = try? container.decode(UUID.self, forKey: .batchID) {
                self = .paste(batchID: id)
            } else {
                self = .user
            }
        case "agent":
            if let id = try? container.decode(UUID.self, forKey: .batchID) {
                self = .agent(batchID: id)
            } else {
                self = .user
            }
        case "copied":
            if let id = try? container.decode(UUID.self, forKey: .eventID) {
                self = .copied(fromEventID: id)
            } else {
                self = .user
            }
        default:
            // Unknown future provenance reads as a hand-entered guest rather than failing.
            self = .user
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .user:
            try container.encode("user", forKey: .kind)
        case .paste(let id):
            try container.encode("paste", forKey: .kind)
            try container.encode(id, forKey: .batchID)
        case .agent(let id):
            try container.encode("agent", forKey: .kind)
            try container.encode(id, forKey: .batchID)
        case .copied(let id):
            try container.encode("copied", forKey: .kind)
            try container.encode(id, forKey: .eventID)
        }
    }
}

// MARK: - Guest

/// One person expected at an event. Names first: nothing here requires Known People.
/// Maps 1:1 onto `MissionPerson` (name, role, category, knownPersonID).
nonisolated struct EventGuest: Codable, Identifiable, Hashable, Sendable {
    var id: UUID
    var name: String
    var role: String?
    var affiliation: String?
    var category: String?
    /// Optional link to a Known Person. Never written by MCP.
    var knownPersonID: UUID?
    var note: String?
    var provenance: GuestProvenance
    /// True for paste/agent batches until the user accepts them.
    var needsReview: Bool
    var addedAt: Date

    init(
        id: UUID = UUID(),
        name: String,
        role: String? = nil,
        affiliation: String? = nil,
        category: String? = nil,
        knownPersonID: UUID? = nil,
        note: String? = nil,
        provenance: GuestProvenance = .user,
        needsReview: Bool = false,
        addedAt: Date = Date()
    ) {
        self.id = id
        self.name = EventGuest.cleanedName(name)
        self.role = EventGuest.cleanedField(role)
        self.affiliation = EventGuest.cleanedField(affiliation)
        self.category = EventGuest.cleanedField(category)
        self.knownPersonID = knownPersonID
        self.note = EventGuest.cleanedField(note)
        self.provenance = provenance
        self.needsReview = needsReview
        self.addedAt = addedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, role, affiliation, category, knownPersonID, note, provenance, needsReview, addedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        role = try container.decodeIfPresent(String.self, forKey: .role)
        affiliation = try container.decodeIfPresent(String.self, forKey: .affiliation)
        category = try container.decodeIfPresent(String.self, forKey: .category)
        knownPersonID = try container.decodeIfPresent(UUID.self, forKey: .knownPersonID)
        note = try container.decodeIfPresent(String.self, forKey: .note)
        provenance = (try? container.decodeIfPresent(GuestProvenance.self, forKey: .provenance)) ?? .user
        needsReview = try container.decodeIfPresent(Bool.self, forKey: .needsReview) ?? false
        addedAt = try container.decodeIfPresent(Date.self, forKey: .addedAt) ?? Date(timeIntervalSince1970: 0)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encodeIfPresent(role, forKey: .role)
        try container.encodeIfPresent(affiliation, forKey: .affiliation)
        try container.encodeIfPresent(category, forKey: .category)
        try container.encodeIfPresent(knownPersonID, forKey: .knownPersonID)
        try container.encodeIfPresent(note, forKey: .note)
        try container.encode(provenance, forKey: .provenance)
        try container.encode(needsReview, forKey: .needsReview)
        try container.encode(addedAt, forKey: .addedAt)
    }

    /// Trims and collapses runs of whitespace, so pasted "Anne  Hathaway" is stored once.
    static func cleanedName(_ value: String) -> String {
        value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func cleanedField(_ value: String?) -> String? {
        guard let value else { return nil }
        let cleaned = value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return cleaned.isEmpty ? nil : cleaned
    }

    /// The same person in the priority-people machinery.
    var missionPerson: MissionPerson {
        MissionPerson(id: id, name: name, role: role, category: category, knownPersonID: knownPersonID)
    }
}

// MARK: - Event

/// The Team of event photography: a library object holding the people expected at a red carpet,
/// premiere, awards show, gala, festival or political event.
nonisolated struct PhotoEvent: Codable, Identifiable, Hashable, Sendable {
    var id: UUID
    var name: String
    var kind: EventKind
    /// Day precision. Persisted as `yyyy-MM-dd`; in memory the start of that day in the current calendar.
    var startDate: Date?
    /// Festivals. Same representation as `startDate`.
    var endDate: Date?
    var venue: String?
    var city: String?
    var guests: [EventGuest]
    var captionTemplate: String?
    /// Bumped by the store on every write; guards against stale writes.
    var revision: Int
    var modifiedAt: Date
    /// Set by "Duplicate as Next Edition".
    var editionOf: UUID?

    init(
        id: UUID = UUID(),
        name: String,
        kind: EventKind = .other,
        startDate: Date? = nil,
        endDate: Date? = nil,
        venue: String? = nil,
        city: String? = nil,
        guests: [EventGuest] = [],
        captionTemplate: String? = nil,
        revision: Int = 0,
        modifiedAt: Date = Date(),
        editionOf: UUID? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.startDate = startDate
        self.endDate = endDate
        self.venue = venue
        self.city = city
        self.guests = guests
        self.captionTemplate = captionTemplate
        self.revision = revision
        self.modifiedAt = modifiedAt
        self.editionOf = editionOf
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, kind, startDate, endDate, venue, city, guests, captionTemplate, revision, modifiedAt, editionOf
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        kind = try container.decodeIfPresent(EventKind.self, forKey: .kind) ?? .other
        startDate = try EventDay.decode(container, forKey: .startDate)
        endDate = try EventDay.decode(container, forKey: .endDate)
        venue = try container.decodeIfPresent(String.self, forKey: .venue)
        city = try container.decodeIfPresent(String.self, forKey: .city)
        guests = try container.decodeIfPresent([EventGuest].self, forKey: .guests) ?? []
        captionTemplate = try container.decodeIfPresent(String.self, forKey: .captionTemplate)
        revision = try container.decodeIfPresent(Int.self, forKey: .revision) ?? 0
        modifiedAt = try container.decodeIfPresent(Date.self, forKey: .modifiedAt) ?? Date(timeIntervalSince1970: 0)
        editionOf = try container.decodeIfPresent(UUID.self, forKey: .editionOf)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(kind, forKey: .kind)
        try container.encodeIfPresent(startDate.map { EventDay.string(from: $0) }, forKey: .startDate)
        try container.encodeIfPresent(endDate.map { EventDay.string(from: $0) }, forKey: .endDate)
        try container.encodeIfPresent(venue, forKey: .venue)
        try container.encodeIfPresent(city, forKey: .city)
        try container.encode(guests, forKey: .guests)
        try container.encodeIfPresent(captionTemplate, forKey: .captionTemplate)
        try container.encode(revision, forKey: .revision)
        try container.encode(modifiedAt, forKey: .modifiedAt)
        try container.encodeIfPresent(editionOf, forKey: .editionOf)
    }

    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? String(localized: "Untitled Event") : trimmed
    }

    /// The year the event is filed under, from its start date.
    func year(calendar: Calendar = .current) -> Int? {
        startDate.map { calendar.component(.year, from: $0) }
    }

    /// Upcoming while today is on or before its last day. Undated events are neither.
    func isUpcoming(today: Date = Date(), calendar: Calendar = .current) -> Bool? {
        guard let last = endDate ?? startDate else { return nil }
        return calendar.startOfDay(for: last) >= calendar.startOfDay(for: today)
    }

    var guestsNeedingReview: Int { guests.filter(\.needsReview).count }
}

// MARK: - Day-precision dates

/// Event dates are calendar days, not instants: "14 March" must read as 14 March on every device
/// and in every time zone, so they persist as `yyyy-MM-dd` strings.
nonisolated enum EventDay {
    static func string(from date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 1, parts.day ?? 1)
    }

    static func date(from string: String, calendar: Calendar = .current) -> Date? {
        let pieces = string.split(separator: "-")
        guard pieces.count == 3,
              let year = Int(pieces[0]), let month = Int(pieces[1]), let day = Int(pieces[2]),
              (1...12).contains(month), (1...31).contains(day) else { return nil }
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        guard let date = calendar.date(from: components),
              calendar.component(.day, from: date) == day else { return nil }
        return calendar.startOfDay(for: date)
    }

    /// Accepts the day string, or a Foundation-encoded instant (normalised to its day).
    fileprivate static func decode<Key: CodingKey>(
        _ container: KeyedDecodingContainer<Key>,
        forKey key: Key
    ) throws -> Date? {
        guard container.contains(key), try !container.decodeNil(forKey: key) else { return nil }
        if let text = try? container.decode(String.self, forKey: key) {
            return date(from: text)
        }
        if let instant = try? container.decode(Date.self, forKey: key) {
            return Calendar.current.startOfDay(for: instant)
        }
        return nil
    }
}

// MARK: - Next edition

nonisolated enum EventEdition {
    /// "Duplicate as Next Edition": same type, venue, city, caption template and guests (with
    /// their roles); dates move forward one year keeping the duration; a year in the name is
    /// bumped. Coverage is derived from photos, so the new edition starts with none.
    static func nextEdition(
        of event: PhotoEvent,
        calendar: Calendar = .current,
        now: Date = Date()
    ) -> PhotoEvent {
        let newStart = event.startDate.map { shiftedOneYear($0, calendar: calendar) }
        var newEnd: Date?
        if let start = event.startDate, let end = event.endDate, let newStart {
            let days = calendar.dateComponents(
                [.day],
                from: calendar.startOfDay(for: start),
                to: calendar.startOfDay(for: end)
            ).day ?? 0
            newEnd = calendar.date(byAdding: .day, value: max(0, days), to: newStart)
        } else if let end = event.endDate {
            newEnd = shiftedOneYear(end, calendar: calendar)
        }
        let guests = event.guests.map { guest in
            EventGuest(
                name: guest.name,
                role: guest.role,
                affiliation: guest.affiliation,
                category: guest.category,
                knownPersonID: guest.knownPersonID,
                note: guest.note,
                provenance: .copied(fromEventID: event.id),
                needsReview: false,
                addedAt: now
            )
        }
        return PhotoEvent(
            name: bumpedName(event.name, fromYear: event.year(calendar: calendar)),
            kind: event.kind,
            startDate: newStart,
            endDate: newEnd,
            venue: event.venue,
            city: event.city,
            guests: guests,
            captionTemplate: event.captionTemplate,
            revision: 0,
            modifiedAt: now,
            editionOf: event.id
        )
    }

    /// One calendar year later. 29 February becomes 28 February in a non-leap year.
    static func shiftedOneYear(_ date: Date, calendar: Calendar = .current) -> Date {
        let day = calendar.startOfDay(for: date)
        return calendar.date(byAdding: .year, value: 1, to: day) ?? day
    }

    /// "Amanda Awards 2027" → "Amanda Awards 2028". Prefers the event's own start year; otherwise
    /// bumps the last four-digit year (1900–2199) in the name. A name without a year is kept.
    static func bumpedName(_ name: String, fromYear year: Int?) -> String {
        let pattern = #"(?<!\d)(19|20|21)\d{2}(?!\d)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return name }
        let ns = name as NSString
        let matches = regex.matches(in: name, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return name }
        let preferred = year.flatMap { year in
            matches.last { Int(ns.substring(with: $0.range)) == year }
        }
        guard let match = preferred ?? matches.last,
              let value = Int(ns.substring(with: match.range)) else { return name }
        return ns.replacingCharacters(in: match.range, with: String(value + 1))
    }
}
