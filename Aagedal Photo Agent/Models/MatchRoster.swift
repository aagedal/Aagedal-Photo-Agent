import Foundation

/// Which side of a match a detection belongs to. Disambiguates the common case
/// where both teams field the same number, told apart by kit colour.
nonisolated enum TeamSide: String, Codable, Sendable, CaseIterable {
    case home
    case away
}

/// How a folder's numbers map to people.
///
/// - `team`: two teams that may share a number, told apart by kit colour (football etc.).
/// - `event`: one startlist where a bib number maps directly to an athlete, no team colour
///   (athletics, cycling, marathon). Colour clustering is skipped.
nonisolated enum MatchMode: String, Codable, Sendable, CaseIterable {
    case team
    case event
}

/// Per-folder match setup: which two teams are playing in this working folder.
///
/// The home/away `Team`s are stored both by id (for re-linking to the live
/// library) and as embedded snapshots, so the folder stays self-contained and
/// keeps resolving player names even if the global Team is later edited or
/// deleted. Persisted to `<folder>/.face_data/match_roster.json`.
nonisolated struct MatchRoster: Codable, Sendable {
    var folderURL: URL
    var homeTeamID: UUID?
    var awayTeamID: UUID?
    var homeTeamSnapshot: Team?
    var awayTeamSnapshot: Team?

    /// Whether this folder is a two-team match or a single-startlist event. Optional for
    /// backwards compatibility with rosters written before bib mode existed; `nil` ⇒ `.team`.
    var mode: MatchMode?

    /// Whether `clusterFlipped` is the photographer's decision for the current teams.
    var clusterMappingConfirmed: Bool
    /// The photographer's confirmed flip choice (swaps which colour cluster maps
    /// to home vs away). Persisted so re-scans reuse the decision.
    var clusterFlipped: Bool
    var lastUpdated: Date

    /// The photographer chose to review jersey numbers without choosing teams ("Continue without
    /// match"). Optional for backwards compatibility; `nil` ⇒ false.
    var reviewsWithoutTeams: Bool?
    /// Players named while reviewing without teams: number → name for this folder only. Kept out of
    /// the team snapshots so it never reaches the Teams library or the `{team1}`/`{match}`
    /// variables. One name per number (no sides); set up the match to tell two teams apart.
    var folderPlayers: [RosterPlayer]?

    init(
        folderURL: URL,
        homeTeamID: UUID? = nil,
        awayTeamID: UUID? = nil,
        homeTeamSnapshot: Team? = nil,
        awayTeamSnapshot: Team? = nil,
        mode: MatchMode? = nil,
        clusterMappingConfirmed: Bool = false,
        clusterFlipped: Bool = false,
        lastUpdated: Date = Date()
    ) {
        self.folderURL = folderURL
        self.homeTeamID = homeTeamID
        self.awayTeamID = awayTeamID
        self.homeTeamSnapshot = homeTeamSnapshot
        self.awayTeamSnapshot = awayTeamSnapshot
        self.mode = mode
        self.clusterMappingConfirmed = clusterMappingConfirmed
        self.clusterFlipped = clusterFlipped
        self.lastUpdated = lastUpdated
    }

    /// Whether the photographer swapped which shirt colour belongs to which team.
    var swapsShirtColors: Bool { clusterMappingConfirmed && clusterFlipped }

    /// The mode, defaulting legacy (un-set) rosters to a two-team match.
    var effectiveMode: MatchMode { mode ?? .team }

    /// The team snapshot for a given side, if set.
    func team(for side: TeamSide) -> Team? {
        switch side {
        case .home: return homeTeamSnapshot
        case .away: return awayTeamSnapshot
        }
    }

    /// In event mode the single startlist is held in the home slot (away stays nil).
    var eventStartlist: Team? { homeTeamSnapshot }

    /// True when enough is set up to resolve names: at least one team/startlist. A team match
    /// resolves best with both sides (kit colour then tells same-number players apart), but a
    /// photographer often only carries their own squad's sheet — so a single team is enough to
    /// start resolving. Numbers not on the configured team(s) simply stay unmatched, and the
    /// confirm-before-write review queue guards against mislabelling the opponent.
    var isReady: Bool {
        homeTeamSnapshot != nil || awayTeamSnapshot != nil
    }

    /// Reviewing numbers with the folder's own list of names, because no team is chosen.
    var isReviewingWithoutTeams: Bool {
        !isReady && reviewsWithoutTeams == true
    }

    /// What number resolution runs against: the match itself once a team is chosen; while
    /// reviewing without teams, the folder's own names as an event-style start list (numbers map
    /// straight to a name, no shirt colours). Nil when there is nothing to resolve against.
    var resolutionRoster: MatchRoster? {
        if isReady { return self }
        guard isReviewingWithoutTeams else { return nil }
        var roster = self
        roster.mode = .event
        roster.homeTeamID = nil
        roster.awayTeamID = nil
        roster.homeTeamSnapshot = Team(
            id: Self.folderPlayersTeamID,
            name: String(localized: "This folder", comment: "Name of the list of players named in one folder while reviewing jersey numbers without a match"),
            primaryColor: TeamKitColor(r: 0.5, g: 0.5, b: 0.5),
            roster: folderPlayers ?? [],
            createdAt: lastUpdated,
            updatedAt: lastUpdated
        )
        roster.awayTeamSnapshot = nil
        roster.clusterMappingConfirmed = true
        roster.clusterFlipped = false
        return roster
    }

    /// Stable id of the synthetic start list built from `folderPlayers`.
    static let folderPlayersTeamID = UUID(uuidString: "00000000-0000-0000-0000-00000000F01D")!

    /// Whether both sides are configured — the case where kit-colour clustering is meaningful.
    var hasBothTeams: Bool {
        homeTeamSnapshot != nil && awayTeamSnapshot != nil
    }

    /// Returns the preferred display tag and all `@` mention shortcut codes for a roster player.
    /// Always keeps the side fallback (`h<N>` / `a<N>` in team mode, `b<N>` in event mode)
    /// alongside any custom `Team.effectiveTaggingKey` (`<key><N>`).
    func mentionTags(forNumber number: Int, side: TeamSide) -> (primary: String, allCodes: [String]) {
        let team = team(for: side)
        let fallbackPrefix: String
        switch (effectiveMode, side) {
        case (.event, _): fallbackPrefix = "b"
        case (.team, .home): fallbackPrefix = "h"
        case (.team, .away): fallbackPrefix = "a"
        }
        let fallbackCode = "\(fallbackPrefix)\(number)"
        if let custom = team?.effectiveTaggingKey {
            let customCode = "\(custom)\(number)"
            return (primary: customCode, allCodes: [customCode, fallbackCode])
        }
        return (primary: fallbackCode, allCodes: [fallbackCode])
    }

    /// Deterministic roster entries (home then away) annotated with their `@` mention tags.
    func taggedPlayers() -> [(player: RosterPlayer, side: TeamSide, teamName: String, primaryTag: String, allCodes: [String])] {
        var result: [(player: RosterPlayer, side: TeamSide, teamName: String, primaryTag: String, allCodes: [String])] = []
        let sides: [TeamSide] = effectiveMode == .event ? [.home] : [.home, .away]
        for side in sides {
            guard let team = team(for: side) else { continue }
            let teamName = team.name.trimmingCharacters(in: .whitespacesAndNewlines)
            for player in team.roster.sorted(by: { ($0.number, $0.playerName) < ($1.number, $1.playerName) }) {
                let tags = mentionTags(forNumber: player.number, side: side)
                result.append((player, side, teamName, tags.primary, tags.allCodes))
            }
        }
        return result
    }

    /// Coaches and staff (home then away) with their `@` mention tags: the team prefix, `t`, and a
    /// 1-based position, e.g. `ht1` or `vgt1`. A code that would shadow a player's tag is dropped.
    func taggedStaff() -> [(member: TeamStaffMember, side: TeamSide, teamName: String, primaryTag: String?, allCodes: [String])] {
        var result: [(member: TeamStaffMember, side: TeamSide, teamName: String, primaryTag: String?, allCodes: [String])] = []
        var usedCodes = Set(taggedPlayers().flatMap(\.allCodes))
        let sides: [TeamSide] = effectiveMode == .event ? [.home] : [.home, .away]
        for side in sides {
            guard let team = team(for: side) else { continue }
            let teamName = team.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let fallbackPrefix = effectiveMode == .event ? "b" : (side == .home ? "h" : "a")
            let prefixes = [team.effectiveTaggingKey, fallbackPrefix].compactMap { $0 }
            for (index, member) in team.effectiveStaff.enumerated() {
                let codes = prefixes.map { "\($0)t\(index + 1)" }.filter { usedCodes.insert($0).inserted }
                result.append((member, side, teamName, codes.first, codes))
            }
        }
        return result
    }
}
