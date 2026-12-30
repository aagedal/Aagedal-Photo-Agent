import Foundation
import Testing
@testable import Aagedal_Photo_Agent

/// Adding a team to Person Names: where it goes, what each roster row would do, and the exact
/// text written. Rules: docs/person-names-links-plan.md, "Importing a team into Person Names".
@MainActor
@Suite("Person Names team import")
struct PersonNamesTeamImportTests {
    private typealias Import = PersonNamesTeamImport

    private func tree(_ text: String) -> [StructuredKeyword] {
        StructuredKeywordParser.parseString(text)
    }

    private func brann(staff: [TeamStaffMember] = [TeamStaffMember(name: "Per Hansen", role: "Head coach")]) -> [Import.Member] {
        Import.members(
            roster: [RosterPlayer(number: 10, playerName: "Kari Nordmann"),
                     RosterPlayer(number: 7, playerName: "Ole Olsen")],
            staff: staff
        )
    }

    private func decisions(_ rows: [Import.Row], _ byName: [String: Import.Decision]) -> [UUID: Import.Decision] {
        var result: [UUID: Import.Decision] = [:]
        for row in rows { if let decision = byName[row.member.name] { result[row.id] = decision } }
        return result
    }

    // MARK: - Members

    @Test("Members are players then staff, without blanks or repeats; staff carry their role as title")
    func members() {
        let members = Import.members(
            roster: [RosterPlayer(number: 1, playerName: " Kari Nordmann "),
                     RosterPlayer(number: 2, playerName: ""),
                     RosterPlayer(number: 3, playerName: "kari nordmann")],
            staff: [TeamStaffMember(name: "Per Hansen", role: "Head coach"),
                    TeamStaffMember(name: "Liv Berg", role: "  ")]
        )
        #expect(members.map(\.name) == ["Kari Nordmann", "Per Hansen", "Liv Berg"])
        #expect(members.map(\.title) == [nil, "Head coach", "Coach"])
        #expect(members[0].detail == "#1")
        #expect(members.map(\.isStaff) == [false, true, true])
    }

    // MARK: - Category language

    @Test("Automatic language follows the names already in the list")
    func detectsLanguage() {
        let norwegian = tree("[Idrett]\n\t[Fotball]\n\t\tOle Olsen\n\t[Håndball]\n")
        #expect(PersonNamesCategoryVocabulary.detectLanguage(in: norwegian, preferring: .english) == .norwegian)

        let swedish = tree("[Sport]\n\t[Fotboll]\n\t\tOle\n")
        #expect(PersonNamesCategoryVocabulary.detectLanguage(in: swedish, preferring: .english) == .swedish)

        // "Sport" alone is shared by several languages: the interface language wins the tie.
        let shared = tree("[Sport]\n\tOle Olsen\n")
        #expect(PersonNamesCategoryVocabulary.detectLanguage(in: shared, preferring: .english) == .english)
        #expect(PersonNamesCategoryVocabulary.detectLanguage(in: shared, preferring: .french) == .french)

        let unrelated = tree("[Politikk]\n\tKari Nordmann\n")
        #expect(PersonNamesCategoryVocabulary.detectLanguage(in: unrelated, preferring: .english) == nil)
        #expect(PersonNamesCategoryLanguageSetting.automatic.resolved(for: unrelated, interface: .korean) == .korean)
        #expect(PersonNamesCategoryLanguageSetting.fixed(.spanish).resolved(for: norwegian) == .spanish)
    }

    @Test("The setting round-trips through its stored value, and unknown values mean Automatic")
    func settingStorage() {
        #expect(PersonNamesCategoryLanguageSetting(storageValue: "nb") == .fixed(.norwegian))
        #expect(PersonNamesCategoryLanguageSetting(storageValue: "automatic") == .automatic)
        #expect(PersonNamesCategoryLanguageSetting(storageValue: "xx") == .automatic)
        #expect(PersonNamesCategoryLanguageSetting.fixed(.korean).storageValue == "ko")
        #expect(PersonNamesCategoryLanguage(languageIdentifier: "nn-NO") == .norwegian)
        #expect(PersonNamesCategoryLanguage(languageIdentifier: "zh-Hans") == .chinese)
        #expect(PersonNamesCategoryLanguage(languageIdentifier: "de") == nil)
    }

    // MARK: - Destination

    @Test("An empty list gets Sport › sport › team in the chosen language")
    func destinationInEmptyList() {
        #expect(Import.proposedDestination(teamName: "Brann", sport: .football, roots: [], language: .norwegian)
                == ["Sport", "Fotball", "Brann"])
        #expect(Import.proposedDestination(teamName: "Real Madrid", sport: .football, roots: [], language: .spanish)
                == ["Deportes", "Fútbol", "Real Madrid"])
        #expect(Import.proposedDestination(teamName: "Team", sport: .iceHockey, roots: [], language: .korean)
                == ["스포츠", "아이스하키", "Team"])
        // A sport without a name of its own goes straight under the top level.
        #expect(Import.proposedDestination(teamName: "Mixed", sport: .other, roots: [], language: .english)
                == ["Sport", "Mixed"])
    }

    @Test("Existing sport and top-level categories are reused in whatever language they're in")
    func destinationReusesExistingCategories() {
        let norwegian = tree("[Sport]\n\t[Fotball]\n\t\t[Viking]\n\t\t\tOle Olsen\n")
        // The list is Norwegian but the language setting says English: existing names still win.
        #expect(Import.proposedDestination(teamName: "Brann", sport: .football, roots: norwegian, language: .english)
                == ["Sport", "Fotball", "Brann"])

        let synonymTop = tree("[Idrett]\n\t[Politikk]\n")
        #expect(Import.proposedDestination(teamName: "Brann", sport: .handball, roots: synonymTop, language: .norwegian)
                == ["Idrett", "Håndball", "Brann"])

        let english = tree("[Sports]\n\t[Soccer]\n")
        #expect(Import.proposedDestination(teamName: "Arsenal", sport: .football, roots: english, language: .norwegian)
                == ["Sports", "Soccer", "Arsenal"])

        // Accents and hyphens are ignored when recognising a sport.
        let unaccented = tree("[Deportes]\n\t[Futbol]\n")
        #expect(Import.proposedDestination(teamName: "Betis", sport: .football, roots: unaccented, language: .spanish)
                == ["Deportes", "Futbol", "Betis"])
    }

    @Test("A category already named like the team is used, preferring one under the team's sport")
    func destinationFindsTeamCategory() {
        let list = tree("""
        [Sport]
        \t[Håndball]
        \t\t[Brann]
        \t[Fotball]
        \t\t[Brann]
        \t\t\tOle Olsen
        """)
        #expect(Import.proposedDestination(teamName: "brann", sport: .football, roots: list, language: .english)
                == ["Sport", "Fotball", "Brann"])

        let elsewhere = tree("[Klubber]\n\t[SK Brann]\n\t\t{Brann}\n\t\tOle Olsen\n")
        #expect(Import.proposedDestination(teamName: "Brann", sport: .football, roots: elsewhere, language: .english)
                == ["Klubber", "SK Brann"])
    }

    @Test("A remembered sport category is used while it exists")
    func destinationUsesRememberedSportCategory() {
        let list = tree("[Sport]\n\t[Eliteserien]\n\t\t[Viking]\n\t[Fotball]\n")
        #expect(Import.proposedDestination(teamName: "Brann", sport: .football, roots: list, language: .norwegian,
                                           rememberedSportPath: ["sport", "eliteserien"])
                == ["Sport", "Eliteserien", "Brann"])
        // Renamed or removed since: back to recognising the sport by name.
        #expect(Import.proposedDestination(teamName: "Brann", sport: .football, roots: list, language: .norwegian,
                                           rememberedSportPath: ["Sport", "OBOS-ligaen"])
                == ["Sport", "Fotball", "Brann"])
    }

    @Test("Path text accepts › > and /, and existing depth ignores people named like a category")
    func pathsAndDepth() {
        #expect(Import.parsePath(" Sport › Fotball>Brann / A-lag ") == ["Sport", "Fotball", "Brann", "A-lag"])
        #expect(Import.formatPath(["Sport", "Fotball"]) == "Sport › Fotball")
        let list = tree("[Sport]\n\t[Fotball]\n\t\tBrann\n")
        #expect(Import.existingDepth(of: ["Sport", "Fotball", "Brann"], in: list) == 2)
        #expect(Import.existingDepth(of: ["sport", "fotball"], in: list) == 2)
        #expect(Import.existingDepth(of: ["Politikk"], in: list) == 0)
    }

    // MARK: - Rows

    @Test("Rows are new, already here, or elsewhere (by name or synonym)")
    func rowStates() {
        let list = tree("""
        [Sport]
        \t[Fotball]
        \t\t[Brann]
        \t\t\tKari Nordmann
        \t\t[Viking]
        \t\t\tOle Olsen
        [Politikk]
        \tP. Hansen
        \t\t{Per Hansen}
        \tPer Hansen
        """)
        let rows = Import.rows(members: brann(), roots: list, destination: ["Sport", "Fotball", "Brann"])
        #expect(rows.map(\.member.name) == ["Kari Nordmann", "Ole Olsen", "Per Hansen"])
        #expect(rows[0].state == .alreadyHere)
        #expect(rows[0].availableDecisions.isEmpty)
        guard case .elsewhere(let ole) = rows[1].state, case .elsewhere(let per) = rows[2].state else {
            Issue.record("Expected elsewhere rows")
            return
        }
        #expect(ole.map(\.pathLabel) == ["Sport › Fotball › Viking"])
        #expect(rows[1].availableDecisions == [.skip, .moveHere, .add])
        #expect(rows[1].defaultDecision == .skip)
        // Two Per Hansens (one only as a synonym): which to move would be a guess.
        #expect(per.map(\.name) == ["P. Hansen", "Per Hansen"])
        #expect(rows[2].availableDecisions == [.skip, .add])

        let empty = Import.rows(members: brann(), roots: [], destination: ["Sport", "Fotball", "Brann"])
        #expect(empty.allSatisfy { $0.state == .new && $0.defaultDecision == .add })
    }

    // MARK: - Applying

    @Test("The plan's example: new players and staff added, a transfer moved, the old category kept")
    func appliesPlanExample() {
        let list = tree("[Sport]\n\t[Fotball]\n\t\t[Viking]\n\t\t\tOle Olsen\n")
        let destination = ["Sport", "Fotball", "Brann"]
        let rows = Import.rows(members: brann(), roots: list, destination: destination)
        let result = Import.apply(rows: rows, decisions: decisions(rows, ["Ole Olsen": .moveHere]),
                                  to: list, destination: destination)
        #expect(result.added == 2)
        #expect(result.moved == 1)
        #expect(StructuredKeywordSerializer.serialize(result.roots) == """
        [Sport]
        \t[Fotball]
        \t\t[Viking]
        \t\t[Brann]
        \t\t\tKari Nordmann
        \t\t\tOle Olsen
        \t\t\tPer Hansen
        \t\t\t\t@Head coach

        """)
    }

    @Test("Everything is created in an empty list, and skipped rows are left out")
    func appliesToEmptyList() {
        let destination = ["Sport", "Fotball", "Brann"]
        let rows = Import.rows(members: brann(), roots: [], destination: destination)
        let result = Import.apply(rows: rows, decisions: decisions(rows, ["Ole Olsen": .skip]),
                                  to: [], destination: destination)
        #expect(StructuredKeywordSerializer.serialize(result.roots) == """
        [Sport]
        \t[Fotball]
        \t\t[Brann]
        \t\t\tKari Nordmann
        \t\t\tPer Hansen
        \t\t\t\t@Head coach

        """)
    }

    @Test("Moving picks the right entry after a subtree, and carries synonyms, keywords and children")
    func moveKeepsEntryDetailsAndNumbering() throws {
        let list = tree("""
        [Sport]
        \tFamily
        \t\tChild One
        \t\tChild Two
        \t[Viking]
        \t\tOle Olsen
        \t\t\t{Ole M. Olsen}
        \t\t\t#fotball
        \t\t\tOle's Dog
        [Politikk]
        \tKari Nordmann
        """)
        let destination = ["Sport", "Brann"]
        let members = Import.members(roster: [RosterPlayer(number: 7, playerName: "Ole Olsen")], staff: [])
        let rows = Import.rows(members: members, roots: list, destination: destination)
        let result = Import.apply(rows: rows, decisions: decisions(rows, ["Ole Olsen": .moveHere]),
                                  to: list, destination: destination)
        #expect(StructuredKeywordSerializer.serialize(result.roots) == """
        [Sport]
        \tFamily
        \t\tChild One
        \t\tChild Two
        \t[Viking]
        \t[Brann]
        \t\tOle Olsen
        \t\t\t{Ole M. Olsen}
        \t\t\t#fotball
        \t\t\tOle's Dog
        [Politikk]
        \tKari Nordmann

        """)
    }

    @Test("Add here too keeps the namesake; a moved coach without a title gets the role")
    func addHereTooAndStaffTitle() {
        let list = tree("[Politikk]\n\tOle Olsen\n[Sport]\n\t[Viking]\n\t\tPer Hansen\n")
        let destination = ["Sport", "Brann"]
        let rows = Import.rows(members: brann(), roots: list, destination: destination)
        let result = Import.apply(
            rows: rows,
            decisions: decisions(rows, ["Ole Olsen": .add, "Per Hansen": .moveHere, "Kari Nordmann": .skip]),
            to: list, destination: destination
        )
        #expect(StructuredKeywordSerializer.serialize(result.roots) == """
        [Politikk]
        \tOle Olsen
        [Sport]
        \t[Viking]
        \t[Brann]
        \t\tOle Olsen
        \t\tPer Hansen
        \t\t\t@Head coach

        """)
    }

    @Test("Nothing chosen changes nothing, and people missing from the roster are never removed")
    func noChangesAndNoRemovals() {
        let list = tree("[Sport]\n\t[Fotball]\n\t\t[Brann]\n\t\t\tKari Nordmann\n\t\t\tRetired Player\n")
        let destination = ["Sport", "Fotball", "Brann"]
        let rows = Import.rows(members: brann(staff: []), roots: list, destination: destination)
        let none = Import.apply(rows: rows, decisions: decisions(rows, ["Ole Olsen": .skip]),
                                to: list, destination: destination)
        #expect(!none.changesSomething)
        #expect(none.roots == list)

        let some = Import.apply(rows: rows, decisions: [:], to: list, destination: destination)
        #expect(some.added == 1)
        #expect(StructuredKeywordSerializer.serialize(some.roots) == """
        [Sport]
        \t[Fotball]
        \t\t[Brann]
        \t\t\tKari Nordmann
        \t\t\tRetired Player
        \t\t\tOle Olsen

        """)
    }

    @Test("A person named like a path level is not turned into a category")
    func personIsNotACategory() {
        let list = tree("[Sport]\n\tBrann\n")
        let destination = ["Sport", "Brann"]
        let members = Import.members(roster: [RosterPlayer(number: 1, playerName: "Kari Nordmann")], staff: [])
        let rows = Import.rows(members: members, roots: list, destination: destination)
        let result = Import.apply(rows: rows, decisions: [:], to: list, destination: destination)
        #expect(StructuredKeywordSerializer.serialize(result.roots) == """
        [Sport]
        \tBrann
        \t[Brann]
        \t\tKari Nordmann

        """)
    }
}
