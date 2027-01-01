import Foundation
import Testing
@testable import Aagedal_Photo_Agent

@Suite("Event records, guest dedupe and editions")
struct EventRecordTests {
    private func day(_ text: String) -> Date {
        EventDay.date(from: text)!
    }

    private func roundTrip<T: Codable>(_ value: T) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
    }

    // MARK: Codec

    @Test("an event round-trips with a custom kind, every provenance and day-precision dates")
    func eventRoundTrip() throws {
        let batch = UUID()
        let source = UUID()
        let event = PhotoEvent(
            name: "Bokbadet 2027",
            kind: .custom("Book Launch"),
            startDate: day("2027-03-14"),
            endDate: day("2027-03-16"),
            venue: "Litteraturhuset",
            city: "Oslo",
            guests: [
                EventGuest(name: "Ane Brun", role: "Artist", affiliation: "Balloon Ranger", provenance: .user),
                EventGuest(name: "Jonas Gahr Støre", role: "Prime Minister", provenance: .paste(batchID: batch), needsReview: true),
                EventGuest(name: "Kari Nordmann", category: "Press", knownPersonID: UUID(), note: "Arrives late",
                           provenance: .agent(batchID: batch)),
                EventGuest(name: "Per Hansen", provenance: .copied(fromEventID: source)),
            ],
            captionTemplate: "{event}",
            revision: 7,
            editionOf: UUID()
        )

        let decoded = try roundTrip(event)

        #expect(decoded == event)
        #expect(decoded.kind == .custom("Book Launch"))
        #expect(decoded.guests.map(\.provenance) == event.guests.map(\.provenance))
        let json = try #require(String(data: JSONEncoder().encode(event), encoding: .utf8))
        #expect(json.contains(#""startDate":"2027-03-14""#))
        #expect(json.contains(#""kind":"Book Launch""#))
    }

    @Test("built-in kinds encode as stable raw strings and decode back")
    func builtInKindsRoundTrip() throws {
        for kind in EventKind.builtIns {
            #expect(try roundTrip(kind) == kind)
            #expect(!kind.isCustom)
        }
        let json = try #require(String(data: JSONEncoder().encode([EventKind.redCarpet]), encoding: .utf8))
        #expect(json == #"["redCarpet"]"#)
    }

    @Test("unknown kind strings decode as custom; blank decodes as other")
    func unknownKindStrings() throws {
        let decoded = try JSONDecoder().decode([EventKind].self, from: Data(#"["vernissage", "  Book Launch ", "", "gala"]"#.utf8))
        #expect(decoded == [.custom("vernissage"), .custom("Book Launch"), .other, .gala])
        #expect(EventKind(rawValue: "Red Carpet") == .custom("Red Carpet"))
    }

    @Test("typed text naming a built-in kind picks the built-in")
    func userTextPicksBuiltIn() {
        #expect(EventKind(userText: "gala") == .gala)
        #expect(EventKind(userText: " red carpet ") == .redCarpet)
        #expect(EventKind(userText: "Premiere") == .premiere)
        #expect(EventKind(userText: "Book launch") == .custom("Book launch"))
        #expect(EventKind(userText: "") == .other)
    }

    @Test("unknown or malformed provenance decodes as a hand-entered guest")
    func unknownProvenance() throws {
        let json = #"[{"kind":"future"},{"kind":"agent"},{"kind":"copied","eventID":"not-a-uuid"},{}]"#
        let decoded = try JSONDecoder().decode([GuestProvenance].self, from: Data(json.utf8))
        #expect(decoded == [.user, .user, .user, .user])
    }

    @Test("records missing optional fields decode with defaults")
    func minimalRecordsDecode() throws {
        let id = UUID()
        let guestID = UUID()
        let json = """
        {"id":"\(id.uuidString)","name":"Gullruten","kind":"awards","startDate":"2027-02-30",
         "guests":[{"id":"\(guestID.uuidString)","name":"Ane Brun"}]}
        """
        let event = try JSONDecoder().decode(PhotoEvent.self, from: Data(json.utf8))
        #expect(event.id == id)
        #expect(event.kind == .awards)
        #expect(event.startDate == nil, "an impossible day reads as no date rather than failing the record")
        #expect(event.revision == 0)
        #expect(event.guests.count == 1)
        #expect(event.guests[0].provenance == .user)
        #expect(event.guests[0].needsReview == false)
    }

    @Test("day strings survive a time-zone change")
    func dayStringsAreTimeZoneFree() throws {
        var oslo = Calendar(identifier: .gregorian)
        oslo.timeZone = TimeZone(identifier: "Europe/Oslo")!
        var losAngeles = Calendar(identifier: .gregorian)
        losAngeles.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let text = EventDay.string(from: EventDay.date(from: "2027-03-14", calendar: oslo)!, calendar: oslo)
        let elsewhere = try #require(EventDay.date(from: text, calendar: losAngeles))
        #expect(EventDay.string(from: elsewhere, calendar: losAngeles) == "2027-03-14")
    }

    // MARK: Name matching

    @Test("identity ignores case, diacritics and extra spaces")
    func identityKey() {
        #expect(EventGuestNameMatching.identityKey("José  Müller ") == EventGuestNameMatching.identityKey("jose muller"))
        #expect(EventGuestNameMatching.identityKey("Bjørn") != EventGuestNameMatching.identityKey("Bjorn"),
                "ø is its own letter; Bjørn/Bjorn is a possible duplicate, not the same name")
    }

    @Test("possible duplicates: loose spelling, or one edit on names of six or more characters",
          arguments: [
              ("Bjørn Ødegård", "Bjorn Odegard", true),
              ("Anne-Marie Lund", "Annemarie Lund", true),
              ("J.K. Rowling", "JK Rowling", true),
              ("Jon Olsen", "Jan Olsen", true),
              ("Ane Brun", "Ane Bruun", true),
              ("Ola Li", "Ola Lie", false),
              ("Kari Nordmann", "Per Hansen", false),
              ("Ane Brun", "ane brun", false),
              ("Jon Olsen", "Jan Olsson", false),
          ])
    func possibleDuplicateRule(lhs: String, rhs: String, expected: Bool) {
        #expect(EventGuestNameMatching.isPossibleDuplicate(lhs, rhs) == expected)
        #expect(EventGuestNameMatching.isPossibleDuplicate(rhs, lhs) == expected)
    }

    // MARK: Bulk add

    @Test("a matching name merges by filling empty fields, never overwriting")
    func matchingNameMerges() throws {
        let existing = [EventGuest(name: "José Müller", role: "Director")]
        let candidates = [
            EventGuestCandidate(name: "jose  muller", role: "Actor", affiliation: "Film X"),
        ]

        let plan = EventGuestBulkAdd.plan(candidates, existing: existing)
        #expect(plan.rows[0].outcome == .merge(into: .existing(existing[0].id), filling: [.affiliation]))

        let result = EventGuestBulkAdd.apply(candidates, to: existing, provenance: .paste(batchID: UUID()), needsReview: true)
        #expect(result.guests.count == 1)
        #expect(result.guests[0].name == "José Müller")
        #expect(result.guests[0].role == "Director")
        #expect(result.guests[0].affiliation == "Film X")
        #expect(result.mergedGuestIDs == [existing[0].id])
        #expect(result.addedGuestIDs.isEmpty)
        #expect(result.guests[0].needsReview == false, "merging into an accepted guest doesn't re-flag it")
    }

    @Test("a matching name that adds nothing is skipped, and re-sending a batch adds nothing")
    func idempotentBatch() {
        let candidates = [
            EventGuestCandidate(name: "Ane Brun", role: "Artist"),
            EventGuestCandidate(name: "Jon Olsen"),
            EventGuestCandidate(name: "Jan Olsen"),
            EventGuestCandidate(name: "  "),
        ]
        let first = EventGuestBulkAdd.apply(candidates, to: [], provenance: .agent(batchID: UUID()), needsReview: true)
        #expect(first.addedGuestIDs.count == 3, "the possible duplicate is added by default, flagged")
        #expect(first.possibleDuplicates.map(\.row) == [2])
        #expect(first.skippedRows == [3])

        let second = EventGuestBulkAdd.apply(candidates, to: first.guests, provenance: .agent(batchID: UUID()), needsReview: true)
        #expect(!second.changed)
        #expect(second.guests == first.guests)
        #expect(second.skippedRows == [0, 1, 2, 3])
        #expect(second.possibleDuplicates.isEmpty)
    }

    @Test("possible duplicates are flagged and never merged silently")
    func possibleDuplicatesNeverMergeSilently() throws {
        let existing = [EventGuest(name: "Bjørn Ødegård", role: "Actor")]
        let candidates = [EventGuestCandidate(name: "Bjorn Odegard", affiliation: "Film X")]

        let plan = EventGuestBulkAdd.plan(candidates, existing: existing)
        #expect(plan.rows[0].outcome == .possibleDuplicate(of: .existing(existing[0].id)))
        #expect(plan.possibleDuplicateCount == 1)

        // Default: a separate guest, with the similarity reported.
        let added = EventGuestBulkAdd.apply(candidates, to: existing, provenance: .user, needsReview: false)
        #expect(added.guests.count == 2)
        #expect(added.guests[0] == existing[0], "the existing guest is untouched")
        let flagged = try #require(added.possibleDuplicates.first)
        #expect(flagged.similarGuestID == existing[0].id)
        #expect(flagged.resolution == .add)
        #expect(flagged.resultingGuestID == added.guests[1].id)

        // Only an explicit choice merges.
        let merged = EventGuestBulkAdd.apply(candidates, to: existing, provenance: .user, needsReview: false,
                                             resolutions: [0: .merge])
        #expect(merged.guests.count == 1)
        #expect(merged.guests[0].name == "Bjørn Ødegård")
        #expect(merged.guests[0].affiliation == "Film X")
        #expect(merged.mergedGuestIDs == [existing[0].id])

        let skipped = EventGuestBulkAdd.apply(candidates, to: existing, provenance: .user, needsReview: false,
                                              resolutions: [0: .skip])
        #expect(skipped.guests == existing)
        #expect(skipped.skippedRows == [0])
    }

    @Test("rows in one batch dedupe against each other")
    func inBatchDedupe() {
        let candidates = [
            EventGuestCandidate(name: "Ane Brun", role: "Artist"),
            EventGuestCandidate(name: "ane brun", affiliation: "Balloon Ranger"),
            EventGuestCandidate(name: "ANE BRUN", role: "Singer"),
            EventGuestCandidate(name: "Ane Bruun"),
        ]
        let plan = EventGuestBulkAdd.plan(candidates, existing: [])
        #expect(plan.rows.map(\.outcome) == [
            .add,
            .merge(into: .row(0), filling: [.affiliation]),
            .skip(.alreadyPresent(.row(0))),
            .possibleDuplicate(of: .row(0)),
        ])

        let result = EventGuestBulkAdd.apply(candidates, to: [], provenance: .user, needsReview: false,
                                             resolutions: [3: .skip])
        #expect(result.guests.count == 1)
        #expect(result.guests[0].role == "Artist")
        #expect(result.guests[0].affiliation == "Balloon Ranger")
        #expect(result.mergedGuestIDs.isEmpty, "filling a guest added by the same batch still counts as one addition")
        #expect(result.skippedRows == [2, 3])
    }

    @Test("additions carry the batch provenance and review flag")
    func provenanceAndReview() {
        let batch = UUID()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let result = EventGuestBulkAdd.apply([EventGuestCandidate(name: "Ane Brun")], to: [],
                                             provenance: .paste(batchID: batch), needsReview: true, now: now)
        #expect(result.batchID == batch)
        #expect(result.guests[0].provenance == .paste(batchID: batch))
        #expect(result.guests[0].needsReview)
        #expect(result.guests[0].addedAt == now)
    }

    @Test("apply re-plans against the current list, so a stale preview can't merge into a removed guest")
    func applyReplansAgainstCurrentList() {
        let guest = EventGuest(name: "Ane Brun")
        let candidates = [EventGuestCandidate(name: "Ane Brun", role: "Artist")]
        #expect(EventGuestBulkAdd.plan(candidates, existing: [guest]).mergeCount == 1)

        let result = EventGuestBulkAdd.apply(candidates, to: [], provenance: .user, needsReview: false)
        #expect(result.addedGuestIDs.count == 1)
        #expect(result.guests[0].role == "Artist")
    }

    @Test("copied guests keep their Known People link only into an empty slot")
    func knownPersonLinkFillsOnlyEmpty() {
        let mine = UUID()
        let theirs = UUID()
        let existing = [EventGuest(name: "Ane Brun", knownPersonID: mine), EventGuest(name: "Jon Olsen")]
        let candidates = [
            EventGuestCandidate(name: "Ane Brun", knownPersonID: theirs),
            EventGuestCandidate(name: "Jon Olsen", knownPersonID: theirs),
        ]
        let result = EventGuestBulkAdd.apply(candidates, to: existing, provenance: .copied(fromEventID: UUID()), needsReview: false)
        #expect(result.guests[0].knownPersonID == mine)
        #expect(result.guests[1].knownPersonID == theirs)
        #expect(result.skippedRows == [0])
    }

    // MARK: Paste parsing

    @Test("paste parser reads Name — Role — Affiliation lines and tolerates list formatting")
    func pasteParser() {
        let text = """
        \u{FEFF}# Amanda 2027 guest list
        Ane Brun — Artist — Balloon Ranger

        1. Jonas Gahr Støre – Prime Minister – Labour
        • Anne-Marie Lund
        Kari Nordmann\tPress\tNRK
        Per Hansen — — Film X
        Liv Ullmann - Actor
        12) Bjørn Ødegård; Director
        """
        let parsed = EventGuestListParser.parse(text)
        #expect(parsed == [
            EventGuestCandidate(name: "Ane Brun", role: "Artist", affiliation: "Balloon Ranger"),
            EventGuestCandidate(name: "Jonas Gahr Støre", role: "Prime Minister", affiliation: "Labour"),
            EventGuestCandidate(name: "Anne-Marie Lund"),
            EventGuestCandidate(name: "Kari Nordmann", role: "Press", affiliation: "NRK"),
            EventGuestCandidate(name: "Per Hansen", role: nil, affiliation: "Film X"),
            EventGuestCandidate(name: "Liv Ullmann", role: "Actor"),
            EventGuestCandidate(name: "Bjørn Ødegård", role: "Director"),
        ])
    }

    // MARK: Next edition

    @Test("Duplicate as Next Edition moves the dates one year and keeps the duration")
    func nextEditionDateShift() {
        let event = PhotoEvent(
            name: "Amanda Awards 2027",
            kind: .awards,
            startDate: day("2027-08-20"),
            endDate: day("2027-08-22"),
            venue: "Haugesund",
            guests: [EventGuest(name: "Ane Brun", role: "Presenter", provenance: .paste(batchID: UUID()), needsReview: true)],
            captionTemplate: "{event}",
            revision: 9
        )
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let next = EventEdition.nextEdition(of: event, now: now)

        #expect(next.id != event.id)
        #expect(next.name == "Amanda Awards 2028")
        #expect(next.kind == .awards)
        #expect(next.startDate == day("2028-08-20"))
        #expect(next.endDate == day("2028-08-22"))
        #expect(next.venue == "Haugesund")
        #expect(next.captionTemplate == "{event}")
        #expect(next.editionOf == event.id)
        #expect(next.revision == 0)
        #expect(next.guests.count == 1)
        #expect(next.guests[0].id != event.guests[0].id)
        #expect(next.guests[0].name == "Ane Brun")
        #expect(next.guests[0].role == "Presenter")
        #expect(next.guests[0].provenance == .copied(fromEventID: event.id))
        #expect(next.guests[0].needsReview == false)
        #expect(next.guests[0].addedAt == now)
    }

    @Test("edition date shift handles leap days, year-end festivals and missing dates")
    func nextEditionEdgeCases() {
        let leap = EventEdition.nextEdition(of: PhotoEvent(name: "Leap Gala", startDate: day("2028-02-29")))
        #expect(leap.startDate == day("2029-02-28"))
        #expect(leap.endDate == nil)

        let yearEnd = EventEdition.nextEdition(of: PhotoEvent(
            name: "Nyttårsfestival 2027", startDate: day("2027-12-30"), endDate: day("2028-01-02")
        ))
        #expect(yearEnd.startDate == day("2028-12-30"))
        #expect(yearEnd.endDate == day("2029-01-02"))
        #expect(yearEnd.name == "Nyttårsfestival 2028")

        let undated = EventEdition.nextEdition(of: PhotoEvent(name: "Premiere"))
        #expect(undated.startDate == nil)
        #expect(undated.endDate == nil)
        #expect(undated.name == "Premiere")
    }

    @Test("edition naming bumps the event's own year first")
    func editionNaming() {
        #expect(EventEdition.bumpedName("Oscars 2027 (2026 films)", fromYear: 2027) == "Oscars 2028 (2026 films)")
        #expect(EventEdition.bumpedName("Gala 2026", fromYear: nil) == "Gala 2027")
        #expect(EventEdition.bumpedName("Studio 54 night", fromYear: 2027) == "Studio 54 night")
        #expect(EventEdition.bumpedName("Room 12345", fromYear: nil) == "Room 12345")
    }

    // MARK: Library filtering

    @Test("upcoming/past, year, type and guest-name search filter the event list")
    func libraryFilters() {
        let today = day("2027-06-15")
        let past = PhotoEvent(name: "Gullruten", kind: .awards, startDate: day("2027-05-01"),
                              guests: [EventGuest(name: "Ane Brun")])
        let ongoing = PhotoEvent(name: "Øya", kind: .festival, startDate: day("2027-06-14"), endDate: day("2027-06-16"))
        let future = PhotoEvent(name: "Book launch", kind: .custom("Book launch"), startDate: day("2028-01-10"))
        let undated = PhotoEvent(name: "Someday")
        let all = [future, ongoing, past, undated]

        func names(_ time: EventTimeFilter, year: Int? = nil, kind: EventKind? = nil, query: String = "") -> [String] {
            EventLibraryFilter.filter(all, query: query, time: time, year: year, kind: kind, today: today).map(\.name)
        }
        #expect(names(.all) == ["Book launch", "Øya", "Gullruten", "Someday"])
        #expect(names(.upcoming) == ["Book launch", "Øya"], "an event still running counts as upcoming")
        #expect(names(.past) == ["Gullruten"])
        #expect(names(.all, year: 2027) == ["Øya", "Gullruten"])
        #expect(names(.all, kind: .custom("Book launch")) == ["Book launch"])
        #expect(names(.all, query: "ane brun") == ["Gullruten"])

        let groups = EventLibraryFilter.groupedByYear(all, soonestFirst: false)
        #expect(groups.map(\.year) == [2028, 2027, nil])
        let upcoming = EventLibraryFilter.groupedByYear([future, ongoing], soonestFirst: true)
        #expect(upcoming.map(\.year) == [2027, 2028])
    }
}
