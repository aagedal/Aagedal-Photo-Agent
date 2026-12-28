import Foundation
import Testing
@testable import Aagedal_Photo_Agent

@Suite("Inline Mention Suggestions & Prefix Memory")
struct InlineMentionServiceTests {

    @Test("activeQuery detects @ and # at valid boundaries and ignores emails or mid-word symbols")
    func activeQueryBoundaries() {
        // Start of string
        let q1 = InlineMentionService.activeQuery(in: "@jonas", caretUTF16: 6)
        #expect(q1 == InlineMentionQuery(kind: .person, triggerRange: NSRange(location: 0, length: 6), query: "jonas"))

        // Bare trigger after space
        let q2 = InlineMentionService.activeQuery(in: "Her ser vi @", caretUTF16: 12)
        #expect(q2 == InlineMentionQuery(kind: .person, triggerRange: NSRange(location: 11, length: 1), query: ""))

        // Keyword after opening paren
        let q3 = InlineMentionService.activeQuery(in: "Tema (#pol", caretUTF16: 10)
        #expect(q3 == InlineMentionQuery(kind: .keyword, triggerRange: NSRange(location: 6, length: 4), query: "pol"))

        // Emoji (surrogate pair = 2 UTF-16 code units) before trigger
        let emojiText = "👋 @støre"
        let q4 = InlineMentionService.activeQuery(in: emojiText, caretUTF16: (emojiText as NSString).length)
        #expect(q4 == InlineMentionQuery(kind: .person, triggerRange: NSRange(location: 3, length: 6), query: "støre"))

        // Rejects email address and mid-word hash
        #expect(InlineMentionService.activeQuery(in: "user@example", caretUTF16: 12) == nil)
        #expect(InlineMentionService.activeQuery(in: "C#sharp", caretUTF16: 7) == nil)
        // Stops once a space is typed (single-word query)
        #expect(InlineMentionService.activeQuery(in: "@jonas ", caretUTF16: 7) == nil)
    }

    @Test("Ranking puts name matches before title-only matches and merges titles across sources")
    func rankingNamesBeforeTitlesAndMerging() {
        let candidates = [
            // Already on photo (no title attached on this source)
            InlineMentionCandidate(kind: .person, canonicalValue: "Jonas Gahr Støre", sourcePriority: 0, sourceLabel: "On photo", originalOrder: 0),
            // Structured people carries title & synonym for Jonas, plus another person whose title starts with "st"
            InlineMentionCandidate(kind: .person, canonicalValue: "Jonas Gahr Støre", title: "statsminister", synonyms: ["Store"], sourcePriority: 2, sourceLabel: "Structured", originalOrder: 1),
            InlineMentionCandidate(kind: .person, canonicalValue: "Ola Nordmann", title: "statssekretær", sourcePriority: 2, sourceLabel: "Structured", originalOrder: 2),
            InlineMentionCandidate(kind: .person, canonicalValue: "Stian Hansen", sourcePriority: 3, sourceLabel: "Quick list", originalOrder: 3),
        ]

        // Query "st": full-name prefix ("Stian Hansen") and word-prefix ("Jonas Gahr Støre") MUST come before title-only ("Ola Nordmann").
        let stResults = InlineMentionService.rank(kind: .person, query: "st", candidates: candidates)
        #expect(stResults.map(\.canonicalValue) == ["Stian Hansen", "Jonas Gahr Støre", "Ola Nordmann"])
        #expect(stResults[1].sourceLabel == "On photo")
        #expect(stResults[1].title == "statsminister")
        #expect(!stResults[1].matchedByTitle)
        #expect(stResults[2].matchedByTitle)

        // Query "statsm": matches Jonas via title only
        let titleResults = InlineMentionService.rank(kind: .person, query: "statsm", candidates: candidates)
        #expect(titleResults.map(\.canonicalValue) == ["Jonas Gahr Støre"])
        #expect(titleResults[0].matchedByTitle)
    }

    @Test("Prefix memory boosts frequently picked candidates for typed first letters")
    func prefixMemoryBoostsPreferredPick() {
        let suiteName = "InlineMentionMemoryStoreTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let memory = InlineMentionMemoryStore(store: defaults)
        let candidates = [
            InlineMentionCandidate(kind: .person, canonicalValue: "Jonas Gahr Støre", title: "statsminister", sourcePriority: 0, sourceLabel: "On photo", originalOrder: 0),
            InlineMentionCandidate(kind: .person, canonicalValue: "Jørgen Oksvold", title: "innsatsleder", sourcePriority: 2, sourceLabel: "Structured", originalOrder: 1),
        ]

        // Before memory: Jonas wins via sourcePriority ("On photo" < "Structured")
        let before = InlineMentionService.rank(kind: .person, query: "j", candidates: candidates, memoryScores: memory.scores(for: .person, query: "j"))
        #expect(before.map(\.canonicalValue) == ["Jonas Gahr Støre", "Jørgen Oksvold"])

        // User types "@jø" and picks Jørgen Oksvold -> records prefixes "j" and "jø" (diacritic-folded: "j", "jo")
        memory.recordSelection(kind: .person, query: "jø", canonicalValue: "Jørgen Oksvold")

        let afterJ = InlineMentionService.rank(kind: .person, query: "j", candidates: candidates, memoryScores: memory.scores(for: .person, query: "j"))
        #expect(afterJ.map(\.canonicalValue) == ["Jørgen Oksvold", "Jonas Gahr Støre"])
    }

    @Test("Confirmation actions produce expected inline text and metadata tagging semantics")
    func confirmActionSemantics() {
        let titledPerson = InlineMentionMatch(
            id: "person:jonas gahr store",
            kind: .person,
            canonicalValue: "Jonas Gahr Støre",
            title: "statsminister",
            sourceLabel: "Structured",
            matchedByTitle: false
        )
        #expect(titledPerson.insertionText(for: .space) == "Jonas Gahr Støre ")
        #expect(!titledPerson.addsToMetadata(for: .space))
        #expect(titledPerson.insertionText(for: .enter) == "statsminister Jonas Gahr Støre")
        #expect(titledPerson.addsToMetadata(for: .enter))
        #expect(titledPerson.insertionText(for: .tab) == "statsminister")
        #expect(!titledPerson.addsToMetadata(for: .tab))

        let untitledPerson = InlineMentionMatch(
            id: "person:ola nordmann",
            kind: .person,
            canonicalValue: "Ola Nordmann",
            title: nil,
            sourceLabel: "Quick list",
            matchedByTitle: false
        )
        #expect(untitledPerson.insertionText(for: .enter) == "Ola Nordmann")
        #expect(untitledPerson.insertionText(for: .tab) == "Ola Nordmann")

        let keyword = InlineMentionMatch(
            id: "keyword:pressekonferanse",
            kind: .keyword,
            canonicalValue: "pressekonferanse",
            title: nil,
            sourceLabel: "Approved",
            matchedByTitle: false
        )
        #expect(keyword.insertionText(for: .space) == "pressekonferanse ")
        #expect(!keyword.addsToMetadata(for: .space))
        #expect(keyword.insertionText(for: .enter) == "pressekonferanse")
        #expect(keyword.addsToMetadata(for: .enter))
        #expect(keyword.insertionText(for: .tab) == "pressekonferanse")
        #expect(!keyword.addsToMetadata(for: .tab))
    }

    @Test("Homonymous keywords in different structured branches stay distinct with tree paths and branch-specific memory")
    func homonymKeywordBranchesStayDistinct() {
        let suiteName = "InlineMentionHomonymTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let memory = InlineMentionMemoryStore(store: defaults)
        let candidates = [
            InlineMentionCandidate(
                kind: .keyword,
                canonicalValue: "Brann",
                contextPath: "sport › fotball",
                expansionValues: ["sport", "fotball", "Brann"],
                sourcePriority: 1,
                sourceLabel: "My Keywords",
                originalOrder: 0
            ),
            InlineMentionCandidate(
                kind: .keyword,
                canonicalValue: "brann",
                contextPath: "ulykke",
                expansionValues: ["ulykke", "brann"],
                sourcePriority: 1,
                sourceLabel: "My Keywords",
                originalOrder: 1
            ),
            // Pathless duplicate from Folder shouldn't create a third bare "brann" row.
            InlineMentionCandidate(
                kind: .keyword,
                canonicalValue: "brann",
                sourcePriority: 4,
                sourceLabel: "Folder",
                originalOrder: 2
            ),
        ]

        let initial = InlineMentionService.rank(kind: .keyword, query: "brann", candidates: candidates)
        #expect(initial.count == 2)
        #expect(initial[0].contextPath == "sport › fotball")
        #expect(initial[0].expansionValues == ["sport", "fotball", "Brann"])
        #expect(initial[1].contextPath == "ulykke")
        #expect(initial[1].expansionValues == ["ulykke", "brann"])

        // Learning a pick on "brann" (ulykke) boosts only the fire branch, not the football club.
        memory.recordSelection(kind: .keyword, query: "br", canonicalValue: initial[1].memoryKey)
        let boosted = InlineMentionService.rank(
            kind: .keyword,
            query: "br",
            candidates: candidates,
            memoryScores: memory.scores(for: .keyword, query: "br")
        )
        #expect(boosted.count == 2)
        #expect(boosted[0].contextPath == "ulykke")
        #expect(boosted[1].contextPath == "sport › fotball")
    }

    @MainActor
    @Test("End-to-end StructuredKeywordService person titles feed @title inline mentions")
    func endToEndStructuredPersonTitleMentions() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("inline-mention-e2e-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try await KeywordListsStoreStorageOverride.$current.withValue(root) {
            let service = StructuredKeywordService(key: .structuredPersonShown, includesAncestors: false)
            try await service.saveTree([
                StructuredKeyword(name: "Regjeringen", kind: .container, children: [
                    StructuredKeyword(
                        name: "Jonas Gahr Støre",
                        kind: .keyword,
                        title: "statsminister",
                        relatedKeywords: ["politikk"]
                    ),
                ]),
            ])

            let nodes = service.allMentionNodes()
            #expect(nodes.count == 1)
            #expect(nodes[0].title == "statsminister")
            #expect(nodes[0].treePath == "Regjeringen")

            let candidates = nodes.enumerated().map { idx, node in
                InlineMentionCandidate(
                    kind: .person,
                    canonicalValue: node.name,
                    title: node.title,
                    synonyms: node.synonyms,
                    contextPath: node.treePath,
                    expansionValues: node.expansionValues,
                    relatedKeywords: node.relatedKeywords,
                    categoryKeywords: node.categoryKeywords,
                    sourcePriority: 2,
                    sourceLabel: "Structured",
                    originalOrder: idx
                )
            }
            let matches = InlineMentionService.rank(kind: .person, query: "statsmin", candidates: candidates)
            #expect(matches.count == 1)
            #expect(matches[0].canonicalValue == "Jonas Gahr Støre")
            #expect(matches[0].title == "statsminister")
            #expect(matches[0].contextPath == "Regjeringen")
            #expect(matches[0].matchedByTitle)
        }
    }

    @Test("Prefix memory boosts structured people inside categories (contextPath does not break person memoryKey)")
    func prefixMemoryWorksForCategorizedPeople() {
        let suiteName = "InlineMentionCategorizedPersonMemoryTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let memory = InlineMentionMemoryStore(store: defaults)
        let candidates = [
            InlineMentionCandidate(
                kind: .person,
                canonicalValue: "Jonas Gahr Støre",
                sourcePriority: 0,
                sourceLabel: "On photo",
                originalOrder: 0
            ),
            InlineMentionCandidate(
                kind: .person,
                canonicalValue: "Jørgen Oksvold",
                title: "innsatsleder",
                contextPath: "Politiet",
                sourcePriority: 2,
                sourceLabel: "Structured",
                originalOrder: 1
            ),
        ]

        let initial = InlineMentionService.rank(kind: .person, query: "j", candidates: candidates)
        #expect(initial.map(\.canonicalValue) == ["Jonas Gahr Støre", "Jørgen Oksvold"])
        let jorgen = initial[1]
        #expect(jorgen.contextPath == "Politiet")

        memory.recordSelection(kind: .person, query: "jø", canonicalValue: jorgen.memoryKey)

        let boosted = InlineMentionService.rank(
            kind: .person,
            query: "j",
            candidates: candidates,
            memoryScores: memory.scores(for: .person, query: "j")
        )
        #expect(boosted.map(\.canonicalValue) == ["Jørgen Oksvold", "Jonas Gahr Støre"])
    }

    @Test("Pathless Approved keyword arriving before multiple structured homonyms enriches every branch")
    func pathlessApprovedEnrichesAllStructuredHomonyms() {
        let candidates = [
            // Approved arrives first (matching MetadataPanel order) with no tree path
            InlineMentionCandidate(
                kind: .keyword,
                canonicalValue: "Brann",
                sourcePriority: 0,
                sourceLabel: "Approved",
                originalOrder: 0
            ),
            InlineMentionCandidate(
                kind: .keyword,
                canonicalValue: "Brann",
                contextPath: "sport › fotball",
                expansionValues: ["sport", "fotball", "Brann"],
                sourcePriority: 1,
                sourceLabel: "My Keywords",
                originalOrder: 1
            ),
            InlineMentionCandidate(
                kind: .keyword,
                canonicalValue: "brann",
                contextPath: "ulykke",
                expansionValues: ["ulykke", "brann"],
                sourcePriority: 1,
                sourceLabel: "My Keywords",
                originalOrder: 2
            ),
        ]

        let ranked = InlineMentionService.rank(kind: .keyword, query: "brann", candidates: candidates)
        #expect(ranked.count == 2)
        #expect(ranked.map(\.contextPath) == ["sport › fotball", "ulykke"])
        #expect(ranked[0].sourceLabel == "Approved")
        #expect(ranked[1].sourceLabel == "Approved")
    }

    @Test("Diacritic-distinct words and names stay separate during deduplication while still matching folded queries")
    func diacriticDistinctCandidatesDoNotMerge() {
        let people = [
            InlineMentionCandidate(kind: .person, canonicalValue: "Pål Hansen", sourcePriority: 2, sourceLabel: "Structured", originalOrder: 0),
            InlineMentionCandidate(kind: .person, canonicalValue: "Pal Hansen", sourcePriority: 3, sourceLabel: "Quick list", originalOrder: 1),
        ]
        let peopleMatches = InlineMentionService.rank(kind: .person, query: "pal", candidates: people)
        #expect(peopleMatches.map(\.canonicalValue) == ["Pål Hansen", "Pal Hansen"])

        let keywords = [
            InlineMentionCandidate(kind: .keyword, canonicalValue: "mål", sourcePriority: 2, sourceLabel: "Quick list", originalOrder: 0),
            InlineMentionCandidate(kind: .keyword, canonicalValue: "mal", sourcePriority: 3, sourceLabel: "Folder", originalOrder: 1),
        ]
        let keywordMatches = InlineMentionService.rank(kind: .keyword, query: "mal", candidates: keywords)
        #expect(keywordMatches.map(\.canonicalValue) == ["mål", "mal"])
    }

    @Test("Top-level structured keyword stays independent from a homonymous nested branch")
    func topLevelStructuredKeywordNotSwallowedByNestedHomonym() {
        let candidates = [
            InlineMentionCandidate(
                kind: .keyword,
                canonicalValue: "Brann",
                synonyms: ["SK Brann"],
                contextPath: nil,
                expansionValues: ["Brann", "SK Brann"],
                sourcePriority: 1,
                sourceLabel: "My Keywords",
                originalOrder: 0
            ),
            InlineMentionCandidate(
                kind: .keyword,
                canonicalValue: "brann",
                contextPath: "ulykke",
                expansionValues: ["ulykke", "brann"],
                sourcePriority: 1,
                sourceLabel: "My Keywords",
                originalOrder: 1
            ),
        ]

        let allMatches = InlineMentionService.rank(kind: .keyword, query: "brann", candidates: candidates)
        #expect(allMatches.count == 2)
        #expect(allMatches[0].contextPath == nil)
        #expect(allMatches[0].expansionValues == ["Brann", "SK Brann"])
        #expect(allMatches[1].contextPath == "ulykke")
        #expect(allMatches[1].expansionValues == ["ulykke", "brann"])

        // Synonym from top-level keyword must match ONLY the top-level entry, not leak into "ulykke › brann".
        let synonymMatches = InlineMentionService.rank(kind: .keyword, query: "SK", candidates: candidates)
        #expect(synonymMatches.count == 1)
        #expect(synonymMatches[0].contextPath == nil)
        #expect(synonymMatches[0].expansionValues == ["Brann", "SK Brann"])
    }

    @Test("activeQuery ignores mid-token carets before word characters while allowing trailing punctuation or whitespace")
    func activeQueryRejectsMidTokenCaret() {
        // Caret inside "@jo|nas" must not trigger a partial replacement.
        #expect(InlineMentionService.activeQuery(in: "@jonas", caretUTF16: 3) == nil)
        #expect(InlineMentionService.activeQuery(in: "Se #poli|tikk", caretUTF16: 8) == nil)

        // Trailing space or punctuation after the caret is allowed.
        let beforeSpace = InlineMentionService.activeQuery(in: "@jo next", caretUTF16: 3)
        #expect(beforeSpace == InlineMentionQuery(kind: .person, triggerRange: NSRange(location: 0, length: 3), query: "jo"))

        let beforePeriod = InlineMentionService.activeQuery(in: "Vi møtte @jo.", caretUTF16: 12)
        #expect(beforePeriod == InlineMentionQuery(kind: .person, triggerRange: NSRange(location: 9, length: 3), query: "jo"))
    }

    @Test("Nordic letters ø and æ fold to ASCII equivalents for search queries")
    func nordicFoldingMatchesAsciiQueries() {
        let candidates = [
            InlineMentionCandidate(kind: .person, canonicalValue: "Jonas Gahr Støre", sourcePriority: 2, sourceLabel: "Person Names", originalOrder: 0),
            InlineMentionCandidate(kind: .person, canonicalValue: "Jørgen Oksvold", sourcePriority: 2, sourceLabel: "Person Names", originalOrder: 1),
            InlineMentionCandidate(kind: .person, canonicalValue: "Ægir Solberg", sourcePriority: 2, sourceLabel: "Person Names", originalOrder: 2),
        ]

        #expect(InlineMentionService.rank(kind: .person, query: "store", candidates: candidates).first?.canonicalValue == "Jonas Gahr Støre")
        #expect(InlineMentionService.rank(kind: .person, query: "jorgen", candidates: candidates).first?.canonicalValue == "Jørgen Oksvold")
        #expect(InlineMentionService.rank(kind: .person, query: "aegir", candidates: candidates).first?.canonicalValue == "Ægir Solberg")
    }

    @Test("lookup distinguishes missing lists from non-matching queries against populated lists")
    func lookupMissingListVsNoMatches() {
        let missingPerson = InlineMentionService.lookup(
            kind: .person,
            query: "",
            candidates: [],
            missingListKindIfEmpty: .personNames
        )
        #expect(missingPerson == .missingList(.personNames))

        let missingKeyword = InlineMentionService.lookup(
            kind: .keyword,
            query: "pol",
            candidates: [],
            missingListKindIfEmpty: .keywords
        )
        #expect(missingKeyword == .missingList(.keywords))

        let missingApproved = InlineMentionService.lookup(
            kind: .keyword,
            query: "",
            candidates: [],
            missingListKindIfEmpty: .approvedKeywords
        )
        #expect(missingApproved == .missingList(.approvedKeywords))

        // While lists are still loading, missingListKindIfEmpty is nil so no false missing-list hint is shown.
        let stillLoading = InlineMentionService.lookup(
            kind: .person,
            query: "",
            candidates: [],
            missingListKindIfEmpty: nil
        )
        #expect(stillLoading == .noMatches)

        // When candidates exist, a query with no match returns .noMatches rather than .missingList.
        let populated = [
            InlineMentionCandidate(kind: .person, canonicalValue: "Jonas Gahr Støre", sourcePriority: 2, sourceLabel: "Person Names", originalOrder: 0)
        ]
        let nonMatching = InlineMentionService.lookup(
            kind: .person,
            query: "zzz",
            candidates: populated,
            missingListKindIfEmpty: .personNames
        )
        #expect(nonMatching == .noMatches)

        let matching = InlineMentionService.lookup(
            kind: .person,
            query: "jon",
            candidates: populated,
            missingListKindIfEmpty: .personNames
        )
        if case .matches(let matches) = matching {
            #expect(matches.map(\.canonicalValue) == ["Jonas Gahr Støre"])
        } else {
            Issue.record("Expected .matches for matching query against populated list")
        }
    }
}
