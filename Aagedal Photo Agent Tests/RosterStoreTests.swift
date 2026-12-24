import Foundation
import Observation
import Testing
@testable import Aagedal_Photo_Agent

@Suite("RosterStore", .serialized)
@MainActor
struct RosterStoreTests {
    private func makeTempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("RosterStoreTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func teardown(_ dir: URL) {
        try? FileManager.default.removeItem(at: dir)
    }

    private func makeTeam(name: String = "Test Team") -> Team {
        Team(name: name, primaryColor: TeamKitColor(r: 0.2, g: 0.4, b: 0.6))
    }

    @Test("a blocked old-root mutation retains durability without publishing into the replacement", arguments: [false, true])
    func oldRootMutationCannotPublish(deleting: Bool) async throws {
        let oldRoot = makeTempDir()
        let replacement = makeTempDir()
        defer { teardown(oldRoot); teardown(replacement) }
        let gate = LibraryRootWriteGate()
        defer { gate.release() }
        let access = RosterLibraryFileAccess(
            ensureDirectory: { try FileManager.default.createDirectory(at: $0, withIntermediateDirectories: true) },
            contentsOfDirectory: { try FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil) },
            readData: { try Data(contentsOf: $0) },
            writeData: { data, url in
                gate.block()
                try data.write(to: url, options: .atomic)
            },
            removeItem: { try FileManager.default.removeItem(at: $0) }
        )
        let team = makeTeam(name: "Old root")
        let record = oldRoot.appendingPathComponent("teams/\(team.id.uuidString).json")
        try FileManager.default.createDirectory(at: record.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(team).write(to: record)
        let deletionIO = DurableDeletionIO(
            writeData: { data, url in gate.block(); try data.write(to: url, options: .atomic) },
            readData: { try Data(contentsOf: $0) },
            removeItem: { try FileManager.default.removeItem(at: $0) }
        )
        let store = RosterStore(persistence: RosterLibraryPersistenceService(access: access), storageRoot: oldRoot, deletionIO: deletionIO)
        await store.loadIfNeeded()
        let mutation = Task {
            if deleting { try await store.delete(id: team.id) }
            else { try await store.upsert(team) }
        }
        try await gate.waitUntilBlocked()
        store.invalidateStorageCache(resolvedStorageURL: replacement)
        let publication = LibraryRootPublicationProbe()
        withObservationTracking { _ = store.teams } onChange: { publication.record() }
        gate.release()
        try await mutation.value

        #expect(store.teams.isEmpty)
        #expect(!publication.didPublish)
        let committedURL: URL
        if deleting {
            committedURL = oldRoot.appendingPathComponent("teams/\(team.id.uuidString).deleted")
            #expect(try JSONDecoder().decode(TeamTombstone.self, from: Data(contentsOf: committedURL)).id == team.id)
            #expect(!FileManager.default.fileExists(atPath: record.path))
        } else {
            committedURL = record
            #expect(try JSONDecoder().decode(Team.self, from: Data(contentsOf: record)).id == team.id)
        }
        #expect(store.shouldSkipRemoteReload(path: committedURL.path, contentChangeDate: nil))
        await store.loadIfNeeded()
        #expect(store.teams.isEmpty)
    }

    @Test("events from a previous root do not reload the current Teams library")
    func oldRootRemoteEventsAreIgnored() async throws {
        let oldRoot = makeTempDir()
        let replacement = makeTempDir()
        defer { teardown(oldRoot); teardown(replacement) }
        let store = RosterStore(storageRoot: oldRoot)
        await store.reloadAfterStorageChange(resolvedStorageURL: replacement)
        let team = makeTeam()
        let record = replacement.appendingPathComponent("teams/\(team.id.uuidString).json")
        try JSONEncoder().encode(team).write(to: record)
        await store.applyRemoteChanges([(oldRoot.appendingPathComponent("teams/old.json"), nil)])
        #expect(store.teams.isEmpty)
        await store.applyRemoteChanges([(record, nil)])
        #expect(store.teams.map(\.id) == [team.id])
    }

    @Test("delete installs a decodable marker, removes the record, and prevents resurrection")
    func durableDeletePreventsResurrection() async throws {
        let dir = makeTempDir()
        defer { teardown(dir) }
        let store = RosterStore(storageRoot: dir)
        await store.loadIfNeeded()
        let team = makeTeam()
        try await store.upsert(team)

        try await store.delete(id: team.id)

        let record = dir.appendingPathComponent("teams/\(team.id.uuidString).json")
        let marker = dir.appendingPathComponent("teams/\(team.id.uuidString).deleted")
        #expect(!FileManager.default.fileExists(atPath: record.path))
        let decoded = try JSONDecoder().decode(TeamTombstone.self, from: Data(contentsOf: marker))
        #expect(decoded.id == team.id)

        // Simulate a stale peer returning the old record. Reload must honor the marker.
        try JSONEncoder().encode(team).write(to: record, options: .atomic)
        await store.reloadAfterStorageChange()
        #expect(store.allTeams().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: record.path))
    }

    @Test("TeamLibraryBundle exports multiple teams without personal face links and round-trips with conflict strategies")
    func teamLibraryBundleRoundTripAndStrategies() throws {
        let localFaceID = UUID()
        let sharedTeamID = UUID()
        let existingTeam = Team(
            id: sharedTeamID,
            name: "Landslaget",
            primaryColor: TeamKitColor(r: 0.8, g: 0.1, b: 0.1),
            sport: .football,
            roster: [
                RosterPlayer(number: 9, playerName: "Erling Haaland", knownPersonID: localFaceID),
                RosterPlayer(number: 10, playerName: "Martin Odegaard"),
            ]
        )
        let secondTeam = Team(
            name: "Kolstad",
            primaryColor: TeamKitColor(r: 0.9, g: 0.1, b: 0.1),
            sport: .handball,
            roster: [RosterPlayer(number: 5, playerName: "Sander Sagosen", knownPersonID: UUID())]
        )

        let exportedData = try TeamLibraryBundle.exportData(for: [secondTeam, existingTeam])
        let decoded = try TeamLibraryBundle.decodeTeams(from: exportedData)
        #expect(decoded.map(\.name) == ["Kolstad", "Landslaget"])
        #expect(decoded.allSatisfy { team in team.roster.allSatisfy { $0.knownPersonID == nil } })

        // Single-team raw JSON also decodes cleanly without leaking face links
        let singleRaw = try JSONEncoder().encode(existingTeam)
        let singleDecoded = try TeamLibraryBundle.decodeTeams(from: singleRaw)
        #expect(singleDecoded.count == 1)
        #expect(singleDecoded[0].roster.allSatisfy { $0.knownPersonID == nil })

        // Update strategy preserves local face links (even if spelling changes on the same number)
        var correctedIncoming = decoded.first { $0.id == sharedTeamID }!
        correctedIncoming.roster = [
            RosterPlayer(number: 9, playerName: "Erling Braut Haaland"),
            RosterPlayer(number: 10, playerName: "Martin Ødegaard"),
        ]
        let updatedBatch = TeamLibraryBundle.prepareImport(
            [correctedIncoming, secondTeam],
            existing: [existingTeam],
            strategy: .updateExistingPreservingFaces
        )
        #expect(updatedBatch.count == 2)
        let updatedLandslaget = try #require(updatedBatch.first { $0.id == sharedTeamID })
        #expect(updatedLandslaget.player(forNumber: 9)?.knownPersonID == localFaceID)
        #expect(updatedLandslaget.player(forNumber: 10)?.playerName == "Martin Ødegaard")

        // Skip strategy imports only new teams
        let skippedBatch = TeamLibraryBundle.prepareImport(
            [correctedIncoming, secondTeam],
            existing: [existingTeam],
            strategy: .skipExisting
        )
        #expect(skippedBatch.map(\.name) == ["Kolstad"])

        // Copy strategy mints fresh UUIDs for conflicting teams
        let copiedBatch = TeamLibraryBundle.prepareImport(
            [correctedIncoming],
            existing: [existingTeam],
            strategy: .importAsNewCopies
        )
        #expect(copiedBatch.count == 1)
        #expect(copiedBatch[0].id != sharedTeamID)
    }

    @Test("upsertBatch saves multiple teams in one library update and every TeamSport defines a symbol")
    func upsertBatchAndSportSymbols() async throws {
        for sport in TeamSport.allCases {
            #expect(!sport.symbolName.isEmpty)
        }

        let dir = makeTempDir()
        defer { teardown(dir) }
        let store = RosterStore(storageRoot: dir)
        await store.loadIfNeeded()

        let a = Team(name: "Brann", primaryColor: TeamKitColor(r: 0.8, g: 0.1, b: 0.1), sport: .football)
        let b = Team(name: "Storhamar", primaryColor: TeamKitColor(r: 0.9, g: 0.8, b: 0.1), sport: .iceHockey)
        try await store.upsertBatch([b, a])

        #expect(store.allTeams().map(\.name) == ["Brann", "Storhamar"])
        await store.reloadAfterStorageChange()
        #expect(store.allTeams().map(\.name) == ["Brann", "Storhamar"])
    }

    @Test("failed marker persistence keeps the original team usable")
    func failedMarkerPersistencePreservesTeam() async throws {
        let dir = makeTempDir()
        defer { teardown(dir) }
        let team = makeTeam(name: "Preserved")
        let failingDeletionIO = DurableDeletionIO(
            writeData: { _, _ in throw CocoaError(.fileWriteNoPermission) },
            readData: { try CloudCoordinatedIO.readData(at: $0) },
            removeItem: { try CloudCoordinatedIO.removeItem(at: $0) }
        )
        let store = RosterStore(storageRoot: dir, deletionIO: failingDeletionIO)
        await store.loadIfNeeded()
        try await store.upsert(team)
        let record = dir.appendingPathComponent("teams/\(team.id.uuidString).json")
        let marker = dir.appendingPathComponent("teams/\(team.id.uuidString).deleted")

        do {
            try await store.delete(id: team.id)
            Issue.record("Expected deletion to fail")
        } catch {
            #expect(error is DurableDeletionError)
        }

        #expect(store.team(byID: team.id)?.name == "Preserved")
        #expect(FileManager.default.fileExists(atPath: record.path))
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test("re-importing a previously deleted team survives reload without losing data")
    func reimportingDeletedTeamSurvivesReload() async throws {
        let dir = makeTempDir()
        defer { teardown(dir) }
        let store = RosterStore(storageRoot: dir)
        await store.loadIfNeeded()

        let original = Team(
            name: "Rosenborg",
            primaryColor: TeamKitColor(r: 0.95, g: 0.95, b: 0.95),
            sport: .football,
            roster: [RosterPlayer(number: 9, playerName: "Player Nine")]
        )
        try await store.upsert(original)
        try await store.delete(id: original.id)

        let tombstone = dir.appendingPathComponent("teams/\(original.id.uuidString).deleted")
        #expect(FileManager.default.fileExists(atPath: tombstone.path))
        #expect(store.allTeams().isEmpty)

        // Re-importing the exported team with the same UUID must survive reload.
        let saved = try await store.upsertBatch([original])
        #expect(saved.count == 1)
        #expect(saved[0].id != original.id)
        #expect(saved[0].name == "Rosenborg")
        #expect(store.allTeams().map(\.id) == [saved[0].id])

        await store.reloadAfterStorageChange()
        #expect(store.allTeams().count == 1)
        #expect(store.allTeams().first?.id == saved[0].id)
        #expect(store.allTeams().first?.name == "Rosenborg")
        #expect(store.allTeams().first?.player(forNumber: 9)?.playerName == "Player Nine")
        #expect(FileManager.default.fileExists(atPath: tombstone.path))
    }

    @Test("upsertBatch publishes already-committed teams when a later write fails")
    func upsertBatchPublishesPartialCommitOnError() async throws {
        let dir = makeTempDir()
        defer { teardown(dir) }

        let counter = RosterBatchWriteCounter()
        let access = RosterLibraryFileAccess(
            ensureDirectory: { try FileManager.default.createDirectory(at: $0, withIntermediateDirectories: true) },
            contentsOfDirectory: { try FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil) },
            readData: { try Data(contentsOf: $0) },
            writeData: { data, url in
                if counter.next() == 2 {
                    throw CocoaError(.fileWriteNoPermission)
                }
                try data.write(to: url, options: .atomic)
            },
            removeItem: { try FileManager.default.removeItem(at: $0) }
        )
        let store = RosterStore(persistence: RosterLibraryPersistenceService(access: access), storageRoot: dir)
        await store.loadIfNeeded()

        let first = makeTeam(name: "Alpha")
        let second = makeTeam(name: "Beta")
        do {
            _ = try await store.upsertBatch([first, second])
            Issue.record("Expected second write to fail")
        } catch {
            #expect((error as NSError).code == CocoaError.fileWriteNoPermission.rawValue)
        }

        #expect(store.allTeams().map(\.id) == [first.id])
    }

    @Test("refreshFromDisk picks up external writes without clearing existing teams")
    func refreshFromDiskIsNonDestructive() async throws {
        let dir = makeTempDir()
        defer { teardown(dir) }
        let store = RosterStore(storageRoot: dir)
        await store.loadIfNeeded()

        let alpha = makeTeam(name: "Alpha")
        try await store.upsert(alpha)

        let beta = makeTeam(name: "Beta")
        let betaURL = dir.appendingPathComponent("teams/\(beta.id.uuidString).json")
        try JSONEncoder().encode(beta).write(to: betaURL, options: .atomic)

        let emptyProbe = LibraryRootPublicationProbe()
        withObservationTracking {
            _ = store.teams
        } onChange: {
            Task { @MainActor in
                if store.teams.isEmpty { emptyProbe.record() }
            }
        }
        await store.refreshFromDisk(resolvedStorageURL: dir)
        await Task.yield()
        #expect(!emptyProbe.didPublish)
        #expect(store.allTeams().map(\.name) == ["Alpha", "Beta"])
    }

    @Test("TeamLibraryBundle.prepareImport deduplicates same-target updates and deduplicated keeps newest")
    func teamLibraryBundleDeduplicatesSameTargetUpdates() throws {
        let faceID = UUID()
        let existing = Team(
            name: "Molde",
            primaryColor: TeamKitColor(r: 0.1, g: 0.2, b: 0.8),
            sport: .football,
            roster: [RosterPlayer(number: 9, playerName: "Player Nine", knownPersonID: faceID)]
        )
        let firstIncoming = Team(
            id: UUID(),
            name: "Molde",
            primaryColor: TeamKitColor(r: 0.1, g: 0.2, b: 0.8),
            sport: .football,
            roster: [RosterPlayer(number: 9, playerName: "Intermediate Nine")]
        )
        let secondIncoming = Team(
            id: UUID(),
            name: "molde",
            primaryColor: TeamKitColor(r: 0.1, g: 0.3, b: 0.9),
            sport: .football,
            roster: [
                RosterPlayer(number: 9, playerName: "Final Nine"),
                RosterPlayer(number: 10, playerName: "New Ten"),
            ]
        )

        let prepared = TeamLibraryBundle.prepareImport(
            [firstIncoming, secondIncoming],
            existing: [existing],
            strategy: .updateExistingPreservingFaces
        )
        #expect(prepared.count == 1)
        let updated = try #require(prepared.first)
        #expect(updated.id == existing.id)
        #expect(updated.player(forNumber: 9)?.playerName == "Final Nine")
        #expect(updated.player(forNumber: 9)?.knownPersonID == faceID)
        #expect(updated.player(forNumber: 10)?.playerName == "New Ten")

        let sharedID = UUID()
        let older = Team(
            id: sharedID,
            name: "Older",
            primaryColor: TeamKitColor(r: 0.2, g: 0.2, b: 0.2),
            sport: .football,
            updatedAt: Date(timeIntervalSince1970: 100)
        )
        let newer = Team(
            id: sharedID,
            name: "Newer",
            primaryColor: TeamKitColor(r: 0.2, g: 0.2, b: 0.2),
            sport: .football,
            updatedAt: Date(timeIntervalSince1970: 200)
        )
        let deduped = TeamLibraryBundle.deduplicated([older, newer])
        #expect(deduped.count == 1)
        #expect(deduped.first?.name == "Newer")
    }
}

@Suite("Roster library persistence service")
struct RosterLibraryPersistenceServiceTests {
    private let root = URL(fileURLWithPath: "/tmp/roster-library-service-tests", isDirectory: true)

    @Test("conflict resolution preserves unavailable and mismatched inputs and failed writes",
          arguments: ["success", "unreadable-current", "unreadable-version", "wrong-current", "wrong-version", "write-failure", "resolve-failure", "no-conflict", "ordinary-wrong", "corrupt-current", "corrupt-version", "cancel-read"])
    func conflictResolutionPreservesEvidence(scenario: String) async throws {
        let original = makeTeam(name: "Current")
        var newest = original
        newest.name = "Newer conflict"
        newest.updatedAt = original.updatedAt.addingTimeInterval(100)
        let currentURL = root.appendingPathComponent("teams/\(original.id.uuidString).json")
        let versionURL = root.appendingPathComponent("captured-version")
        let originalData = try JSONEncoder().encode(original)
        let newestData = try JSONEncoder().encode(newest)
        let wrongData = try JSONEncoder().encode(makeTeam(name: "Unrelated"))
        let probe = RosterConflictProbe()
        let access = RosterLibraryFileAccess(
            ensureDirectory: { _ in },
            contentsOfDirectory: { _ in [currentURL] },
            readData: { _ in
                if scenario == "unreadable-current" { throw CocoaError(.fileReadNoPermission) }
                if scenario == "corrupt-current" { return Data("invalid".utf8) }
                return scenario == "wrong-current" || scenario == "ordinary-wrong" ? wrongData : originalData
            },
            writeData: { data, url in
                if scenario == "write-failure" { throw CocoaError(.fileWriteNoPermission) }
                probe.recordWrite(data: data, url: url)
            },
            removeItem: { _ in Issue.record("Must not remove library files") }
        )
        let conflicts = RosterLibraryConflictAccess(
            versions: { _ in
                if scenario == "no-conflict" || scenario == "ordinary-wrong" { return [] }
                return [RosterLibraryConflictVersion(url: versionURL) {
                    probe.recordResolution()
                    if scenario == "resolve-failure" { throw CocoaError(.fileWriteNoPermission) }
                }]
            },
            readVersion: { _ in
                if scenario == "unreadable-version" { throw CocoaError(.fileReadNoPermission) }
                if scenario == "corrupt-version" { return Data("invalid".utf8) }
                if scenario == "cancel-read" { withUnsafeCurrentTask { $0?.cancel() } }
                return scenario == "wrong-version" ? wrongData : newestData
            }
        )
        let service = RosterLibraryPersistenceService(access: access, conflictAccess: conflicts)
        let result = await Task { await service.load(from: root, requestID: UUID()) }.value
        if scenario == "cancel-read" {
            guard case .cancelledAfterPrefix(_, _, let commits) = result else {
                Issue.record("Expected cancellation after conflict read")
                return
            }
            #expect(commits.isEmpty)
            #expect(probe.writes.isEmpty)
            #expect(probe.resolutionCount == 0)
            return
        }
        guard case .loaded(let snapshot) = result else {
            Issue.record("Expected completed load")
            return
        }
        let committed = scenario == "success" || scenario == "resolve-failure"
        #expect(probe.resolutionCount == (committed ? 1 : 0))
        #expect(snapshot.cleanupCommitURLs.contains(currentURL) == committed)
        #expect(probe.writes.contains(where: { $0.1 == currentURL }) == committed)
        if ["wrong-current", "ordinary-wrong", "unreadable-current", "corrupt-current"].contains(scenario) {
            #expect(snapshot.teams.isEmpty)
        } else {
            #expect(snapshot.teams.map(\.name) == [committed ? newest.name : original.name])
        }
        #expect(!probe.ranOnMainThread)
    }

    @Test("pre-cancelled load performs no filesystem access")
    func preCancelledLoadDoesNoWork() async {
        let probe = RosterLibraryFileAccessProbe()
        let service = RosterLibraryPersistenceService(access: probe.fileAccess)
        let requestID = UUID()

        let result = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await service.load(from: root, requestID: requestID)
        }.value

        guard case .cancelledBeforeAccess(let resultID) = result else {
            Issue.record("Expected cancellation before access")
            return
        }
        #expect(resultID == requestID)
        #expect(probe.invocationCount == 0)
    }

    @Test("load returns a sorted snapshot on its Dispatch worker with caller task context")
    @MainActor
    func loadReturnsSortedSnapshot() async throws {
        let alpha = makeTeam(name: "Alpha")
        let zulu = makeTeam(name: "Zulu")
        let queue = DispatchSerialQueue(label: "test.roster.load")
        let probe = RosterLibraryFileAccessProbe(teams: [zulu, alpha], checkContext: contextCheck(queue))
        let service = RosterLibraryPersistenceService(access: probe.fileAccess, filesystemQueue: queue)

        let result = await RosterExecutorContext.$marker.withValue(root) {
            await service.load(from: root, requestID: UUID())
        }

        guard case .loaded(let snapshot) = result else {
            Issue.record("Expected a complete snapshot")
            return
        }
        #expect(snapshot.teams.map(\.name) == ["Alpha", "Zulu"])
        #expect(snapshot.inspectedEntryCount == 2)
        #expect(!probe.ranOnMainThread)
    }

    @Test("cancellation after a record read reports the exact inspected prefix")
    func cancellationReportsPrefix() async {
        let queue = DispatchSerialQueue(label: "test.roster.cancel-read")
        let probe = RosterLibraryFileAccessProbe(
            teams: [makeTeam(name: "One"), makeTeam(name: "Two")],
            cancelDuringFirstRead: true, checkContext: contextCheck(queue)
        )
        let service = RosterLibraryPersistenceService(access: probe.fileAccess, filesystemQueue: queue)
        let requestID = UUID()

        let result = await Task {
            await RosterExecutorContext.$marker.withValue(root) {
                await service.load(from: root, requestID: requestID)
            }
        }.value

        guard case .cancelledAfterPrefix(let resultID, let count, let cleanupURLs) = result else {
            Issue.record("Expected explicit partial-prefix cancellation")
            return
        }
        #expect(resultID == requestID)
        #expect(count == 1)
        #expect(cleanupURLs.isEmpty)
        #expect(probe.readInvocationCount == 1)
    }

    @Test("upsert reports a durable commit when cancellation arrives during write")
    func upsertReportsDurablePostCancellationCommit() async throws {
        let queue = DispatchSerialQueue(label: "test.roster.cancel-write")
        let probe = RosterLibraryFileAccessProbe(cancelDuringWrite: true, checkContext: contextCheck(queue))
        let service = RosterLibraryPersistenceService(access: probe.fileAccess, filesystemQueue: queue)
        let team = makeTeam(name: "Committed")

        let result = try await Task {
            try await RosterExecutorContext.$marker.withValue(root) {
                try await service.upsert(team, in: root, requestID: UUID())
            }
        }.value

        guard case .committed(let commit) = result else {
            Issue.record("Expected durable commit evidence")
            return
        }
        #expect(commit.team.id == team.id)
        #expect(commit.cancellationRequestedAfterCommit)
        #expect(probe.writtenURLs.last?.lastPathComponent == "\(team.id.uuidString).json")
    }

    @Test("deletion keeps verification and record removal on its worker after cancellation")
    @MainActor
    func deleteTransactionPreservesTaskContext() async throws {
        let team = makeTeam(name: "Deleted")
        let queue = DispatchSerialQueue(label: "test.roster.delete")
        let check = contextCheck(queue)
        let probe = RosterLibraryFileAccessProbe(checkContext: check)
        let markerURL = root.appendingPathComponent("teams/\(team.id.uuidString).deleted")
        let recordURL = root.appendingPathComponent("teams/\(team.id.uuidString).json")
        let markerData = try JSONEncoder().encode(TeamTombstone(id: team.id, deletedAt: Date()))
        let io = DurableDeletionIO(
            writeData: { @Sendable data, url in
                check()
                #expect(url == markerURL)
                let decoded = try JSONDecoder().decode(TeamTombstone.self, from: data)
                #expect(decoded.id == team.id)
                withUnsafeCurrentTask { $0?.cancel() }
            },
            readData: { @Sendable url in
                check()
                #expect(url == markerURL)
                #expect(Task.isCancelled)
                return markerData
            },
            removeItem: { @Sendable url in
                check()
                #expect(url == recordURL)
                #expect(Task.isCancelled)
            }
        )
        let service = RosterLibraryPersistenceService(access: probe.fileAccess, deletionIO: io, filesystemQueue: queue)
        let requestID = UUID()
        let result = try await Task {
            try await RosterExecutorContext.$marker.withValue(root) {
                try await service.delete(teamID: team.id, in: root, requestID: requestID)
            }
        }.value
        guard case .committed(let commit) = result else {
            Issue.record("A completed deletion must preserve its durable result")
            return
        }
        #expect(commit.requestID == requestID)
        #expect(commit.teamID == team.id)
        #expect(commit.markerURL == markerURL)
        #expect(commit.cancellationRequestedAfterCommit)
    }

    @Test("store source keeps coordinated file operations inside the serialized service")
    func sourceContract() throws {
        let workspace = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: workspace.appendingPathComponent(
                "Aagedal Photo Agent/Services/RosterStore.swift"
            ),
            encoding: .utf8
        )
        let ownerStart = try #require(source.range(of: "final class RosterStore"))
        let ownerSource = source[ownerStart.lowerBound...]

        #expect(source.contains("actor RosterLibraryPersistenceService"))
        #expect(source.contains("case cancelledAfterPrefix"))
        #expect(source.contains("cancellationRequestedAfterCommit"))
        #expect(ownerSource.contains("await persistence.load("))
        #expect(ownerSource.contains("try await persistence.upsert("))
        #expect(ownerSource.contains("try await persistence.delete("))
        #expect(!ownerSource.contains("CloudCoordinatedIO."))
        #expect(!ownerSource.contains("Data(contentsOf:"))
        #expect(!ownerSource.contains("NSFileVersion."))
    }

    @Test("directory enumeration failure returns .failed instead of caching an empty library")
    func enumerationFailureReturnsFailed() async {
        let access = RosterLibraryFileAccess(
            ensureDirectory: { _ in },
            contentsOfDirectory: { _ in throw CocoaError(.fileReadNoPermission) },
            readData: { _ in throw CocoaError(.fileReadUnknown) },
            writeData: { _, _ in },
            removeItem: { _ in }
        )
        let service = RosterLibraryPersistenceService(access: access)
        let requestID = UUID()
        let result = await service.load(from: root, requestID: requestID)
        guard case .failed(let returnedID) = result else {
            Issue.record("Expected .failed on enumeration error, got \(result)")
            return
        }
        #expect(returnedID == requestID)
    }

    private func contextCheck(_ queue: DispatchSerialQueue) -> @Sendable () -> Void {
        let expectedRoot = root
        return {
            #expect(queue.isIsolatingCurrentContext() == true)
            #expect(!Thread.isMainThread)
            #expect(RosterExecutorContext.marker == expectedRoot)
        }
    }

    private func makeTeam(name: String) -> Team {
        Team(name: name, primaryColor: TeamKitColor(r: 0.2, g: 0.4, b: 0.6))
    }
}

private nonisolated enum RosterExecutorContext {
    @TaskLocal static var marker: URL?
}

private nonisolated final class RosterLibraryFileAccessProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let teamData: [String: Data]
    private let cancelDuringFirstRead: Bool
    private let cancelDuringWrite: Bool
    private let checkContext: @Sendable () -> Void
    private var count = 0
    private var readCount = 0
    private var observedMainThread = false
    private var committedURLs: [URL] = []

    init(
        teams: [Team] = [],
        cancelDuringFirstRead: Bool = false,
        cancelDuringWrite: Bool = false,
        checkContext: @escaping @Sendable () -> Void = {}
    ) {
        teamData = Dictionary(uniqueKeysWithValues: teams.map { team in
            ("\(team.id.uuidString).json", try! JSONEncoder().encode(team))
        })
        self.cancelDuringFirstRead = cancelDuringFirstRead
        self.cancelDuringWrite = cancelDuringWrite
        self.checkContext = checkContext
    }

    var fileAccess: RosterLibraryFileAccess {
        RosterLibraryFileAccess(
            ensureDirectory: { [self] _ in recordInvocation() },
            contentsOfDirectory: { [self] directory in
                recordInvocation()
                return teamData.keys.sorted().map { directory.appendingPathComponent($0) }
            },
            readData: { [self] url in
                recordInvocation()
                let readNumber = lock.withLock { () -> Int in
                    readCount += 1
                    return readCount
                }
                if cancelDuringFirstRead, readNumber == 1 {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                guard let data = teamData[url.lastPathComponent] else {
                    throw CocoaError(.fileReadNoSuchFile)
                }
                return data
            },
            writeData: { [self] _, url in
                recordInvocation()
                lock.withLock { committedURLs.append(url) }
                if cancelDuringWrite {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            },
            removeItem: { [self] _ in recordInvocation() }
        )
    }

    private func recordInvocation() {
        checkContext()
        lock.withLock {
            count += 1
            observedMainThread = observedMainThread || Thread.isMainThread
        }
    }

    var invocationCount: Int { lock.withLock { count } }
    var readInvocationCount: Int { lock.withLock { readCount } }
    var ranOnMainThread: Bool { lock.withLock { observedMainThread } }
    var writtenURLs: [URL] { lock.withLock { committedURLs } }
}

@Suite("Shared cloud download filesystem boundary")
struct CloudDownloadServiceTests {
    @Test("download requests are ordered, deduplicated and run off MainActor despite failures")
    @MainActor
    func orderedDownloadRequests() async {
        let urls = [URL(fileURLWithPath: "/virtual/one.json"), URL(fileURLWithPath: "/virtual/two.json")]
        let probe = CloudDownloadProbe(failedURL: urls[0])
        let service = CloudDownloadService(startDownloading: probe.start)
        let result = await service.requestDownloads(for: [urls[0], urls[0], urls[1]])
        #expect(result.attemptedURLs == urls)
        #expect(result.failedURLs == [urls[0]])
        #expect(!result.wasCancelled)
        #expect(probe.urls == urls)
        #expect(!probe.ranOnMainThread)
    }

    @Test("pre-cancellation touches no cloud files")
    func preCancellation() async {
        let probe = CloudDownloadProbe()
        let service = CloudDownloadService(startDownloading: probe.start)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await service.requestDownloads(for: [URL(fileURLWithPath: "/virtual/one.json")])
        }
        let result = await task.value
        #expect(result.wasCancelled)
        #expect(result.attemptedURLs.isEmpty)
        #expect(probe.urls.isEmpty)
    }

    @Test("cancellation during a non-preemptible request preserves its exact attempted prefix")
    func partialCancellation() async {
        let urls = [URL(fileURLWithPath: "/virtual/one.json"), URL(fileURLWithPath: "/virtual/two.json")]
        let probe = CloudDownloadProbe(cancelAtInvocation: 1)
        let service = CloudDownloadService(startDownloading: probe.start)
        let result = await Task { await service.requestDownloads(for: urls) }.value
        #expect(result.wasCancelled)
        #expect(result.attemptedURLs == [urls[0]])
        #expect(probe.urls == [urls[0]])
    }

    @Test("shared download boundary accepts all library file types without filtering")
    func libraryFileTypes() async {
        let urls = ["people/person.json", "teams/team.deleted", "items/watermark/image.png", "keywords.json"]
            .map { URL(fileURLWithPath: "/virtual/" + $0) }
        let probe = CloudDownloadProbe()
        let service = CloudDownloadService(startDownloading: probe.start)
        let result = await service.requestDownloads(for: urls)
        #expect(result.attemptedURLs == urls)
        #expect(result.failedURLs.isEmpty)
        #expect(probe.urls == urls)
    }

    @Test("cancellation during a failed request preserves both attempt and failure evidence")
    func failedRequestCancellation() async {
        let urls = [URL(fileURLWithPath: "/virtual/one.json"), URL(fileURLWithPath: "/virtual/two.json")]
        let probe = CloudDownloadProbe(failedURL: urls[0], cancelAtInvocation: 1)
        let service = CloudDownloadService(startDownloading: probe.start)
        let result = await Task { await service.requestDownloads(for: urls) }.value
        #expect(result.wasCancelled)
        #expect(result.attemptedURLs == [urls[0]])
        #expect(result.failedURLs == [urls[0]])
        #expect(probe.urls == [urls[0]])
    }

    @Test("overlapping cloud batches never enter filesystem access concurrently")
    func serializedBatches() async {
        let probe = CloudDownloadProbe(delay: 0.01)
        let service = CloudDownloadService(startDownloading: probe.start)
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<8 {
                group.addTask {
                    _ = await service.requestDownloads(for: [URL(fileURLWithPath: "/virtual/\(index).json")])
                }
            }
        }
        #expect(probe.urls.count == 8)
        #expect(probe.maximumConcurrentCalls == 1)
    }

    @Test("cloud coordinators own cancellation and submit immutable URL batches",
          arguments: ["Roster", "KnownPeople", "Watermark", "KeywordLists"])
    func coordinatorSourceContract(library: String) throws {
        let workspace = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: workspace.appendingPathComponent(
            "Aagedal Photo Agent/Services/\(library)CloudCoordinator.swift"
        ), encoding: .utf8)
        let start = try #require(source.range(of: "@MainActor\nfinal class \(library)CloudCoordinator"))
        let coordinator = String(source[start.lowerBound...])
        #expect(!coordinator.contains("FileManager.default.startDownloadingUbiquitousItem"))
        #expect(coordinator.contains("await downloadService.requestDownloads(for: urls)"))
        #expect(coordinator.contains("for task in pendingDownloads.values { task.cancel() }"))
    }
}

/// Every mutable probe field is protected by `lock`; injected work may run on any actor executor.
private nonisolated final class CloudDownloadProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let failedURL: URL?
    private let cancelAtInvocation: Int?
    private let delay: TimeInterval
    private var recordedURLs: [URL] = []
    private var observedMainThread = false
    private var activeCalls = 0
    private var maximumCalls = 0

    init(failedURL: URL? = nil, cancelAtInvocation: Int? = nil, delay: TimeInterval = 0) {
        self.failedURL = failedURL
        self.cancelAtInvocation = cancelAtInvocation
        self.delay = delay
    }

    func start(_ url: URL) throws {
        let shouldCancel = lock.withLock {
            recordedURLs.append(url)
            observedMainThread = observedMainThread || Thread.isMainThread
            activeCalls += 1
            maximumCalls = max(maximumCalls, activeCalls)
            return recordedURLs.count == cancelAtInvocation
        }
        defer { lock.withLock { activeCalls -= 1 } }
        if shouldCancel { withUnsafeCurrentTask { $0?.cancel() } }
        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
        if url == failedURL { throw CocoaError(.fileReadUnknown) }
    }

    var urls: [URL] { lock.withLock { recordedURLs } }
    var ranOnMainThread: Bool { lock.withLock { observedMainThread } }
    var maximumConcurrentCalls: Int { lock.withLock { maximumCalls } }
}

/// Blocks only worker filesystem access; the test awaits a continuation without blocking MainActor.
nonisolated final class LibraryRootWriteGate: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var blocked = false
    private var waiter: CheckedContinuation<Void, Error>?

    func block() {
        let continuation = lock.withLock {
            blocked = true
            let continuation = waiter
            waiter = nil
            return continuation
        }
        continuation?.resume()
        semaphore.waitBounded()
    }

    func waitUntilBlocked() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let alreadyBlocked = lock.withLock {
                if blocked { return true }
                waiter = continuation
                return false
            }
            if alreadyBlocked {
                continuation.resume()
            } else {
                DispatchQueue.global().asyncAfter(deadline: .now() + 5) { [self] in
                    let expired = lock.withLock {
                        let pending = waiter
                        waiter = nil
                        return pending
                    }
                    expired?.resume(throwing: LibraryRootWriteGateTimeout())
                }
            }
        }
    }

    func release() { semaphore.signal() }
}

nonisolated final class LibraryRootPublicationProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var published = false
    func record() { lock.withLock { published = true } }
    var didPublish: Bool { lock.withLock { published } }
}

private nonisolated final class RosterBatchWriteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }
}

private nonisolated struct LibraryRootWriteGateTimeout: Error {}

/// Mutable test evidence is protected by the lock across the persistence actor and test executor.
private nonisolated final class RosterConflictProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedWrites: [(Data, URL)] = []
    private var resolutions = 0
    private var observedMainThread = false
    func recordWrite(data: Data, url: URL) {
        lock.withLock {
            recordedWrites.append((data, url))
            observedMainThread = observedMainThread || Thread.isMainThread
        }
    }
    func recordResolution() {
        lock.withLock {
            // Conflict cleanup is allowed only after the durable replacement.
            #expect(!recordedWrites.isEmpty)
            resolutions += 1
            observedMainThread = observedMainThread || Thread.isMainThread
        }
    }
    var writes: [(Data, URL)] { lock.withLock { recordedWrites } }
    var resolutionCount: Int { lock.withLock { resolutions } }
    var ranOnMainThread: Bool { lock.withLock { observedMainThread } }
}
