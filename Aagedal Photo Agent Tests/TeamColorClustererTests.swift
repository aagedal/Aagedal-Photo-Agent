import Testing
import Foundation
@testable import Aagedal_Photo_Agent

@Suite("TeamColorClusterer")
struct TeamColorClustererTests {

    /// Two clearly separated kit colours (white vs red) cluster correctly and map
    /// each cluster to the right configured kit.
    @Test("Separates two distinct kit colours and maps to sides")
    func separatesTwoKits() throws {
        let clusterer = TeamColorClusterer()
        let white = ColorRGB(r: 0.95, g: 0.95, b: 0.95)
        let red = ColorRGB(r: 0.82, g: 0.10, b: 0.12)

        // A handful of noisy samples around each kit.
        var colors: [ColorRGB] = []
        for d in stride(from: -0.03, through: 0.03, by: 0.015) {
            colors.append(ColorRGB(r: white.r + d, g: white.g - d, b: white.b))
            colors.append(ColorRGB(r: red.r - d, g: red.g + d, b: red.b + d))
        }

        let result = try #require(clusterer.cluster(colors: colors, homeKits: [white], awayKits: [red]))

        // Home cluster should be near white, away near red.
        #expect(result.homeCentroid.r > 0.7 && result.homeCentroid.g > 0.7)
        #expect(result.awayCentroid.r > 0.5 && result.awayCentroid.g < 0.4)
        #expect(result.confidence > 0.5)

        // A white sample → home, a red sample → away.
        #expect(clusterer.side(for: white, in: result, flipped: false) == .home)
        #expect(clusterer.side(for: red, in: result, flipped: false) == .away)

        // Flipping swaps the mapping.
        #expect(clusterer.side(for: white, in: result, flipped: true) == .away)
        #expect(clusterer.side(for: red, in: result, flipped: true) == .home)
    }

    /// A team wearing its alternate (away) kit should still map to its own side, because the
    /// clusterer considers every candidate kit colour, not just the primary.
    @Test("A team in its alternate kit still maps to its own side")
    func alternateKitMapsCorrectly() throws {
        let clusterer = TeamColorClusterer()
        let black = ColorRGB(r: 0.08, g: 0.08, b: 0.09)   // home's alternate kit (worn today)
        let white = ColorRGB(r: 0.95, g: 0.95, b: 0.95)   // away kit
        var colors: [ColorRGB] = []
        for d in stride(from: -0.02, through: 0.02, by: 0.01) {
            colors.append(ColorRGB(r: black.r + d, g: black.g + d, b: black.b + d))
            colors.append(ColorRGB(r: white.r - d, g: white.g - d, b: white.b - d))
        }
        // Home: red primary + black alternate. Away: white.
        let result = try #require(clusterer.cluster(
            colors: colors,
            homeKits: [ColorRGB(r: 0.82, g: 0.10, b: 0.12), black],
            awayKits: [white]
        ))
        #expect(clusterer.side(for: black, in: result, flipped: false) == .home)
        #expect(clusterer.side(for: white, in: result, flipped: false) == .away)
    }

    @Test("Returns nil when there aren't enough colours")
    func nilForTooFewColours() {
        let clusterer = TeamColorClusterer()
        #expect(clusterer.cluster(colors: [], homeKits: [ColorRGB(r: 1, g: 1, b: 1)], awayKits: [ColorRGB(r: 0, g: 0, b: 0)]) == nil)
        #expect(clusterer.cluster(colors: [ColorRGB(r: 0.5, g: 0.5, b: 0.5)], homeKits: [ColorRGB(r: 1, g: 1, b: 1)], awayKits: [ColorRGB(r: 0, g: 0, b: 0)]) == nil)
    }

    private func team(_ kit: ColorRGB, alternate: ColorRGB? = nil) -> Team {
        Team(name: "Team", primaryColor: TeamKitColor(kit),
             secondaryColor: alternate.map { TeamKitColor($0) }, sport: .handball, roster: [])
    }

    @Test("The kit check reports whether the shirts in the photos fit each team")
    func kitColorCheck() throws {
        let blue = ColorRGB(r: 0.2, g: 0.4, b: 0.9), navy = ColorRGB(r: 0.16, g: 0.22, b: 0.37)
        let red = ColorRGB(r: 0.85, g: 0.2, b: 0.2), brick = ColorRGB(r: 0.64, g: 0.26, b: 0.19)
        let home = team(blue), away = team(red)
        func check(_ side: TeamSide, _ team: Team, _ opponent: Team?,
                   _ cluster: TeamColorClusterer.ClusterResult?, swapped: Bool = false) -> KitColorCheck {
            KitColorCheck.evaluate(side: side, team: team, opponent: opponent, cluster: cluster, swapped: swapped)
        }

        #expect(check(.home, home, nil, nil) == .notUsed)
        #expect(check(.home, home, away, nil) == .notCompared)
        #expect(check(.home, home, team(ColorRGB(r: 0.22, g: 0.4, b: 0.88)), nil) == .kitsLookAlike)
        // An alternate kit gives the teams a way to be told apart.
        #expect(check(.home, home, team(blue, alternate: red), nil) == .notCompared)

        // Darker, duller shirts than the configured kits still belong to the nearest team.
        let seen = TeamColorClusterer.ClusterResult(homeCentroid: navy, awayCentroid: brick,
                                                    confidence: 0.8, homeCount: 68, awayCount: 19)
        #expect(check(.home, home, away, seen) == .matches(navy))
        #expect(check(.away, away, home, seen) == .matches(brick))
        // Swapped: red shirts can't be the blue team's until its kit colour is corrected.
        #expect(check(.home, home, away, seen, swapped: true) == .doesNotMatch(brick))
        #expect(check(.home, team(brick), team(navy), seen, swapped: true) == .matches(brick))

        // Both teams saved as red, but one plays in navy.
        #expect(check(.home, team(ColorRGB(r: 0.72, g: 0.17, b: 0.2), alternate: ColorRGB(r: 1, g: 1, b: 1)),
                      away, seen) == .doesNotMatch(navy))

        // Away's kit is set wrongly: its shirts are closer to home's colour.
        let bothBluish = TeamColorClusterer.ClusterResult(homeCentroid: navy, awayCentroid: blue,
                                                          confidence: 0.8, homeCount: 5, awayCount: 5)
        #expect(check(.away, away, home, bothBluish) == .doesNotMatch(blue))
        var unclear = seen
        unclear.confidence = 0.3
        #expect(check(.home, home, away, unclear) == .photosLookAlike(navy))
    }

    @Test("Shirts are compared by hue, or by lightness when they have none")
    func shirtComparison() {
        func same(_ a: (Double, Double, Double), _ b: (Double, Double, Double)) -> Bool {
            TeamColorClusterer.couldBeSameShirt(ColorRGB(r: a.0, g: a.1, b: a.2), ColorRGB(r: b.0, g: b.1, b: b.2))
        }
        let white = (1.0, 1.0, 1.0), black = (0.08, 0.08, 0.09), blue = (0.2, 0.4, 0.9), red = (0.8, 0.1, 0.1)
        #expect(same((0.1, 0.12, 0.2), blue))
        #expect(same((0.8, 0.74, 0.65), white))
        #expect(same((0.16, 0.16, 0.18), black))
        #expect(!same((0.16, 0.22, 0.37), red))
        #expect(!same((0.16, 0.22, 0.37), white))
        #expect(!same((0.1, 0.1, 0.1), white))
        #expect(!same((0.9, 0.9, 0.9), red))
    }

    @Test("A swap counts only when the photographer made it for the current teams")
    func swapNeedsDecision() {
        let folder = URL(fileURLWithPath: "/tmp/match")
        #expect(!MatchRoster(folderURL: folder, clusterFlipped: true).swapsShirtColors)
        #expect(!MatchRoster(folderURL: folder, clusterMappingConfirmed: true).swapsShirtColors)
        #expect(MatchRoster(folderURL: folder, clusterMappingConfirmed: true, clusterFlipped: true).swapsShirtColors)
    }
}
