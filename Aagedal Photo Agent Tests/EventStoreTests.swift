import Foundation
import Testing
@testable import Aagedal_Photo_Agent

@Suite("EventStore", .serialized)
@MainActor
struct EventStoreTests {
    private func makeTempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("EventStoreTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func teardown(_ dir: URL) {
        try? FileManager.default.removeItem(at: dir)
    }

    private func recordsDir(_ root: URL) -> URL {
        root.appendingPathComponent("events", isDirectory: true)
    }

    private func recordURL(_ root: URL, _ id: UUID) -> URL {
        recordsDir(root).appendingPathComponent("\(id.uuidString).json")
    }

    private func tombstoneURL(_ root: URL, _ id: UUID) -> URL {
        recordsDir(root).appendingPathComponent("\(id.uuidString).deleted")
    }

    private func write(_ event: PhotoEvent, to root: URL) throws {
        try FileManager.default.createDirectory(at: recordsDir(root), withIntermediateDirectories: true)
        try JSONEncoder().encode(event).write(to: recordURL(root, event.id), options: .atomic)
    }

    private func readRecord(_ root: URL, _ id: UUID) throws -> PhotoEvent {
        try JSONDecoder().decode(PhotoEvent.self, from: Data(contentsOf: recordURL(root, id)))
    }

    @Test("load reads one record per event, newest first, and backs up a corrupt record")
    func loadReadsRecords() async throws {
        let root = makeTempDir()
        defer { teardown(root) }
        let older = PhotoEvent(name: "Gullruten 2026", kind: .awards, startDate: EventDay.date(from: "2026-05-01"))
        let newer = PhotoEvent(name: "Amanda 2027", kind: .awards, startDate: EventDay.date(from: "2027-08-20"))
        let undated = PhotoEvent(name: "Someday", kind: .custom("Vernissage"))
        try write(older, to: root)
        try write(newer, to: root)
        try write(undated, to: root)
        let corruptID = UUID()
        try Data("{not json".utf8).write(to: recordURL(root, corruptID))
        try Data("{}".utf8).write(to: recordsDir(root).appendingPathComponent("notes.json"))

        let store = EventStore(storageRoot: root)
        await store.loadIfNeeded()

        #expect(store.events.map(\.id) == [newer.id, older.id, undated.id])
        #expect(store.event(byID: undated.id)?.kind == .custom("Vernissage"))
        let names = try FileManager.default.contentsOfDirectory(atPath: recordsDir(root).path)
        #expect(names.contains { $0.hasPrefix("\(corruptID.uuidString).json.corrupt.") })
    }

    @Test("upsert writes the record, bumps the revision and publishes the event")
    func upsertWritesAndBumpsRevision() async throws {
        let root = makeTempDir()
        defer { teardown(root) }
        let store = EventStore(storageRoot: root)
        await store.loadIfNeeded()

        var event = PhotoEvent(name: "Premiere", kind: .premiere, guests: [EventGuest(name: "Ane Brun")])
        let first = try #require(try await store.upsert(event))
        #expect(first.revision == 1)
        #expect(try readRecord(root, event.id).revision == 1)
        #expect(try readRecord(root, event.id).guests.map(\.name) == ["Ane Brun"])

        event.name = "Premiere: Film X"
        let second = try #require(try await store.upsert(event))
        #expect(second.revision == 2, "a write from an older copy still lands past the stored revision")
        #expect(store.events.count == 1)
        #expect(store.event(byID: event.id)?.name == "Premiere: Film X")
        #expect(store.event(byID: event.id)?.revision == 2)

        let reloaded = EventStore(storageRoot: root)
        await reloaded.loadIfNeeded()
        #expect(reloaded.events.first?.name == "Premiere: Film X")
    }

    @Test("a write with a stale expected revision is refused and leaves the record alone")
    func staleRevisionRefused() async throws {
        let root = makeTempDir()
        defer { teardown(root) }
        let store = EventStore(storageRoot: root)
        var event = try #require(try await store.upsert(PhotoEvent(name: "Gala")))
        #expect(event.revision == 1)

        // Someone else writes revision 2.
        var other = event
        other.name = "Gala (edited elsewhere)"
        other.revision = 1
        try write(other, to: root)
        var bumped = try readRecord(root, event.id)
        bumped.revision = 2
        try write(bumped, to: root)

        event.name = "Gala (stale)"
        await #expect(throws: EventStoreError.staleRevision) {
            try await store.upsert(event, expectedRevision: 1)
        }
        #expect(try readRecord(root, event.id).name == "Gala (edited elsewhere)")

        await #expect(throws: EventStoreError.eventNotFound) {
            try await store.upsert(PhotoEvent(name: "Never saved"), expectedRevision: 0)
        }
    }

    @Test("addGuests runs the shared bulk add and refuses a stale revision")
    func addGuestsThroughStore() async throws {
        let root = makeTempDir()
        defer { teardown(root) }
        let store = EventStore(storageRoot: root)
        let source = UUID()
        let saved = try #require(try await store.upsert(PhotoEvent(name: "Gala", guests: [EventGuest(name: "Ane Brun")])))

        let result = try await store.addGuests(
            [EventGuestCandidate(name: "ane brun", role: "Artist"), EventGuestCandidate(name: "Jon Olsen")],
            toEventID: saved.id,
            expectedRevision: saved.revision,
            provenance: .copied(fromEventID: source),
            needsReview: false
        )
        #expect(result.addedGuestIDs.count == 1)
        #expect(result.mergedGuestIDs.count == 1)
        let stored = try readRecord(root, saved.id)
        #expect(stored.revision == saved.revision + 1)
        #expect(stored.guests.map(\.name) == ["Ane Brun", "Jon Olsen"])
        #expect(stored.guests[0].role == "Artist")
        #expect(stored.guests[1].provenance == .copied(fromEventID: source))

        await #expect(throws: EventStoreError.staleRevision) {
            try await store.addGuests([EventGuestCandidate(name: "Kari Nordmann")], toEventID: saved.id,
                                      expectedRevision: saved.revision, provenance: .user, needsReview: false)
        }
        #expect(try readRecord(root, saved.id).guests.count == 2)
    }

    @Test("delete installs a tombstone, removes the record and prevents resurrection")
    func deleteWritesTombstone() async throws {
        let root = makeTempDir()
        defer { teardown(root) }
        let store = EventStore(storageRoot: root)
        await store.loadIfNeeded()
        let event = try #require(try await store.upsert(PhotoEvent(name: "Festival")))

        try await store.delete(id: event.id)

        #expect(store.events.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: recordURL(root, event.id).path))
        let marker = try JSONDecoder().decode(EventTombstone.self, from: Data(contentsOf: tombstoneURL(root, event.id)))
        #expect(marker.id == event.id)

        // A stale peer brings the old record back; reload honours the tombstone and cleans it up.
        try write(event, to: root)
        await store.reloadAfterStorageChange()
        #expect(store.allEvents().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: recordURL(root, event.id).path))
    }

    @Test("re-saving a deleted event's id mints a fresh id instead of racing the tombstone")
    func upsertAfterDeleteMintsNewID() async throws {
        let root = makeTempDir()
        defer { teardown(root) }
        let store = EventStore(storageRoot: root)
        let event = try #require(try await store.upsert(PhotoEvent(name: "Gala")))
        try await store.delete(id: event.id)

        let recreated = try #require(try await store.upsert(event))
        #expect(recreated.id != event.id)
        #expect(recreated.name == "Gala")

        let reloaded = EventStore(storageRoot: root)
        await reloaded.loadIfNeeded()
        #expect(reloaded.events.map(\.id) == [recreated.id])
    }

    @Test("tombstones expire after 30 days; younger ones keep shadowing records")
    func tombstoneRetention() async throws {
        let root = makeTempDir()
        defer { teardown(root) }
        let expired = PhotoEvent(name: "Old")
        let fresh = PhotoEvent(name: "Fresh")
        try FileManager.default.createDirectory(at: recordsDir(root), withIntermediateDirectories: true)
        let now = Date()
        try JSONEncoder().encode(EventTombstone(id: expired.id, deletedAt: now.addingTimeInterval(-31 * 24 * 3600)))
            .write(to: tombstoneURL(root, expired.id))
        try JSONEncoder().encode(EventTombstone(id: fresh.id, deletedAt: now.addingTimeInterval(-24 * 3600)))
            .write(to: tombstoneURL(root, fresh.id))
        try write(fresh, to: root)

        let store = EventStore(persistence: EventLibraryPersistenceService(now: { now }), storageRoot: root)
        await store.loadIfNeeded()

        #expect(store.events.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: tombstoneURL(root, expired.id).path))
        #expect(FileManager.default.fileExists(atPath: tombstoneURL(root, fresh.id).path))
        #expect(!FileManager.default.fileExists(atPath: recordURL(root, fresh.id).path))
    }

    @Test("an unreadable tombstone with a valid id still shadows its record")
    func unreadableTombstoneShadows() async throws {
        let root = makeTempDir()
        defer { teardown(root) }
        let event = PhotoEvent(name: "Shadowed")
        try write(event, to: root)
        try Data("garbage".utf8).write(to: tombstoneURL(root, event.id))

        let store = EventStore(storageRoot: root)
        await store.loadIfNeeded()
        #expect(store.events.isEmpty)
    }

    @Test("refreshFromDisk and remote changes pick up external writes")
    func externalWritesReload() async throws {
        let root = makeTempDir()
        defer { teardown(root) }
        let store = EventStore(storageRoot: root)
        await store.loadIfNeeded()
        let first = PhotoEvent(name: "From another Mac")
        try write(first, to: root)
        await store.refreshFromDisk()
        #expect(store.events.map(\.id) == [first.id])

        let second = PhotoEvent(name: "Synced later")
        try write(second, to: root)
        await store.applyRemoteChanges([(root.appendingPathComponent("teams/\(second.id.uuidString).json"), nil)])
        #expect(store.events.count == 1, "changes outside the events folder are ignored")
        await store.applyRemoteChanges([(recordURL(root, second.id), nil)])
        #expect(Set(store.events.map(\.id)) == [first.id, second.id])
    }

    @Test("iCloud conflicts resolve to the newest modification")
    func conflictResolutionKeepsNewest() async throws {
        let root = makeTempDir()
        defer { teardown(root) }
        var current = PhotoEvent(name: "Gala", revision: 3, modifiedAt: Date(timeIntervalSince1970: 1_000))
        try write(current, to: root)
        var newer = current
        newer.name = "Gala (newer)"
        newer.revision = 2
        newer.modifiedAt = Date(timeIntervalSince1970: 2_000)
        let conflictURL = root.appendingPathComponent("conflict.json")
        try JSONEncoder().encode(newer).write(to: conflictURL)
        let resolved = LockedFlag()
        let recordPath = recordURL(root, current.id).resolvingSymlinksInPath().path
        let conflicts = EventLibraryConflictAccess(
            versions: { url in
                guard url.resolvingSymlinksInPath().path == recordPath, !resolved.value else { return [] }
                return [EventLibraryConflictVersion(url: conflictURL) { resolved.set() }]
            },
            readVersion: { try Data(contentsOf: $0) }
        )

        let store = EventStore(persistence: EventLibraryPersistenceService(conflictAccess: conflicts), storageRoot: root)
        await store.loadIfNeeded()

        current = try readRecord(root, current.id)
        #expect(store.events.first?.name == "Gala (newer)")
        #expect(current.name == "Gala (newer)")
        #expect(current.revision == 4, "the merged record moves past every revision it replaced")
        #expect(resolved.value)
    }
}

nonisolated private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool { lock.withLock { flag } }
    func set() { lock.withLock { flag = true } }
}
