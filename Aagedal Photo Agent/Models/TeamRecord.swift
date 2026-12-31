import Foundation

/// A single roster entry: a jersey number mapped to a player name.
///
/// `knownPersonID` is the optional bridge to the face-recognition Known People
/// database. It stays `nil` until the photographer confirms a face↔number link,
/// at which point the matched face is promoted into Known People and its id is
/// stamped here — so future games recognise the player by face before the number
/// is even visible. The Team database itself never stores face embeddings.
nonisolated struct RosterPlayer: Codable, Identifiable, Sendable, Hashable {
    let id: UUID
    var number: Int
    var playerName: String
    var knownPersonID: UUID?

    init(
        id: UUID = UUID(),
        number: Int,
        playerName: String,
        knownPersonID: UUID? = nil
    ) {
        self.id = id
        self.number = number
        self.playerName = playerName
        self.knownPersonID = knownPersonID
    }
}

/// A coach, trainer, or other named person on a team sheet who wears no jersey number.
nonisolated struct TeamStaffMember: Codable, Identifiable, Sendable, Hashable {
    static let headCoachRole = "Head coach"
    static let defaultRole = "Coach"

    let id: UUID
    var name: String
    var role: String

    init(id: UUID = UUID(), name: String, role: String = TeamStaffMember.defaultRole) {
        self.id = id
        self.name = name
        self.role = role
    }

    var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The role, defaulting blank values to "Coach".
    var displayRole: String {
        let trimmed = role.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? Self.defaultRole : trimmed
    }
}

/// A configured team kit colour (sRGB, components 0...1).
nonisolated struct TeamKitColor: Codable, Sendable, Equatable, Hashable {
    /// Same colour as shown on screen. Converting through SwiftUI's `Color` shifts the components
    /// slightly each time, so `==` reports a difference between a colour and its own saved copy.
    func isSameColor(as other: TeamKitColor) -> Bool {
        abs(r - other.r) < 0.001 && abs(g - other.g) < 0.001 && abs(b - other.b) < 0.001
    }

    var r: Double
    var g: Double
    var b: Double

    init(r: Double, g: Double, b: Double) {
        self.r = r
        self.g = g
        self.b = b
    }
}

/// The sport a team (or startlist) plays, used to search/filter a large library.
nonisolated enum TeamSport: String, Codable, Sendable, CaseIterable {
    case football
    case handball
    case basketball
    case iceHockey
    case volleyball
    case rugby
    case americanFootball
    case athletics
    case cycling
    case other

    var displayName: String {
        switch self {
        case .football: String(localized: "Football")
        case .handball: String(localized: "Handball")
        case .basketball: String(localized: "Basketball")
        case .iceHockey: String(localized: "Ice hockey")
        case .volleyball: String(localized: "Volleyball")
        case .rugby: String(localized: "Rugby")
        case .americanFootball: String(localized: "American football")
        case .athletics: String(localized: "Athletics")
        case .cycling: String(localized: "Cycling")
        case .other: String(localized: "Other", comment: "Sport category: any other sport")
        }
    }

    /// SF Symbol representing this sport category across lists, filters, and pickers.
    var symbolName: String {
        switch self {
        case .football: "soccerball"
        case .handball: "figure.handball"
        case .basketball: "basketball"
        case .iceHockey: "hockey.puck"
        case .volleyball: "volleyball"
        case .rugby: "figure.rugby"
        case .americanFootball: "football"
        case .athletics: "figure.run"
        case .cycling: "figure.outdoor.cycle"
        case .other: "sportscourt"
        }
    }

    /// Whether this sport is played team against team, so a match has an opponent. Athletics and
    /// cycling are individual events with one start list. `.other` (and teams whose sport was
    /// never set) counts as a team sport, matching Match Setup's default two-team mode.
    var isTeamSport: Bool {
        switch self {
        case .athletics, .cycling: false
        default: true
        }
    }
}

/// The gender category a team or start list competes in. Kept as data instead of being typed
/// into the team name ("Norge (Kvinner)"), so captions can say it in the delivery language.
/// Optional on `Team`; `nil` means unspecified.
nonisolated enum TeamCategory: String, Codable, Sendable, CaseIterable {
    case women
    case men
    case mixed

    /// UI label in the app language.
    var displayName: String {
        switch self {
        case .women: String(localized: "Women", comment: "Team category: women's team")
        case .men: String(localized: "Men", comment: "Team category: men's team")
        case .mixed: String(localized: "Mixed", comment: "Team category: mixed team")
        }
    }

    var symbolName: String {
        switch self {
        case .women: "figure.stand.dress"
        case .men: "figure.stand"
        case .mixed: "figure.2"
        }
    }

    /// The word written into metadata by `{teamCategory}` / `{teamCategory:LANG}`. Metadata stays
    /// in the data language, not the UI language, so the language is chosen in the template.
    /// Unknown or missing languages fall back to English.
    func metadataWord(languageCode: String?) -> String {
        let code = (languageCode ?? "en")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
        let base = code.split(separator: "-").first.map(String.init) ?? code
        let words: (women: String, men: String, mixed: String)
        switch base {
        case "nb", "no", "nn": words = ("kvinner", "menn", "mixed")
        case "sv": words = ("damer", "herrar", "mixed")
        case "da": words = ("kvinder", "mænd", "mixed")
        case "de": words = ("Frauen", "Männer", "Mixed")
        case "fr": words = ("femmes", "hommes", "mixte")
        case "es": words = ("mujeres", "hombres", "mixto")
        case "zh": words = ("女子", "男子", "混合")
        default: words = ("women", "men", "mixed")
        }
        switch self {
        case .women: return words.women
        case .men: return words.men
        case .mixed: return words.mixed
        }
    }

    /// Language codes `{teamCategory:LANG}` knows, for documentation.
    static let metadataLanguageCodes = ["en", "nb", "nn", "sv", "da", "de", "fr", "es", "zh"]

    /// Recognizes a category typed at the end of a team name, e.g. "Norge (Kvinner)" or
    /// "Norway Women", returning the name without it. Only a trailing, clearly delimited word
    /// matches, so names such as "Manchester United" are never touched.
    static func splitTrailingCategory(from name: String) -> (name: String, category: TeamCategory)? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffixes: [(String, TeamCategory)] = [
            ("kvinner", .women), ("damer", .women), ("women", .women), ("woman", .women),
            ("ladies", .women), ("kvinder", .women), ("frauen", .women), ("femmes", .women),
            ("menn", .men), ("herrer", .men), ("herrar", .men), ("men", .men), ("mænd", .men),
            ("männer", .men), ("hommes", .men),
            ("mixed", .mixed), ("mix", .mixed), ("mixte", .mixed),
        ]
        let folded = trimmed.folding(options: [.caseInsensitive], locale: nil)
        for (word, category) in suffixes {
            for (open, close) in [("(", ")"), ("[", "]"), ("", "")] {
                let suffix = open.isEmpty ? " \(word)" : "\(open)\(word)\(close)"
                guard folded.hasSuffix(suffix) else { continue }
                var base = String(trimmed.dropLast(suffix.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if base.hasSuffix("-") || base.hasSuffix("–") || base.hasSuffix(",") {
                    base = String(base.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
                }
                guard !base.isEmpty else { continue }
                return (base, category)
            }
        }
        return nil
    }
}

/// A team in the reusable, iCloud-synced Teams library.
///
/// Stands alone with zero face data: the photographer enters or imports the team sheet
/// (number → player) up front. Kit colours drive the colour-based home/away
/// disambiguation when two teams share a number.
nonisolated struct Team: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var name: String
    var primaryColor: TeamKitColor
    /// Optional alternate (away/change) kit, worn when the primary clashes with the opponent.
    /// Considered alongside the primary when matching sampled colours to this team.
    var secondaryColor: TeamKitColor?
    /// Optional alternate kit for the goalkeeper, who often wears a different colour.
    var goalkeeperColor: TeamKitColor?
    /// Sport category for search/filter. Optional for backwards compatibility; `nil` ⇒ `.other`.
    var sport: TeamSport?
    /// Women / men / mixed. Optional for backwards compatibility; `nil` ⇒ unspecified. Absent in
    /// team files written before categories existed.
    var category: TeamCategory?
    /// Optional 2–4 letter custom prefix for `@` mention tagging (e.g. `"vg"` → `@vg7`).
    /// Requires 2–4 ASCII letters so it never overlaps single-letter `h`/`a` (home/away) or `f` (face).
    var taggingKey: String?
    var roster: [RosterPlayer]
    /// Coaches, trainers and other staff. Optional for backwards compatibility with team files
    /// written before staff existed; read through `effectiveStaff`.
    var staff: [TeamStaffMember]?
    /// Optional flag-like emblem shown in place of the kit-colour dot. Absent in older team files.
    var emblem: TeamEmblem?
    var createdAt: Date
    var updatedAt: Date

    init(
        id: UUID = UUID(),
        name: String,
        primaryColor: TeamKitColor,
        secondaryColor: TeamKitColor? = nil,
        goalkeeperColor: TeamKitColor? = nil,
        sport: TeamSport? = nil,
        category: TeamCategory? = nil,
        taggingKey: String? = nil,
        roster: [RosterPlayer] = [],
        staff: [TeamStaffMember]? = nil,
        emblem: TeamEmblem? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.primaryColor = primaryColor
        self.secondaryColor = secondaryColor
        self.goalkeeperColor = goalkeeperColor
        self.sport = sport
        self.category = category
        self.taggingKey = Self.sanitizedTaggingKey(taggingKey)
        self.roster = roster
        self.staff = staff?.isEmpty == true ? nil : staff
        self.emblem = emblem
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    /// The sport, defaulting legacy (un-set) teams to `.other`.
    var effectiveSport: TeamSport { sport ?? .other }

    /// Named staff in display order; blank rows are dropped.
    var effectiveStaff: [TeamStaffMember] {
        (staff ?? []).filter { !$0.trimmedName.isEmpty }
    }

    /// Sanitized custom tagging key (2–4 lowercase ASCII letters), or `nil` when unset/invalid.
    var effectiveTaggingKey: String? {
        Self.sanitizedTaggingKey(taggingKey)
    }

    /// Normalizes a user-supplied custom tagging key to 2–4 lowercase ASCII letters.
    /// Single-letter keys are rejected so they never collide with `h` (home), `a` (away), or `f` (face).
    static func sanitizedTaggingKey(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let letters = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .filter { $0.isASCII && $0.isLetter }
        guard letters.count >= 2 else { return nil }
        return String(letters.prefix(4))
    }

    /// Formats the `@` mention tag shown beside a roster player (e.g. `"vg7"` when a custom key
    /// is configured, otherwise `"\(fallbackPrefix)\(number)"` when provided).
    func mentionTag(forNumber number: Int, fallbackPrefix: String? = nil) -> String? {
        if let custom = effectiveTaggingKey {
            return "\(custom)\(number)"
        }
        if let fallbackPrefix, !fallbackPrefix.isEmpty {
            return "\(fallbackPrefix)\(number)"
        }
        return nil
    }

    /// Find the roster entry for a given number, if any.
    func player(forNumber number: Int) -> RosterPlayer? {
        roster.first { $0.number == number }
    }

    /// Returns a copy of `incoming` with `knownPersonID` links preserved from `existing`.
    /// Matches unique normalized player names first (so jersey number changes keep their face link),
    /// then falls back to unclaimed matching jersey numbers (so spelling fixes keep their face link).
    static func preservingFaceLinks(
        in incoming: [RosterPlayer],
        from existing: [RosterPlayer]
    ) -> [RosterPlayer] {
        let linkedExisting = existing.filter { $0.knownPersonID != nil }
        guard !linkedExisting.isEmpty else { return incoming }

        func normalized(_ name: String) -> String {
            name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }

        let byName = Dictionary(grouping: linkedExisting) { normalized($0.playerName) }
        var claimedExistingIDs = Set<UUID>()
        var result = incoming

        // Pass 1: unique normalized name match
        for index in result.indices where result[index].knownPersonID == nil {
            let key = normalized(result[index].playerName)
            guard !key.isEmpty,
                  let matches = byName[key],
                  matches.count == 1,
                  let match = matches.first,
                  !claimedExistingIDs.contains(match.id),
                  let personID = match.knownPersonID else { continue }
            result[index].knownPersonID = personID
            claimedExistingIDs.insert(match.id)
        }

        // Pass 2: unclaimed matching jersey number (preserves link across spelling corrections)
        let byNumber = Dictionary(
            linkedExisting.map { ($0.number, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        for index in result.indices where result[index].knownPersonID == nil {
            guard let match = byNumber[result[index].number],
                  !claimedExistingIDs.contains(match.id),
                  let personID = match.knownPersonID else { continue }
            result[index].knownPersonID = personID
            claimedExistingIDs.insert(match.id)
        }

        return result
    }
}

