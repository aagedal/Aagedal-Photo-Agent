import Foundation
import Testing
@testable import Aagedal_Photo_Agent

@Suite("MCP event library")
struct MCPEventLibraryTests {
    nonisolated final class DataBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Data?
        func read() -> Data? { lock.withLock { value } }
        func write(_ newValue: Data?) { lock.withLock { value = newValue } }
    }

    private func store(mutations: Bool = true) throws -> MCPAuthorizationStore {
        let box = DataBox()
        let store = MCPAuthorizationStore(readConfigurationData: { box.read() }, writeConfigurationData: { box.write($0) })
        var configuration = MCPAuthorizationConfiguration()
        configuration.isEnabled = true
        configuration.allowsEventMutations = mutations
        try store.save(configuration)
        return store
    }

    /// Physical /private/tmp path: the helper's no-follow walk refuses the /var symlink.
    private func folder(_ label: String) throws -> URL {
        let url = URL(fileURLWithPath: "/private/tmp/apa-mcp-events-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func library(_ store: MCPAuthorizationStore, root: URL, review: URL, now: Date = Date()) -> MCPEventLibrary {
        MCPEventLibrary(authorizationStore: store, resolveDirectory: { root }, resolveReviewDirectory: { review }, now: { now })
    }

    private func guest(_ name: String, role: String? = nil, affiliation: String? = nil) -> MCPJSONValue {
        var object: [String: MCPJSONValue] = ["name": .string(name)]
        if let role { object["role"] = .string(role) }
        if let affiliation { object["affiliation"] = .string(affiliation) }
        return .object(object)
    }

    private func createArguments(id: UUID, guests: [MCPJSONValue]? = nil) -> [String: MCPJSONValue] {
        var arguments: [String: MCPJSONValue] = [
            "eventID": .string(id.uuidString), "name": .string(" Amanda  2027 "), "kind": .string("Awards"),
            "startDate": .string("2027-08-20"), "endDate": .string("2027-08-22"),
            "venue": .string("Haugesund Theatre"), "city": .string("Haugesund"),
        ]
        if let guests { arguments["guests"] = .array(guests) }
        return arguments
    }

    private func savedEvent(_ id: UUID, in root: URL) throws -> PhotoEvent {
        try JSONDecoder().decode(PhotoEvent.self, from: Data(contentsOf: root.appendingPathComponent(id.uuidString + ".json")))
    }

    private func revision(_ result: [String: MCPJSONValue]) throws -> String {
        try #require(result["revision"]?.stringValue)
    }

    @Test("create, list and get round-trip; a retry with the same content creates nothing")
    func createListGet() throws {
        let root = try folder("lib"), review = try folder("review")
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: review) }
        let auth = try store()
        let lib = library(auth, root: root, review: review)
        let id = UUID()
        let created = try lib.create(arguments: createArguments(id: id, guests: [guest("Anne Hathaway", role: "Nominee")]))
        #expect(created["created"] == .bool(true))
        let saved = try savedEvent(id, in: root)
        #expect(saved.name == "Amanda 2027")
        #expect(saved.kind == .awards)
        #expect(saved.guests.map(\.name) == ["Anne Hathaway"])
        #expect(saved.guests.allSatisfy { $0.needsReview && $0.knownPersonID == nil })
        let batch = try #require(created["batchID"]?.stringValue.flatMap(UUID.init(uuidString:)))
        #expect(saved.guests.first?.provenance == .agent(batchID: batch))

        let bytes = try Data(contentsOf: root.appendingPathComponent(id.uuidString + ".json"))
        let retry = try lib.create(arguments: createArguments(id: id, guests: [guest("Anne Hathaway", role: "Nominee")]))
        #expect(retry["created"] == .bool(false))
        #expect(try Data(contentsOf: root.appendingPathComponent(id.uuidString + ".json")) == bytes)
        var changed = createArguments(id: id)
        changed["name"] = .string("Something Else")
        #expect(throws: MCPEventLibrary.Failure.eventAlreadyExists) { try lib.create(arguments: changed) }

        let listed = try lib.list(arguments: [:])
        #expect(listed["count"] == .integer(1))
        let detail = try lib.get(arguments: ["eventID": .string(id.uuidString)])
        #expect(detail["startDate"] == .string("2027-08-20"))
        #expect(detail["endDate"] == .string("2027-08-22"))
        let guests = try #require(detail["guests"]?.arrayValue)
        #expect(guests.first?.objectValue?["source"] == .string("agent"))
        #expect(guests.first?.objectValue?["needsReview"] == .bool(true))
        #expect(detail["revision"] == created["revision"])
    }

    @Test("list filters by year, when and guest name")
    func listFilters() throws {
        let root = try folder("lib"), review = try folder("review")
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: review) }
        let auth = try store()
        let today = try #require(EventDay.date(from: "2027-06-01"))
        let lib = library(auth, root: root, review: review, now: today)
        _ = try lib.create(arguments: createArguments(id: UUID(), guests: [guest("Renate Reinsve")]))
        _ = try lib.create(arguments: ["eventID": .string(UUID().uuidString), "name": .string("Gala 2026"), "startDate": .string("2026-02-01")])
        _ = try lib.create(arguments: ["eventID": .string(UUID().uuidString), "name": .string("Someday")])
        #expect(try lib.list(arguments: ["year": .integer(2027)])["count"] == .integer(1))
        #expect(try lib.list(arguments: ["when": .string("upcoming")])["count"] == .integer(1))
        #expect(try lib.list(arguments: ["when": .string("past")])["count"] == .integer(1))
        #expect(try lib.list(arguments: ["when": .string("undated")])["count"] == .integer(1))
        #expect(try lib.list(arguments: ["query": .string("reinsve")])["count"] == .integer(1))
        #expect(try lib.list(arguments: ["kind": .string("awards")])["count"] == .integer(1))
        #expect(throws: MCPEventLibrary.Failure.invalidArguments) { try lib.list(arguments: ["when": .string("soon")]) }
    }

    @Test("add_guests reuses the shared dedupe: merges fill empty fields, re-sending adds nothing")
    func addGuestsIdempotent() throws {
        let root = try folder("lib"), review = try folder("review")
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: review) }
        let auth = try store()
        let lib = library(auth, root: root, review: review)
        let id = UUID()
        _ = try lib.create(arguments: createArguments(id: id, guests: [guest("Per Hansen")]))
        let batch: [MCPJSONValue] = [
            guest("per  hansen", role: "Director"),
            guest("Kari Nordmann", role: "Host"),
            guest("Kari Nordmann"),
        ]
        let first = try lib.addGuests(arguments: ["eventID": .string(id.uuidString), "guests": .array(batch)])
        #expect(first["added"] == .integer(1))
        #expect(first["merged"] == .integer(1))
        #expect(first["skipped"] == .integer(1))
        #expect(first["possibleDuplicates"] == .integer(0))
        let saved = try savedEvent(id, in: root)
        #expect(saved.guests.map(\.name) == ["Per Hansen", "Kari Nordmann"])
        #expect(saved.guests[0].role == "Director")
        let batchID = try #require(first["batchID"]?.stringValue.flatMap(UUID.init(uuidString:)))
        #expect(saved.guests[1].provenance == .agent(batchID: batchID))
        #expect(saved.guests[1].needsReview)
        #expect(saved.revision == 2)

        let bytes = try Data(contentsOf: root.appendingPathComponent(id.uuidString + ".json"))
        let again = try lib.addGuests(arguments: ["eventID": .string(id.uuidString), "guests": .array(batch)])
        #expect(again["batchID"] == first["batchID"])
        #expect(again["added"] == .integer(0))
        #expect(again["merged"] == .integer(0))
        #expect(again["skipped"] == .integer(3))
        #expect(try Data(contentsOf: root.appendingPathComponent(id.uuidString + ".json")) == bytes)
    }

    @Test("A possible duplicate is added separately and reported, never merged")
    func possibleDuplicatesFlagged() throws {
        let root = try folder("lib"), review = try folder("review")
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: review) }
        let auth = try store()
        let lib = library(auth, root: root, review: review)
        let id = UUID()
        _ = try lib.create(arguments: createArguments(id: id, guests: [guest("Jonas Gahr Støre", role: "Prime Minister")]))
        let result = try lib.addGuests(arguments: ["eventID": .string(id.uuidString),
                                                   "guests": .array([guest("Jonas Gahr Store", role: "Guest")])])
        #expect(result["added"] == .integer(1))
        #expect(result["possibleDuplicates"] == .integer(1))
        let rows = try #require(result["possibleDuplicateRows"]?.arrayValue)
        #expect(rows.first?.objectValue?["similarTo"] == .string("Jonas Gahr Støre"))
        let saved = try savedEvent(id, in: root)
        #expect(saved.guests.count == 2)
        #expect(saved.guests[0].name == "Jonas Gahr Støre")
        #expect(saved.guests[0].role == "Prime Minister")
    }

    @Test("Stale revisions are refused unless the change is already in place")
    func staleRevision() throws {
        let root = try folder("lib"), review = try folder("review")
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: review) }
        let auth = try store()
        let lib = library(auth, root: root, review: review)
        let id = UUID()
        let created = try lib.create(arguments: createArguments(id: id))
        let original = try revision(created)

        let updated = try lib.update(arguments: ["eventID": .string(id.uuidString), "expectedRevision": .string(original),
                                                 "venue": .string("Festiviteten"), "city": .null])
        #expect(updated["updated"] == .bool(true))
        #expect(try savedEvent(id, in: root).venue == "Festiviteten")
        #expect(try savedEvent(id, in: root).city == nil)
        // The same update retried with the old revision succeeds without another write.
        let retry = try lib.update(arguments: ["eventID": .string(id.uuidString), "expectedRevision": .string(original),
                                               "venue": .string("Festiviteten"), "city": .null])
        #expect(retry["updated"] == .bool(false))
        #expect(throws: MCPEventLibrary.Failure.staleRevision) {
            try lib.update(arguments: ["eventID": .string(id.uuidString), "expectedRevision": .string(original), "name": .string("New")])
        }
        #expect(throws: MCPEventLibrary.Failure.staleRevision) {
            try lib.addGuests(arguments: ["eventID": .string(id.uuidString), "expectedRevision": .string(original),
                                          "guests": .array([guest("Late Arrival")])])
        }
        let current = try revision(try lib.get(arguments: ["eventID": .string(id.uuidString)]))
        _ = try lib.addGuests(arguments: ["eventID": .string(id.uuidString), "expectedRevision": .string(current),
                                          "guests": .array([guest("Late Arrival")])])
        // Re-sending the landed batch with its (now stale) revision is still a success.
        let resent = try lib.addGuests(arguments: ["eventID": .string(id.uuidString), "expectedRevision": .string(current),
                                                   "guests": .array([guest("Late Arrival")])])
        #expect(resent["added"] == .integer(0))
        #expect(throws: MCPEventLibrary.Failure.invalidArguments) {
            try lib.update(arguments: ["eventID": .string(id.uuidString), "name": .string("No revision")])
        }
    }

    @Test("remove_guests undoes a batch by batchID; repeating removes nothing")
    func removeByBatch() throws {
        let root = try folder("lib"), review = try folder("review")
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: review) }
        let auth = try store()
        let lib = library(auth, root: root, review: review)
        let id = UUID()
        _ = try lib.create(arguments: createArguments(id: id, guests: [guest("Keeper")]))
        let added = try lib.addGuests(arguments: ["eventID": .string(id.uuidString),
                                                  "guests": .array([guest("One"), guest("Two")])])
        let batch = try #require(added["batchID"])
        let removed = try lib.removeGuests(arguments: ["eventID": .string(id.uuidString), "batchID": batch])
        #expect(removed["removed"] == .integer(2))
        #expect(try savedEvent(id, in: root).guests.map(\.name) == ["Keeper"])
        #expect(try lib.removeGuests(arguments: ["eventID": .string(id.uuidString), "batchID": batch])["removed"] == .integer(0))
        let keeper = try #require(try savedEvent(id, in: root).guests.first?.id)
        _ = try lib.removeGuests(arguments: ["eventID": .string(id.uuidString), "guestIDs": .array([.string(keeper.uuidString)])])
        #expect(try savedEvent(id, in: root).guests.isEmpty)
        #expect(throws: MCPEventLibrary.Failure.invalidArguments) {
            try lib.removeGuests(arguments: ["eventID": .string(id.uuidString), "batchID": batch,
                                             "guestIDs": .array([.string(keeper.uuidString)])])
        }
    }

    @Test("Input limits: 2,000 guests per call, unknown fields and Known People links refused")
    func inputValidation() throws {
        let root = try folder("lib"), review = try folder("review")
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: review) }
        let auth = try store()
        let lib = library(auth, root: root, review: review)
        let tools = MCPFoundationTools(authorizationStore: auth, eventLibrary: lib)
        let id = UUID()
        _ = try lib.create(arguments: createArguments(id: id))

        let tooMany = (0...MCPEventLibrary.maximumGuestsPerCall).map { guest("Guest \($0)") }
        let capped = tools.callTool(name: "add_guests", arguments: ["eventID": .string(id.uuidString), "guests": .array(tooMany)])
        #expect(capped.objectValue?["structuredContent"]?.objectValue?["code"] == .string("event_guest_limit_exceeded"))
        let atCap = Array(tooMany.dropLast())
        #expect(try lib.addGuests(arguments: ["eventID": .string(id.uuidString), "guests": .array(atCap)])["added"]
                == .integer(Int64(MCPEventLibrary.maximumGuestsPerCall)))

        let linked: MCPJSONValue = .object(["name": .string("Linked"), "knownPersonID": .string(UUID().uuidString)])
        let refused = tools.callTool(name: "add_guests", arguments: ["eventID": .string(id.uuidString), "guests": .array([linked])])
        #expect(refused.objectValue?["structuredContent"]?.objectValue?["code"] == .string("invalid_arguments"))
        let unknownTop = tools.callTool(name: "create_event", arguments: ["eventID": .string(UUID().uuidString), "name": .string("X"),
                                                                          "knownPersonID": .string(UUID().uuidString)])
        #expect(unknownTop.objectValue?["structuredContent"]?.objectValue?["code"] == .string("invalid_arguments"))
        #expect(throws: MCPEventLibrary.Failure.invalidArguments) {
            try lib.create(arguments: ["eventID": .string(UUID().uuidString), "name": .string("Bad"), "endDate": .string("2027-01-02")])
        }
        #expect(throws: MCPEventLibrary.Failure.invalidArguments) {
            try lib.create(arguments: ["eventID": .string(UUID().uuidString), "name": .string("Bad"), "startDate": .string("2027-02-30")])
        }
        #expect(throws: MCPEventLibrary.Failure.invalidArguments) {
            try lib.addGuests(arguments: ["eventID": .string(id.uuidString), "guests": .array([.object(["role": .string("No name")])])])
        }
    }

    @Test("Writes need their own opt-in; reads need only local automation")
    func authorization() throws {
        let root = try folder("lib"), review = try folder("review")
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: review) }
        let auth = try store(mutations: false)
        let lib = library(auth, root: root, review: review)
        #expect(throws: MCPEventLibrary.Failure.eventMutationsDisabled) { try lib.create(arguments: createArguments(id: UUID())) }
        #expect(try lib.list(arguments: [:])["eventMutationsEnabled"] == .bool(false))
        #expect(throws: MCPEventLibrary.Failure.eventNotFound) { try lib.get(arguments: ["eventID": .string(UUID().uuidString)]) }
    }

    @Test("With iCloud sync on, changes queue for review and retries report the decision")
    func iCloudReviewQueue() throws {
        let cloud = try folder("cloud"), review = try folder("review")
        defer { try? FileManager.default.removeItem(at: cloud); try? FileManager.default.removeItem(at: review) }
        let auth = try store()
        let id = UUID()
        // Seed the "cloud" library through a local writer pointed at it.
        _ = try library(auth, root: cloud, review: review).create(arguments: createArguments(id: id))
        let cloudLibrary = MCPEventLibrary(
            authorizationStore: auth,
            resolveDirectory: { throw MCPEventLibrary.Failure.cloudLibraryUnavailable },
            resolveReadDirectory: { (cloud, "icloud") },
            resolveReviewDirectory: { review }
        )
        let before = try Data(contentsOf: cloud.appendingPathComponent(id.uuidString + ".json"))
        let arguments: [String: MCPJSONValue] = ["eventID": .string(id.uuidString), "guests": .array([guest("Queued Guest", role: "Host")])]
        let queued = try cloudLibrary.addGuests(arguments: arguments)
        #expect(queued["status"] == .string("awaiting_confirmation"))
        #expect(queued["added"] == .integer(1))
        #expect(queued["applied"] == .bool(false))
        #expect(try Data(contentsOf: cloud.appendingPathComponent(id.uuidString + ".json")) == before)

        let queue = MCPEventReviewQueue(directory: review)
        let pending = try queue.pendingProposals()
        #expect(pending.count == 1)
        #expect(pending.first?.kind == .addGuests)
        #expect(pending.first?.guests?.first?.name == "Queued Guest")
        let retry = try cloudLibrary.addGuests(arguments: arguments)
        #expect(retry["proposalID"] == queued["proposalID"])
        #expect(try queue.pendingProposals().count == 1)

        try queue.finish(try #require(pending.first), accepted: true)
        #expect(try cloudLibrary.addGuests(arguments: arguments)["status"] == .string("accepted"))
        #expect(try queue.pendingProposals().isEmpty)

        let newID = UUID()
        let create = try cloudLibrary.create(arguments: createArguments(id: newID, guests: [guest("First")]))
        #expect(create["status"] == .string("awaiting_confirmation"))
        #expect(create["created"] == .bool(false))
        #expect(try queue.pendingProposals().first?.event?.guests.allSatisfy(\.needsReview) == true)
    }

    @Test("Batch IDs depend on the event and the exact cleaned rows")
    func deterministicBatchIDs() {
        let event = UUID()
        let a = [EventGuestCandidate(name: "Anne  Hathaway", role: "Nominee")]
        let b = [EventGuestCandidate(name: "Anne Hathaway", role: "Nominee")]
        #expect(MCPEventLibrary.batchID(eventID: event, candidates: a) == MCPEventLibrary.batchID(eventID: event, candidates: b))
        #expect(MCPEventLibrary.batchID(eventID: event, candidates: a) != MCPEventLibrary.batchID(eventID: UUID(), candidates: a))
        #expect(MCPEventLibrary.batchID(eventID: event, candidates: a)
                != MCPEventLibrary.batchID(eventID: event, candidates: [EventGuestCandidate(name: "Anne Hathaway")]))
    }

    @Test("An approved guest batch runs against the event's current guest list")
    @MainActor
    func reviewedBatchApplies() async throws {
        let root = try folder("store")
        defer { try? FileManager.default.removeItem(at: root) }
        let auth = try store()
        let eventStore = EventStore(storageRoot: root)
        let saved = try #require(try await eventStore.upsert(PhotoEvent(name: "Gala", guests: [EventGuest(name: "Per Hansen")])))
        let batch = UUID()
        let proposal = MCPEventReviewProposal.addGuests(
            eventID: saved.id, eventName: saved.name, baseRevision: "sha256:old", batchID: batch,
            guests: [MCPEventGuestInput(EventGuestCandidate(name: "per hansen", role: "Host")),
                     MCPEventGuestInput(EventGuestCandidate(name: "Kari Nordmann"))],
            submittedAt: Date())
        try await eventStore.applyReviewedProposal(proposal, cloudEnabled: false, authorizationStore: auth)
        let updated = try #require(eventStore.event(byID: saved.id))
        #expect(updated.guests.map(\.name) == ["Per Hansen", "Kari Nordmann"])
        #expect(updated.guests[0].role == "Host")
        #expect(updated.guests[1].provenance == .agent(batchID: batch))
        #expect(updated.guests[1].needsReview)
    }
}
