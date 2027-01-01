import Foundation

/// Values for the match metadata variables, taken from a folder's `MatchRoster`:
///
/// - `{team1}` / `{team2}`: the teams' names (home, then away). In an individual event,
///   `{team1}` is the start list and `{team2}` is empty.
/// - `{match}`: "Team 1 – Team 2", or the one team or start list that is set.
/// - `{teamCategory}`: women / men / mixed in English; `{teamCategory:nb}` etc. picks the
///   delivery language (metadata stays in the data language, never the UI language).
///
/// Like `(number)`, these are folder facts, resolved per image before ordinary interpolation.
/// The folder's guest-list variables (`{event}`, `{eventVenue}`, `{guestRole}`,
/// `{guestAffiliation}`, see `EventCaptionVariables`) ride along in `event`, so every path that
/// resolves the match tokens resolves those as well.
nonisolated struct SportsMatchVariables: Sendable, Equatable {
    var team1: String
    var team2: String
    var category: TeamCategory?
    var event: EventCaptionVariables = .empty

    static let empty = SportsMatchVariables(team1: "", team2: "", category: nil)

    init(team1: String, team2: String, category: TeamCategory?, event: EventCaptionVariables = .empty) {
        self.team1 = team1.trimmingCharacters(in: .whitespacesAndNewlines)
        self.team2 = team2.trimmingCharacters(in: .whitespacesAndNewlines)
        self.category = category
        self.event = event
    }

    init(roster: MatchRoster?, event: EventCaptionVariables = .empty) {
        guard let roster else {
            self = .empty
            self.event = event
            return
        }
        let first = roster.homeTeamSnapshot
        let second = roster.effectiveMode == .event ? nil : roster.awayTeamSnapshot
        self.init(
            team1: first?.name ?? "",
            team2: second?.name ?? "",
            category: first?.category ?? second?.category,
            event: event
        )
    }

    /// "Team 1 – Team 2" with an en dash, or whichever side is set.
    var match: String {
        switch (team1.isEmpty, team2.isEmpty) {
        case (false, false): "\(team1) – \(team2)"
        case (false, true): team1
        case (true, false): team2
        case (true, true): ""
        }
    }

    // MARK: - Tokens

    static let team1Token = "{team1}"
    static let team2Token = "{team2}"
    static let matchToken = "{match}"
    static let categoryToken = "{teamCategory}"

    /// Regex alternation (inside `{…}`) for every match token, shared with the span resolver's
    /// token grammar and the template placeholder detector.
    static let tokenAlternation = #"team1|team2|match|teamCategory(?::[A-Za-z]{2,3}(?:[-_][A-Za-z]{2,4})?)?|"#
        + EventCaptionVariables.tokenAlternation

    private static let tokenExpression = try! NSRegularExpression(pattern: "\\{(?:\(tokenAlternation))\\}")

    static func isMatchToken(_ token: String) -> Bool {
        let range = NSRange(token.startIndex..<token.endIndex, in: token)
        guard let match = tokenExpression.firstMatch(in: token, range: range) else { return false }
        return match.range == range
    }

    static func containsToken(in text: String?) -> Bool {
        guard let text, text.contains("{") else { return false }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return tokenExpression.firstMatch(in: text, range: range) != nil
    }

    /// The value for a match token, or nil when `token` is not one.
    func value(for token: String) -> String? {
        switch token {
        case Self.team1Token: return team1
        case Self.team2Token: return team2
        case Self.matchToken: return match
        case Self.categoryToken: return category?.metadataWord(languageCode: nil) ?? ""
        default:
            if let eventValue = event.value(for: token) { return eventValue }
            guard token.hasPrefix("{teamCategory:"), token.hasSuffix("}"), Self.isMatchToken(token) else {
                return nil
            }
            let language = String(token.dropFirst("{teamCategory:".count).dropLast())
            return category?.metadataWord(languageCode: language) ?? ""
        }
    }

    /// Replaces every match token in `text`.
    func resolving(in text: String) -> String {
        guard Self.containsToken(in: text) else { return text }
        let nsText = text as NSString
        var output = ""
        var cursor = 0
        for match in Self.tokenExpression.matches(in: text, range: NSRange(location: 0, length: nsText.length)) {
            output += nsText.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            let token = nsText.substring(with: match.range)
            output += value(for: token) ?? token
            cursor = match.range.location + match.range.length
        }
        output += nsText.substring(from: cursor)
        return output
    }
}

extension FieldVariableProvenance {
    /// Whether any tracked span came from a match variable.
    nonisolated var containsSportsMatchSpan: Bool {
        spans.contains { SportsMatchVariables.isMatchToken($0.variableToken) }
    }
}
