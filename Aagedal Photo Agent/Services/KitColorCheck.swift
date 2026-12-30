import Foundation

/// How well a team's kit colour fits the shirts seen in the photos. Shown on the team's card in
/// Match Setup, because same-number players are told apart by kit colour.
nonisolated enum KitColorCheck: Equatable, Sendable {
    /// Only one team is set, so colour is not used.
    case notUsed
    /// Both teams are set but no shirt colours have been read from the photos yet.
    case notCompared
    /// The two teams' kit colours are too alike to tell their players apart.
    case kitsLookAlike
    /// The shirts matched to this team fit its kit colour.
    case matches(ColorRGB)
    /// The shirts matched to this team are another colour than its kit, or closer to the opponent's.
    case doesNotMatch(ColorRGB)
    /// The scan could not clearly separate two shirt colours.
    case photosLookAlike(ColorRGB)

    /// Below this CIELAB distance two kits are hard to separate in photos.
    static let lookAlikeDistance = 20.0
    static let minimumConfidence: Float = 0.5

    static func evaluate(side: TeamSide, team: Team, opponent: Team?,
                         cluster: TeamColorClusterer.ClusterResult?, swapped: Bool) -> KitColorCheck {
        guard let opponent else { return .notUsed }
        guard let cluster else {
            let alike = outfieldKits(team).allSatisfy { kit in
                outfieldKits(opponent).allSatisfy { TeamColorClusterer.distance(kit, $0) < lookAlikeDistance }
            }
            return alike ? .kitsLookAlike : .notCompared
        }
        let seen = (side == .home) != swapped ? cluster.homeCentroid : cluster.awayCentroid
        let looksRight = outfieldKits(team).contains { TeamColorClusterer.couldBeSameShirt(seen, $0) }
        // Which team wears it is the photographer's own decision after a swap.
        if swapped { return looksRight ? .matches(seen) : .doesNotMatch(seen) }
        if cluster.confidence < minimumConfidence { return .photosLookAlike(seen) }
        return looksRight && nearest(seen, team.kitColors) <= nearest(seen, opponent.kitColors)
            ? .matches(seen) : .doesNotMatch(seen)
    }

    private static func outfieldKits(_ team: Team) -> [ColorRGB] {
        [team.primaryColor.colorRGB, team.secondaryColor?.colorRGB].compactMap { $0 }
    }

    private static func nearest(_ color: ColorRGB, _ kits: [ColorRGB]) -> Double {
        kits.map { TeamColorClusterer.distance(color, $0) }.min() ?? .greatestFiniteMagnitude
    }
}
