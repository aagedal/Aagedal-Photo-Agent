import Testing
import Foundation
@testable import Aagedal_Photo_Agent

/// The rules in docs/person-names-links-plan.md, "How a link is worked out", one test each,
/// plus the worked examples (namesakes, a name change, a politician who leaves politics).
@Suite("PersonNamesLinkResolver")
struct PersonNamesLinkResolverTests {

    private static func resolver(_ text: String) -> PersonNamesLinkResolver {
        PersonNamesLinkResolver(roots: StructuredKeywordParser.parseString(text))
    }

    private static let namesakes = resolver("""
    [Sport]
    \t[Fotball]
    \t\t[Brann]
    \t\t\tOle Olsen
    [Politikk]
    \t[Høyre]
    \t\tOle Olsen
    \t\t\t@Stortingsrepresentant
    \t[Arbeiderpartiet]
    \t\tKari Nordmann
    \t\t\t@Statsråd

    """)

    // MARK: - Index

    @Test("Only people become entries; categories don't, and paths list the categories above")
    func entriesAndPaths() {
        let entries = Self.namesakes.entries
        #expect(entries.map(\.name) == ["Ole Olsen", "Ole Olsen", "Kari Nordmann"])
        #expect(entries[0].path == ["Sport", "Fotball", "Brann"])
        #expect(entries[1].pathLabel == "Politikk › Høyre")
        #expect(entries[1].title == "Stortingsrepresentant")
    }

    // MARK: - Rules

    @Test("Rule 1: same name in the remembered place links without changing the note")
    func sameNameSamePlace() {
        let note = PersonNamesLinkNote(name: "Ole Olsen", path: ["Politikk", "Høyre"], nameWasShared: true)
        let result = Self.namesakes.resolve(name: "Ole Olsen", note: note)
        #expect(result.status.resolvedEntry?.path == ["Politikk", "Høyre"])
        #expect(result.status == .linked(Self.namesakes.entries[1]))
        #expect(result.updatedNote == nil)
    }

    @Test("A first unique match is remembered")
    func firstMatchWritesNote() {
        let result = Self.namesakes.resolve(name: "Kari Nordmann", note: nil)
        #expect(result.status.resolvedEntry?.name == "Kari Nordmann")
        #expect(result.updatedNote == PersonNamesLinkNote(
            name: "Kari Nordmann", path: ["Politikk", "Arbeiderpartiet"], nameWasShared: false))
    }

    @Test("Names match ignoring case and Unicode normalization, but not accents")
    func matchingKey() {
        let resolver = Self.resolver("Martin Ødegaard\nJos\u{00E9} Mourinho\n")
        #expect(resolver.resolve(name: "martin ødegaard", note: nil).status.resolvedEntry != nil)
        #expect(resolver.resolve(name: "  Martin Ødegaard ", note: nil).status.resolvedEntry != nil)
        // Decomposed é (e + combining acute) is the same name as precomposed é.
        #expect(resolver.resolve(name: "Jose\u{0301} Mourinho", note: nil).status.resolvedEntry?.name == "Jos\u{00E9} Mourinho")
        // Accents still tell names apart; "Did you mean…" covers near misses.
        #expect(resolver.resolve(name: "Martin Odegaard", note: nil).status == .notFound)
        #expect(resolver.resolve(name: "Jose Mourinho", note: nil).status == .notFound)
    }

    @Test("Rule 2: an unshared name that moved is followed quietly (politician leaves politics)")
    func movedQuietly() {
        let resolver = Self.resolver("""
        [Tidligere politikere]
        \tKari Nordmann

        """)
        let note = PersonNamesLinkNote(name: "Kari Nordmann", path: ["Politikk", "Arbeiderpartiet"], nameWasShared: false)
        let result = resolver.resolve(name: "Kari Nordmann", note: note)
        #expect(result.status.resolvedEntry?.path == ["Tidligere politikere"])
        #expect(result.updatedNote?.path == ["Tidligere politikere"])
        #expect(result.updatedNote?.nameWasShared == false)
    }

    @Test("Rule 2: a name that was shared and now appears in one other place must be confirmed")
    func movedButWasShared() {
        // There were two Ole Olsens; the remembered one (Høyre) is gone, Brann's is left.
        let resolver = Self.resolver("""
        [Sport]
        \t[Fotball]
        \t\t[Brann]
        \t\t\tOle Olsen

        """)
        let note = PersonNamesLinkNote(name: "Ole Olsen", path: ["Politikk", "Høyre"], nameWasShared: true)
        let result = resolver.resolve(name: "Ole Olsen", note: note)
        #expect(result.status == .moved(resolver.entries[0]))
        #expect(result.status.resolvedEntry == nil)
        #expect(result.status.needsAttention)
        #expect(result.updatedNote == nil)
    }

    @Test("A new namesake doesn't disturb a remembered link, but the note learns the name is shared")
    func newNamesake() {
        let note = PersonNamesLinkNote(name: "Ole Olsen", path: ["Politikk", "Høyre"], nameWasShared: false)
        let result = Self.namesakes.resolve(name: "Ole Olsen", note: note)
        #expect(result.status.resolvedEntry?.path == ["Politikk", "Høyre"])
        #expect(result.updatedNote == PersonNamesLinkNote(name: "Ole Olsen", path: ["Politikk", "Høyre"], nameWasShared: true))
    }

    @Test("Rule 3: several places and nothing remembered is ambiguous, and nothing is stored")
    func ambiguous() {
        let result = Self.namesakes.resolve(name: "Ole Olsen", note: nil)
        #expect(result.status == .ambiguous(Array(Self.namesakes.entries.prefix(2))))
        #expect(result.updatedNote == nil)

        let stale = PersonNamesLinkNote(name: "Ole Olsen", path: ["Gone"], nameWasShared: false)
        #expect(Self.namesakes.resolve(name: "Ole Olsen", note: stale).status == .ambiguous(Array(Self.namesakes.entries.prefix(2))))
    }

    @Test("Rule 4: a name found only as a synonym links to that entry (name change, old name kept)")
    func linkedViaSynonym() {
        let resolver = Self.resolver("""
        [Politikk]
        \tKari Hansen
        \t\t{Kari Nordmann}

        """)
        let result = resolver.resolve(name: "Kari Nordmann", note: nil)
        #expect(result.status == .linkedViaSynonym(resolver.entries[0]))
        #expect(result.status.resolvedEntry?.name == "Kari Hansen")
        #expect(result.status.needsAttention)
        #expect(result.updatedNote?.name == "Kari Hansen")
    }

    @Test("Rule 5: not found stores nothing")
    func notFound() {
        let result = Self.namesakes.resolve(name: "Per Hansen", note: nil)
        #expect(result.status == .notFound)
        #expect(result.updatedNote == nil)
        #expect(Self.namesakes.resolve(name: "  ", note: nil).status == .notFound)
    }

    @Test("Team players prefer the entry inside the team's own category")
    func teamPreference() {
        let resolver = Self.resolver("""
        [Sport]
        \t[Fotball]
        \t\t[Viking]
        \t\t\tOle Olsen
        \t\t[Brann]
        \t\t\tOle Olsen

        """)
        #expect(resolver.resolve(name: "Ole Olsen", teamName: "brann").resolvedEntry?.path == ["Sport", "Fotball", "Brann"])
        #expect(resolver.resolve(name: "Ole Olsen", teamName: nil) == .ambiguous(resolver.entries))
        #expect(resolver.resolve(name: "Ole Olsen", teamName: "Lyn") == .ambiguous(resolver.entries))
    }

    @Test("A confirmed choice records whether the name is shared")
    func confirmedNote() {
        let brann = Self.namesakes.entries[0]
        #expect(Self.namesakes.confirmedNote(for: brann) == PersonNamesLinkNote(
            name: "Ole Olsen", path: ["Sport", "Fotball", "Brann"], nameWasShared: true))
        let kari = Self.namesakes.entries[2]
        #expect(Self.namesakes.confirmedNote(for: kari).nameWasShared == false)
        // After confirming, the same tree resolves to the chosen namesake.
        let note = Self.namesakes.confirmedNote(for: brann)
        #expect(Self.namesakes.resolve(name: "Ole Olsen", note: note).status == .linked(brann))
    }

    // MARK: - Suggestions

    @Test("Did you mean: a renamed entry in the remembered category comes first")
    func suggestionsAfterNameChange() {
        let resolver = Self.resolver("""
        [Politikk]
        \t[Arbeiderpartiet]
        \t\tKari Hansen
        \t\t\t@Statsråd
        \t\tPer Nordmann
        [Sport]
        \tKari Hanssen
        [Kultur]
        \tTotally Different

        """)
        let note = PersonNamesLinkNote(name: "Kari Nordmann", path: ["Politikk", "Arbeiderpartiet"], nameWasShared: false)
        let suggestions = resolver.suggestions(for: "Kari Nordmann", note: note, title: "Statsråd")
        #expect(suggestions.first?.name == "Kari Hansen", "\(suggestions.map(\.name))")
        #expect(suggestions.count <= 3)
        #expect(!suggestions.map(\.name).contains("Totally Different"))
    }

    @Test("Did you mean: spelling ignores accents and Nordic letters")
    func suggestionsIgnoreAccents() {
        let resolver = Self.resolver("Martin Ødegaard\nErling Haaland\n")
        #expect(resolver.suggestions(for: "Martin Odegaard", note: nil).first?.name == "Martin Ødegaard")
        #expect(resolver.suggestions(for: "Erling Håland", note: nil).first?.name == "Erling Haaland")
        #expect(resolver.suggestions(for: "Zzz Qqq", note: nil).isEmpty)
    }

    @Test("Edit-distance similarity")
    func similarity() {
        #expect(PersonNamesLinkResolver.similarity("abc", "abc") == 1)
        #expect(PersonNamesLinkResolver.similarity("", "") == 1)
        #expect(PersonNamesLinkResolver.similarity("abc", "") == 0)
        #expect(abs(PersonNamesLinkResolver.similarity("kari hansen", "kari hanssen") - (1 - 1.0 / 12)) < 0.0001)
        // Word by word: a shared surname alone isn't a near spelling.
        #expect(PersonNamesLinkResolver.nameSimilarity("kari nordmann", "per nordmann") < 0.75)
        #expect(PersonNamesLinkResolver.nameSimilarity("kari hansen", "kari hanssen") > 0.8)
        #expect(PersonNamesLinkResolver.nameSimilarity("ole m. olsen", "ole olsen") >= 0.75)
    }
}
