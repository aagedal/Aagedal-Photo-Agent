import Foundation

/// A match's team sheets laid out for picking a name: one column per team (or one startlist),
/// players by number, then coaches and staff.
nonisolated struct TeamSheet: Sendable {
    struct Entry: Identifiable, Sendable {
        let id: String
        let name: String
        /// Set for players; staff wear no number.
        let player: RosterPlayer?
        /// Set for staff.
        let role: String?
    }

    struct Column: Identifiable, Sendable {
        let side: TeamSide
        let teamName: String
        let entries: [Entry]
        var id: TeamSide { side }
    }

    let columns: [Column]

    init(match: MatchRoster, displayName: (RosterPlayer) -> String = { $0.playerName }) {
        let players = match.taggedPlayers()
        let staff = match.taggedStaff()
        let isEvent = match.effectiveMode == .event
        let sides: [TeamSide] = isEvent ? [.home] : [.home, .away]
        columns = sides.compactMap { side in
            guard let team = match.team(for: side) else { return nil }
            let name = team.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let fallback = isEvent
                ? String(localized: "Startlist", comment: "Team sheet column title for an event without teams")
                : (side == .home ? String(localized: "Home", comment: "Home team") : String(localized: "Away", comment: "Away team"))
            let playerEntries = players.filter { $0.side == side }.map {
                Entry(id: "\(side.rawValue)-\($0.player.id)", name: displayName($0.player), player: $0.player, role: nil)
            }
            let staffEntries = staff.filter { $0.side == side && !$0.member.trimmedName.isEmpty }.map {
                Entry(id: "\(side.rawValue)-\($0.member.id)", name: $0.member.trimmedName, player: nil, role: $0.member.displayRole)
            }
            return Column(side: side, teamName: name.isEmpty ? fallback : name, entries: playerEntries + staffEntries)
        }
    }

    /// Entries matching what was typed: a number matches exactly that number, anything else
    /// matches part of a name or role. Empty text matches nothing, so nothing is preselected.
    func matches(_ text: String) -> [Entry] {
        let query = text.trimmingCharacters(in: CharacterSet(charactersIn: "#").union(.whitespacesAndNewlines))
        guard !query.isEmpty else { return [] }
        let entries = columns.flatMap(\.entries)
        if let number = Int(query) { return entries.filter { $0.player?.number == number } }
        func contains(_ text: String?) -> Bool {
            text?.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
        return entries.filter { contains($0.name) || contains($0.role) }
    }
}
