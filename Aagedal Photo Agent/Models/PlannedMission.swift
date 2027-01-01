import Foundation
import UniformTypeIdentifiers

extension UTType {
    nonisolated static let photoAgentMissionPreset = UTType(
        exportedAs: QuickMissionPreset.dragTypeIdentifier,
        conformingTo: .utf8PlainText
    )
}

// MARK: - Mission Person

/// A person expected on a planned shoot. Used to prioritize "Person Shown" autocomplete
/// and face-naming suggestions without blindly stamping everyone onto every imported photo.
nonisolated struct MissionPerson: Codable, Identifiable, Hashable, Sendable {
    var id: UUID
    var name: String
    var role: String?
    var category: String?
    var knownPersonID: UUID?

    init(
        id: UUID = UUID(),
        name: String,
        role: String? = nil,
        category: String? = nil,
        knownPersonID: UUID? = nil
    ) {
        self.id = id
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedRole = role?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.role = (trimmedRole?.isEmpty == true) ? nil : trimmedRole
        let trimmedCategory = category?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.category = (trimmedCategory?.isEmpty == true) ? nil : trimmedCategory
        self.knownPersonID = knownPersonID
    }

    var displayLabel: String {
        if let role, !role.isEmpty {
            return "\(name) — \(role)"
        }
        if let category, !category.isEmpty {
            return "\(name) (\(category))"
        }
        return name
    }
}

/// Deterministic parser for pasting or importing a list of people for a planned mission.
/// Accepts one person per line in forms like:
/// - `Henrik Bjørdal`
/// - `Henrik Bjørdal — Vålerenga` (or `-`, `–`, `,`, `;`, `\t`)
nonisolated enum MissionPeopleListImporter {
    static func parse(
        _ text: String,
        mergingInto existing: [MissionPerson] = [],
        category: String? = nil
    ) -> [MissionPerson] {
        var result = existing
        var seenNormalizedNames = Set(
            existing.map { normalizedKey($0.name) }
        )
        let normalizedCategory = category?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveCategory = (normalizedCategory?.isEmpty == true) ? nil : normalizedCategory

        let cleanedText = text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
        for rawLine in cleanedText.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            if line.hasPrefix("#") { continue }

            let (name, role) = splitNameAndRole(from: line)
            guard !name.isEmpty else { continue }
            let key = normalizedKey(name)
            if seenNormalizedNames.contains(key) {
                // If an existing entry lacks a role or category and the imported line provides one, enrich it.
                if let idx = result.firstIndex(where: { normalizedKey($0.name) == key }) {
                    if let role, result[idx].role == nil {
                        result[idx].role = role
                    }
                    if let effectiveCategory, result[idx].category == nil {
                        result[idx].category = effectiveCategory
                    }
                }
                continue
            }
            seenNormalizedNames.insert(key)
            result.append(MissionPerson(name: name, role: role, category: effectiveCategory))
        }
        return result
    }

    /// Merges already-canonical names (such as Structured Person Shown or Quick List entries)
    /// without splitting on commas/dashes or skipping `#`-prefixed strings.
    static func mergeStructuredNames(
        _ names: [String],
        into existing: [MissionPerson] = [],
        category: String? = nil
    ) -> [MissionPerson] {
        var result = existing
        var seenNormalizedNames = Set(existing.map { normalizedKey($0.name) })
        let normalizedCategory = category?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveCategory = (normalizedCategory?.isEmpty == true) ? nil : normalizedCategory

        for rawName in names {
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            let key = normalizedKey(name)
            if seenNormalizedNames.contains(key) {
                if let effectiveCategory,
                   let idx = result.firstIndex(where: { normalizedKey($0.name) == key }),
                   result[idx].category == nil {
                    result[idx].category = effectiveCategory
                }
                continue
            }
            seenNormalizedNames.insert(key)
            result.append(MissionPerson(name: name, role: nil, category: effectiveCategory))
        }
        return result
    }

    private static func splitNameAndRole(from line: String) -> (String, String?) {
        // Explicit multi-character separators first so hyphenated names ("Anne-Marie") stay intact.
        for separator in [" — ", " – ", " - ", "\t", ";", ","] {
            if let range = line.range(of: separator) {
                let name = String(line[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                let role = String(line[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty {
                    return (name, role.isEmpty ? nil : role)
                }
            }
        }
        return (line, nil)
    }

    private static func normalizedKey(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }
}

// MARK: - Mission Contact (Private — never written to IPTC/XMP)

nonisolated struct MissionContact: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: UUID
    var name: String
    var role: String
    var phone: String
    var email: String

    init(
        id: UUID = UUID(),
        name: String = "",
        role: String = "",
        phone: String = "",
        email: String = ""
    ) {
        self.id = id
        self.name = name
        self.role = role
        self.phone = phone
        self.email = email
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, role, phone, email
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        self.role = try container.decodeIfPresent(String.self, forKey: .role) ?? ""
        self.phone = try container.decodeIfPresent(String.self, forKey: .phone) ?? ""
        self.email = try container.decodeIfPresent(String.self, forKey: .email) ?? ""
    }

    var isEmpty: Bool {
        name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && role.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && phone.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var displaySummary: String {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedRole = role.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedName.isEmpty, !trimmedRole.isEmpty {
            return "\(trimmedName) (\(trimmedRole))"
        }
        if !trimmedName.isEmpty { return trimmedName }
        if !trimmedRole.isEmpty { return trimmedRole }
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedEmail.isEmpty { return trimmedEmail }
        return phone.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Compares two contact lists by user-facing fields (ignoring synthetic `id`s from legacy JSON).
    static func hasSameContent(_ lhs: [MissionContact], _ rhs: [MissionContact]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return zip(lhs, rhs).allSatisfy { a, b in
            a.name == b.name && a.role == b.role && a.phone == b.phone && a.email == b.email
        }
    }
}

// MARK: - Optional Sports / Event Match Setup

nonisolated struct MissionMatchConfiguration: Codable, Equatable, Sendable {
    var mode: MatchMode
    var homeTeamID: UUID?
    var awayTeamID: UUID?
    var homeTeamSnapshot: Team?
    var awayTeamSnapshot: Team?

    init(
        mode: MatchMode = .team,
        homeTeamID: UUID? = nil,
        awayTeamID: UUID? = nil,
        homeTeamSnapshot: Team? = nil,
        awayTeamSnapshot: Team? = nil
    ) {
        self.mode = mode
        self.homeTeamID = homeTeamID
        self.awayTeamID = awayTeamID
        self.homeTeamSnapshot = homeTeamSnapshot
        self.awayTeamSnapshot = awayTeamSnapshot
    }

    var isConfigured: Bool {
        homeTeamSnapshot != nil || awayTeamSnapshot != nil
    }

    var summaryLabel: String? {
        switch mode {
        case .team:
            if let home = homeTeamSnapshot?.name, let away = awayTeamSnapshot?.name {
                return String(localized: "\(home) vs \(away)")
            }
            return homeTeamSnapshot?.name ?? awayTeamSnapshot?.name
        case .event:
            return homeTeamSnapshot?.name
        }
    }

    /// Builds a per-folder `MatchRoster` ready to be saved via `MatchRosterService`.
    func makeMatchRoster(for folderURL: URL) -> MatchRoster? {
        guard isConfigured else { return nil }
        return MatchRoster(
            folderURL: folderURL,
            homeTeamID: homeTeamID,
            awayTeamID: mode == .team ? awayTeamID : nil,
            homeTeamSnapshot: homeTeamSnapshot,
            awayTeamSnapshot: mode == .team ? awayTeamSnapshot : nil,
            mode: mode
        )
    }

    /// Prioritized people derived from configured teams / event startlist.
    var rosterPeople: [MissionPerson] {
        var teams: [Team] = []
        if let home = homeTeamSnapshot { teams.append(home) }
        if mode == .team, let away = awayTeamSnapshot { teams.append(away) }
        return FolderPrioritizedPeopleMerger.people(fromTeams: teams)
    }
}

/// Merges a folder's explicit mission prioritized people with any configured Match/Event Roster players.
nonisolated enum FolderPrioritizedPeopleMerger {
    static func people(fromRoster roster: MatchRoster?) -> [MissionPerson] {
        guard let roster, roster.isReady else { return [] }
        var teams: [Team] = []
        if let home = roster.homeTeamSnapshot { teams.append(home) }
        if roster.effectiveMode == .team, let away = roster.awayTeamSnapshot { teams.append(away) }
        return people(fromTeams: teams)
    }

    static func people(fromTeams teams: [Team]) -> [MissionPerson] {
        var seen = Set<String>()
        var result: [MissionPerson] = []
        for team in teams {
            let teamLabel = team.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let category = teamLabel.isEmpty ? nil : teamLabel
            for player in team.roster {
                let trimmedName = player.playerName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedName.isEmpty else { continue }
                let key = normalizedKey(trimmedName)
                guard seen.insert(key).inserted else { continue }
                let roleText = teamLabel.isEmpty ? "#\(player.number)" : "#\(player.number) \(teamLabel)"
                result.append(MissionPerson(
                    name: trimmedName,
                    role: roleText,
                    category: category,
                    knownPersonID: player.knownPersonID
                ))
            }
        }
        for team in teams {
            let teamLabel = team.name.trimmingCharacters(in: .whitespacesAndNewlines)
            for member in team.effectiveStaff where seen.insert(normalizedKey(member.trimmedName)).inserted {
                result.append(staffPerson(member, teamName: teamLabel))
            }
        }
        return result
    }

    static func merge(
        missionPeople: [MissionPerson],
        matchRoster: MatchRoster?
    ) -> [MissionPerson] {
        var seen = Set<String>()
        var merged: [MissionPerson] = []
        for person in missionPeople {
            let trimmed = person.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if seen.insert(normalizedKey(trimmed)).inserted {
                merged.append(person)
            }
        }
        for rosterPerson in people(fromRoster: matchRoster) {
            if seen.insert(normalizedKey(rosterPerson.name)).inserted {
                merged.append(rosterPerson)
            }
        }
        return merged
    }

    private static func staffPerson(_ member: TeamStaffMember, teamName: String) -> MissionPerson {
        MissionPerson(
            name: member.trimmedName,
            role: teamName.isEmpty ? member.displayRole : "\(member.displayRole) \(teamName)",
            category: teamName.isEmpty ? nil : teamName
        )
    }

    static func normalizedKey(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }

    /// Builds stable 1-based prioritized slots from Mission people followed by Match/Event Roster
    /// players, then coaches/staff (last, so adding one never renumbers a player). When a Mission person also appears on the Match Roster, their Mission slot keeps
    /// its position and inherits the roster jersey `@` tag codes (e.g. `vg7`, `h7`).
    ///
    /// Event guests (a folder's guest list) come after Mission people and before roster players.
    /// Their badge is the guest's role, or the event name.
    static func slots(
        missionPeople: [MissionPerson],
        matchRoster: MatchRoster?,
        eventGuests: [EventGuest] = [],
        eventName: String? = nil
    ) -> [FolderPrioritizedSlot] {
        let rosterEntries = matchRoster?.taggedPlayers() ?? []
        let staffEntries = matchRoster?.taggedStaff() ?? []
        var rosterByName: [String: (primaryTag: String?, allCodes: [String])] = [:]
        for entry in rosterEntries {
            let trimmed = entry.player.playerName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = normalizedKey(trimmed)
            if rosterByName[key] == nil {
                rosterByName[key] = (entry.primaryTag, entry.allCodes)
            }
        }
        for entry in staffEntries {
            let key = normalizedKey(entry.member.trimmedName)
            if rosterByName[key] == nil {
                rosterByName[key] = (entry.primaryTag, entry.allCodes)
            }
        }

        var seen = Set<String>()
        var result: [FolderPrioritizedSlot] = []

        func appendEntry(person: MissionPerson, badge: String, rosterTag: String?, extraCodes: [String]) {
            let slotNumber = result.count + 1
            var codes = ["\(slotNumber)"]
            for code in extraCodes where !codes.contains(code) {
                codes.append(code)
            }
            result.append(FolderPrioritizedSlot(
                slotNumber: slotNumber,
                person: person,
                badge: badge,
                rosterTag: rosterTag,
                shortcutCodes: codes
            ))
        }

        for person in missionPeople {
            let trimmed = person.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = normalizedKey(trimmed)
            guard seen.insert(key).inserted else { continue }
            let rosterMatch = rosterByName[key]
            appendEntry(
                person: person,
                badge: String(localized: "Mission", comment: "Badge: person comes from the planned mission"),
                rosterTag: rosterMatch?.primaryTag,
                extraCodes: rosterMatch?.allCodes ?? []
            )
        }

        let guestBadgeFallback = eventName.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : $0 }
            ?? String(localized: "Guest", comment: "Badge: person comes from the folder's event guest list")
        for guest in eventGuests {
            let trimmed = guest.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = normalizedKey(trimmed)
            guard seen.insert(key).inserted else { continue }
            let rosterMatch = rosterByName[key]
            appendEntry(
                person: guest.missionPerson,
                badge: guest.role ?? guestBadgeFallback,
                rosterTag: rosterMatch?.primaryTag,
                extraCodes: rosterMatch?.allCodes ?? []
            )
        }

        for entry in rosterEntries {
            let trimmed = entry.player.playerName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = normalizedKey(trimmed)
            guard seen.insert(key).inserted else { continue }
            let roleText = entry.teamName.isEmpty
                ? "#\(entry.player.number)"
                : "#\(entry.player.number) \(entry.teamName)"
            let person = MissionPerson(
                name: trimmed,
                role: roleText,
                category: entry.teamName.isEmpty ? nil : entry.teamName,
                knownPersonID: entry.player.knownPersonID
            )
            appendEntry(
                person: person,
                badge: String(localized: "Roster", comment: "Badge: person comes from the match roster"),
                rosterTag: entry.primaryTag,
                extraCodes: entry.allCodes
            )
        }

        for entry in staffEntries where seen.insert(normalizedKey(entry.member.trimmedName)).inserted {
            appendEntry(
                person: staffPerson(entry.member, teamName: entry.teamName),
                badge: FolderPrioritizedSlot.staffBadge,
                rosterTag: entry.primaryTag,
                extraCodes: entry.allCodes
            )
        }

        return result
    }
}

/// Stable 1-based entry in a folder's priority list (Mission + Match/Event Roster),
/// carrying both its slot number and any roster `@` mention codes (e.g. `vg7`, `h7`).
nonisolated struct FolderPrioritizedSlot: Identifiable, Hashable, Sendable {
    static let staffBadge = String(localized: "Staff", comment: "Badge: team staff member")

    var id: UUID { person.id }
    var isStaff: Bool { badge == Self.staffBadge }

    /// The first `limit` slots plus any staff beyond them: staff sort after every player, so a
    /// plain cut-off would always hide them.
    static func visible(_ slots: [FolderPrioritizedSlot], limit: Int) -> [FolderPrioritizedSlot] {
        slots.prefix(limit) + slots.dropFirst(limit).filter(\.isStaff)
    }

    let slotNumber: Int
    let person: MissionPerson
    let badge: String
    /// Primary jersey tag when backed by a Match/Event Roster (e.g. `"vg7"`, `"h7"`, `"b101"`).
    let rosterTag: String?
    /// All `@` mention codes resolving to this entry: `["<slotNumber>"]` plus roster codes.
    let shortcutCodes: [String]

    var slotBadge: String {
        if let rosterTag, !rosterTag.isEmpty {
            return "\(slotNumber) · \(rosterTag)"
        }
        return "\(slotNumber)"
    }

    /// True when `rawQuery` (with optional leading `@`) matches this slot's number or roster tag.
    func matchesQuery(_ rawQuery: String) -> Bool {
        let stripped = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .drop(while: { $0 == "@" })
        guard !stripped.isEmpty else { return false }
        let query = String(stripped)
        if shortcutCodes.contains(where: { $0 == query || $0.hasPrefix(query) }) {
            return true
        }
        let normName = Self.searchFolded(person.name)
        let normQuery = Self.searchFolded(query)
        return !normQuery.isEmpty && normName.contains(normQuery)
    }

    private static func searchFolded(_ value: String) -> String {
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

    /// True when `rawQuery` is an exact match for this slot's number or one of its roster codes.
    func matchesCodeExactly(_ rawQuery: String) -> Bool {
        let stripped = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .drop(while: { $0 == "@" })
        guard !stripped.isEmpty else { return false }
        return shortcutCodes.contains(String(stripped))
    }
}

// MARK: - Mission Color Palette

nonisolated enum MissionColorPreset: String, CaseIterable, Codable, Sendable, Identifiable {
    case blue = "#2563EB"
    case teal = "#0D9488"
    case indigo = "#6366F1"
    case purple = "#9333EA"
    case amber = "#D97706"
    case rose = "#E11D48"
    case emerald = "#059669"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .blue: return String(localized: "Blue")
        case .teal: return String(localized: "Teal")
        case .indigo: return String(localized: "Indigo")
        case .purple: return String(localized: "Purple")
        case .amber: return String(localized: "Amber")
        case .rose: return String(localized: "Rose")
        case .emerald: return String(localized: "Emerald")
        }
    }
}

// MARK: - Planned Mission

/// A personal scheduled shoot/assignment with pre-programmed IPTC metadata,
/// prioritized people for "Person Shown" auto-suggest, optional sports/event match setup,
/// and private shoot notes & contact info.
nonisolated struct PlannedMission: Codable, Identifiable, Equatable, Sendable {
    static let currentSchemaVersion = 1
    static let defaultDurationMinutes = 120

    var schemaVersion: Int
    var id: UUID
    var title: String
    var startDate: Date
    var endDate: Date
    var colorHex: String

    /// Pre-programmed IPTC metadata suggested at ingest.
    var metadata: IPTCMetadata
    /// When true and `metadata.latitude`/`longitude` are set, GPS coordinates are included on ingest.
    var includeGPS: Bool

    /// Prioritized people list used for "Person Shown" autocomplete and face naming.
    var prioritizedPeople: [MissionPerson]
    /// Optional two-team match or event startlist to seed `.face_data/match_roster.json` on ingest.
    var matchConfiguration: MissionMatchConfiguration?
    /// Optional reference to an event in the Events library. Its guest list becomes a
    /// priority source for the folder, read live so edits to the event carry through.
    var eventID: UUID?

    /// Private shoot notes (parking, accreditation, brief, embargo). Never written to IPTC/XMP.
    var shootNotes: String
    /// Private contact people for this assignment. Never written to IPTC/XMP.
    var contacts: [MissionContact]

    /// Folders where this mission has already been applied on ingest or manually linked.
    var linkedFolderPaths: [String]
    /// Optional macOS bookmark data keyed by standardized folder path so linked folders
    /// continue to resolve if renamed or moved on the same volume.
    var linkedFolderBookmarks: [String: Data]?
    var createdAt: Date
    var updatedAt: Date

    /// Convenience access to the primary (first) contact person.
    var contact: MissionContact {
        get { nonEmptyContacts.first ?? contacts.first ?? MissionContact() }
        set {
            if contacts.isEmpty {
                if !newValue.isEmpty {
                    contacts = [newValue]
                }
            } else {
                contacts[0] = newValue
            }
        }
    }

    var nonEmptyContacts: [MissionContact] {
        contacts.filter { !$0.isEmpty }
    }

    init(
        id: UUID = UUID(),
        title: String = "New Mission",
        startDate: Date,
        endDate: Date,
        colorHex: String = MissionColorPreset.blue.rawValue,
        metadata: IPTCMetadata = IPTCMetadata(),
        includeGPS: Bool = false,
        prioritizedPeople: [MissionPerson] = [],
        matchConfiguration: MissionMatchConfiguration? = nil,
        eventID: UUID? = nil,
        shootNotes: String = "",
        contact: MissionContact = MissionContact(),
        contacts: [MissionContact]? = nil,
        linkedFolderPaths: [String] = [],
        linkedFolderBookmarks: [String: Data]? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.schemaVersion = Self.currentSchemaVersion
        self.id = id
        self.title = title
        self.startDate = startDate
        self.endDate = max(endDate, startDate.addingTimeInterval(15 * 60))
        self.colorHex = colorHex
        self.metadata = metadata
        self.includeGPS = includeGPS
        self.prioritizedPeople = prioritizedPeople
        self.matchConfiguration = matchConfiguration
        self.eventID = eventID
        self.shootNotes = shootNotes
        if let contacts {
            self.contacts = contacts
        } else {
            self.contacts = contact.isEmpty ? [] : [contact]
        }
        self.linkedFolderPaths = linkedFolderPaths
        self.linkedFolderBookmarks = linkedFolderBookmarks
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, id, title, startDate, endDate, colorHex
        case metadata, includeGPS, prioritizedPeople, matchConfiguration, eventID
        case shootNotes, contact, contacts
        case linkedFolderPaths, linkedFolderBookmarks, createdAt, updatedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? Self.currentSchemaVersion
        self.id = try container.decode(UUID.self, forKey: .id)
        self.title = try container.decode(String.self, forKey: .title)
        self.startDate = try container.decode(Date.self, forKey: .startDate)
        self.endDate = try container.decode(Date.self, forKey: .endDate)
        self.colorHex = try container.decodeIfPresent(String.self, forKey: .colorHex) ?? MissionColorPreset.blue.rawValue
        self.metadata = try container.decodeIfPresent(IPTCMetadata.self, forKey: .metadata) ?? IPTCMetadata()
        self.includeGPS = try container.decodeIfPresent(Bool.self, forKey: .includeGPS) ?? false
        self.prioritizedPeople = try container.decodeIfPresent([MissionPerson].self, forKey: .prioritizedPeople) ?? []
        self.matchConfiguration = try container.decodeIfPresent(MissionMatchConfiguration.self, forKey: .matchConfiguration)
        self.eventID = try? container.decodeIfPresent(UUID.self, forKey: .eventID)
        self.shootNotes = try container.decodeIfPresent(String.self, forKey: .shootNotes) ?? ""
        if let decodedContacts = try container.decodeIfPresent([MissionContact].self, forKey: .contacts) {
            self.contacts = decodedContacts
        } else if let legacyContact = try container.decodeIfPresent(MissionContact.self, forKey: .contact),
                  !legacyContact.isEmpty {
            self.contacts = [legacyContact]
        } else {
            self.contacts = []
        }
        self.linkedFolderPaths = try container.decodeIfPresent([String].self, forKey: .linkedFolderPaths) ?? []
        self.linkedFolderBookmarks = try container.decodeIfPresent([String: Data].self, forKey: .linkedFolderBookmarks)
        self.createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        self.updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? self.createdAt
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(id, forKey: .id)
        try container.encode(title, forKey: .title)
        try container.encode(startDate, forKey: .startDate)
        try container.encode(endDate, forKey: .endDate)
        try container.encode(colorHex, forKey: .colorHex)
        try container.encode(metadata, forKey: .metadata)
        try container.encode(includeGPS, forKey: .includeGPS)
        try container.encode(prioritizedPeople, forKey: .prioritizedPeople)
        try container.encodeIfPresent(matchConfiguration, forKey: .matchConfiguration)
        try container.encodeIfPresent(eventID, forKey: .eventID)
        try container.encode(shootNotes, forKey: .shootNotes)
        try container.encode(contacts, forKey: .contacts)
        // Also persist the primary contact under the legacy `contact` key for backward compatibility.
        try container.encode(nonEmptyContacts.first ?? MissionContact(), forKey: .contact)
        try container.encode(linkedFolderPaths, forKey: .linkedFolderPaths)
        try container.encodeIfPresent(linkedFolderBookmarks, forKey: .linkedFolderBookmarks)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(updatedAt, forKey: .updatedAt)
    }

    var isIngested: Bool {
        !linkedFolderPaths.isEmpty
    }

    /// User-facing title shown on Planning timeline clips, sidebar rows, and ingest suggestions.
    /// Uses `title` when explicitly set (other than the default placeholder), otherwise falls back
    /// to the pre-programmed IPTC Headline, and finally `"Untitled Mission"`.
    var displayTitle: String {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedHeadline = metadata.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedTitle.isEmpty, trimmedTitle != "New Mission" {
            return trimmedTitle
        }
        if !trimmedHeadline.isEmpty {
            return trimmedHeadline
        }
        if trimmedTitle == "New Mission" {
            // Stored placeholder title (stays English in data); show it in the UI language.
            return String(localized: "New Mission")
        }
        return trimmedTitle.isEmpty ? String(localized: "Untitled Mission") : trimmedTitle
    }

    /// Updates `title` and keeps `metadata.title` (IPTC Headline) in sync when Headline was
    /// empty or previously matched `title`, avoiding stale headlines after renaming a clip.
    mutating func updateTitle(_ newValue: String) {
        let previousTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let previousHeadline = metadata.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
        title = newValue
        if previousHeadline.isEmpty || previousHeadline == previousTitle {
            metadata.title = trimmed.isEmpty ? nil : newValue
        }
    }

    /// Updates the pre-programmed IPTC Headline (`metadata.title`) and keeps `title` in sync so
    /// Planning timeline clips, sidebar rows, and ingest folder names reflect the new headline.
    mutating func updateHeadline(_ newValue: String) {
        let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let previousHeadline = metadata.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let previousTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        metadata.title = trimmed.isEmpty ? nil : newValue
        if !trimmed.isEmpty {
            title = trimmed
        } else if previousTitle == previousHeadline {
            title = ""
        }
    }

    var hasPreprogrammedMetadata: Bool {
        let m = effectiveMetadataForIngest()
        return !(m.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            || !(m.description?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            || !m.keywords.isEmpty
            || !(m.city?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            || !(m.sublocation?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            || !(m.country?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            || !(m.event?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            || !(m.jobId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            || !(m.credit?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            || !(m.copyright?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            || !(m.creator?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            || (m.latitude != nil && m.longitude != nil)
    }

    /// Returns the IPTC metadata that should be applied when the user accepts this mission.
    /// Private fields (`shootNotes`, `contact`) and per-image `personShown` are NEVER included,
    /// and GPS is stripped unless `includeGPS` is enabled.
    func effectiveMetadataForIngest() -> IPTCMetadata {
        var copy = metadata
        // Person Shown is strictly per-image, never stamped globally onto an entire shoot.
        copy.personShown = []
        if !includeGPS {
            copy.latitude = nil
            copy.longitude = nil
        }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if (copy.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true),
           !trimmedTitle.isEmpty,
           trimmedTitle != "New Mission" {
            copy.title = trimmedTitle
        }
        return copy
    }

    /// Builds the private folder sidecar context for a linked/ingested folder.
    func makeFolderContext(linkedAt: Date = Date()) -> FolderMissionContext {
        let activeContacts = nonEmptyContacts
        return FolderMissionContext(
            missionID: id,
            missionTitle: displayTitle,
            scheduledStart: startDate,
            scheduledEnd: endDate,
            prioritizedPeople: prioritizedPeople,
            eventID: eventID,
            shootNotes: shootNotes,
            contact: activeContacts.first,
            contacts: activeContacts.isEmpty ? nil : activeContacts,
            linkedAt: linkedAt,
            updatedAt: updatedAt
        )
    }

    /// Short human-readable summary of what applying this mission will attach.
    var ingestCapabilitySummary: String {
        var parts: [String] = []
        if hasPreprogrammedMetadata { parts.append(String(localized: "Metadata")) }
        if !metadata.keywords.isEmpty {
            parts.append(String(localized: "\(metadata.keywords.count) kw", comment: "Abbreviation: number of keywords"))
        }
        if includeGPS, metadata.latitude != nil, metadata.longitude != nil { parts.append("GPS") }
        if let matchSummary = matchConfiguration?.summaryLabel {
            parts.append(String(localized: "Match: \(matchSummary)"))
        }
        if !prioritizedPeople.isEmpty {
            parts.append(prioritizedPeople.count == 1
                ? String(localized: "1 priority person")
                : String(localized: "\(prioritizedPeople.count) priority people"))
        }
        return parts.isEmpty ? String(localized: "Folder title & shoot link") : parts.joined(separator: " · ")
    }
}

// MARK: - Folder Mission Context (Private sidecar at <folder>/.photo_metadata/mission_context.json)

/// Lightweight private context attached to a photo folder when a planned mission is applied.
/// Stored as open JSON inside `<folder>/.photo_metadata/mission_context.json` so it travels
/// with the folder across renames and moves, survives face-data cleanup, and is NEVER written
/// into IPTC/XMP metadata.
nonisolated struct FolderMissionContext: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var missionID: UUID
    var missionTitle: String
    var scheduledStart: Date?
    var scheduledEnd: Date?
    var prioritizedPeople: [MissionPerson]
    /// Event (in the Events library) whose guest list the mission brought along.
    /// Optional so older sidecars decode unchanged.
    var eventID: UUID?
    var shootNotes: String
    /// Legacy primary contact person (retained for backward compatibility with older sidecars).
    var contact: MissionContact?
    /// All contact people attached to this mission.
    var contacts: [MissionContact]?
    var linkedAt: Date
    /// Timestamp of the last edit to this context (or the mission snapshot that produced it),
    /// used to reconcile changes if a linked folder was renamed/moved while offline.
    var updatedAt: Date?

    init(
        missionID: UUID,
        missionTitle: String,
        scheduledStart: Date? = nil,
        scheduledEnd: Date? = nil,
        prioritizedPeople: [MissionPerson] = [],
        eventID: UUID? = nil,
        shootNotes: String = "",
        contact: MissionContact? = nil,
        contacts: [MissionContact]? = nil,
        linkedAt: Date = Date(),
        updatedAt: Date? = nil
    ) {
        self.schemaVersion = Self.currentSchemaVersion
        self.missionID = missionID
        self.missionTitle = missionTitle
        self.scheduledStart = scheduledStart
        self.scheduledEnd = scheduledEnd
        self.prioritizedPeople = prioritizedPeople
        self.eventID = eventID
        self.shootNotes = shootNotes
        if let contacts {
            let nonEmpty = contacts.filter { !$0.isEmpty }
            self.contacts = nonEmpty.isEmpty ? nil : nonEmpty
            self.contact = nonEmpty.first
        } else {
            self.contact = contact
            self.contacts = (contact.map { $0.isEmpty ? nil : [$0] }) ?? nil
        }
        self.linkedAt = linkedAt
        self.updatedAt = updatedAt ?? linkedAt
    }

    /// Non-empty contacts for this folder, falling back to legacy single `contact` if `contacts` is absent.
    var effectiveContacts: [MissionContact] {
        if let contacts {
            return contacts.filter { !$0.isEmpty }
        }
        if let contact, !contact.isEmpty {
            return [contact]
        }
        return []
    }

    var effectiveUpdatedAt: Date {
        updatedAt ?? linkedAt
    }

    var prioritizedPersonNames: [String] {
        prioritizedPeople.map(\.name).filter { !$0.isEmpty }
    }
}

// MARK: - Ingest Mission Suggestion Matcher

nonisolated enum MissionSuggestionMatchReason: Equatable, Sendable {
    case timeWindowOverlap
    case sameCaptureDay
    case nearbyDay(dayDelta: Int)

    var badgeText: String {
        switch self {
        case .timeWindowOverlap:
            return String(localized: "Exact time match")
        case .sameCaptureDay:
            return String(localized: "Same day")
        case .nearbyDay(let delta):
            if delta == -1 { return String(localized: "Day before") }
            if delta == 1 { return String(localized: "Day after") }
            return delta < 0 ? String(localized: "\(-delta) days earlier") : String(localized: "\(delta) days later")
        }
    }
}

nonisolated struct MissionSuggestion: Identifiable, Equatable, Sendable {
    var id: UUID { mission.id }
    let mission: PlannedMission
    let reason: MissionSuggestionMatchReason
    let score: Int
}

/// Pure, deterministic matcher that ranks planned missions for an import batch or capture-date group.
/// Suggestions are always opt-in: this matcher never mutates files or metadata.
nonisolated enum MissionSuggestionMatcher {
    /// Matches planned missions against a capture date string (`yyyy-MM-dd`) and optional EXIF capture timestamps.
    static func suggestions(
        forCaptureDateString dateString: String?,
        captureTimes: [Date],
        missions: [PlannedMission],
        referenceDate: Date = Date(),
        calendar: Calendar = .current,
        nearbyDayTolerance: Int = 2,
        limit: Int = 5
    ) -> [MissionSuggestion] {
        guard !missions.isEmpty, limit > 0 else { return [] }

        let anchorDay: Date
        let captureInterval: DateInterval?
        if let minTime = captureTimes.min(), let maxTime = captureTimes.max() {
            anchorDay = calendar.startOfDay(for: minTime)
            captureInterval = DateInterval(start: minTime, end: max(minTime, maxTime))
        } else if let dateString, let parsedDay = parseCaptureDateString(dateString, calendar: calendar) {
            anchorDay = calendar.startOfDay(for: parsedDay)
            captureInterval = nil
        } else {
            anchorDay = calendar.startOfDay(for: referenceDate)
            captureInterval = nil
        }

        // Allow 45 minutes of clock-skew / early-arrival buffer when testing time overlap.
        let overlapGrace: TimeInterval = 45 * 60
        var ranked: [MissionSuggestion] = []

        for mission in missions {
            let missionStartDay = calendar.startOfDay(for: mission.startDate)
            let missionEndDay = calendar.startOfDay(for: mission.endDate)
            let dayDelta = calendar.dateComponents([.day], from: anchorDay, to: missionStartDay).day ?? 999

            let spansAnchorDay = anchorDay >= missionStartDay && anchorDay <= missionEndDay
            var matchedReason: MissionSuggestionMatchReason?
            var score = 0

            if let captureInterval {
                let paddedStart = mission.startDate.addingTimeInterval(-overlapGrace)
                let paddedEnd = max(paddedStart, mission.endDate.addingTimeInterval(overlapGrace))
                let paddedMission = DateInterval(start: paddedStart, end: paddedEnd)
                if paddedMission.intersects(captureInterval) {
                    let overlapStart = max(paddedMission.start, captureInterval.start)
                    let overlapEnd = min(paddedMission.end, captureInterval.end)
                    let overlapMinutes = Int(max(0, overlapEnd.timeIntervalSince(overlapStart)) / 60)
                    matchedReason = .timeWindowOverlap
                    score = 10_000 + min(overlapMinutes, 1_440)
                }
            }

            if matchedReason == nil, spansAnchorDay {
                matchedReason = .sameCaptureDay
                // Prefer missions whose start time is closest to the capture timestamps if known.
                let proximityBonus: Int
                if let firstCapture = captureTimes.min() {
                    let hoursApart = abs(firstCapture.timeIntervalSince(mission.startDate)) / 3600
                    proximityBonus = max(0, 500 - Int(hoursApart * 20))
                } else {
                    proximityBonus = 0
                }
                score = 5_000 + proximityBonus
            }

            if matchedReason == nil, abs(dayDelta) <= nearbyDayTolerance {
                matchedReason = .nearbyDay(dayDelta: dayDelta)
                // Slightly prefer missions before/on capture day over future ones when ingesting late.
                let directionPenalty = dayDelta > 0 ? 50 : 0
                score = 1_000 - abs(dayDelta) * 200 - directionPenalty
            }

            if let reason = matchedReason {
                // Slightly prefer un-ingested missions over already-ingested ones on tie.
                let uningestedBonus = mission.isIngested ? 0 : 25
                ranked.append(MissionSuggestion(
                    mission: mission,
                    reason: reason,
                    score: score + uningestedBonus
                ))
            }
        }

        return ranked
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.mission.startDate < rhs.mission.startDate
            }
            .prefix(limit)
            .map { $0 }
    }

    private static func parseCaptureDateString(_ value: String, calendar: Calendar) -> Date? {
        let prefix = String(value.prefix(10))
        let parts = prefix.split { $0 == "-" || $0 == ":" }
        guard parts.count == 3,
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              let day = Int(parts[2]) else { return nil }
        return calendar.date(from: DateComponents(year: year, month: month, day: day))
    }
}

// MARK: - Quick Mission Presets

/// User-editable reusable mission preset shown in the Planning sidebar.
/// Click to schedule immediately or drag onto any day track in the timeline.
nonisolated struct QuickMissionPreset: Codable, Identifiable, Equatable, Hashable, Sendable {
    static let dragTypeIdentifier = "com.aagedal.photo-agent.mission-preset"
    static let dragPayloadPrefix = "aagedal-mission-preset:"

    var id: UUID
    var title: String
    var colorHex: String
    var durationMinutes: Int
    var keywords: [String]
    var matchMode: MatchMode?
    var defaultEvent: String?
    var defaultCity: String?
    var defaultSublocation: String?
    var shootNotes: String

    init(
        id: UUID = UUID(),
        title: String,
        colorHex: String = MissionColorPreset.blue.rawValue,
        durationMinutes: Int = PlannedMission.defaultDurationMinutes,
        keywords: [String] = [],
        matchMode: MatchMode? = nil,
        defaultEvent: String? = nil,
        defaultCity: String? = nil,
        defaultSublocation: String? = nil,
        shootNotes: String = ""
    ) {
        self.id = id
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        self.title = trimmed.isEmpty ? String(localized: "Untitled Preset") : trimmed
        self.colorHex = colorHex
        self.durationMinutes = min(24 * 60, max(15, durationMinutes))
        self.keywords = keywords
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        self.matchMode = matchMode
        self.defaultEvent = Self.cleanedOptional(defaultEvent)
        self.defaultCity = Self.cleanedOptional(defaultCity)
        self.defaultSublocation = Self.cleanedOptional(defaultSublocation)
        self.shootNotes = shootNotes.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var clampedDurationMinutes: Int {
        min(24 * 60, max(15, durationMinutes))
    }

    var formattedDuration: String {
        let mins = clampedDurationMinutes
        let hours = mins / 60
        let rem = mins % 60
        if hours > 0 && rem > 0 { return String(localized: "\(hours)h \(rem)m", comment: "Duration: hours and minutes") }
        if hours > 0 { return String(localized: "\(hours)h", comment: "Duration: hours") }
        return String(localized: "\(rem)m", comment: "Duration: minutes")
    }

    var dragPayload: String {
        Self.dragPayloadPrefix + id.uuidString
    }

    static func presetID(fromDragPayload payload: String) -> UUID? {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(dragPayloadPrefix) else { return nil }
        return UUID(uuidString: String(trimmed.dropFirst(dragPayloadPrefix.count)))
    }

    func makeMission(startDate: Date, endDate: Date? = nil) -> PlannedMission {
        var meta = IPTCMetadata()
        meta.keywords = keywords
        meta.event = defaultEvent
        meta.city = defaultCity
        meta.sublocation = defaultSublocation
        let resolvedEndDate = endDate ?? startDate.addingTimeInterval(TimeInterval(clampedDurationMinutes * 60))
        return PlannedMission(
            title: title,
            startDate: startDate,
            endDate: resolvedEndDate,
            colorHex: colorHex,
            metadata: meta,
            matchConfiguration: matchMode.map { MissionMatchConfiguration(mode: $0) },
            shootNotes: shootNotes
        )
    }

    static let defaults: [QuickMissionPreset] = [
        QuickMissionPreset(
            id: UUID(uuidString: "11111111-1111-1111-1111-111111111101")!,
            title: String(localized: "Sports Match"),
            colorHex: MissionColorPreset.blue.rawValue,
            durationMinutes: PlannedMission.defaultDurationMinutes,
            keywords: ["sports"],
            matchMode: .team
        ),
        QuickMissionPreset(
            id: UUID(uuidString: "11111111-1111-1111-1111-111111111102")!,
            title: String(localized: "Press Briefing"),
            colorHex: MissionColorPreset.teal.rawValue,
            durationMinutes: PlannedMission.defaultDurationMinutes,
            keywords: ["news", "press"]
        ),
        QuickMissionPreset(
            id: UUID(uuidString: "11111111-1111-1111-1111-111111111103")!,
            title: String(localized: "Editorial Portrait"),
            colorHex: MissionColorPreset.purple.rawValue,
            durationMinutes: PlannedMission.defaultDurationMinutes,
            keywords: ["portrait", "editorial"]
        ),
    ]

    private static func cleanedOptional(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
