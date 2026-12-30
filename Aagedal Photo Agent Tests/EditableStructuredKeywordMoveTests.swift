import Testing
import Foundation
@testable import Aagedal_Photo_Agent

/// Move to Category… in the structured editor: which places a row may move to, and that a
/// move carries the whole subtree (names, titles, synonyms, keywords, children) along.
@MainActor
@Suite("EditableStructuredKeyword moving")
struct EditableStructuredKeywordMoveTests {

    private static let sample = """
    [Sport]
    \t[Fotball]
    \t\t[Viking]
    \t\t\tOle Olsen
    \t\t\t\t@Spiss
    \t\t\t\t{Ole M. Olsen}
    \t\t\t\t#fotball
    \t\t[Brann]
    [Politikk]
    \tNorway
    \t\tKari Nordmann
    [Empty]

    """

    private func makeTree() -> EditableStructuredKeyword {
        EditableStructuredKeyword.root(from: StructuredKeywordParser.parseString(Self.sample))
    }

    private func node(_ path: [String], in root: EditableStructuredKeyword) throws -> EditableStructuredKeyword {
        var current = root
        for name in path {
            current = try #require(current.children.first { $0.name == name }, "Missing \(name)")
        }
        return current
    }

    @Test("Destinations list the top level, every category and keywords with children, in tree order")
    func destinationsInTreeOrder() throws {
        let root = makeTree()
        let ole = try node(["Sport", "Fotball", "Viking", "Ole Olsen"], in: root)
        let destinations = root.moveDestinations(for: ole)

        #expect(destinations.map(\.isTopLevel) == [true, false, false, false, false, false, false])
        // Viking (the current parent) and Ole himself are left out; "Norway" is a keyword but
        // has children, so it counts; "Kari Nordmann" is a plain leaf, so it doesn't.
        #expect(destinations.dropFirst().map(\.name) == ["Sport", "Fotball", "Brann", "Politikk", "Norway", "Empty"])
        let brann = try #require(destinations.first { $0.name == "Brann" })
        #expect(brann.path == ["Sport", "Fotball"])
        #expect(brann.fullPath == ["Sport", "Fotball", "Brann"])
    }

    @Test("A category can't move into itself, its own subcategories, or where it already is")
    func noCyclesOrNoOps() throws {
        let root = makeTree()
        let sport = try node(["Sport"], in: root)
        let fotball = try node(["Sport", "Fotball"], in: root)

        let names = root.moveDestinations(for: sport).map(\.name)
        #expect(!names.contains("Sport"))
        #expect(!names.contains("Fotball"))
        #expect(!names.contains("Viking"))
        #expect(names == ["Politikk", "Norway", "Empty"])
        // Already at the top level, so "Top Level" isn't offered.
        #expect(!root.moveDestinations(for: sport).contains { $0.isTopLevel })

        #expect(!sport.canMove(into: sport))
        #expect(!sport.canMove(into: fotball))
        #expect(!sport.canMove(into: root))
        #expect(!root.canMove(into: sport))
        #expect(!sport.move(into: fotball))
    }

    @Test("Moving carries the whole subtree and appends it to the destination")
    func moveCarriesSubtree() throws {
        let root = makeTree()
        let viking = try node(["Sport", "Fotball", "Viking"], in: root)
        let politikk = try node(["Politikk"], in: root)

        #expect(viking.move(into: politikk))
        #expect(viking.parent === politikk)
        #expect(politikk.children.map(\.name) == ["Norway", "Viking"])
        #expect(try node(["Sport", "Fotball"], in: root).children.map(\.name) == ["Brann"])
        #expect(viking.ancestorNames == ["Politikk"])

        let text = StructuredKeywordSerializer.serialize(root.snapshotChildren())
        #expect(text == """
        [Sport]
        \t[Fotball]
        \t\t[Brann]
        [Politikk]
        \tNorway
        \t\tKari Nordmann
        \t[Viking]
        \t\tOle Olsen
        \t\t\t@Spiss
        \t\t\t{Ole M. Olsen}
        \t\t\t#fotball
        [Empty]

        """)
    }

    @Test("A nested row can move to the top level and into an empty category")
    func moveToTopLevelAndEmptyCategory() throws {
        let root = makeTree()
        let kari = try node(["Politikk", "Norway", "Kari Nordmann"], in: root)
        let empty = try node(["Empty"], in: root)

        let topLevel = try #require(root.moveDestinations(for: kari).first)
        #expect(topLevel.isTopLevel)
        #expect(topLevel.fullPath.isEmpty)
        #expect(kari.move(into: topLevel.node))
        #expect(root.children.last === kari)
        #expect(kari.ancestorNames.isEmpty)

        #expect(kari.move(into: empty))
        #expect(empty.children.map(\.name) == ["Kari Nordmann"])
        #expect(kari.ancestorNames == ["Empty"])
    }
}
