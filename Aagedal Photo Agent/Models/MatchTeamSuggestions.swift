import Foundation

/// A match saved for another folder nearby (a sibling shoot folder), offered again when a new
/// folder has no match yet.
nonisolated struct RecentFolderMatch: Equatable, Sendable {
    let homeTeamID: UUID
    let awayTeamID: UUID?
    let folderName: String
    let lastUpdated: Date
}

/// Teams the jersey review queue suggests before a match is set up: teams whose players were
/// recognised in the folder, and the matches of neighbouring folders. Pure, so it's testable;
/// picking a suggestion goes through the same `setMatchTeams` as the quick pick.
nonisolated enum MatchTeamSuggestions {
    struct Suggestion: Equatable, Identifiable, Sendable {
        enum Reason: Equatable, Sendable {
            /// This many of the teams' players are named or recognised in the folder.
            case recognisedPlayers(Int)
            /// The match set up for a neighbouring folder.
            case recentMatch(folderName: String)
        }

        let home: Team
        let away: Team?
        let reason: Reason

        var id: String { "\(home.id.uuidString)-\(away?.id.uuidString ?? "none")" }

        static func == (lhs: Suggestion, rhs: Suggestion) -> Bool {
            lhs.home.id == rhs.home.id && lhs.away?.id == rhs.away?.id && lhs.reason == rhs.reason
        }
    }

    /// Up to `limit` suggestions: the teams with recognised players first (best two paired when
    /// they can play each other), then recent matches of neighbouring folders, newest first.
    /// Teams that no longer exist in the library are skipped, and each pairing is offered once.
    static func suggestions(
        library: [Team],
        folderPersonNames: [String],
        folderKnownPersonIDs: Set<UUID>,
        recentMatches: [RecentFolderMatch],
        limit: Int = 3
    ) -> [Suggestion] {
        guard limit > 0 else { return [] }
        let teamSports = library.filter(\.effectiveSport.isTeamSport)
        let names = Set(folderPersonNames.map(InlineMentionService.canonicalKey))
        var result: [Suggestion] = []
        var offered = Set<Set<UUID>>()

        func offer(_ suggestion: Suggestion) {
            let pairing = Set([suggestion.home.id] + (suggestion.away.map { [$0.id] } ?? []))
            guard result.count < limit, offered.insert(pairing).inserted else { return }
            result.append(suggestion)
        }

        // Teams with players recognised in the folder.
        let scored: [(team: Team, count: Int)] = teamSports.compactMap { team in
            let count = team.roster.count { player in
                if let id = player.knownPersonID, folderKnownPersonIDs.contains(id) { return true }
                return names.contains(InlineMentionService.canonicalKey(player.playerName))
            }
            return count > 0 ? (team, count) : nil
        }
        .sorted {
            if $0.count != $1.count { return $0.count > $1.count }
            return $0.team.name.localizedStandardCompare($1.team.name) == .orderedAscending
        }
        if let best = scored.first {
            let opponent = scored.dropFirst().first { MatchTeamFilter.areCompatible(best.team, $0.team) }
            offer(Suggestion(home: best.team, away: opponent?.team,
                             reason: .recognisedPlayers(best.count + (opponent?.count ?? 0))))
        }

        // Matches of neighbouring folders.
        let teamsByID = Dictionary(teamSports.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for match in recentMatches.sorted(by: { $0.lastUpdated > $1.lastUpdated }) {
            guard let home = teamsByID[match.homeTeamID] else { continue }
            let away = match.awayTeamID.flatMap { teamsByID[$0] }
            if match.awayTeamID != nil, away == nil { continue }
            offer(Suggestion(home: home, away: away, reason: .recentMatch(folderName: match.folderName)))
        }
        return result
    }

    /// The matches saved in the folders next to `folderURL` (for a `RAW`/`JPEG` subfolder, next
    /// to the shoot folder), newest first. Reads at most `maxFolders` of the most recently
    /// changed neighbours, so a large archive stays quick.
    @concurrent
    static func recentNeighbourMatches(around folderURL: URL, maxFolders: Int = 40) async -> [RecentFolderMatch] {
        let standardized = folderURL.standardizedFileURL
        let leaf = standardized.lastPathComponent.uppercased()
        let shootFolder = (leaf == "RAW" || leaf == "JPEG") ? standardized.deletingLastPathComponent() : standardized
        let parent = shootFolder.deletingLastPathComponent()
        guard parent.path != shootFolder.path else { return [] }
        let fileManager = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .contentModificationDateKey]
        guard let entries = try? fileManager.contentsOfDirectory(
            at: parent, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
        ) else { return [] }
        let neighbours = entries
            .filter { $0.standardizedFileURL.path != shootFolder.standardizedFileURL.path }
            .compactMap { url -> (URL, Date)? in
                guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isDirectory == true else { return nil }
                return (url, values.contentModificationDate ?? .distantPast)
            }
            .sorted { $0.1 > $1.1 }
            .prefix(maxFolders)
        var matches: [RecentFolderMatch] = []
        for (url, _) in neighbours {
            if Task.isCancelled { return [] }
            guard let data = try? Data(contentsOf: MatchRosterService.fileURL(for: url)),
                  let roster = try? JSONDecoder().decode(MatchRoster.self, from: data),
                  roster.effectiveMode == .team,
                  let home = roster.homeTeamID else { continue }
            matches.append(RecentFolderMatch(homeTeamID: home, awayTeamID: roster.awayTeamID,
                                             folderName: url.lastPathComponent, lastUpdated: roster.lastUpdated))
        }
        return matches.sorted { $0.lastUpdated > $1.lastUpdated }
    }
}
