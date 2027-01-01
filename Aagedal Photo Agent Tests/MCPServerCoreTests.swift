import Darwin
import CoreFoundation
import Foundation
import Testing
@testable import Aagedal_Photo_Agent

@Suite("Local MCP transport and authorization")
struct MCPServerCoreTests {
    nonisolated final class DataBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Data?

        func read() -> Data? { lock.withLock { value } }
        func write(_ newValue: Data?) { lock.withLock { value = newValue } }
    }

    private func store(box: DataBox = DataBox()) -> MCPAuthorizationStore {
        MCPAuthorizationStore(
            readConfigurationData: { box.read() },
            writeConfigurationData: { box.write($0) }
        )
    }

    private func temporaryFolder(_ suffix: String = UUID().uuidString) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("apa-mcp-tests-\(suffix)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func temporaryTeamFolder() throws -> URL {
        // Foundation's temporaryDirectory can retain /var, a system symlink. Exercise the
        // helper's deliberate no-follow walk using the physical /private/tmp directory.
        let root = URL(fileURLWithPath: "/private/tmp/apa-mcp-teams-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    private func teamArguments(id: UUID = UUID()) -> [String: MCPJSONValue] {
        ["teamID": .string(id.uuidString), "name": .string(" Example FC "), "sport": .string("football"),
         "primaryColor": .object(["r": .integer(1), "g": .integer(0), "b": .number(0.5)]),
         "roster": .array([.object(["number": .integer(10), "playerName": .string("Ada Player")]),
                           .object(["number": .integer(1), "playerName": .string("Sam Keeper")])])]
    }

    private func voiceMemoRecord(photo: URL, memo: URL) throws -> URL {
        let record = photo.deletingLastPathComponent().appendingPathComponent(".\(photo.lastPathComponent).voice-memo.json")
        let bytes = try JSONSerialization.data(withJSONObject: ["schemaVersion": 2,
            "profileIdentifier": "custom-reviewed-profile", "imageFilename": photo.lastPathComponent,
            "memoFilename": memo.lastPathComponent])
        try bytes.write(to: record)
        return record
    }

    @Test("Voice memo admission requires a persisted relationship and returns bounded comparison evidence only")
    func voiceMemoRelationshipAdmission() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = root.appendingPathComponent("frame.jpg")
        let memo = root.appendingPathComponent("different.WAV")
        try Data("source".utf8).write(to: photo)
        try Data("not decoded audio".utf8).write(to: memo)
        let authorization = store()
        try authorization.addRoot(root)
        try authorization.setEnabled(true)
        let facade = MCPAutomationFacade(authorizationStore: authorization)
        let absent = try #require(facade.inspectPhotoVoiceMemo(path: photo.path).objectValue)
        #expect(absent["associationState"] == .string("none"))
        #expect(absent["audioRevision"] == .null)
        let relationship = try voiceMemoRecord(photo: photo, memo: memo)
        let available = try #require(facade.inspectPhotoVoiceMemo(path: photo.path).objectValue)
        #expect(available["associationState"] == .string("available"))
        #expect(available["audioByteCount"] == .integer(17))
        #expect(available["audioContentDecoded"] == .bool(false))
        #expect(available["executionAvailable"] == .bool(false))
        #expect(available["providerReadiness"] == .string("unavailable-in-helper"))
        #expect(available["audioRevision"]?.stringValue?.count == 64)
        #expect(available["relationshipRevision"]?.stringValue?.count == 64)
        let encoded = String(decoding: try JSONEncoder().encode(MCPJSONValue.object(available)), as: UTF8.self)
        #expect(!encoded.contains("not decoded audio"))
        #expect(!encoded.contains("custom-reviewed-profile"))
        #expect(!encoded.contains(relationship.path))
        #expect(available["transcript"] == nil)
        try Data("new bytes".utf8).write(to: memo)
        let changed = try #require(facade.inspectPhotoVoiceMemo(path: photo.path).objectValue)
        #expect(changed["audioRevision"] != available["audioRevision"])
        try FileManager.default.removeItem(at: memo)
        #expect(throws: MCPVoiceMemoAdmissionError.memoUnavailable) { _ = try facade.inspectPhotoVoiceMemo(path: photo.path) }
    }

    @Test("Voice memo relationship parsing refuses malformed, stale and unsafe authority", arguments: [
        #"{"schemaVersion":true,"profileIdentifier":"p","imageFilename":"frame.jpg","memoFilename":"memo.wav"}"#,
        #"{"schemaVersion":3,"profileIdentifier":"p","imageFilename":"frame.jpg","memoFilename":"memo.wav"}"#,
        #"{"schemaVersion":2,"profileIdentifier":" ","imageFilename":"frame.jpg","memoFilename":"memo.wav"}"#,
        #"{"schemaVersion":2,"profileIdentifier":"p","imageFilename":"old.jpg","memoFilename":"memo.wav"}"#,
        #"{"schemaVersion":2,"profileIdentifier":"p","imageFilename":"frame.jpg","memoFilename":"../memo.wav"}"#,
        #"{"schemaVersion":2,"profileIdentifier":"p","imageFilename":"frame.jpg","memoFilename":"memo.mp3"}"#,
        #"{"schemaVersion":2,"profileIdentifier":"p","imageFilename":"frame.jpg","memoFilename":"memo.wav","imageIdentity":{"byteCount":true,"sha256":"bad"}}"#,
        #"{"schemaVersion":2,"profileIdentifier":"p","imageFilename":"frame.jpg","memoFilename":"memo.wav","memoIdentity":{"byteCount":-1,"sha256":"bad"}}"#,
        #"{"schemaVersion":2,"profileIdentifier":"p","imageFilename":"frame.jpg","memoFilename":"memo.wav","memoIdentity":{"byteCount":5,"sha256":42}}"#,
        #"{"schemaVersion":2,"profileIdentifier":"p","imageFilename":"frame.jpg","memoFilename":"memo.wav","provenance":"unexpected"}"#,
        #"{"schemaVersion":2,"profileIdentifier":"p","imageFilename":"frame.jpg","memoFilename":"memo.wav","imageDiscoveryHint":{"canonicalPath":false}}"#,
    ])
    func voiceMemoMalformedAuthority(record: String) throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = root.appendingPathComponent("frame.jpg")
        let memo = root.appendingPathComponent("memo.wav")
        try Data("source".utf8).write(to: photo)
        try Data("audio".utf8).write(to: memo)
        let relationship = try voiceMemoRecord(photo: photo, memo: memo)
        try Data(record.utf8).write(to: relationship)
        let authorization = store()
        try authorization.addRoot(root)
        try authorization.setEnabled(true)
        #expect(throws: MCPVoiceMemoAdmissionError.invalidRelationship) {
            _ = try MCPAutomationFacade(authorizationStore: authorization).inspectPhotoVoiceMemo(path: photo.path)
        }
    }

    @Test("Voice memo admission rejects substituted, special, hardlinked and private WAV targets", arguments: ["symlink", "fifo", "hardlink", "private", "oversized"])
    func voiceMemoUnsafeTargets(kind: String) throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = root.appendingPathComponent("frame.jpg")
        let memo = root.appendingPathComponent(kind == "private" ? ".caption-recovery-memo.wav" : "memo.wav")
        try Data("source".utf8).write(to: photo)
        if kind == "symlink" { try FileManager.default.createSymbolicLink(at: memo, withDestinationURL: photo) }
        else if kind == "fifo" { #expect(Darwin.mkfifo(memo.path, 0o600) == 0) }
        else if kind == "hardlink" {
            let originalAudio = root.appendingPathComponent("original-audio.wav")
            try Data("audio".utf8).write(to: originalAudio)
            try FileManager.default.linkItem(at: originalAudio, to: memo)
        }
        else {
            try Data("audio".utf8).write(to: memo)
            if kind == "oversized" {
                let handle = try FileHandle(forWritingTo: memo)
                try handle.truncate(atOffset: UInt64(MCPVoiceMemoAdmission.maximumAudioBytes + 1))
                try handle.close()
            }
        }
        _ = try voiceMemoRecord(photo: photo, memo: memo)
        let authorization = store()
        try authorization.addRoot(root)
        try authorization.setEnabled(true)
        #expect(throws: (any Error).self) {
            _ = try MCPAutomationFacade(authorizationStore: authorization).inspectPhotoVoiceMemo(path: photo.path)
        }
    }

    @Test("Voice memo admission revalidates relationship, WAV, photo and authority after processing", arguments: ["memo", "relationship", "photo", "authorization", "new-relationship"])
    func voiceMemoPublicationRevalidation(change: String) throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = root.appendingPathComponent("frame.jpg")
        let memo = root.appendingPathComponent("memo.wav")
        try Data("source".utf8).write(to: photo)
        try Data("audio".utf8).write(to: memo)
        let relationship = try voiceMemoRecord(photo: photo, memo: memo)
        if change == "new-relationship" { try FileManager.default.removeItem(at: relationship) }
        let authorization = store()
        try authorization.addRoot(root)
        try authorization.setEnabled(true)
        let facade = MCPAutomationFacade(authorizationStore: authorization, onVoiceMemoCaptureCheckpoint: {
            #expect(throws: (any Error).self) { try MCPProcessReservation.acquirePhoto(photo) }
            switch change {
            case "memo": try? Data("changed".utf8).write(to: memo)
            case "relationship", "new-relationship": try? Data("changed".utf8).write(to: relationship)
            case "photo": try? Data("changed".utf8).write(to: photo)
            default: try? authorization.setEnabled(false)
            }
        })
        #expect(throws: (any Error).self) { _ = try facade.inspectPhotoVoiceMemo(path: photo.path) }
    }

    @Test("Voice memo schema one and historical identity hints preserve current read-only admission", arguments: [1, 2])
    func voiceMemoHistoricalContentEvidence(schema: Int) throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = root.appendingPathComponent("frame.jpg")
        let memo = root.appendingPathComponent("memo.wav")
        let source = Data("source".utf8), audio = Data("audio".utf8)
        try source.write(to: photo)
        try audio.write(to: memo)
        let relationship = try voiceMemoRecord(photo: photo, memo: memo)
        let sourceHash = "41cf6794ba4200b839c53531555f0f3998df4cbb01a4d5cb0b94e3ca5e23947d"
        let audioHash = "6ed8919ce20490a5e3ad8630a4fab69475297abd07db73918dd5f36fcfaeb11b"
        let record: [String: Any] = ["schemaVersion": schema, "profileIdentifier": "custom-reviewed-profile",
            "imageFilename": "frame.jpg", "memoFilename": "memo.wav",
            "imageIdentity": ["byteCount": source.count, "sha256": sourceHash],
            "memoIdentity": ["byteCount": audio.count, "sha256": audioHash],
            "imageDiscoveryHint": ["canonicalPath": "/private/unavailable/old.jpg",
                "fileResourceIdentifier": ["representation": "string", "value": "opaque-old-hint"]]]
        let recordBytes = try JSONSerialization.data(withJSONObject: record)
        try recordBytes.write(to: relationship)
        let authorization = store()
        try authorization.addRoot(root)
        try authorization.setEnabled(true)
        let facade = MCPAutomationFacade(authorizationStore: authorization)
        let first = try #require(facade.inspectPhotoVoiceMemo(path: photo.path).objectValue)
        #expect(first["historicalPhotoContentMatches"] == .bool(true))
        #expect(first["historicalAudioContentMatches"] == .bool(true))
        #expect(try Data(contentsOf: photo) == source)
        #expect(try Data(contentsOf: memo) == audio)
        #expect(try Data(contentsOf: relationship) == recordBytes)
        try Data("edited source".utf8).write(to: photo)
        try Data("replaced audio".utf8).write(to: memo)
        let updated = try #require(facade.inspectPhotoVoiceMemo(path: photo.path).objectValue)
        #expect(updated["associationState"] == .string("available"))
        #expect(updated["historicalPhotoContentMatches"] == .bool(false))
        #expect(updated["historicalAudioContentMatches"] == .bool(false))
    }

    @Test("Voice memo relationship itself must remain a bounded owned regular file", arguments: ["symlink", "fifo", "hardlink", "oversized"])
    func voiceMemoUnsafeRelationships(kind: String) throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = root.appendingPathComponent("frame.jpg")
        let memo = root.appendingPathComponent("memo.wav")
        try Data("source".utf8).write(to: photo)
        try Data("audio".utf8).write(to: memo)
        let relationship = try voiceMemoRecord(photo: photo, memo: memo)
        let original = root.appendingPathComponent("original.json")
        try FileManager.default.moveItem(at: relationship, to: original)
        if kind == "symlink" { try FileManager.default.createSymbolicLink(at: relationship, withDestinationURL: original) }
        else if kind == "fifo" { #expect(Darwin.mkfifo(relationship.path, 0o600) == 0) }
        else if kind == "hardlink" { try FileManager.default.linkItem(at: original, to: relationship) }
        else {
            try Data().write(to: relationship)
            let handle = try FileHandle(forWritingTo: relationship)
            try handle.truncate(atOffset: 1_048_577)
            try handle.close()
        }
        let authorization = store()
        try authorization.addRoot(root)
        try authorization.setEnabled(true)
        #expect(throws: (any Error).self) { _ = try MCPAutomationFacade(authorizationStore: authorization).inspectPhotoVoiceMemo(path: photo.path) }
    }

    @Test("Voice memo admission obeys fresh enablement and photo authorization")
    func voiceMemoAuthorization() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = root.appendingPathComponent("frame.jpg")
        try Data("source".utf8).write(to: photo)
        let authorization = store()
        let facade = MCPAutomationFacade(authorizationStore: authorization)
        #expect(throws: MCPAuthorizationError.disabled) { _ = try facade.inspectPhotoVoiceMemo(path: photo.path) }
        try authorization.setEnabled(true)
        #expect(throws: MCPAuthorizationError.outsideAuthorizedRoots) { _ = try facade.inspectPhotoVoiceMemo(path: photo.path) }
    }

    @Test("Voice memo admission refuses replaced roots and ancestor directories", arguments: [false, true])
    func voiceMemoAncestorRevalidation(replaceRoot: Bool) throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let nested = root.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        let photo = nested.appendingPathComponent("frame.jpg")
        let memo = nested.appendingPathComponent("memo.wav")
        try Data("source".utf8).write(to: photo)
        try Data("audio".utf8).write(to: memo)
        _ = try voiceMemoRecord(photo: photo, memo: memo)
        let authorization = store()
        try authorization.addRoot(root)
        try authorization.setEnabled(true)
        let displaced = replaceRoot ? root.appendingPathExtension("old") : root.appendingPathComponent("old-nested")
        defer { try? FileManager.default.removeItem(at: displaced) }
        let facade = MCPAutomationFacade(authorizationStore: authorization, onVoiceMemoCaptureCheckpoint: {
            let replaced = replaceRoot ? root : nested
            try? FileManager.default.moveItem(at: replaced, to: displaced)
            try? FileManager.default.createDirectory(at: replaced, withIntermediateDirectories: false)
        })
        #expect(throws: (any Error).self) { _ = try facade.inspectPhotoVoiceMemo(path: photo.path) }
    }

    @Test("Voice memo tool accepts only one path and reports no mutation authority")
    func voiceMemoToolContract() throws {
        let authorization = store()
        try authorization.setEnabled(true)
        let tools = MCPFoundationTools(authorizationStore: authorization)
        #expect(tools.supportsTool(named: "get_photo_voice_memo"))
        let capabilities = tools.callTool(name: "get_server_capabilities", arguments: [:]).objectValue?["structuredContent"]?.objectValue
        guard case .array(let implemented) = capabilities?["implementedCapabilities"] else {
            Issue.record("Missing capability array"); return
        }
        #expect(implemented.contains(.string("persisted-voice-memo-inspection")))
        for arguments: [String: MCPJSONValue] in [[:], ["path": .integer(1)], ["path": .string("/private/tmp/photo.jpg"), "execute": .bool(true)]] {
            #expect(tools.callTool(name: "get_photo_voice_memo", arguments: arguments).objectValue?["structuredContent"]?.objectValue?["code"] == .string("invalid_arguments"))
        }
    }

    @Test("Operation discovery is strict, read-only and survives helper reconnect without exposing owners")
    func operationDiscovery() throws {
        let root = URL(fileURLWithPath: "/private/tmp/apa-operation-discovery-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = AutomationOperationRegistry(storageDirectory: root)
        let authorization = store()
        let tools = MCPFoundationTools(authorizationStore: authorization, operationRegistry: registry)
        #expect(tools.callTool(name: "list_operations", arguments: [:]).objectValue?["structuredContent"]?.objectValue?["code"] == .string("disabled"))
        try authorization.setEnabled(true)
        for arguments: [String: MCPJSONValue] in [["operationID": .string(UUID().uuidString)], ["path": .string(root.path)], ["execute": .bool(true)]] {
            #expect(tools.callTool(name: "list_operations", arguments: arguments).objectValue?["structuredContent"]?.objectValue?["code"] == .string("invalid_arguments"))
        }
        #expect(tools.callTool(name: "list_operations", arguments: [:]).objectValue?["structuredContent"]?.objectValue?["operations"] == .array([]))
        let owner = UUID()
        let date = Date(timeIntervalSince1970: 1_000)
        let older = try registry.enqueue(kind: .iptcDraft, ownerID: owner, now: date)
        let firstID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let secondID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let first = try registry.enqueue(kind: .voiceTranscription, ownerID: owner, operationID: firstID, now: date.addingTimeInterval(1))
        _ = try registry.configureBatch(first.id, ownerID: owner, itemCount: 64, now: date.addingTimeInterval(2))
        _ = try registry.enqueue(kind: .faceScan, ownerID: owner, operationID: secondID, now: date.addingTimeInterval(1))
        _ = try registry.requestCancellation(older.id, now: date.addingTimeInterval(3))
        let before = try registry.records()
        let result = tools.callTool(name: "list_operations", arguments: [:])
        let value = try #require(result.objectValue?["structuredContent"]?.objectValue)
        guard case .array(let operations) = value["operations"] else { Issue.record("Missing operation summaries"); return }
        #expect(operations.map { $0.objectValue?["operationID"] } == [.string(firstID.uuidString.lowercased()), .string(secondID.uuidString.lowercased()), .string(older.id.uuidString.lowercased())])
        #expect(value["count"] == .integer(3))
        #expect(value["maximumRecords"] == .integer(256))
        #expect(value["discoveryOnly"] == .bool(true))
        #expect(value["executorLiveness"] == .string("unknown"))
        #expect(operations[0].objectValue?["batchProgress"] == .object(["itemCount": .integer(64), "completedCount": .integer(0)]))
        #expect(operations[2].objectValue?["cancellationRequested"] == .bool(true))
        #expect(try registry.records() == before)
        let encoded = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
        #expect(!encoded.contains(owner.uuidString.lowercased()))
        #expect(!encoded.contains(owner.uuidString))
        #expect(!encoded.contains(root.path))
        #expect(!encoded.contains("receiptSHA256"))
        let restarted = MCPFoundationTools(authorizationStore: authorization,
            operationRegistry: AutomationOperationRegistry(storageDirectory: root))
        #expect(restarted.callTool(name: "list_operations", arguments: [:]) == result)
        let definition = try #require(tools.toolDefinitions(configuration: try authorization.load()).first { $0.objectValue?["name"] == .string("list_operations") }?.objectValue)
        #expect(definition["annotations"]?.objectValue?["readOnlyHint"] == .bool(true))
        #expect(definition["inputSchema"]?.objectValue?["properties"] == .object([:]))
        #expect(definition["inputSchema"]?.objectValue?["additionalProperties"] == .bool(false))
        try authorization.setEnabled(false)
        #expect(restarted.callTool(name: "list_operations", arguments: [:]).objectValue?["structuredContent"]?.objectValue?["code"] == .string("disabled"))
    }

    @Test("Operation discovery fits full retained capacity and refuses corrupt history without leaking bytes")
    func operationDiscoveryCapacityAndCorruption() throws {
        let root = URL(fileURLWithPath: "/private/tmp/apa-operation-list-capacity-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = AutomationOperationRegistry(storageDirectory: root)
        let owner = UUID()
        for _ in 0..<256 { _ = try registry.enqueue(kind: .voiceTranscription, ownerID: owner) }
        let authorization = store()
        try authorization.setEnabled(true)
        let tools = MCPFoundationTools(authorizationStore: authorization, operationRegistry: registry)
        let result = tools.callTool(name: "list_operations", arguments: [:])
        #expect(result.objectValue?["isError"] == .bool(false))
        let value = try #require(result.objectValue?["structuredContent"])
        #expect(value.objectValue?["count"] == .integer(256))
        #expect(try JSONEncoder().encode(value).count <= MCPServerConstants.maximumToolResultBytes)
        try Data("sensitive filename and transcript".utf8).write(to: root.appendingPathComponent("operations.json"))
        let refused = tools.callTool(name: "list_operations", arguments: [:])
        #expect(refused.objectValue?["structuredContent"]?.objectValue?["code"] == .string("operation_storage_invalid"))
        let text = String(decoding: try JSONEncoder().encode(refused), as: UTF8.self)
        #expect(!text.contains("sensitive"))
        #expect(!text.contains(root.path))
    }

    @Test("Operation tools require fresh enablement and exact opaque identifiers")
    func operationAuthorizationAndArguments() throws {
        let root = URL(fileURLWithPath: "/private/tmp/apa-operations-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = AutomationOperationRegistry(storageDirectory: root)
        let record = try registry.enqueue(kind: .faceScan, ownerID: UUID())
        let store = store()
        let tools = MCPFoundationTools(authorizationStore: store, operationRegistry: registry)
        let arguments: [String: MCPJSONValue] = ["operationID": .string(record.id.uuidString)]
        for name in ["get_operation_status", "cancel_operation"] {
            #expect(tools.callTool(name: name, arguments: arguments).objectValue?["structuredContent"]?.objectValue?["code"] == .string("disabled"))
        }
        try store.setEnabled(true)
        for name in ["get_operation_status", "cancel_operation"] {
            let invalidArguments: [[String: MCPJSONValue]] = [[:], ["operationID": .integer(1)], ["operationID": .null],
                ["operationID": .string(" /private/photo.jpg ")],
                ["operationID": .string(record.id.uuidString), "ownerID": .string(UUID().uuidString)]]
            for invalid in invalidArguments {
                #expect(tools.callTool(name: name, arguments: invalid).objectValue?["structuredContent"]?.objectValue?["code"] == .string("invalid_arguments"))
            }
            #expect(tools.callTool(name: name, arguments: ["operationID": .string(UUID().uuidString)]).objectValue?["structuredContent"]?.objectValue?["code"] == .string("unknown_operation"))
        }
        #expect(try registry.inspect(record.id) == record)
        try store.setEnabled(false)
        #expect(tools.callTool(name: "cancel_operation", arguments: arguments).objectValue?["isError"] == .bool(true))
        #expect(try registry.inspect(record.id) == record)
    }

    @Test("Operation cancellation persists only a request and status omits owner identity")
    func operationCancellationAndPrivacy() throws {
        let root = URL(fileURLWithPath: "/private/tmp/apa-operations-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = AutomationOperationRegistry(storageDirectory: root)
        let owner = UUID()
        let record = try registry.enqueue(kind: .voiceTranscription, ownerID: owner)
        _ = try registry.start(record.id, ownerID: owner)
        let store = store()
        try store.setEnabled(true)
        let tools = MCPFoundationTools(authorizationStore: store, operationRegistry: registry)
        let arguments: [String: MCPJSONValue] = ["operationID": .string(record.id.uuidString)]
        let result = tools.callTool(name: "cancel_operation", arguments: arguments)
        let value = try #require(result.objectValue?["structuredContent"]?.objectValue)
        #expect(value["state"] == .string("running"))
        #expect(value["terminal"] == .bool(false))
        #expect(value["cancellationRequested"] == .bool(true))
        #expect(value["outcome"] == .null)
        #expect(value["executorLiveness"] == .string("unknown"))
        #expect(value["recoveryResolution"] == .null)
        #expect(value["batchProgress"] == .null)
        #expect(Set(value.keys) == ["operationID", "kind", "state", "terminal", "outcome", "cancellationRequested", "createdAt", "updatedAt", "scope", "executorLiveness", "cancellationRequestedAt", "recoveryResolution", "batchProgress"])
        let restarted = MCPFoundationTools(authorizationStore: store,
            operationRegistry: AutomationOperationRegistry(storageDirectory: root))
        #expect(restarted.callTool(name: "get_operation_status", arguments: arguments) == result)
        #expect(restarted.callTool(name: "cancel_operation", arguments: arguments) == result)
        _ = try registry.acknowledgeCancellation(record.id, ownerID: owner, outcome: .partialUncertain)
        let terminal = restarted.callTool(name: "get_operation_status", arguments: arguments)
        #expect(terminal.objectValue?["structuredContent"]?.objectValue?["state"] == .string("cancelled"))
        #expect(terminal.objectValue?["structuredContent"]?.objectValue?["outcome"] == .string("partialUncertain"))
        #expect(restarted.callTool(name: "cancel_operation", arguments: arguments) == terminal)
    }

    @Test("Batch operation status exposes only ordered counts and closed item outcomes")
    func batchOperationProgressProjection() throws {
        let root = URL(fileURLWithPath: "/private/tmp/apa-batch-status-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = AutomationOperationRegistry(storageDirectory: root)
        let owner = UUID()
        let record = try registry.enqueue(kind: .voiceTranscription, ownerID: owner)
        _ = try registry.configureBatch(record.id, ownerID: owner, itemCount: 3)
        _ = try registry.start(record.id, ownerID: owner)
        _ = try registry.startBatchItem(record.id, ownerID: owner, index: 0)
        _ = try registry.finishBatchItem(record.id, ownerID: owner, index: 0, outcome: .draftSaved)
        _ = try registry.startBatchItem(record.id, ownerID: owner, index: 1)
        let authorization = store()
        try authorization.setEnabled(true)
        let tools = MCPFoundationTools(authorizationStore: authorization, operationRegistry: registry)
        let arguments: [String: MCPJSONValue] = ["operationID": .string(record.id.uuidString)]
        let result = tools.callTool(name: "get_operation_status", arguments: arguments)
        let progress = try #require(result.objectValue?["structuredContent"]?.objectValue?["batchProgress"]?.objectValue)
        #expect(Set(progress.keys) == ["itemCount", "completedCount", "items"])
        #expect(progress["itemCount"] == .integer(3))
        #expect(progress["completedCount"] == .integer(1))
        #expect(progress["items"] == .array([
            .object(["index": .integer(0), "state": .string("completed"), "outcome": .string("draftSaved")]),
            .object(["index": .integer(1), "state": .string("running"), "outcome": .null]),
            .object(["index": .integer(2), "state": .string("queued"), "outcome": .null]),
        ]))
        let restarted = MCPFoundationTools(authorizationStore: authorization,
            operationRegistry: AutomationOperationRegistry(storageDirectory: root))
        #expect(restarted.callTool(name: "get_operation_status", arguments: arguments) == result)
        let encoded = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
        #expect(!encoded.contains(root.path))
        #expect(!encoded.contains(owner.uuidString))
        _ = try registry.finishBatchItem(record.id, ownerID: owner, index: 1, outcome: .failed)
        _ = try registry.finish(record.id, ownerID: owner, outcome: .failed)
        let failed = tools.callTool(name: "get_operation_status", arguments: arguments)
        #expect(failed.objectValue?["structuredContent"]?.objectValue?["outcome"] == .string("failed"))
        #expect(failed.objectValue?["structuredContent"]?.objectValue?["batchProgress"]?.objectValue?["completedCount"] == .integer(2))
        guard let itemValue = failed.objectValue?["structuredContent"]?.objectValue?["batchProgress"]?.objectValue?["items"],
              case .array(let items) = itemValue else {
            Issue.record("Missing retained batch items")
            return
        }
        #expect(items.first?.objectValue?["outcome"] == .string("draftSaved"))
    }

    @Test("Operation discovery distinguishes coordination from execution and storage errors are private")
    func operationDiscoveryAndStorageFailure() throws {
        let root = URL(fileURLWithPath: "/private/tmp/apa-operations-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = AutomationOperationRegistry(storageDirectory: root)
        let record = try registry.enqueue(kind: .iptcPatch, ownerID: UUID())
        let store = store()
        try store.setEnabled(true)
        let tools = MCPFoundationTools(authorizationStore: store, operationRegistry: registry)
        let definitions = tools.toolDefinitions(configuration: try store.load())
        let status = try #require(definitions.first { $0.objectValue?["name"] == .string("get_operation_status") }?.objectValue)
        let cancel = try #require(definitions.first { $0.objectValue?["name"] == .string("cancel_operation") }?.objectValue)
        #expect(status["annotations"]?.objectValue?["readOnlyHint"] == .bool(true))
        #expect(cancel["annotations"]?.objectValue?["readOnlyHint"] == .bool(false))
        #expect(cancel["annotations"]?.objectValue?["idempotentHint"] == .bool(true))
        #expect(cancel["inputSchema"]?.objectValue?["additionalProperties"] == .bool(false))
        #expect(tools.callTool(name: "get_server_capabilities", arguments: [:]).objectValue?["structuredContent"]?.objectValue?["operationExecutorsConnected"] == .bool(false))
        try Data("sensitive filename and transcript".utf8).write(to: root.appendingPathComponent("operations.json"))
        for name in ["get_operation_status", "cancel_operation"] {
            let result = tools.callTool(name: name, arguments: ["operationID": .string(record.id.uuidString)])
            #expect(result.objectValue?["structuredContent"]?.objectValue?["code"] == .string("operation_storage_invalid"))
            let text = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
            #expect(!text.contains("sensitive"))
            #expect(!text.contains(root.path))
            #expect(!text.contains(record.ownerID.uuidString))
        }
    }

    @Test("Team creation persists a compatible complete roster and retries without duplicating")
    func createsTeamAndRetries() throws {
        let root = try temporaryTeamFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = store()
        var configuration = MCPAuthorizationConfiguration()
        configuration.isEnabled = true
        configuration.allowsTeamCreation = true
        try store.save(configuration)
        let library = MCPTeamLibrary(authorizationStore: store, resolveDirectory: { root })
        let tools = MCPFoundationTools(authorizationStore: store, teamLibrary: library)
        let arguments = teamArguments()
        let result = tools.callTool(name: "create_team", arguments: arguments)
        #expect(result.objectValue?["isError"] == .bool(false))
        #expect(result.objectValue?["structuredContent"]?.objectValue?["created"] == .bool(true))
        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        #expect(files.count == 1)
        let bytes = try Data(contentsOf: #require(files.first))
        let saved = try JSONDecoder().decode(Team.self, from: bytes)
        #expect(saved.name == "Example FC")
        #expect(saved.roster.map(\.number) == [1, 10])
        #expect(saved.roster.allSatisfy { $0.knownPersonID == nil })
        #expect(try library.create(arguments: arguments)["created"] == .bool(false))
        #expect(try Data(contentsOf: files[0]) == bytes)
        var changed = arguments
        changed["name"] = .string("Different FC")
        #expect(throws: MCPTeamLibrary.Failure.teamAlreadyExists) { try library.create(arguments: changed) }
        #expect(try Data(contentsOf: files[0]) == bytes)
    }

    @Test("Team writes require a separate grant, reject bad rosters, and never follow links")
    func validatesTeamCreation() throws {
        let root = try temporaryTeamFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = store()
        let library = MCPTeamLibrary(authorizationStore: store, resolveDirectory: { root })
        #expect(throws: MCPTeamLibrary.Failure.teamCreationDisabled) { try library.create(arguments: teamArguments()) }
        try store.setEnabled(true)
        #expect(throws: MCPTeamLibrary.Failure.teamCreationDisabled) { try library.create(arguments: teamArguments()) }
        var config = try store.load()
        config.allowsTeamCreation = true
        try store.save(config)
        var invalid = teamArguments()
        invalid["roster"] = .array([.object(["number": .integer(1), "playerName": .string("One")]),
                                    .object(["number": .integer(1), "playerName": .string("Two")])])
        #expect(throws: MCPTeamLibrary.Failure.invalidArguments) { try library.create(arguments: invalid) }
        for (key, value) in [("name", MCPJSONValue.string("  ")), ("sport", .string("invalid")),
                             ("primaryColor", .object(["r": .integer(2), "g": .integer(0), "b": .integer(0)])),
                             ("roster", .array([.object(["number": .integer(-1), "playerName": .string("No")])]))] {
            var args = teamArguments(); args[key] = value
            #expect(throws: MCPTeamLibrary.Failure.invalidArguments) { try library.create(arguments: args) }
        }
        let id = UUID()
        try Data().write(to: root.appendingPathComponent(id.uuidString + ".deleted"))
        #expect(throws: MCPTeamLibrary.Failure.teamAlreadyExists) { try library.create(arguments: teamArguments(id: id)) }
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
        let linked = MCPTeamLibrary(authorizationStore: store, resolveDirectory: { link })
        #expect(throws: MCPTeamLibrary.Failure.storageUnavailable) { try linked.create(arguments: teamArguments()) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).count == 2)
    }

    @Test("Team creation queues cloud imports and honors revocation before publication")
    func teamCreationRoutingAndRevocation() throws {
        let root = try temporaryTeamFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = store()
        var config = MCPAuthorizationConfiguration()
        config.isEnabled = true
        config.allowsTeamCreation = true
        try store.save(config)
        let reviewRoot = root.appendingPathComponent("reviews", isDirectory: true)
        let cloud = MCPTeamLibrary(authorizationStore: store, resolveDirectory: {
            throw MCPTeamLibrary.Failure.cloudLibraryUnavailable
        }, resolveReviewDirectory: { reviewRoot })
        let arguments = teamArguments()
        #expect(try cloud.create(arguments: arguments)["status"] == .string("awaiting_confirmation"))
        #expect(try cloud.create(arguments: arguments)["created"] == .bool(false))
        let queue = MCPTeamReviewQueue(directory: reviewRoot)
        let pending = try queue.pending()
        #expect(pending.count == 1)
        try queue.finish(#require(pending.first), accepted: false)
        #expect(try cloud.create(arguments: arguments)["status"] == .string("rejected"))
        #expect(try queue.pending().isEmpty)
        let switchedToLocal = MCPTeamLibrary(authorizationStore: store, resolveDirectory: { root },
                                            resolveReviewDirectory: { reviewRoot })
        #expect(try switchedToLocal.create(arguments: arguments)["status"] == .string("rejected"))
        let revoked = MCPTeamLibrary(authorizationStore: store, resolveDirectory: {
            try store.setEnabled(false)
            return root
        })
        #expect(throws: MCPTeamLibrary.Failure.teamCreationDisabled) { try revoked.create(arguments: teamArguments()) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["reviews"])
    }

    @Test("MCP-created teams load through the app's Teams library")
    @MainActor
    func createdTeamLoadsInApp() async throws {
        let root = try temporaryTeamFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let authorization = store()
        var config = MCPAuthorizationConfiguration()
        config.isEnabled = true
        config.allowsTeamCreation = true
        try authorization.save(config)
        let library = MCPTeamLibrary(authorizationStore: authorization, resolveDirectory: {
            root.appendingPathComponent("teams", isDirectory: true)
        })
        let args = teamArguments()
        _ = try library.create(arguments: args)
        let rosterStore = RosterStore(storageRoot: root)
        await rosterStore.loadIfNeeded()
        let team = try #require(rosterStore.allTeams().first)
        #expect(team.id.uuidString == args["teamID"]?.stringValue)
        #expect(team.roster.map(\.playerName) == ["Sam Keeper", "Ada Player"])
    }

    @Test("Reviewed imports use the app store, preserve existing teams and retain durable decisions")
    @MainActor
    func reviewedTeamImport() async throws {
        let root = try temporaryTeamFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let authorization = store()
        var config = MCPAuthorizationConfiguration()
        config.isEnabled = true
        config.allowsTeamCreation = true
        try authorization.save(config)
        let queue = MCPTeamReviewQueue(directory: root.appendingPathComponent("requests"))
        let args = teamArguments()
        _ = try queue.submit(arguments: args, authorizationStore: authorization)
        let team = try #require(queue.pending().first)
        let destination = root.appendingPathComponent("cloud-test-library")
        let appStore = RosterStore(storageRoot: destination)
        let coordinator = TeamImportReviewCoordinator()
        try await coordinator.decide(team, accepted: true, destination: destination, cloudEnabled: true,
                                     queue: queue, store: appStore, authorizationStore: authorization)
        #expect(appStore.team(byID: team.id)?.roster == team.roster)
        #expect(try queue.submit(arguments: args, authorizationStore: authorization)["status"] == .string("accepted"))
        #expect(try queue.pending().isEmpty)
        // A stale second window cannot change the completed decision.
        await #expect(throws: MCPTeamLibrary.Failure.teamAlreadyExists) {
            try await coordinator.decide(team, accepted: false, destination: destination, cloudEnabled: true,
                                         queue: queue, store: appStore, authorizationStore: authorization)
        }
        var changed = team
        changed.name = "Should not replace"
        await #expect(throws: MCPTeamLibrary.Failure.teamAlreadyExists) {
            try await appStore.importReviewedTeam(changed, destination: destination, cloudEnabled: true,
                                                  authorizationStore: authorization)
        }
        #expect(appStore.team(byID: team.id)?.name == team.name)
    }

    @Test("Reviewed creation rechecks authority inside the coordinated write")
    func reviewedCreationCommitGate() async throws {
        let root = try temporaryTeamFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let team = try MCPTeamLibrary.parse(teamArguments())
        let persistence = RosterLibraryPersistenceService()
        await #expect(throws: MCPTeamLibrary.Failure.teamCreationDisabled) {
            try await persistence.createReviewedTeam(team, in: root, requestID: UUID()) {
                throw MCPTeamLibrary.Failure.teamCreationDisabled
            }
        }
        let record = root.appendingPathComponent("teams/\(team.id.uuidString).json")
        #expect(!FileManager.default.fileExists(atPath: record.path))
        let placeholder = record.deletingLastPathComponent().appendingPathComponent(".\(record.lastPathComponent).icloud")
        try Data("undownloaded".utf8).write(to: placeholder)
        do {
            _ = try await persistence.createReviewedTeam(team, in: root, requestID: UUID(), validate: {})
            Issue.record("An undownloaded team must not be replaced")
        } catch {
            #expect(!FileManager.default.fileExists(atPath: record.path))
            #expect(try String(contentsOf: placeholder, encoding: .utf8) == "undownloaded")
        }
    }

    @Test("MCP list_teams, get_team, and update_team inspect and correct teams while preserving face links")
    func inspectsAndUpdatesExistingTeams() throws {
        let root = try temporaryTeamFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = store()
        var config = MCPAuthorizationConfiguration()
        config.isEnabled = true
        config.allowsTeamCreation = true
        try store.save(config)

        let linkedPersonID = UUID()
        let secondLinkedID = UUID()
        let teamID = UUID()
        let seeded = Team(
            id: teamID,
            name: "Marokko",
            primaryColor: TeamKitColor(r: 0.75, g: 0.1, b: 0.1),
            secondaryColor: TeamKitColor(r: 1, g: 1, b: 1),
            goalkeeperColor: TeamKitColor(r: 0.1, g: 0.6, b: 0.3),
            sport: .other,
            roster: [
                RosterPlayer(number: 1, playerName: "Yassine Bounou", knownPersonID: linkedPersonID),
                RosterPlayer(number: 2, playerName: "Achraf Hakmi", knownPersonID: secondLinkedID),
                RosterPlayer(number: 9, playerName: "Old Player"),
            ]
        )
        try JSONEncoder().encode(seeded).write(to: root.appendingPathComponent("\(teamID.uuidString).json"))

        let library = MCPTeamLibrary(authorizationStore: store, resolveDirectory: { root })
        let tools = MCPFoundationTools(authorizationStore: store, teamLibrary: library)

        // list_teams returns summary without requiring mutation flag
        let listed = tools.callTool(name: "list_teams", arguments: ["query": .string("maro")])
        #expect(listed.objectValue?["isError"] == .bool(false))
        let listedTeams = try #require(listed.objectValue?["structuredContent"]?.objectValue?["teams"]?.arrayValue)
        #expect(listedTeams.count == 1)
        let revision = try #require(listedTeams.first?.objectValue?["revision"]?.stringValue)

        // get_team exposes hasLinkedFace without leaking knownPersonID UUIDs
        let fetched = tools.callTool(name: "get_team", arguments: ["teamID": .string(teamID.uuidString)])
        #expect(fetched.objectValue?["isError"] == .bool(false))
        let fetchedRoster = try #require(fetched.objectValue?["structuredContent"]?.objectValue?["roster"]?.arrayValue)
        #expect(fetchedRoster.count == 3)
        #expect(fetchedRoster[0].objectValue?["hasLinkedFace"] == .bool(true))
        #expect(fetchedRoster[0].objectValue?["knownPersonID"] == nil)

        // Stale expectedRevision is refused
        #expect(throws: MCPTeamLibrary.Failure.staleRevision) {
            try library.update(arguments: [
                "teamID": .string(teamID.uuidString),
                "expectedRevision": .string("sha256:stale"),
                "sport": .string("football"),
            ])
        }

        // Incremental update: change sport, clear away kit, fix #2 spelling, add #10, remove #9, hex colour
        let updateResult = tools.callTool(name: "update_team", arguments: [
            "teamID": .string(teamID.uuidString),
            "expectedRevision": .string(revision),
            "sport": .string("football"),
            "primaryColor": .string("#C8102E"),
            "secondaryColor": .null,
            "upsertPlayers": .array([
                .object(["number": .integer(2), "playerName": .string("Achraf Hakimi")]),
                .object(["number": .integer(10), "playerName": .string("Brahim Diaz")]),
            ]),
            "removeNumbers": .array([.integer(9)]),
        ])
        #expect(updateResult.objectValue?["isError"] == .bool(false))
        let saved = try JSONDecoder().decode(Team.self, from: Data(contentsOf: root.appendingPathComponent("\(teamID.uuidString).json")))
        #expect(saved.effectiveSport == .football)
        #expect(saved.secondaryColor == nil)
        #expect(saved.goalkeeperColor != nil)
        #expect(saved.roster.map(\.number) == [1, 2, 10])
        #expect(saved.player(forNumber: 1)?.knownPersonID == linkedPersonID)
        #expect(saved.player(forNumber: 2)?.playerName == "Achraf Hakimi")
        #expect(saved.player(forNumber: 2)?.knownPersonID == secondLinkedID)
        #expect(saved.player(forNumber: 10)?.knownPersonID == nil)

        // Full roster replacement preserves face links even across a jersey number change
        let replaceResult = tools.callTool(name: "update_team", arguments: [
            "teamID": .string(teamID.uuidString),
            "roster": .array([
                .object(["number": .integer(12), "playerName": .string("Yassine Bounou")]),
                .object(["number": .integer(2), "playerName": .string("Achraf Hakimi")]),
            ]),
        ])
        #expect(replaceResult.objectValue?["isError"] == .bool(false))
        let replaced = try JSONDecoder().decode(Team.self, from: Data(contentsOf: root.appendingPathComponent("\(teamID.uuidString).json")))
        #expect(replaced.player(forNumber: 12)?.knownPersonID == linkedPersonID)
        #expect(replaced.player(forNumber: 2)?.knownPersonID == secondLinkedID)
    }

    @Test("MCP team tools create, read, update, keep and clear the team category, and reject unknown values")
    func teamCategoryRoundTrip() throws {
        let root = try temporaryTeamFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = store()
        var config = MCPAuthorizationConfiguration()
        config.isEnabled = true
        config.allowsTeamCreation = true
        try store.save(config)
        let library = MCPTeamLibrary(authorizationStore: store, resolveDirectory: { root })
        let tools = MCPFoundationTools(authorizationStore: store, teamLibrary: library)
        let teamID = UUID()
        let file = root.appendingPathComponent("\(teamID.uuidString).json")
        func saved() throws -> Team { try JSONDecoder().decode(Team.self, from: Data(contentsOf: file)) }

        // The schemas offer the category on both write tools.
        #expect(MCPTeamLibrary.properties["category"] != nil)
        #expect(MCPTeamLibrary.updateProperties["category"] != nil)

        // Create with a category.
        var arguments = teamArguments(id: teamID)
        arguments["category"] = .string("women")
        let created = tools.callTool(name: "create_team", arguments: arguments)
        #expect(created.objectValue?["isError"] == .bool(false))
        #expect(created.objectValue?["structuredContent"]?.objectValue?["category"] == .string("women"))
        #expect(try saved().category == .women)
        // A retry with the same content is idempotent; a different category is a different team.
        #expect(try library.create(arguments: arguments)["created"] == .bool(false))
        var otherCategory = arguments
        otherCategory["category"] = .string("men")
        #expect(throws: MCPTeamLibrary.Failure.teamAlreadyExists) { try library.create(arguments: otherCategory) }

        // Read tools return it.
        let listed = tools.callTool(name: "list_teams", arguments: [:])
        let listedTeam = try #require(listed.objectValue?["structuredContent"]?.objectValue?["teams"]?.arrayValue?.first)
        #expect(listedTeam.objectValue?["category"] == .string("women"))
        let fetched = tools.callTool(name: "get_team", arguments: ["teamID": .string(teamID.uuidString)])
        #expect(fetched.objectValue?["structuredContent"]?.objectValue?["category"] == .string("women"))

        // Updating something else leaves the category alone.
        _ = try library.update(arguments: ["teamID": .string(teamID.uuidString), "name": .string("Norway")])
        #expect(try saved().name == "Norway")
        #expect(try saved().category == .women)

        // Update the category.
        let updated = tools.callTool(name: "update_team", arguments: [
            "teamID": .string(teamID.uuidString), "category": .string("mixed"),
        ])
        #expect(updated.objectValue?["isError"] == .bool(false))
        #expect(updated.objectValue?["structuredContent"]?.objectValue?["category"] == .string("mixed"))
        #expect(try saved().category == .mixed)

        // Clear it, with "unspecified" and with null.
        _ = try library.update(arguments: ["teamID": .string(teamID.uuidString), "category": .string("unspecified")])
        #expect(try saved().category == nil)
        let readBack = tools.callTool(name: "get_team", arguments: ["teamID": .string(teamID.uuidString)])
        #expect(readBack.objectValue?["structuredContent"]?.objectValue?["category"] == .string("unspecified"))
        _ = try library.update(arguments: ["teamID": .string(teamID.uuidString), "category": .string("men")])
        #expect(try saved().category == .men)
        _ = try library.update(arguments: ["teamID": .string(teamID.uuidString), "category": .null])
        #expect(try saved().category == nil)

        // Unknown values are rejected on both tools, and nothing changes.
        let before = try Data(contentsOf: file)
        #expect(throws: MCPTeamLibrary.Failure.invalidArguments) {
            try library.update(arguments: ["teamID": .string(teamID.uuidString), "category": .string("Kvinner")])
        }
        #expect(throws: MCPTeamLibrary.Failure.invalidArguments) {
            try library.update(arguments: ["teamID": .string(teamID.uuidString), "category": .integer(1)])
        }
        var invalidCreate = teamArguments()
        invalidCreate["category"] = .string("ladies")
        #expect(throws: MCPTeamLibrary.Failure.invalidArguments) { try library.create(arguments: invalidCreate) }
        invalidCreate["category"] = .null
        #expect(throws: MCPTeamLibrary.Failure.invalidArguments) { try library.create(arguments: invalidCreate) }
        #expect(try Data(contentsOf: file) == before)
    }

    @Test("MCP update_team queues iCloud updates for in-app review and preserves linked faces on approval")
    @MainActor
    func cloudTeamUpdateReviewFlow() async throws {
        let root = try temporaryTeamFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let authorization = store()
        var config = MCPAuthorizationConfiguration()
        config.isEnabled = true
        config.allowsTeamCreation = true
        try authorization.save(config)

        let destination = root.appendingPathComponent("cloud-library", isDirectory: true)
        let teamsDir = destination.appendingPathComponent("teams", isDirectory: true)
        try FileManager.default.createDirectory(at: teamsDir, withIntermediateDirectories: true)

        let linkedPersonID = UUID()
        let teamID = UUID()
        let original = Team(
            id: teamID,
            name: "Vålerenga",
            primaryColor: TeamKitColor(r: 0.1, g: 0.3, b: 0.8),
            sport: .other,
            roster: [RosterPlayer(number: 7, playerName: "Player Seven", knownPersonID: linkedPersonID)]
        )
        try JSONEncoder().encode(original).write(to: teamsDir.appendingPathComponent("\(teamID.uuidString).json"))

        let reviewRoot = root.appendingPathComponent("reviews", isDirectory: true)
        let library = MCPTeamLibrary(
            authorizationStore: authorization,
            resolveDirectory: { throw MCPTeamLibrary.Failure.cloudLibraryUnavailable },
            resolveReadDirectory: { (teamsDir, "icloud") },
            resolveReviewDirectory: { reviewRoot }
        )

        let updateArgs: [String: MCPJSONValue] = [
            "teamID": .string(teamID.uuidString),
            "sport": .string("football"),
            "upsertPlayers": .array([
                .object(["number": .integer(7), "playerName": .string("Player Seven Corrected")]),
                .object(["number": .integer(11), "playerName": .string("New Striker")]),
            ]),
        ]
        let queued = try library.update(arguments: updateArgs)
        #expect(queued["status"] == .string("awaiting_confirmation"))
        #expect(queued["updated"] == .bool(false))

        let queue = MCPTeamReviewQueue(directory: reviewRoot)
        let proposals = try queue.pendingProposals()
        #expect(proposals.count == 1)
        let proposal = try #require(proposals.first)
        #expect(proposal.kind == .update)

        let appStore = RosterStore(storageRoot: destination)
        let coordinator = TeamImportReviewCoordinator()
        try await coordinator.decide(
            proposal,
            accepted: true,
            destination: destination,
            cloudEnabled: true,
            queue: queue,
            store: appStore,
            authorizationStore: authorization
        )

        let updatedTeam = try #require(appStore.team(byID: teamID))
        #expect(updatedTeam.effectiveSport == .football)
        #expect(updatedTeam.player(forNumber: 7)?.playerName == "Player Seven Corrected")
        #expect(updatedTeam.player(forNumber: 7)?.knownPersonID == linkedPersonID)
        #expect(updatedTeam.player(forNumber: 11)?.playerName == "New Striker")
        #expect(try queue.pendingProposals().isEmpty)
        #expect(try library.update(arguments: updateArgs)["status"] == .string("accepted"))
    }

    @Test("MCP update_team iCloud retry after approval with expectedRevision returns accepted and still rejects stale changes")
    @MainActor
    func cloudTeamUpdateRetryWithExpectedRevision() async throws {
        let root = try temporaryTeamFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let authorization = store()
        var config = MCPAuthorizationConfiguration()
        config.isEnabled = true
        config.allowsTeamCreation = true
        try authorization.save(config)

        let destination = root.appendingPathComponent("cloud-library", isDirectory: true)
        let teamsDir = destination.appendingPathComponent("teams", isDirectory: true)
        try FileManager.default.createDirectory(at: teamsDir, withIntermediateDirectories: true)

        let teamID = UUID()
        let original = Team(
            id: teamID,
            name: "Lillestrøm",
            primaryColor: TeamKitColor(r: 0.9, g: 0.8, b: 0.1),
            sport: .other,
            roster: [RosterPlayer(number: 9, playerName: "Player Nine")]
        )
        let teamFile = teamsDir.appendingPathComponent("\(teamID.uuidString).json")
        try JSONEncoder().encode(original).write(to: teamFile)

        let reviewRoot = root.appendingPathComponent("reviews", isDirectory: true)
        let library = MCPTeamLibrary(
            authorizationStore: authorization,
            resolveDirectory: { throw MCPTeamLibrary.Failure.cloudLibraryUnavailable },
            resolveReadDirectory: { (teamsDir, "icloud") },
            resolveReviewDirectory: { reviewRoot }
        )

        let initialRevision = try #require(library.get(arguments: ["teamID": .string(teamID.uuidString)])["revision"]?.stringValue)
        let updateArgs: [String: MCPJSONValue] = [
            "teamID": .string(teamID.uuidString),
            "expectedRevision": .string(initialRevision),
            "sport": .string("football"),
            "upsertPlayers": .array([
                .object(["number": .integer(10), "playerName": .string("Player Ten")]),
            ]),
        ]

        let queued = try library.update(arguments: updateArgs)
        #expect(queued["status"] == .string("awaiting_confirmation"))

        let queue = MCPTeamReviewQueue(directory: reviewRoot)
        let proposal = try #require(queue.pendingProposals().first)
        let appStore = RosterStore(storageRoot: destination)
        let coordinator = TeamImportReviewCoordinator()
        try await coordinator.decide(
            proposal,
            accepted: true,
            destination: destination,
            cloudEnabled: true,
            queue: queue,
            store: appStore,
            authorizationStore: authorization
        )

        // Retrying the exact same call with the original expectedRevision returns accepted.
        let retry = try library.update(arguments: updateArgs)
        #expect(retry["status"] == .string("accepted"))
        #expect(retry["updated"] == .bool(true))

        // A different patch using the stale expectedRevision must still fail with staleRevision.
        var differentArgs = updateArgs
        differentArgs["name"] = .string("Concurrent Edit")
        #expect(throws: MCPTeamLibrary.Failure.staleRevision) {
            _ = try library.update(arguments: differentArgs)
        }

        // If the on-disk team changes again after approval, the old expectedRevision must be stale.
        var externallyChanged = try #require(appStore.team(byID: teamID))
        externallyChanged.name = "Modified Later"
        try await appStore.upsert(externallyChanged)
        #expect(throws: MCPTeamLibrary.Failure.staleRevision) {
            _ = try library.update(arguments: updateArgs)
        }
    }

    private func staffRow(_ name: String, _ role: String? = nil) -> MCPJSONValue {
        var row: [String: MCPJSONValue] = ["name": .string(name)]
        if let role { row["role"] = .string(role) }
        return .object(row)
    }

    @Test("MCP creates, reads, changes and removes coaches and staff")
    func managesTeamStaff() throws {
        let root = try temporaryTeamFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let authorization = store()
        var config = MCPAuthorizationConfiguration()
        config.isEnabled = true
        config.allowsTeamCreation = true
        try authorization.save(config)
        let library = MCPTeamLibrary(authorizationStore: authorization, resolveDirectory: { root })

        let id = UUID()
        var create = teamArguments(id: id)
        create["staff"] = .array([staffRow(" Kari Coach ", "Head coach"), staffRow("Per Physio")])
        #expect(try library.create(arguments: create)["staffCount"] == .integer(2))
        #expect(try library.create(arguments: create)["created"] == .bool(false))
        var changed = create
        changed["staff"] = .array([staffRow("Someone Else")])
        #expect(throws: MCPTeamLibrary.Failure.teamAlreadyExists) { try library.create(arguments: changed) }

        func saved() throws -> [TeamStaffMember] {
            try JSONDecoder().decode(Team.self, from: Data(contentsOf: root.appendingPathComponent("\(id.uuidString).json"))).effectiveStaff
        }
        let original = try saved()
        #expect(original.map(\.name) == ["Kari Coach", "Per Physio"])
        #expect(original.map(\.role) == ["Head coach", TeamStaffMember.defaultRole])
        #expect(try library.get(arguments: ["teamID": .string(id.uuidString)])["staff"]?.arrayValue?.first
            == staffRow("Kari Coach", "Head coach"))

        // Adding someone, re-roling another, and leaving out a role that must be kept.
        let teamID: MCPJSONValue = .string(id.uuidString)
        let updated = try library.update(arguments: ["teamID": teamID, "upsertStaff": .array([
            staffRow("per physio", "Physio"), staffRow("Kari Coach"), staffRow("Ola Assistant", "Assistant coach"),
        ])])
        let changes = updated["changes"]?.objectValue
        #expect(changes?["staffAdded"] == .integer(1))
        #expect(changes?["staffUpdated"] == .integer(1))
        #expect(changes?["staffRemoved"] == .integer(0))
        #expect(try saved().map(\.role) == ["Head coach", "Physio", "Assistant coach"])
        #expect(try saved().prefix(2).map(\.id) == original.map(\.id))

        // Other updates leave staff alone.
        _ = try library.update(arguments: ["teamID": teamID, "name": .string("Renamed")])
        #expect(try saved().count == 3)
        _ = try library.update(arguments: ["teamID": teamID, "removeStaff": .array([.string("OLA ASSISTANT")])])
        #expect(try saved().map(\.name) == ["Kari Coach", "per physio"])
        _ = try library.update(arguments: ["teamID": teamID, "staff": .array([])])
        #expect(try saved().isEmpty)

        for invalid: [String: MCPJSONValue] in [
            ["staff": .array([]), "upsertStaff": .array([staffRow("A")])],
            ["staff": .array([]), "removeStaff": .array([.string("A")])],
            ["upsertStaff": .array([staffRow("A"), staffRow("a")])],
            ["upsertStaff": .array([staffRow(" ")])],
            ["upsertStaff": .array([staffRow("A", "")])],
            ["upsertStaff": .array([.object(["name": .string("A"), "number": .integer(1)])])],
            ["staff": .array((0...100).map { staffRow("Person \($0)") })],
            ["removeStaff": .array([.integer(1)])],
        ] {
            var arguments = invalid
            arguments["teamID"] = teamID
            #expect(throws: MCPTeamLibrary.Failure.invalidArguments) { try library.update(arguments: arguments) }
        }
    }

    @Test("MCP sets, reads, keeps and clears a team emblem")
    func managesTeamEmblem() throws {
        let root = try temporaryTeamFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let authorization = store()
        var config = MCPAuthorizationConfiguration()
        config.isEnabled = true
        config.allowsTeamCreation = true
        try authorization.save(config)
        let library = MCPTeamLibrary(authorizationStore: authorization, resolveDirectory: { root })

        let id = UUID()
        var create = teamArguments(id: id)
        create["emblem"] = .object([
            "layout": .string("borderedNordicCross"),
            "colors": .array([.string("#BA0C2F"), .string("#FFFFFF"), .object(["r": .number(0), "g": .number(0.125), "b": .number(0.357)])]),
        ])
        _ = try library.create(arguments: create)
        func saved() throws -> TeamEmblem? {
            try JSONDecoder().decode(Team.self, from: Data(contentsOf: root.appendingPathComponent("\(id.uuidString).json"))).emblem
        }
        #expect(try saved()?.layout == .borderedNordicCross)
        #expect(try saved()?.colors.count == 3)
        let read = try library.get(arguments: ["teamID": .string(id.uuidString)])["emblem"]?.objectValue
        #expect(read?["layout"] == .string("borderedNordicCross"))

        let teamID: MCPJSONValue = .string(id.uuidString)
        _ = try library.update(arguments: ["teamID": teamID, "name": .string("Renamed")])
        #expect(try saved()?.layout == .borderedNordicCross)
        _ = try library.update(arguments: ["teamID": teamID, "emblem": .object([
            "layout": .string("horizontalTribandWideCenter"), "colors": .array([.string("#AA151B"), .string("#F1BF00")]),
        ])])
        #expect(try saved()?.layout == .horizontalTribandWideCenter)
        // A missing colour repeats the last one.
        #expect(try saved()?.resolvedColors.count == 3)
        _ = try library.update(arguments: ["teamID": teamID, "emblem": .null])
        #expect(try saved() == nil)

        for invalid: MCPJSONValue in [
            .object(["layout": .string("hexagon"), "colors": .array([.string("#FFFFFF")])]),
            .object(["layout": .string("solid"), "colors": .array([])]),
            .object(["layout": .string("solid"), "colors": .array(Array(repeating: .string("#FFFFFF"), count: 4))]),
            .object(["layout": .string("solid")]),
        ] {
            #expect(throws: MCPTeamLibrary.Failure.invalidArguments) {
                try library.update(arguments: ["teamID": teamID, "emblem": invalid])
            }
        }
    }

    @Test("Reviewed iCloud updates apply staff changes, and other proposals keep staff added meanwhile")
    @MainActor
    func cloudStaffUpdateReview() async throws {
        let root = try temporaryTeamFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let authorization = store()
        var config = MCPAuthorizationConfiguration()
        config.isEnabled = true
        config.allowsTeamCreation = true
        try authorization.save(config)
        let destination = root.appendingPathComponent("cloud-library", isDirectory: true)
        let teamsDir = destination.appendingPathComponent("teams", isDirectory: true)
        let reviewRoot = root.appendingPathComponent("reviews", isDirectory: true)
        let appStore = RosterStore(storageRoot: destination)
        let id = UUID()
        try await appStore.upsert(Team(id: id, name: "Brann", primaryColor: TeamKitColor(r: 1, g: 0, b: 0),
                                       sport: .football, roster: [RosterPlayer(number: 7, playerName: "Seven")]))
        let library = MCPTeamLibrary(
            authorizationStore: authorization,
            resolveDirectory: { throw MCPTeamLibrary.Failure.cloudLibraryUnavailable },
            resolveReadDirectory: { (teamsDir, "icloud") },
            resolveReviewDirectory: { reviewRoot }
        )
        let queue = MCPTeamReviewQueue(directory: reviewRoot)
        func approve() async throws {
            let proposal = try #require(queue.pendingProposals().first)
            try await TeamImportReviewCoordinator().decide(
                proposal, accepted: true, destination: destination, cloudEnabled: true,
                queue: queue, store: appStore, authorizationStore: authorization)
        }

        let addCoach: [String: MCPJSONValue] = [
            "teamID": .string(id.uuidString), "upsertStaff": .array([staffRow("Kari Coach", "Head coach")]),
        ]
        #expect(try library.update(arguments: addCoach)["status"] == .string("awaiting_confirmation"))
        #expect(appStore.team(byID: id)?.effectiveStaff.isEmpty == true)
        try await approve()
        #expect(appStore.team(byID: id)?.effectiveStaff.map(\.name) == ["Kari Coach"])
        #expect(try library.update(arguments: addCoach)["status"] == .string("accepted"))

        // A player-only proposal must not undo a coach added in the app while it waited.
        _ = try library.update(arguments: ["teamID": .string(id.uuidString), "upsertPlayers": .array([
            .object(["number": .integer(8), "playerName": .string("Eight")])])])
        var edited = try #require(appStore.team(byID: id))
        edited.staff = edited.effectiveStaff + [TeamStaffMember(name: "Added In App")]
        try await appStore.upsert(edited)
        try await approve()
        #expect(appStore.team(byID: id)?.effectiveStaff.map(\.name) == ["Kari Coach", "Added In App"])
        #expect(appStore.team(byID: id)?.roster.count == 2)

        // The same for a category set in the app while a player-only proposal waited.
        _ = try library.update(arguments: ["teamID": .string(id.uuidString), "upsertPlayers": .array([
            .object(["number": .integer(9), "playerName": .string("Nine")])])])
        edited = try #require(appStore.team(byID: id))
        edited.category = .women
        try await appStore.upsert(edited)
        try await approve()
        #expect(appStore.team(byID: id)?.category == .women)
        #expect(appStore.team(byID: id)?.roster.count == 3)

        // A proposal that does change the category still applies it.
        _ = try library.update(arguments: ["teamID": .string(id.uuidString), "category": .string("men")])
        try await approve()
        #expect(appStore.team(byID: id)?.category == .men)

        // An emblem-only proposal is queued for review, not answered with the category decision above.
        let setEmblem: [String: MCPJSONValue] = ["teamID": .string(id.uuidString), "emblem": .object([
            "layout": .string("verticalBicolor"), "colors": .array([.string("#FF0000"), .string("#FFFFFF")]),
        ])]
        #expect(try library.update(arguments: setEmblem)["status"] == .string("awaiting_confirmation"))
        try await approve()
        #expect(appStore.team(byID: id)?.emblem?.layout == .verticalBicolor)
        #expect(try library.update(arguments: setEmblem)["status"] == .string("accepted"))

        // A different emblem is a new proposal too.
        let otherEmblem: [String: MCPJSONValue] = ["teamID": .string(id.uuidString), "emblem": .object([
            "layout": .string("solid"), "colors": .array([.string("#0000FF")]),
        ])]
        #expect(try library.update(arguments: otherEmblem)["status"] == .string("awaiting_confirmation"))
        try await approve()
        #expect(appStore.team(byID: id)?.emblem?.layout == .solid)
    }

    @Test("MCP local incremental update preserves face links on jersey change without misassigning reassigned numbers")
    func localIncrementalUpdateFaceLinkPreservation() throws {
        let root = try temporaryTeamFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let authorization = store()
        var config = MCPAuthorizationConfiguration()
        config.isEnabled = true
        config.allowsTeamCreation = true
        try authorization.save(config)

        let keeperFaceID = UUID()
        let defenderFaceID = UUID()
        let teamID = UUID()
        let seeded = Team(
            id: teamID,
            name: "Viking",
            primaryColor: TeamKitColor(r: 0.1, g: 0.2, b: 0.6),
            sport: .football,
            roster: [
                RosterPlayer(number: 1, playerName: "Yassine Bounou", knownPersonID: keeperFaceID),
                RosterPlayer(number: 2, playerName: "Achraf Hakimi", knownPersonID: defenderFaceID),
            ]
        )
        let teamFile = root.appendingPathComponent("\(teamID.uuidString).json")
        try JSONEncoder().encode(seeded).write(to: teamFile)

        let library = MCPTeamLibrary(authorizationStore: authorization, resolveDirectory: { root })
        _ = try library.update(arguments: [
            "teamID": .string(teamID.uuidString),
            "removeNumbers": .array([.integer(1)]),
            "upsertPlayers": .array([
                .object(["number": .integer(12), "playerName": .string("Yassine Bounou")]),
                .object(["number": .integer(1), "playerName": .string("New Keeper")]),
            ]),
        ])

        let saved = try JSONDecoder().decode(Team.self, from: Data(contentsOf: teamFile))
        #expect(saved.player(forNumber: 12)?.playerName == "Yassine Bounou")
        #expect(saved.player(forNumber: 12)?.knownPersonID == keeperFaceID)
        #expect(saved.player(forNumber: 1)?.playerName == "New Keeper")
        #expect(saved.player(forNumber: 1)?.knownPersonID == nil)
        #expect(saved.player(forNumber: 2)?.knownPersonID == defenderFaceID)
    }

    @Test("MCP parseColor rejects signed hex strings and submitUpdate refuses symlinked updates directory")
    func rejectsSignedHexColorAndSymlinkedUpdatesDirectory() throws {
        let root = try temporaryTeamFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let authorization = store()
        var config = MCPAuthorizationConfiguration()
        config.isEnabled = true
        config.allowsTeamCreation = true
        try authorization.save(config)

        let library = MCPTeamLibrary(authorizationStore: authorization, resolveDirectory: { root })
        for badColor in ["+12345", "#+12345", "-12345", "#-12345"] {
            var args = teamArguments()
            args["primaryColor"] = .string(badColor)
            #expect(throws: MCPTeamLibrary.Failure.invalidArguments) {
                _ = try library.create(arguments: args)
            }
        }

        let reviewRoot = root.appendingPathComponent("reviews", isDirectory: true)
        try FileManager.default.createDirectory(at: reviewRoot, withIntermediateDirectories: true)
        let targetDir = root.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: reviewRoot.appendingPathComponent("updates"),
            withDestinationURL: targetDir
        )
        let queue = MCPTeamReviewQueue(directory: reviewRoot)
        let team = try MCPTeamLibrary.parse(teamArguments())
        #expect(throws: MCPTeamLibrary.Failure.storageUnavailable) {
            _ = try queue.submitUpdate(
                team: team,
                baseRevision: "sha256:0000",
                changes: [:],
                authorizationStore: authorization
            )
        }
    }

    @Test("Automation is disabled until the user explicitly opts in")
    func disabledByDefault() throws {
        let store = store()
        #expect(try store.load() == MCPAuthorizationConfiguration())
        #expect(throws: MCPAuthorizationError.disabled) {
            _ = try store.authorizeExistingPath("/tmp")
        }
    }

    @Test("The filesystem root is too broad to authorize")
    func rejectsFilesystemRoot() throws {
        #expect(throws: MCPAuthorizationError.rootTooBroad) {
            _ = try store().addRoot(URL(fileURLWithPath: "/", isDirectory: true))
        }
    }

    @Test("Legacy authorization loads and every save invalidates retained authority")
    func authorizationRevisionSurvivesReloadAndRotates() throws {
        let box = DataBox()
        box.write(Data(#"{"schemaVersion":1,"isEnabled":true,"roots":[]}"#.utf8))
        let original = store(box: box)
        let legacy = try original.load()
        #expect(legacy.authorizationRevision == nil)
        #expect(legacy.isEnabled)
        try original.save(legacy)
        let granted = try original.load()
        #expect(granted.authorizationRevision != nil)
        #expect(try store(box: box).load() == granted)
        try original.setEnabled(false)
        let revoked = try original.load()
        try original.setEnabled(true)
        let regranted = try original.load()
        #expect(regranted.isEnabled == granted.isEnabled)
        #expect(regranted.roots == granted.roots)
        #expect(regranted.authorizationRevision != granted.authorizationRevision)
        #expect(regranted.authorizationRevision != revoked.authorizationRevision)
        // Saving a retained configuration cannot restore its older generation.
        try original.save(granted)
        #expect(try original.load().authorizationRevision != granted.authorizationRevision)
    }

    @Test("A failed refresh refuses previously admitted authority and cannot overwrite it")
    func authorizationRefreshFailureFailsClosed() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = root.appendingPathComponent("frame.jpg")
        try Data("pixels".utf8).write(to: photo)
        let box = DataBox()
        let writer = store(box: box)
        try writer.addRoot(root)
        try writer.setEnabled(true)
        let persisted = try #require(box.read())
        // Once the preference backend cannot refresh, stale cached bytes must never be used.
        let reader = MCPAuthorizationStore(readConfigurationData: {
            if box.read() == nil { throw MCPAuthorizationStore.PersistenceError.refreshFailed }
            return persisted
        }, writeConfigurationData: { box.write($0) })
        _ = try reader.authorizeExistingPath(photo.path)
        box.write(nil)
        #expect(throws: MCPAuthorizationStore.PersistenceError.refreshFailed) { _ = try reader.load() }
        #expect(throws: MCPAuthorizationStore.PersistenceError.refreshFailed) {
            _ = try reader.authorizeExistingPath(photo.path)
        }
        #expect(throws: MCPAuthorizationStore.PersistenceError.refreshFailed) { try reader.setEnabled(true) }
        #expect(box.read() == nil)
    }

    @Test("Failed authorization persistence propagates through every settings mutation")
    func authorizationWriteFailureIsReported() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let box = DataBox()
        let persisted = store(box: box)
        let grant = try persisted.addRoot(root)
        try persisted.setEnabled(true)
        let before = box.read()
        let failing = MCPAuthorizationStore(readConfigurationData: { box.read() }, writeConfigurationData: { _ in
            throw MCPAuthorizationStore.PersistenceError.writeFailed
        })
        #expect(throws: MCPAuthorizationStore.PersistenceError.writeFailed) { try failing.setEnabled(false) }
        #expect(throws: MCPAuthorizationStore.PersistenceError.writeFailed) { try failing.removeRoot(id: grant.id) }
        #expect(throws: MCPAuthorizationStore.PersistenceError.writeFailed) { _ = try failing.addRoot(root) }
        #expect(throws: MCPAuthorizationStore.PersistenceError.writeFailed) { try failing.save(try persisted.load()) }
        #expect(box.read() == before)
    }

    @Test("A failed preferences flush discards dirty authority before the next refresh", arguments: [false, true])
    func failedPreferencesFlushCannotGrantLater(previouslyEnabled: Bool) throws {
        let suite = "com.aagedal.mcp-authorization-tests.\(UUID().uuidString)"
        defer {
            CFPreferencesSetAppValue(MCPServerConstants.configurationKey as CFString, nil, suite as CFString)
            _ = CFPreferencesAppSynchronize(suite as CFString)
        }
        let store = MCPAuthorizationStore(preferencesSuiteName: suite)
        var previous = MCPAuthorizationConfiguration()
        previous.isEnabled = previouslyEnabled
        try store.save(previous)
        let attempts = DataBox()
        var updated = previous
        updated.isEnabled = !previouslyEnabled
        let data = try JSONEncoder().encode(updated)
        #expect(throws: MCPAuthorizationStore.PersistenceError.writeFailed) {
            try MCPAuthorizationStore.writePreferences(data, in: suite, synchronize: { domain in
                if attempts.read() != nil { return false }
                attempts.write(Data([1]))
                return CFPreferencesAppSynchronize(domain as CFString)
            })
        }
        // The real cache was dirtied by a grant or revocation. The injected failure occurs
        // only at its flush; a later refresh must neither publish a grant nor restore one.
        #expect(CFPreferencesCopyAppValue(MCPServerConstants.configurationKey as CFString, suite as CFString) == nil)
        #expect(try !store.load().isEnabled)
        #expect(CFPreferencesCopyAppValue(MCPServerConstants.configurationKey as CFString, suite as CFString) == nil)
    }

    @Test("A canonical regular file under an unchanged authorized folder is admitted")
    func admitsAuthorizedRegularFile() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = root.appendingPathComponent("frame.jpg")
        try Data("pixels".utf8).write(to: photo)

        let store = store()
        let grant = try store.addRoot(root)
        try store.setEnabled(true)
        let target = try store.authorizeExistingPath(photo.path)

        #expect(target.url == photo.standardizedFileURL)
        #expect(target.rootID == grant.id)
        #expect(!target.isDirectory)
    }

    @Test("Traversal, links, special files, and app-private folders are refused")
    func rejectsUnsafeTargets() throws {
        let root = try temporaryFolder()
        let outside = try temporaryFolder()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }
        let safe = root.appendingPathComponent("safe.jpg")
        try Data("safe".utf8).write(to: safe)
        let outsideFile = outside.appendingPathComponent("outside.jpg")
        try Data("outside".utf8).write(to: outsideFile)
        let link = root.appendingPathComponent("linked.jpg")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outsideFile)
        let hardlink = root.appendingPathComponent("hardlinked.jpg")
        try FileManager.default.linkItem(at: outsideFile, to: hardlink)
        let fifo = root.appendingPathComponent("pipe")
        #expect(Darwin.mkfifo(fifo.path, 0o600) == 0)
        let privateFolder = root.appendingPathComponent(".photo_metadata", isDirectory: true)
        try FileManager.default.createDirectory(at: privateFolder, withIntermediateDirectories: false)
        let privateFile = privateFolder.appendingPathComponent("frame.json")
        try Data().write(to: privateFile)

        let store = store()
        try store.addRoot(root)
        try store.setEnabled(true)

        #expect(throws: MCPAuthorizationError.traversal) {
            _ = try store.authorizeExistingPath("\(root.path)/../\(root.lastPathComponent)/safe.jpg")
        }
        #expect(throws: MCPAuthorizationError.aliasOrSymbolicLink) {
            _ = try store.authorizeExistingPath(link.path)
        }
        #expect(throws: MCPAuthorizationError.aliasOrSymbolicLink) {
            _ = try store.authorizeExistingPath(hardlink.path)
        }
        #expect(throws: MCPAuthorizationError.specialFile) {
            _ = try store.authorizeExistingPath(fifo.path)
        }
        #expect(throws: MCPAuthorizationError.privateAppStorage) {
            _ = try store.authorizeExistingPath(privateFile.path)
        }
        #expect(throws: MCPAuthorizationError.outsideAuthorizedRoots) {
            _ = try store.authorizeExistingPath(outsideFile.path)
        }
        // A missing path outside every root must fail identically to an existing one, so the
        // error code can't be used to probe whether arbitrary files exist.
        let missingOutside = outsideFile.deletingLastPathComponent()
            .appendingPathComponent("missing-\(UUID().uuidString).jpg")
        #expect(!FileManager.default.fileExists(atPath: missingOutside.path))
        #expect(throws: MCPAuthorizationError.outsideAuthorizedRoots) {
            _ = try store.authorizeExistingPath(missingOutside.path)
        }
    }

    @Test("Replacing an authorized folder at the same path revokes the grant")
    func rejectsReplacedRoot() throws {
        let parent = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: parent) }
        let root = parent.appendingPathComponent("Authorized", isDirectory: true)
        let moved = parent.appendingPathComponent("Old", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let store = store()
        try store.addRoot(root)
        try store.setEnabled(true)
        try FileManager.default.moveItem(at: root, to: moved)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let replacement = root.appendingPathComponent("frame.jpg")
        try Data().write(to: replacement)

        #expect(throws: MCPAuthorizationError.rootChanged) {
            _ = try store.authorizeExistingPath(replacement.path)
        }
    }

    @Test("Photo and folder reservations refuse overlap and release after completion")
    func reservationsRefuseOverlap() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let jpeg = folder.appendingPathComponent("frame.jpg")
        let raw = folder.appendingPathComponent("frame.cr2")
        let other = folder.appendingPathComponent("other.jpg")
        for url in [jpeg, raw, other] { try Data("pixels".utf8).write(to: url) }

        let photoLease = try MCPProcessReservation.acquirePhoto(jpeg)
        defer { photoLease.release() }
        #expect(throws: MCPProcessReservationError.busy) {
            _ = try MCPProcessReservation.acquirePhoto(raw)
        }
        #expect(throws: MCPProcessReservationError.busy) {
            _ = try MCPProcessReservation.acquireFolder(folder)
        }
        let otherLease = try MCPProcessReservation.acquirePhoto(other)
        otherLease.release()
        photoLease.release()
        let folderLease = try MCPProcessReservation.acquireFolder(folder)
        #expect(throws: MCPProcessReservationError.busy) {
            _ = try MCPProcessReservation.acquirePhoto(other)
        }
        folderLease.release()
        let released = try MCPProcessReservation.acquirePhoto(raw)
        released.release()
    }

    @Test("Photo and folder reservations share one lock across NFC and NFD Unicode spellings")
    func reservationsNormalizeUnicodePaths() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let nfcName = "B\u{00E5}t-\u{00E9}.jpg"
        let nfdName = "Ba\u{030A}t-e\u{0301}.jpg"
        let nfcURL = folder.appendingPathComponent(nfcName)
        let nfdURL = folder.appendingPathComponent(nfdName)
        try Data("pixels".utf8).write(to: nfcURL)

        let lease = try MCPProcessReservation.acquirePhoto(nfcURL)
        defer { lease.release() }
        #expect(lease.coversPhoto(nfdURL))
        #expect(throws: MCPProcessReservationError.busy) {
            _ = try MCPProcessReservation.acquirePhoto(nfdURL)
        }
    }

    @Test("Initialize negotiation and tool discovery identify read and create-only contracts")
    func initializeAndListTools() throws {
        let store = store()
        let session = MCPServerSession(authorizationStore: store)
        let initialize = try #require(session.response(forLine: Data(
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2099-01-01","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#.utf8
        )))
        let initializeJSON = try json(initialize)
        #expect(initializeJSON["jsonrpc"] as? String == "2.0")
        #expect((initializeJSON["result"] as? [String: Any])?["protocolVersion"] as? String == MCPServerConstants.latestProtocolVersion)

        #expect(session.response(forLine: Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8)) == nil)
        let response = try #require(session.response(forLine: Data(
            #"{"jsonrpc":"2.0","id":"tools","method":"tools/list","params":{}}"#.utf8
        )))
        let result = try #require((try json(response))["result"] as? [String: Any])
        let tools = try #require(result["tools"] as? [[String: Any]])
        #expect(tools.map { $0["name"] as? String } == [
            "start_voice_transcription",
            "open_voice_transcription_review",
            "prepare_voice_transcription", "get_voice_transcription_plan", "get_voice_transcription_review_capacity", "list_voice_transcription_review_requests", "request_voice_transcription_review", "get_voice_transcription_review_request", "cancel_voice_transcription_review_request", "get_native_review_request_capacity", "request_iptc_patch_review", "get_native_review_request", "cancel_native_review_request", "list_operations", "get_operation_status", "cancel_operation", "list_teams", "get_team", "create_team", "update_team", "get_server_capabilities", "list_supported_photo_formats", "list_metadata_fields", "open_face_scan_review", "get_face_scan_review_capacity", "request_face_scan_review", "get_face_scan_review_request", "cancel_face_scan_review_request", "prepare_face_scan", "list_templates", "inspect_develop_template", "preview_develop_template", "preview_metadata_template", "preview_metadata_template_batch", "list_transcription_providers", "list_authorized_roots", "inspect_path_authorization",
            "inspect_photo_revision", "get_photo_metadata", "prepare_iptc_patch", "get_iptc_patch_plan", "inspect_iptc_patch_publication_requirements", "get_photo_voice_memo", "inspect_app_photo_draft",
            "list_folder_contents", "list_native_review_requests", "list_face_scan_review_requests",
            "list_missions", "get_mission", "list_mission_presets", "suggest_missions_for_folder", "get_folder_mission_context", "create_mission", "update_mission", "delete_mission",
            "preview_auto_draft", "get_auto_draft_review_capacity", "list_auto_draft_review_requests", "request_auto_draft_review", "get_auto_draft_review_request", "cancel_auto_draft_review_request", "open_auto_draft_review",
            "inspect_ingest_source", "plan_ingest", "get_ingest_review_capacity", "list_ingest_review_requests", "request_ingest_review", "get_ingest_review_request", "cancel_ingest_review_request", "open_ingest_review",
            "get_export_settings", "plan_export", "get_export_review_capacity", "list_export_review_requests", "request_export_review", "get_export_review_request", "cancel_export_review_request", "open_export_review",
        ])
        let mutatingTools: Set<String> = [
            "open_face_scan_review", "get_face_scan_review_capacity", "request_face_scan_review", "cancel_face_scan_review_request",
            "start_voice_transcription", "open_voice_transcription_review",
            "create_team", "update_team",
            "prepare_voice_transcription", "get_voice_transcription_review_capacity", "request_voice_transcription_review", "cancel_voice_transcription_review_request",
            "cancel_operation", "get_native_review_request_capacity", "request_iptc_patch_review", "cancel_native_review_request",
            "create_mission", "update_mission", "delete_mission",
            "get_auto_draft_review_capacity", "request_auto_draft_review", "cancel_auto_draft_review_request", "open_auto_draft_review",
            "get_ingest_review_capacity", "request_ingest_review", "cancel_ingest_review_request", "open_ingest_review",
            "get_export_review_capacity", "request_export_review", "cancel_export_review_request", "open_export_review",
        ]
        for tool in tools {
            let annotations = try #require(tool["annotations"] as? [String: Any])
            #expect(annotations["readOnlyHint"] as? Bool == (!mutatingTools.contains(tool["name"] as? String ?? "")))
            #expect(annotations["destructiveHint"] as? Bool == false)
            #expect(annotations["openWorldHint"] as? Bool == false)
        }
    }

    @Test("Template preview protocol refuses missing, unknown and mistyped authority arguments")
    func templatePreviewArguments() throws {
        let authorization = store()
        try authorization.setEnabled(true)
        let tools = MCPFoundationTools(authorizationStore: authorization)
        let arguments: [String: MCPJSONValue] = [
            "templateID": .string(UUID().uuidString), "templateRevision": .string("sha256:" + String(repeating: "a", count: 64)),
            "mode": .string("replace"), "path": .string("/unavailable/photo.jpg"),
            "sourceRevision": .string("source"), "xmpSidecarRevision": .string("xmp"),
            "appSidecarRevision": .string("app"),
        ]
        for key in MCPMetadataTemplatePreview.argumentKeys {
            var missing = arguments
            missing.removeValue(forKey: key)
            let absent = tools.callTool(name: "preview_metadata_template", arguments: missing)
            #expect(absent.objectValue?["isError"] == .bool(true))
            var wrongType = arguments
            wrongType[key] = .bool(true)
            #expect(tools.callTool(name: "preview_metadata_template", arguments: wrongType).objectValue?["isError"] == .bool(true))
        }
        var unknown = arguments
        unknown["commit"] = .bool(true)
        #expect(tools.callTool(name: "preview_metadata_template", arguments: unknown).objectValue?["isError"] == .bool(true))
        try authorization.setEnabled(false)
        #expect(tools.callTool(name: "preview_metadata_template", arguments: arguments).objectValue?["isError"] == .bool(true))
    }

    @Test("Develop preview protocol requires exact typed authority and refuses execution arguments")
    func developPreviewArguments() throws {
        let authorization = store()
        try authorization.setEnabled(true)
        let tools = MCPFoundationTools(authorizationStore: authorization)
        let arguments: [String: MCPJSONValue] = [
            "templateID": .string(UUID().uuidString.lowercased()),
            "templateRevision": .string("sha256:" + String(repeating: "a", count: 64)),
            "path": .string("/unavailable/photo.jpg"),
            "sourceRevision": .string("source"), "xmpSidecarRevision": .string("xmp"),
            "appSidecarRevision": .string("app"),
        ]
        for key in MCPDevelopTemplatePreview.argumentKeys {
            var missing = arguments
            missing.removeValue(forKey: key)
            let absent = tools.callTool(name: "preview_develop_template", arguments: missing)
            #expect(absent.objectValue?["structuredContent"]?.objectValue?["code"] == .string("invalid_arguments"))
            var wrongType = arguments
            wrongType[key] = .bool(true)
            let result = tools.callTool(name: "preview_develop_template", arguments: wrongType)
            #expect(result.objectValue?["structuredContent"]?.objectValue?["code"] == .string("invalid_arguments"))
        }
        var unknown = arguments
        unknown["execute"] = .bool(true)
        let result = tools.callTool(name: "preview_develop_template", arguments: unknown)
        #expect(result.objectValue?["structuredContent"]?.objectValue?["code"] == .string("invalid_arguments"))
        try authorization.setEnabled(false)
        #expect(tools.callTool(name: "preview_develop_template", arguments: arguments).objectValue?["isError"] == .bool(true))
    }

    @Test("Face preparation tool refuses execution arguments and reports only read-only inventory")
    func facePreparationToolContract() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("image".utf8).write(to: root.appendingPathComponent("frame.jpg"))
        let authorization = store()
        try authorization.addRoot(root)
        try authorization.setEnabled(true)
        let tools = MCPFoundationTools(authorizationStore: authorization)
        for arguments: [String: MCPJSONValue] in [[:], ["path": .bool(true)],
            ["path": .string(root.path), "execute": .bool(true)],
            ["path": .string(root.path), "forceFullScan": .string("true")]] {
            let result = tools.callTool(name: "prepare_face_scan", arguments: arguments)
            #expect(result.objectValue?["structuredContent"]?.objectValue?["code"] == .string("invalid_arguments"))
        }
        let result = tools.callTool(name: "prepare_face_scan", arguments: ["path": .string(root.path)])
        #expect(result.objectValue?["isError"] == .bool(false))
        let content = try #require(result.objectValue?["structuredContent"]?.objectValue)
        #expect(content["photoCount"] == .integer(1))
        #expect(content["executionAvailable"] == .bool(false))
        #expect(content["mutationAuthorized"] == .bool(false))
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(".face_data").path))
        #expect(!tools.supportsTool(named: "start_face_scan"))
        try authorization.setEnabled(false)
        #expect(tools.callTool(name: "prepare_face_scan", arguments: ["path": .string(root.path)])
            .objectValue?["structuredContent"]?.objectValue?["code"] == .string("disabled"))
    }

    @Test("Durable face review tools bind original evidence and only hand off native presentation")
    func durableFaceReviewTools() throws {
        let root = try temporaryTeamFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = root.appendingPathComponent("frame.jpg")
        let original = Data("disposable image".utf8)
        try original.write(to: photo)
        let authorization = store()
        try authorization.addRoot(root); try authorization.setEnabled(true)
        let requests = MCPFaceScanReviewRequestStore(storageDirectory: root.appendingPathComponent("requests"))
        nonisolated final class Calls: @unchecked Sendable {
            private let lock = NSLock()
            private var handles: [(UUID, UUID)] = []
            func add(_ id: UUID, _ epoch: UUID) { lock.withLock { handles.append((id, epoch)) } }
            var count: Int { lock.withLock { handles.count } }
        }
        let calls = Calls()
        let tools = MCPFoundationTools(authorizationStore: authorization, faceScanReviewRequests: requests,
            nativeFaceReviewInvocation: { id, epoch in calls.add(id, epoch); return try .init(status: .reviewRequired) })
        func content(_ name: String, _ arguments: [String: MCPJSONValue] = [:]) throws -> [String: MCPJSONValue] {
            let result = tools.callTool(name: name, arguments: arguments)
            #expect(result.objectValue?["isError"] == .bool(false))
            return try #require(result.objectValue?["structuredContent"]?.objectValue)
        }
        let capacity = try content("get_face_scan_review_capacity")
        let epoch = try #require(capacity["requestEpoch"])
        let handles: [String: MCPJSONValue] = ["requestID": .string(UUID().uuidString.lowercased()), "requestEpoch": epoch]
        let arguments = handles.merging(["path": .string(root.path), "includeJerseyNumbers": .bool(true)]) { _, new in new }
        let first = try content("request_face_scan_review", arguments)
        #expect(first["forceFullScan"] == .bool(true))
        #expect(first["executionAvailable"] == .bool(false))
        #expect(try content("request_face_scan_review", arguments) == first)
        #expect(try content("get_face_scan_review_request", handles) == first)
        let handoff = try content("open_face_scan_review", handles)
        #expect(handoff["status"] == .string("reviewRequired"))
        #expect(handoff["consentGranted"] == .bool(false))
        #expect(calls.count == 1)
        for tool in ["open_face_scan_review", "get_face_scan_review_request", "cancel_face_scan_review_request"] {
            var bad = handles; bad["consent"] = .bool(true)
            #expect(tools.callTool(name: tool, arguments: bad).objectValue?["structuredContent"]?.objectValue?["code"] == .string("invalid_arguments"))
        }
        try Data("changed inventory".utf8).write(to: photo)
        #expect(tools.callTool(name: "open_face_scan_review", arguments: handles).objectValue?["isError"] == .bool(true))
        #expect(calls.count == 1)
        // Historical status remains inspectable after inventory change and cancellation.
        #expect(try content("get_face_scan_review_request", handles) == first)
        let cancelled = try content("cancel_face_scan_review_request", handles)
        #expect(cancelled["status"] == .string("cancelled"))
        #expect(try content("get_face_scan_review_request", handles) == cancelled)
        #expect(tools.callTool(name: "open_face_scan_review", arguments: handles).objectValue?["isError"] == .bool(true))
        #expect(calls.count == 1)
        #expect(!tools.supportsTool(named: "start_face_scan"))
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(".face_data").path))
        try authorization.setEnabled(false)
        #expect(tools.callTool(name: "get_face_scan_review_request", arguments: handles).objectValue?["structuredContent"]?.objectValue?["code"] == .string("disabled"))
    }

    @Test("Owned JSON draft inspection exposes only bounded descriptive fields and is not effective IPTC")
    func inspectsOwnedDescriptiveDraft() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = root.appendingPathComponent("frame.jpg")
        try Data("image".utf8).write(to: photo)
        let privateFolder = root.appendingPathComponent(".photo_metadata", isDirectory: true)
        try FileManager.default.createDirectory(at: privateFolder, withIntermediateDirectories: false)
        let app = privateFolder.appendingPathComponent("frame.jpg.meta.json")
        let authorization = store()
        try authorization.addRoot(root)
        let facade = MCPAutomationFacade(authorizationStore: authorization)
        #expect(throws: MCPAuthorizationError.disabled) {
            _ = try facade.inspectAppPhotoDraft(path: photo.path)
        }
        try authorization.setEnabled(true)

        let absent = try #require(facade.inspectAppPhotoDraft(path: photo.path).objectValue)
        #expect(absent["appSidecarDraftState"] == .string("absent"))
        #expect(absent["fields"] == .object([:]))
        let document: [String: Any] = [
            "schemaVersion": 1, "sourceFile": "frame.jpg", "pendingChanges": true,
            "metadata": [
                "title": "Reporter caption", "description": "The mayor speaks.",
                "keywords": ["city", "opening"], "personShown": ["Mayor A"],
                "cameraRaw": "must not appear", "unknownFutureField": "private extension",
            ],
            "voiceMemoTranscript": "private transcript", "history": ["private history"],
        ]
        try JSONSerialization.data(withJSONObject: document).write(to: app)
        let result = try #require(facade.inspectAppPhotoDraft(path: photo.path).objectValue)
        #expect(result["appSidecarDraftState"] == .string("pending"))
        #expect(result["effectiveIPTCResolved"] == .bool(false))
        #expect(result["sourceRevision"]?.stringValue?.count == 64)
        #expect(result["appSidecarRevision"]?.stringValue?.count == 64)
        let fields = try #require(result["fields"]?.objectValue)
        #expect(fields["title"] == .string("Reporter caption"))
        #expect(fields["keywords"] == .array([.string("city"), .string("opening")]))
        #expect(fields["personShown"] == .array([.string("Mayor A")]))
        #expect(fields["cameraRaw"] == nil)
        let text = String(describing: result)
        #expect(!text.contains("private transcript"))
        #expect(!text.contains("private history"))
        #expect(!text.contains("private extension"))

        var newer = document
        newer["schemaVersion"] = 2
        try JSONSerialization.data(withJSONObject: newer).write(to: app)
        #expect(throws: MCPAutomationReadError.unreadableDraft) {
            _ = try facade.inspectAppPhotoDraft(path: photo.path)
        }
        #expect(try facade.inspectPhotoRevision(path: photo.path).objectValue?["appSidecarDraftState"] == .string("unsupported-schema"))
    }

    @Test("Typed draft scalars preserve production values, absence, and explicit clears")
    func inspectsTypedDraftScalars() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = root.appendingPathComponent("frame.jpg")
        try Data("image".utf8).write(to: photo)
        let folder = root.appendingPathComponent(".photo_metadata", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let sidecar = folder.appendingPathComponent("frame.jpg.meta.json")
        let authorization = store()
        try authorization.addRoot(root)
        try authorization.setEnabled(true)
        let facade = MCPAutomationFacade(authorizationStore: authorization)
        func write(_ fields: [String: Any]) throws {
            try JSONSerialization.data(withJSONObject: [
                "schemaVersion": 1, "sourceFile": "frame.jpg", "pendingChanges": true, "metadata": fields,
            ]).write(to: sidecar)
        }
        var metadata = IPTCMetadata()
        metadata.digitalSourceType = .digitalCapture
        metadata.captureDate = "2026-09-19T12:34:56+02:00"
        metadata.urgency = 0
        metadata.rating = -1
        metadata.label = ""
        metadata.latitude = 59.91
        metadata.longitude = -10.75
        let encoded = try JSONEncoder().encode(metadata)
        try write(try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any]))
        let expected = try #require(JSONDecoder().decode(MCPJSONValue.self, from: encoded).objectValue)
        let fields = try #require(facade.inspectAppPhotoDraft(path: photo.path).objectValue?["fields"]?.objectValue)
        for key in ["digitalSourceType", "captureDate", "urgency", "rating", "label", "latitude", "longitude"] {
            #expect(fields[key] == expected[key])
        }
        try write(["rating": NSNull(), "urgency": NSNull(), "latitude": NSNull(), "label": NSNull()])
        #expect(try facade.inspectAppPhotoDraft(path: photo.path).objectValue?["fields"] == .object([:]))
        // Inspection preserves legacy/current creator keys independently and does not claim
        // enum or editor-range validation of stored draft values.
        try write(["creator": " Legacy ", "creators": [], "digitalSourceType": "future-kind",
                   "rating": 42, "urgency": -2, "latitude": 0, "longitude": 180])
        let raw = try #require(facade.inspectAppPhotoDraft(path: photo.path).objectValue?["fields"]?.objectValue)
        #expect(raw["creator"] == .string(" Legacy "))
        #expect(raw["creators"] == .array([]))
        #expect(raw["digitalSourceType"] == .string("future-kind"))
        #expect(raw["rating"] == .integer(42))
        #expect(raw["urgency"] == .integer(-2))
        #expect(raw["latitude"] == .number(0))
        #expect(raw["longitude"] == .number(180))
        let invalid: [[String: Any]] = [
            ["rating": true], ["urgency": false], ["rating": "5"], ["urgency": 1.5],
            ["rating": 1e30], ["latitude": true], ["longitude": "10.7"], ["latitude": []],
            ["label": 2], ["captureDate": 123], ["digitalSourceType": [:]], ["creator": []],
            ["label": String(repeating: "ø", count: 16_385)],
            ["description": String(repeating: "a", count: 32_768),
             "label": String(repeating: "b", count: 32_768), "captureDate": "overflow"],
        ]
        for fields in invalid {
            try write(fields)
            #expect(throws: MCPAutomationReadError.unreadableDraft) {
                _ = try facade.inspectAppPhotoDraft(path: photo.path)
            }
            let lease = try MCPProcessReservation.acquirePhoto(photo)
            lease.release()
        }
    }

    @Test("Structured editorial draft records preserve production pairing, order, and clears")
    func inspectsStructuredDraftRecords() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = root.appendingPathComponent("frame.jpg")
        try Data("image".utf8).write(to: photo)
        let folder = root.appendingPathComponent(".photo_metadata", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let sidecar = folder.appendingPathComponent("frame.jpg.meta.json")
        let authorization = store()
        try authorization.addRoot(root)
        try authorization.setEnabled(true)
        let facade = MCPAutomationFacade(authorizationStore: authorization)
        var metadata = IPTCMetadata()
        metadata.imageSuppliers = [.init(identifier: "agency:1", name: "News, North"), .init(name: "Second")]
        metadata.locationsCreated = [.init(identifiers: ["place:1"], city: "Oslo", latitude: 59.9, longitude: 10.7)]
        metadata.locationsShown = []
        metadata.creatorContactInfo = .init(addressLines: ["First", "Second"], emails: ["news@example.test"])
        metadata.mediaTopics = [.init(termIdentifier: "urn:topic:1", name: "Topic")]
        metadata.genres = []
        let encoded = try JSONEncoder().encode(metadata)
        let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let expected = try #require(JSONDecoder().decode(MCPJSONValue.self, from: encoded).objectValue)
        func write(_ fields: [String: Any]) throws {
            try JSONSerialization.data(withJSONObject: [
                "schemaVersion": 1, "sourceFile": "frame.jpg", "pendingChanges": true, "metadata": fields,
            ]).write(to: sidecar)
        }
        try write(object)
        let fields = try #require(facade.inspectAppPhotoDraft(path: photo.path).objectValue?["fields"]?.objectValue)
        for key in ["imageSuppliers", "locationsCreated", "locationsShown", "creatorContactInfo", "mediaTopics", "genres"] {
            #expect(fields[key] == expected[key])
        }
        try write(["imageSuppliers": NSNull(), "creatorContactInfo": [:], "locationsShown": []])
        let cleared = try #require(facade.inspectAppPhotoDraft(path: photo.path).objectValue?["fields"]?.objectValue)
        #expect(cleared["imageSuppliers"] == nil)
        #expect(cleared["creatorContactInfo"] == .object([:]))
        #expect(cleared["locationsShown"] == .array([]))
        try write(["imageSuppliers": [["name": "Agency", "privateExtension": "secret"]]])
        let filtered = try #require(facade.inspectAppPhotoDraft(path: photo.path).objectValue?["fields"]?.objectValue)
        #expect(filtered["imageSuppliers"] == .array([.object(["name": .string("Agency")])]))

        let invalid: [[String: Any]] = [
            ["imageSuppliers": "flattened"], ["imageSuppliers": [["name": 1]]],
            ["locationsShown": [["latitude": true]]], ["locationsCreated": [["longitude": "10.7"]]],
            ["creatorContactInfo": ["emails": [1]]], ["creatorContactInfo": []],
            ["mediaTopics": [["name": "missing identifier"]]], ["genres": [["termIdentifier": NSNull()]]],
            ["imageSuppliers": Array(repeating: ["name": "a"], count: 129)],
            ["locationsShown": [["identifiers": Array(repeating: "a", count: 129)]]],
            ["creatorContactInfo": ["emails": [String(repeating: "ø", count: 513)]]],
            ["imageSuppliers": [["name": String(repeating: "ø", count: 16_385)]]],
            ["description": String(repeating: "a", count: 32_768),
             "imageSuppliers": [["name": String(repeating: "b", count: 32_768), "identifier": "overflow"]]],
        ]
        for fields in invalid {
            try write(fields)
            #expect(throws: MCPAutomationReadError.unreadableDraft) {
                _ = try facade.inspectAppPhotoDraft(path: photo.path)
            }
            let lease = try MCPProcessReservation.acquirePhoto(photo)
            lease.release()
        }
    }

    @Test("Draft Title alternatives preserve order, clears, and Headline independently")
    func inspectsLocalizedDraftTitles() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = root.appendingPathComponent("frame.jpg")
        try Data("image".utf8).write(to: photo)
        let folder = root.appendingPathComponent(".photo_metadata", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let sidecar = folder.appendingPathComponent("frame.jpg.meta.json")
        let authorization = store()
        try authorization.addRoot(root)
        try authorization.setEnabled(true)
        let facade = MCPAutomationFacade(authorizationStore: authorization)
        let titles = [LocalizedMetadataText(languageTag: "nb", value: "Norsk tittel"),
                      LocalizedMetadataText(languageTag: "x-default", value: "English title")]
        let encoded = try JSONEncoder().encode(titles)
        let alternatives = try JSONSerialization.jsonObject(with: encoded)
        for value in [alternatives, [], NSNull()] as [Any] {
            let record: [String: Any] = [
                "schemaVersion": 1, "sourceFile": "frame.jpg", "pendingChanges": true,
                "metadata": ["title": "Independent headline", "localizedTitles": value],
            ]
            try JSONSerialization.data(withJSONObject: record).write(to: sidecar)
            let fields = try #require(facade.inspectAppPhotoDraft(path: photo.path).objectValue?["fields"]?.objectValue)
            #expect(fields["title"] == .string("Independent headline"))
            if value is NSNull {
                #expect(fields["localizedTitles"] == nil)
            } else {
                let expected = try JSONDecoder().decode(MCPJSONValue.self, from: JSONSerialization.data(withJSONObject: value))
                #expect(fields["localizedTitles"] == expected)
            }
        }
        let invalidTitles: [Any] = [
            Array(repeating: ["languageTag": "en", "value": "title"], count: 129),
            [["languageTag": String(repeating: "n", count: 1_025), "value": "title"]],
            [["languageTag": "en", "value": String(repeating: "ø", count: 16_385)]],
            Array(repeating: ["languageTag": "en", "value": String(repeating: "a", count: 32_768)], count: 2),
        ]
        for value in invalidTitles {
            let record: [String: Any] = [
                "schemaVersion": 1, "sourceFile": "frame.jpg", "pendingChanges": true,
                "metadata": ["localizedTitles": value],
            ]
            try JSONSerialization.data(withJSONObject: record).write(to: sidecar)
            #expect(throws: MCPAutomationReadError.unreadableDraft) {
                _ = try facade.inspectAppPhotoDraft(path: photo.path)
            }
        }
    }

    @Test("Draft reads refuse coerced headers and malformed localized Title", arguments: [
        #"{"schemaVersion":true,"pendingChanges":true,"metadata":{}}"#,
        #"{"schemaVersion":1,"pendingChanges":1,"metadata":{}}"#,
        #"{"schemaVersion":"1","pendingChanges":true,"metadata":{}}"#,
        #"{"version":true,"pendingChanges":true,"metadata":{}}"#,
        #"{"schemaVersion":1,"pendingChanges":true,"metadata":{"localizedTitles":[{"languageTag":"en","value":7}]}}"#,
        #"{"schemaVersion":1,"pendingChanges":true,"metadata":{"localizedTitles":[{"value":"missing language"}]}}"#,
        #"{"schemaVersion":1,"pendingChanges":true,"metadata":{"localizedTitles":"invalid"}}"#,
    ])
    func refusesMalformedDraftTypes(record: String) throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = root.appendingPathComponent("frame.jpg")
        try Data("image".utf8).write(to: photo)
        let folder = root.appendingPathComponent(".photo_metadata", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let sidecar = folder.appendingPathComponent("frame.jpg.meta.json")
        let authorization = store()
        try authorization.addRoot(root)
        try authorization.setEnabled(true)
        let facade = MCPAutomationFacade(authorizationStore: authorization)
        var object = try #require(JSONSerialization.jsonObject(with: Data(record.utf8)) as? [String: Any])
        object["sourceFile"] = "frame.jpg"
        try JSONSerialization.data(withJSONObject: object).write(to: sidecar)
        #expect(throws: MCPAutomationReadError.unreadableDraft) {
            _ = try facade.inspectAppPhotoDraft(path: photo.path)
        }
        let lease = try MCPProcessReservation.acquirePhoto(photo)
        lease.release()
    }

    @Test("Revision tokens detect an in-place rewrite of identical bytes after modification time is restored")
    func detectsRestoredModificationTime() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = root.appendingPathComponent("frame.jpg")
        try Data("first".utf8).write(to: photo)
        let authorization = store()
        try authorization.addRoot(root)
        try authorization.setEnabled(true)
        let facade = MCPAutomationFacade(authorizationStore: authorization)
        let first = try #require(facade.inspectPhotoRevision(path: photo.path).objectValue)
        var original = stat()
        #expect(Darwin.lstat(photo.path, &original) == 0)

        let descriptor = Darwin.open(photo.path, O_WRONLY)
        #expect(descriptor >= 0)
        defer { if descriptor >= 0 { _ = Darwin.close(descriptor) } }
        Darwin.usleep(2_000)
        let replacement = Array("first".utf8)
        #expect(replacement.withUnsafeBytes { Darwin.pwrite(descriptor, $0.baseAddress, replacement.count, 0) } == replacement.count)
        var times = [original.st_atimespec, original.st_mtimespec]
        #expect(times.withUnsafeMutableBufferPointer {
            Darwin.utimensat(AT_FDCWD, photo.path, $0.baseAddress, 0)
        } == 0)
        var rewritten = stat()
        #expect(Darwin.lstat(photo.path, &rewritten) == 0)
        #expect(original.st_ino == rewritten.st_ino)
        #expect(original.st_size == rewritten.st_size)
        #expect(original.st_mtimespec.tv_sec == rewritten.st_mtimespec.tv_sec)
        #expect(original.st_mtimespec.tv_nsec == rewritten.st_mtimespec.tv_nsec)
        #expect(original.st_ctimespec.tv_sec != rewritten.st_ctimespec.tv_sec
            || original.st_ctimespec.tv_nsec != rewritten.st_ctimespec.tv_nsec)
        let second = try #require(facade.inspectPhotoRevision(path: photo.path).objectValue)
        #expect(second["sourceRevision"] != first["sourceRevision"])
    }

    @Test("An earlier carrier change prevents publishing combined photo evidence")
    func refusesCrossCarrierChange() throws {
        for carrier in ["source", "xmp", "app", "new-xmp"] {
            let root = try temporaryFolder()
            defer { try? FileManager.default.removeItem(at: root) }
            let photo = root.appendingPathComponent("frame.jpg")
            let xmp = root.appendingPathComponent("frame.xmp")
            let privateFolder = root.appendingPathComponent(".photo_metadata", isDirectory: true)
            let app = privateFolder.appendingPathComponent("frame.jpg.meta.json")
            try Data("image-one".utf8).write(to: photo)
            try Data("xmp-one".utf8).write(to: xmp)
            try FileManager.default.createDirectory(at: privateFolder, withIntermediateDirectories: false)
            try Data(#"{"schemaVersion":1,"sourceFile":"frame.jpg","pendingChanges":false,"metadata":{"title":"one"}}"#.utf8)
                .write(to: app)
            if carrier == "new-xmp" { try FileManager.default.removeItem(at: xmp) }
            let authorization = store()
            try authorization.addRoot(root)
            try authorization.setEnabled(true)
            let facade = MCPAutomationFacade(authorizationStore: authorization) {
                let target = switch carrier {
                case "source": photo
                case "app": app
                default: xmp
                }
                try? Data("changed-at-checkpoint".utf8).write(to: target)
            }
            #expect(throws: MCPAutomationReadError.photoChanged) {
                _ = try facade.inspectAppPhotoDraft(path: photo.path)
            }
        }
    }

    @Test("Revision inspection binds source, XMP, and owned JSON changes to separate opaque tokens")
    func inspectsPhotoRevision() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = root.appendingPathComponent("frame.jpg")
        let xmp = root.appendingPathComponent("frame.xmp")
        let privateFolder = root.appendingPathComponent(".photo_metadata", isDirectory: true)
        try FileManager.default.createDirectory(at: privateFolder, withIntermediateDirectories: false)
        let app = privateFolder.appendingPathComponent("frame.jpg.meta.json")
        try Data("photo-a".utf8).write(to: photo)
        let store = store()
        try store.addRoot(root)
        try store.setEnabled(true)
        let facade = MCPAutomationFacade(authorizationStore: store)

        let first = try #require(facade.inspectPhotoRevision(path: photo.path).objectValue)
        #expect(first["appSidecarPresent"] == .bool(false))
        #expect(first["appSidecarDraftState"] == .string("absent"))
        #expect(first["xmpSidecarPresent"] == .bool(false))
        #expect(first["sourceRevision"]?.stringValue?.count == 64)
        let session = MCPServerSession(authorizationStore: store)
        _ = session.response(forLine: Data(
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#.utf8
        ))
        _ = session.response(forLine: Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
        let protocolLine = #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"inspect_photo_revision","arguments":{"path":"\#(photo.path)"}}}"#
        let protocolResponse = try #require(session.response(forLine: Data(protocolLine.utf8)))
        let protocolResult = try #require((try json(protocolResponse))["result"] as? [String: Any])
        let structured = try #require(protocolResult["structuredContent"] as? [String: Any])
        #expect(protocolResult["isError"] as? Bool == false)
        #expect(structured["sourceRevision"] as? String == first["sourceRevision"]?.stringValue)
        try Data("<xmp>one</xmp>".utf8).write(to: xmp)
        let second = try #require(facade.inspectPhotoRevision(path: photo.path).objectValue)
        #expect(second["sourceRevision"] == first["sourceRevision"])
        #expect(second["xmpSidecarRevision"] != first["xmpSidecarRevision"])
        try Data(#"{"schemaVersion":1,"sourceFile":"frame.jpg","pendingChanges":true,"metadata":{"description":"private caption"}}"#.utf8)
            .write(to: app)
        let third = try #require(facade.inspectPhotoRevision(path: photo.path).objectValue)
        #expect(third["appSidecarPresent"] == .bool(true))
        #expect(third["appSidecarDraftState"] == .string("pending"))
        #expect(third["appSidecarRevision"] != second["appSidecarRevision"])
        #expect(!String(describing: third).contains("private caption"))
        try Data("photo-b".utf8).write(to: photo)
        let fourth = try #require(facade.inspectPhotoRevision(path: photo.path).objectValue)
        #expect(fourth["sourceRevision"] != third["sourceRevision"])
        #expect(fourth["appSidecarRevision"] == third["appSidecarRevision"])
        let replaced = root.appendingPathComponent("replaced.jpg")
        try FileManager.default.moveItem(at: photo, to: replaced)
        try Data("photo-b".utf8).write(to: photo)
        let fifth = try #require(facade.inspectPhotoRevision(path: photo.path).objectValue)
        #expect(fifth["sourceRevision"] != fourth["sourceRevision"])
        #expect(fifth["appSidecarRevision"] == fourth["appSidecarRevision"])
    }

    @Test("Parsed snapshot publication retains the photo lease and releases it after success or failure",
          arguments: [false, true])
    func parsedPublicationLease(parserFails: Bool) throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = root.appendingPathComponent("frame.jpg")
        try Data("source".utf8).write(to: photo)
        let store = store()
        try store.addRoot(root)
        try store.setEnabled(true)
        let facade = MCPAutomationFacade(authorizationStore: store)
        let parse = {
            try facade.withPhotoSnapshot(path: photo.path) { snapshot in
                #expect(throws: (any Error).self) { try MCPProcessReservation.acquirePhoto(photo) }
                #expect(snapshot.sourceBytes == Data("source".utf8))
                if parserFails { throw MCPAutomationReadError.unreadableDraft }
                return "parsed"
            }
        }
        if parserFails {
            #expect(throws: MCPAutomationReadError.self) { try parse() }
        } else {
            #expect(try parse() == "parsed")
        }
        let lease = try MCPProcessReservation.acquirePhoto(photo)
        lease.release()
    }

    @Test("Changes during parsing refuse provisional results",
          arguments: ["source", "xmp", "new-xmp", "app", "new-app", "authorization", "ancestor"])
    func parsedPublicationRevalidation(change: String) throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let photo = folder.appendingPathComponent("frame.jpg")
        let xmp = folder.appendingPathComponent("frame.xmp")
        let appFolder = folder.appendingPathComponent(".photo_metadata")
        let app = appFolder.appendingPathComponent("frame.jpg.meta.json")
        try Data("source".utf8).write(to: photo)
        if change == "xmp" { try Data("xmp".utf8).write(to: xmp) }
        let draft = Data("{\"schemaVersion\":1,\"sourceFile\":\"frame.jpg\",\"pendingChanges\":true,\"metadata\":{}}".utf8)
        if change == "app" {
            try FileManager.default.createDirectory(at: appFolder, withIntermediateDirectories: false)
            try draft.write(to: app)
        }
        let store = store()
        try store.addRoot(root)
        try store.setEnabled(true)
        let facade = MCPAutomationFacade(authorizationStore: store)
        #expect(throws: (any Error).self) {
            try facade.withPhotoSnapshot(path: photo.path) { _ in
                switch change {
                case "source": try Data("changed".utf8).write(to: photo)
                case "xmp", "new-xmp": try Data("changed".utf8).write(to: xmp)
                case "app": try Data("changed".utf8).write(to: app)
                case "new-app":
                    try FileManager.default.createDirectory(at: appFolder, withIntermediateDirectories: false)
                    try draft.write(to: app)
                case "authorization": try store.setEnabled(false)
                default:
                    try FileManager.default.moveItem(at: folder, to: root.appendingPathComponent("moved"))
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                    try Data("source".utf8).write(to: photo)
                }
                return "must not be published"
            }
        }
        let lease = try MCPProcessReservation.acquirePhoto(photo)
        lease.release()
    }

    @Test("Parser snapshots retain exact carrier bytes and matching revisions", arguments: ["current", "legacy", "foreign", "absent"])
    func capturesImmutableParserInput(carrier: String) throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = root.appendingPathComponent("frame.jpg")
        let xmp = root.appendingPathComponent("frame.xmp")
        let source = Data([0, 255, 1, 2, 3])
        let xmpData = Data("<xmp>exact Unicode: æøå</xmp>".utf8)
        try source.write(to: photo)
        let sourceDate = Date(timeIntervalSince1970: 1_700_000_000)
        let xmpDate = sourceDate.addingTimeInterval(10)
        try FileManager.default.setAttributes([.modificationDate: sourceDate], ofItemAtPath: photo.path)
        if carrier != "absent" {
            try xmpData.write(to: xmp)
            try FileManager.default.setAttributes([.modificationDate: xmpDate], ofItemAtPath: xmp.path)
        }
        let owned = carrier == "current" || carrier == "legacy"
        let owner = owned ? "frame.jpg" : "other.jpg"
        let draft = Data("{\"schemaVersion\":1,\"sourceFile\":\"\(owner)\",\"pendingChanges\":true,\"metadata\":{\"caption\":\"exact\"}}".utf8)
        if carrier != "absent" {
            let folder = root.appendingPathComponent(".photo_metadata")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try draft.write(to: folder.appendingPathComponent(carrier == "current" ? "frame.jpg.meta.json" : "frame.meta.json"))
        }
        let store = store()
        try store.addRoot(root)
        try store.setEnabled(true)
        let facade = MCPAutomationFacade(authorizationStore: store)
        let snapshot = try facade.capturePhotoSnapshot(path: photo.path)
        let revision = try #require(facade.inspectPhotoRevision(path: photo.path).objectValue)
        #expect(snapshot.sourceBytes == source)
        #expect(snapshot.xmpBytes == (carrier == "absent" ? nil : xmpData))
        #expect(snapshot.appSidecarBytes == (owned ? draft : nil))
        #expect(revision["sourceRevision"] == .string(snapshot.sourceRevision))
        #expect(revision["xmpSidecarRevision"] == .string(snapshot.xmpSidecarRevision))
        #expect(revision["appSidecarRevision"] == .string(snapshot.appSidecarRevision))
        #expect(snapshot.sourceModificationDate == sourceDate)
        #expect(snapshot.xmpModificationDate == (carrier == "absent" ? nil : xmpDate))
        try Data("replacement".utf8).write(to: photo)
        #expect(snapshot.sourceBytes == source)
        let lease = try MCPProcessReservation.acquirePhoto(photo)
        lease.release()
    }

    @Test("Parser snapshots distinguish empty carriers from absent carriers", arguments: [0, Int(MCPPhotoCarrierSnapshot.maximumXMPBytes)])
    func admitsBoundedParserInput(xmpSize: Int) throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = root.appendingPathComponent("frame.jpg")
        let xmp = root.appendingPathComponent("frame.xmp")
        try Data().write(to: photo)
        let bytes = Data(repeating: 32, count: xmpSize)
        try bytes.write(to: xmp)
        let store = store()
        try store.addRoot(root)
        try store.setEnabled(true)
        let facade = MCPAutomationFacade(authorizationStore: store)
        let present = try facade.capturePhotoSnapshot(path: photo.path)
        #expect(present.sourceBytes.isEmpty)
        #expect(present.xmpBytes == bytes)
        #expect(present.xmpModificationDate != nil)
        try FileManager.default.removeItem(at: xmp)
        let absent = try facade.capturePhotoSnapshot(path: photo.path)
        #expect(absent.xmpBytes == nil)
        #expect(absent.xmpSidecarRevision != present.xmpSidecarRevision)
    }

    @Test("Parser snapshots refuse oversized source and XMP before allocating their bytes", arguments: ["source", "xmp"])
    func refusesOversizedParserInput(carrier: String) throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = root.appendingPathComponent("frame.jpg")
        try Data("photo".utf8).write(to: photo)
        let oversized = carrier == "source" ? photo : root.appendingPathComponent("frame.xmp")
        if carrier == "xmp" { try Data().write(to: oversized) }
        let handle = try FileHandle(forWritingTo: oversized)
        try handle.truncate(atOffset: UInt64(carrier == "source"
            ? MCPPhotoCarrierSnapshot.maximumSourceBytes + 1
            : MCPPhotoCarrierSnapshot.maximumXMPBytes + 1))
        try handle.close()
        let store = store()
        try store.addRoot(root)
        try store.setEnabled(true)
        #expect(throws: MCPAutomationReadError.unsafeCarrier) {
            _ = try MCPAutomationFacade(authorizationStore: store).capturePhotoSnapshot(path: photo.path)
        }
        if carrier == "xmp" {
            // Revision-only inspection still streams carriers beyond the parser retention cap.
            #expect(try MCPAutomationFacade(authorizationStore: store)
                .inspectPhotoRevision(path: photo.path).objectValue?["xmpSidecarPresent"] == .bool(true))
        }
        let lease = try MCPProcessReservation.acquirePhoto(photo)
        lease.release()
    }

    @Test("Parser snapshots refuse a changed carrier or revoked authorization before publication", arguments: ["source", "xmp", "app", "authorization", "regranted"])
    func refusesChangedParserSnapshot(carrier: String) throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = root.appendingPathComponent("frame.jpg")
        let xmp = root.appendingPathComponent("frame.xmp")
        let folder = root.appendingPathComponent(".photo_metadata")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let app = folder.appendingPathComponent("frame.jpg.meta.json")
        try Data("photo".utf8).write(to: photo)
        try Data("xmp".utf8).write(to: xmp)
        try Data(#"{"schemaVersion":1,"sourceFile":"frame.jpg","pendingChanges":true,"metadata":{}}"#.utf8).write(to: app)
        let store = store()
        try store.addRoot(root)
        try store.setEnabled(true)
        let facade = MCPAutomationFacade(authorizationStore: store, onCaptureCheckpoint: {
            do {
                if carrier == "authorization" { try store.setEnabled(false) }
                else if carrier == "regranted" { try store.setEnabled(false); try store.setEnabled(true) }
                else { try Data("changed".utf8).write(to: carrier == "source" ? photo : carrier == "xmp" ? xmp : app) }
            } catch { Issue.record("Could not inject snapshot change: \(error)") }
        })
        if carrier == "authorization" {
            #expect(throws: MCPAuthorizationError.disabled) { _ = try facade.capturePhotoSnapshot(path: photo.path) }
        } else if carrier == "regranted" {
            #expect(throws: MCPAuthorizationError.rootChanged) { _ = try facade.capturePhotoSnapshot(path: photo.path) }
        } else {
            #expect(throws: MCPAutomationReadError.photoChanged) { _ = try facade.capturePhotoSnapshot(path: photo.path) }
        }
        let lease = try MCPProcessReservation.acquirePhoto(photo)
        lease.release()
    }

    @Test("Owned sidecar state is bounded, and two owned naming generations are refused")
    func inspectsOwnedDraftStateAndRejectsAmbiguousCarriers() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = root.appendingPathComponent("frame.jpg")
        let privateFolder = root.appendingPathComponent(".photo_metadata", isDirectory: true)
        try FileManager.default.createDirectory(at: privateFolder, withIntermediateDirectories: false)
        let current = privateFolder.appendingPathComponent("frame.jpg.meta.json")
        let legacy = privateFolder.appendingPathComponent("frame.meta.json")
        try Data("pixels".utf8).write(to: photo)
        let store = store()
        try store.addRoot(root)
        try store.setEnabled(true)
        let facade = MCPAutomationFacade(authorizationStore: store)

        try Data(#"{"schemaVersion":1,"sourceFile":"frame.jpg","pendingChanges":false}"#.utf8).write(to: current)
        let saved = try #require(facade.inspectPhotoRevision(path: photo.path).objectValue)
        #expect(saved["appSidecarDraftState"] == .string("saved"))
        try Data(#"{"version":1,"sourceFile":"frame.jpg","pendingChanges":false,"orientationDraft":{}}"#.utf8).write(to: current)
        let orientationDraft = try #require(facade.inspectPhotoRevision(path: photo.path).objectValue)
        #expect(orientationDraft["appSidecarDraftState"] == .string("pending"))
        try Data(#"{"schemaVersion":2,"sourceFile":"frame.jpg","pendingChanges":true}"#.utf8).write(to: current)
        let newer = try #require(facade.inspectPhotoRevision(path: photo.path).objectValue)
        #expect(newer["appSidecarDraftState"] == .string("unsupported-schema"))
        try Data(#"{"schemaVersion":1,"sourceFile":"other.jpg","pendingChanges":true}"#.utf8).write(to: legacy)
        let foreign = try #require(facade.inspectPhotoRevision(path: photo.path).objectValue)
        #expect(foreign["appSidecarDraftState"] == .string("unsupported-schema"))
        try Data(#"{"schemaVersion":1,"sourceFile":"frame.jpg","pendingChanges":true}"#.utf8).write(to: legacy)
        #expect(throws: MCPAutomationReadError.unsafeCarrier) {
            _ = try facade.inspectPhotoRevision(path: photo.path)
        }
    }

    @Test("Revision inspection refuses busy photos and unrelated or linked metadata carriers")
    func refusesUnsafeRevisionInspection() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = root.appendingPathComponent("frame.jpg")
        let xmp = root.appendingPathComponent("frame.xmp")
        let privateFolder = root.appendingPathComponent(".photo_metadata", isDirectory: true)
        try FileManager.default.createDirectory(at: privateFolder, withIntermediateDirectories: false)
        let app = privateFolder.appendingPathComponent("frame.jpg.meta.json")
        try Data("photo".utf8).write(to: photo)
        let store = store()
        try store.addRoot(root)
        try store.setEnabled(true)
        let facade = MCPAutomationFacade(authorizationStore: store)
        let lease = try MCPProcessReservation.acquirePhoto(photo)
        #expect(throws: MCPProcessReservationError.busy) {
            _ = try facade.inspectPhotoRevision(path: photo.path)
        }
        lease.release()
        try Data(#"{"sourceFile":"different.jpg"}"#.utf8).write(to: app)
        #expect(throws: MCPAutomationReadError.unsafeCarrier) {
            _ = try facade.inspectPhotoRevision(path: photo.path)
        }
        try FileManager.default.removeItem(at: app)
        try FileManager.default.createSymbolicLink(at: xmp, withDestinationURL: photo)
        #expect(throws: MCPAutomationReadError.unsafeCarrier) {
            _ = try facade.inspectPhotoRevision(path: photo.path)
        }
    }

    @Test("FIFO sidecars are refused without waiting for a writer", arguments: ["xmp", "current", "legacy"])
    func refusesFIFOWithoutBlocking(carrier: String) throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = root.appendingPathComponent("frame.jpg")
        try Data("photo".utf8).write(to: photo)
        let privateFolder = root.appendingPathComponent(".photo_metadata", isDirectory: true)
        try FileManager.default.createDirectory(at: privateFolder, withIntermediateDirectories: false)
        let fifo = carrier == "xmp" ? root.appendingPathComponent("frame.xmp")
            : privateFolder.appendingPathComponent(carrier == "current" ? "frame.jpg.meta.json" : "frame.meta.json")
        try #require(Darwin.mkfifo(fifo.path, 0o600) == 0)
        let authorization = store()
        try authorization.addRoot(root)
        try authorization.setEnabled(true)
        let facade = MCPAutomationFacade(authorizationStore: authorization)
        let completed = DispatchSemaphore(value: 0)
        let outcome = DataBox()
        DispatchQueue.global().async {
            defer { completed.signal() }
            do {
                _ = try facade.inspectPhotoRevision(path: photo.path)
                outcome.write(Data("unexpected-success".utf8))
            } catch MCPAutomationReadError.unsafeCarrier {
                outcome.write(Data("unsafe-carrier".utf8))
            } catch {
                outcome.write(Data("unexpected-error".utf8))
            }
        }
        let finishedWithoutWriter = completed.wait(timeout: .now() + 2) == .success
        #expect(finishedWithoutWriter)
        if !finishedWithoutWriter {
            // Unblock the old implementation so a regression fails instead of hanging the suite.
            let rescue = Darwin.open(fifo.path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
            defer { if rescue >= 0 { _ = Darwin.close(rescue) } }
            try #require(completed.wait(timeout: .now() + 2) == .success)
        }
        #expect(outcome.read() == Data("unsafe-carrier".utf8))
        try FileManager.default.removeItem(at: fifo)
        // The refusal must also release the shared photo lease for the next request.
        #expect(try facade.inspectPhotoRevision(path: photo.path).objectValue?["appSidecarDraftState"] == .string("absent"))
    }

    @Test("Carrier streaming accepts short chunks and limits each read to the captured length")
    func boundedCarrierShortReads() throws {
        var remaining = 1_048_579
        var consumed = 0
        var requests: [Int] = []
        try MCPBoundedCarrierReader.read(byteCount: Int64(remaining), readChunk: { requested in
            requests.append(requested)
            let count = min(remaining, min(requested, 524_288))
            remaining -= count
            return Data(repeating: 42, count: count)
        }, consume: { consumed += $0.count })
        #expect(consumed == 1_048_579)
        #expect(requests == [1_048_576, 524_291, 3, 1])
    }

    @Test("Carrier growth is bounded to one probe byte and never consumed as evidence")
    func boundedCarrierGrowth() throws {
        var requestedBytes = 0
        var consumed = 0
        #expect(throws: MCPAutomationReadError.photoChanged) {
            try MCPBoundedCarrierReader.read(byteCount: 3, readChunk: { requested in
                requestedBytes += requested
                // Models a writer that always supplies more bytes, never EOF.
                return Data(repeating: 42, count: requested)
            }, consume: { consumed += $0.count })
        }
        #expect(requestedBytes == 4)
        #expect(consumed == 3)
    }

    @Test("Carrier truncation and invalid sizes refuse evidence")
    func boundedCarrierTruncation() throws {
        #expect(throws: MCPAutomationReadError.photoChanged) {
            try MCPBoundedCarrierReader.read(byteCount: 1, readChunk: { _ in nil }, consume: { _ in
                Issue.record("A truncated carrier must not publish bytes")
            })
        }
        #expect(throws: MCPAutomationReadError.unsafeCarrier) {
            try MCPBoundedCarrierReader.read(byteCount: -1, readChunk: { _ in
                Issue.record("An invalid captured size must not read")
                return nil
            }, consume: { _ in })
        }
        try MCPBoundedCarrierReader.read(byteCount: 0, readChunk: { requested in
            #expect(requested == 1)
            return nil
        }, consume: { _ in Issue.record("An empty carrier must not publish bytes") })
    }

    @Test("Nested photo and carriers are read from the granted root; linked private storage is refused")
    func anchoredNestedRevisionInspection() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let nested = root.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        let photo = nested.appendingPathComponent("frame.jpg")
        let xmp = nested.appendingPathComponent("frame.xmp")
        try Data("pixels".utf8).write(to: photo)
        try Data("sidecar".utf8).write(to: xmp)
        let store = store()
        try store.addRoot(root)
        try store.setEnabled(true)
        let facade = MCPAutomationFacade(authorizationStore: store)
        let first = try #require(facade.inspectPhotoRevision(path: photo.path).objectValue)
        #expect(first["xmpSidecarPresent"] == .bool(true))
        #expect(first["appSidecarPresent"] == .bool(false))

        let outside = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: outside) }
        let linkedPrivate = nested.appendingPathComponent(".photo_metadata", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linkedPrivate, withDestinationURL: outside)
        #expect(throws: MCPAutomationReadError.unsafeCarrier) {
            _ = try facade.inspectPhotoRevision(path: photo.path)
        }
    }

    @Test("Retargeting a nested ancestor during carrier capture refuses publication")
    func refusesRetargetedPhotoAncestor() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let parent = root.appendingPathComponent("case", isDirectory: true)
        let nested = parent.appendingPathComponent("selection", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let photo = nested.appendingPathComponent("frame.jpg")
        let xmp = nested.appendingPathComponent("frame.xmp")
        try Data("original photo".utf8).write(to: photo)
        try Data("original sidecar".utf8).write(to: xmp)
        let authorization = store()
        try authorization.addRoot(root)
        try authorization.setEnabled(true)
        let stable = MCPAutomationFacade(authorizationStore: authorization)
        let before = try #require(stable.inspectPhotoRevision(path: photo.path).objectValue)

        let relocated = root.appendingPathComponent("relocated", isDirectory: true)
        let replacement = parent.appendingPathComponent("selection", isDirectory: true)
        let racing = MCPAutomationFacade(authorizationStore: authorization) {
            try! FileManager.default.moveItem(at: nested, to: relocated)
            try! FileManager.default.createDirectory(at: replacement, withIntermediateDirectories: false)
            try! Data("replacement photo".utf8).write(to: replacement.appendingPathComponent("frame.jpg"))
        }
        #expect(throws: MCPAutomationReadError.photoChanged) {
            _ = try racing.inspectPhotoRevision(path: photo.path)
        }
        try FileManager.default.removeItem(at: replacement)
        try FileManager.default.moveItem(at: relocated, to: nested)
        let after = try #require(stable.inspectPhotoRevision(path: photo.path).objectValue)
        #expect(after["sourceRevision"] == before["sourceRevision"])
        #expect(after["xmpSidecarRevision"] == before["xmpSidecarRevision"])
    }

    @Test("Format discovery uses the exact GUI admission catalog and does not claim universal embedded writes")
    func discoversInputFormats() throws {
        let session = MCPServerSession(authorizationStore: store())
        _ = session.response(forLine: Data(
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#.utf8
        ))
        _ = session.response(forLine: Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
        let response = try #require(session.response(forLine: Data(
            #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_supported_photo_formats","arguments":{}}}"#.utf8
        )))
        let result = try #require((try json(response))["result"] as? [String: Any])
        let structured = try #require(result["structuredContent"] as? [String: Any])
        #expect(Set(try #require(structured["inputExtensions"] as? [String])) == SupportedImageFormats.fileExtensions)
        #expect(Set(try #require(structured["rawSidecarExtensions"] as? [String])) == SupportedImageFormats.rawExtensions)
        #expect(structured["embeddedWriteSupport"] as? String == "format-and-carrier-dependent")
        #expect(result["isError"] as? Bool == false)
    }

    @Test("Field discovery is available while disabled and describes only implemented read contracts")
    func discoversEditorialFields() throws {
        let session = MCPServerSession(authorizationStore: store())
        _ = session.response(forLine: Data(
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#.utf8
        ))
        _ = session.response(forLine: Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
        let response = try #require(session.response(forLine: Data(
            #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_metadata_fields","arguments":{}}}"#.utf8
        )))
        let result = try #require((try json(response))["result"] as? [String: Any])
        #expect(result["isError"] as? Bool == false)
        let catalog = try #require(result["structuredContent"] as? [String: Any])
        let fields = try #require(catalog["fields"] as? [[String: Any]])
        let ids = try fields.map { try #require($0["id"] as? String) }
        #expect(ids == MCPEditorialFieldCatalog.fieldKeys.sorted())
        #expect(catalog["mutationToolsAvailable"] as? Bool == false)
        #expect(catalog["effectiveAbsentValue"] is NSNull)
        #expect(catalog["draftAbsentValue"] as? String == "omitted")
        #expect(catalog["embeddedWriteSupport"] as? String == "format-and-carrier-dependent")
        for field in fields {
            #expect((field["mutationOperations"] as? [String])?.isEmpty == true)
            #expect(field["readTools"] as? [String] == ["get_photo_metadata", "inspect_app_photo_draft"])
        }
        func schema(_ id: String) throws -> [String: Any] {
            try #require(fields.first { $0["id"] as? String == id }?["valueSchema"] as? [String: Any])
        }
        #expect(try schema("title")["type"] as? String == "string")
        #expect(try schema("urgency")["type"] as? String == "integer")
        #expect(try schema("latitude")["type"] as? String == "number")
        #expect(try schema("keywords")["type"] as? String == "array")
        let titleItem = try #require(try schema("localizedTitles")["items"] as? [String: Any])
        #expect(titleItem["required"] as? [String] == ["languageTag", "value"])
        let locationItem = try #require(try schema("locationsShown")["items"] as? [String: Any])
        let properties = try #require(locationItem["properties"] as? [String: [String: Any]])
        #expect(properties["latitude"]?["type"] as? String == "number")
        #expect(properties["identifiers"]?["type"] as? String == "array")
        #expect(locationItem["additionalProperties"] as? Bool == false)
        let termItem = try #require(try schema("mediaTopics")["items"] as? [String: Any])
        #expect(termItem["required"] as? [String] == ["termIdentifier"])
        #expect(try schema("creatorContactInfo")["type"] as? String == "object")
        #expect(!ids.contains("voiceMemoTranscript"))
        #expect(!ids.contains("cameraRaw"))
        #expect(response.count < MCPServerConstants.maximumToolResultBytes)

        let extra = try #require(session.response(forLine: Data(
            #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"list_metadata_fields","arguments":{"path":"/tmp"}}}"#.utf8
        )))
        let error = try #require((try json(extra))["result"] as? [String: Any])
        #expect(error["isError"] as? Bool == true)
        #expect((error["structuredContent"] as? [String: Any])?["code"] as? String == "invalid_arguments")
    }

    @Test("Malformed tool-call shapes and unknown names fail at the protocol boundary")
    func rejectsMalformedToolCalls() throws {
        let session = MCPServerSession(authorizationStore: store())
        _ = session.response(forLine: Data(
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#.utf8
        ))
        _ = session.response(forLine: Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
        for call in [
            #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"unknown","arguments":{}}}"#,
            #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"list_supported_photo_formats","arguments":[]}}"#,
            #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":""}}"#,
        ] {
            let response = try #require(session.response(forLine: Data(call.utf8)))
            #expect((try json(response)["error"] as? [String: Any])?["code"] as? Int == -32602)
        }
        let extra = try #require(session.response(forLine: Data(
            #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"list_supported_photo_formats","arguments":{"path":"/tmp"}}}"#.utf8
        )))
        let result = try #require((try json(extra))["result"] as? [String: Any])
        #expect(result["isError"] as? Bool == true)
        #expect((result["structuredContent"] as? [String: Any])?["code"] as? String == "invalid_arguments")
    }

    @Test("Malformed input, lifecycle misuse, unsupported methods, and notifications follow JSON-RPC")
    func protocolErrorsAndNotifications() throws {
        let session = MCPServerSession(authorizationStore: store())
        let malformed = try #require(session.response(forLine: Data("{".utf8)))
        #expect((try json(malformed)["error"] as? [String: Any])?["code"] as? Int == -32700)
        let earlyList = try #require(session.response(forLine: Data(
            #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8
        )))
        #expect((try json(earlyList)["error"] as? [String: Any])?["code"] as? Int == -32002)
        let unknown = try #require(session.response(forLine: Data(
            #"{"jsonrpc":"2.0","id":2,"method":"unknown"}"#.utf8
        )))
        #expect((try json(unknown)["error"] as? [String: Any])?["code"] as? Int == -32601)
        #expect(session.response(forLine: Data(#"{"jsonrpc":"2.0","method":"notifications/cancelled"}"#.utf8)) == nil)
    }

    @Test("Valid JSON with invalid request shapes is distinct from malformed JSON")
    func invalidEnvelopesAreNotParseErrors() throws {
        let session = MCPServerSession(authorizationStore: store())
        for request in [
            "[]", "null", "true", "42", #""request""#,
            #"{"jsonrpc":"2.0","id":true,"method":"ping"}"#,
            #"{"jsonrpc":"2.0","id":1.5,"method":"ping"}"#,
            #"{"jsonrpc":"2.0","id":{},"method":"ping"}"#,
            #"{"jsonrpc":2,"id":1,"method":"ping"}"#,
            #"{"jsonrpc":"2.0","id":1,"method":42}"#,
        ] {
            let response = try #require(session.response(forLine: Data(request.utf8)))
            #expect((try json(response)["error"] as? [String: Any])?["code"] as? Int == -32600)
        }
        for request in ["{", "[}", "{\"jsonrpc\":"] {
            let response = try #require(session.response(forLine: Data(request.utf8)))
            #expect((try json(response)["error"] as? [String: Any])?["code"] as? Int == -32700)
        }
        let wrongMethod = try #require(session.response(forLine: Data(
            #"{"jsonrpc":"2.0","id":"correlation","method":42}"#.utf8
        )))
        #expect(try json(wrongMethod)["id"] as? String == "correlation")
    }

    @Test("Explicit null IDs and malformed initialized notifications cannot finish initialization")
    func invalidNotificationsDoNotAdvanceLifecycle() throws {
        let session = MCPServerSession(authorizationStore: store())
        _ = session.response(forLine: Data(
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#.utf8
        ))
        let nullID = try #require(session.response(forLine: Data(
            #"{"jsonrpc":"2.0","id":null,"method":"notifications/initialized"}"#.utf8
        )))
        #expect((try json(nullID)["error"] as? [String: Any])?["code"] as? Int == -32600)
        for params in ["null", "[]", "true", "42", #""invalid""#] {
            #expect(session.response(forLine: Data(
                "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\",\"params\":\(params)}".utf8
            )) == nil)
        }
        let earlyList = try #require(session.response(forLine: Data(
            #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#.utf8
        )))
        #expect((try json(earlyList)["error"] as? [String: Any])?["code"] as? Int == -32002)
        #expect(session.response(forLine: Data(
            #"{"jsonrpc":"2.0","method":"notifications/initialized","params":{}}"#.utf8
        )) == nil)
        let list = try #require(session.response(forLine: Data(
            #"{"jsonrpc":"2.0","id":3,"method":"tools/list"}"#.utf8
        )))
        #expect(try json(list)["result"] != nil)
        for params in ["null", "[]", "true", "42"] {
            let response = try #require(session.response(forLine: Data(
                "{\"jsonrpc\":\"2.0\",\"id\":\"params\",\"method\":\"ping\",\"params\":\(params)}".utf8
            )))
            #expect(try json(response)["id"] as? String == "params")
            #expect((try json(response)["error"] as? [String: Any])?["code"] as? Int == -32602)
        }
    }

    nonisolated private struct ResultTools: MCPToolServing {
        let result: MCPJSONValue
        func toolDefinitions(configuration: MCPAuthorizationConfiguration) -> [MCPJSONValue] { [] }
        func supportsTool(named name: String) -> Bool { true }
        func callTool(name: String, arguments: [String: MCPJSONValue]) -> MCPJSONValue { result }
    }

    @Test("Oversized and unencodable tool results produce bounded correlated errors")
    func resultEncodingFailuresRemainProtocolResponses() throws {
        for result in [MCPJSONValue.number(.infinity), .object([
            "text": .string(String(repeating: "x", count: MCPServerConstants.maximumMessageBytes)),
        ])] {
            let session = MCPServerSession(authorizationStore: store(), tools: ResultTools(result: result))
            _ = session.response(forLine: Data(
                #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#.utf8
            ))
            _ = session.response(forLine: Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
            let response = try #require(session.response(forLine: Data(
                #"{"jsonrpc":"2.0","id":"output","method":"tools/call","params":{"name":"test"}}"#.utf8
            )))
            #expect(response.count <= MCPServerConstants.maximumMessageBytes)
            #expect(try json(response)["id"] as? String == "output")
            #expect((try json(response)["error"] as? [String: Any])?["code"] as? Int == -32603)
            #expect(try json(response)["result"] == nil)
        }
    }

    @Test("A near-limit request ID cannot overflow an error response")
    func oversizedErrorEnvelopeIsBounded() throws {
        let session = MCPServerSession(authorizationStore: store())
        let prefix = #"{"jsonrpc":"2.0","method":"unknown","id":""#
        let suffix = #""}"#
        let identifier = String(repeating: "x", count:
            MCPServerConstants.maximumMessageBytes - prefix.utf8.count - suffix.utf8.count)
        let request = Data((prefix + identifier + suffix).utf8)
        #expect(request.count == MCPServerConstants.maximumMessageBytes)
        let response = try #require(session.response(forLine: request))
        #expect(response.count <= MCPServerConstants.maximumMessageBytes)
        #expect(try json(response)["id"] is NSNull)
        #expect((try json(response)["error"] as? [String: Any])?["code"] as? Int == -32601)
    }

    @Test("STDIO terminates an oversized unterminated frame with one bounded response")
    func stdioBoundsUnterminatedFrames() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("stdin")
        try Data(repeating: 0x78, count: 32_768).write(to: source)
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let output = Pipe()
        let diagnostics = Pipe()
        MCPStdioServer(session: MCPServerSession(authorizationStore: store()), maximumMessageBytes: 128).run(
            input: input, output: output.fileHandleForWriting, diagnostics: diagnostics.fileHandleForWriting
        )
        try output.fileHandleForWriting.close()
        try diagnostics.fileHandleForWriting.close()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        let lines = try #require(String(data: bytes, encoding: .utf8)).split(separator: "\n")
        #expect(lines.count == 1)
        #expect(bytes.count < 128)
        #expect((try json(Data(lines[0].utf8))["error"] as? [String: Any])?["code"] as? Int == -32600)
        #expect(diagnostics.fileHandleForReading.readDataToEndOfFile().isEmpty)
    }

    @Test("STDIO emits newline-delimited protocol bytes only and accepts EOF after a final message")
    func stdioIsProtocolClean() throws {
        let input = Pipe()
        let output = Pipe()
        let diagnostics = Pipe()
        let request = #"{"jsonrpc":"2.0","id":9,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#
        try input.fileHandleForWriting.write(contentsOf: Data(request.utf8))
        try input.fileHandleForWriting.close()

        MCPStdioServer(session: MCPServerSession(authorizationStore: store())).run(
            input: input.fileHandleForReading,
            output: output.fileHandleForWriting,
            diagnostics: diagnostics.fileHandleForWriting
        )
        try output.fileHandleForWriting.close()
        try diagnostics.fileHandleForWriting.close()
        let outputData = output.fileHandleForReading.readDataToEndOfFile()
        let diagnosticData = diagnostics.fileHandleForReading.readDataToEndOfFile()
        let outputString = try #require(String(data: outputData, encoding: .utf8))

        #expect(outputString.hasSuffix("\n"))
        #expect(outputString.split(separator: "\n").count == 1)
        #expect(try json(Data(outputString.dropLast().utf8))["jsonrpc"] as? String == "2.0")
        #expect(diagnosticData.isEmpty)
    }

    @Test("STDIO bounds complete lines and resumes at EOF without leaking diagnostics")
    func stdioBoundsLinesAndProcessesFinalRequest() throws {
        let input = Pipe()
        let output = Pipe()
        let diagnostics = Pipe()
        let initialize = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#
        let oversized = String(repeating: "x", count: 160)
        let ping = #"{"jsonrpc":"2.0","id":2,"method":"ping"}"#
        try input.fileHandleForWriting.write(contentsOf: Data((initialize + "\r\n" + oversized + "\n" + ping).utf8))
        try input.fileHandleForWriting.close()
        MCPStdioServer(session: MCPServerSession(authorizationStore: store()), maximumMessageBytes: 128).run(
            input: input.fileHandleForReading,
            output: output.fileHandleForWriting,
            diagnostics: diagnostics.fileHandleForWriting
        )
        try output.fileHandleForWriting.close()
        try diagnostics.fileHandleForWriting.close()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        let lines = try #require(String(data: bytes, encoding: .utf8)).split(separator: "\n")
        #expect(lines.count == 3)
        let responses = try lines.map { try json(Data($0.utf8)) }
        #expect((responses[0]["result"] as? [String: Any])?["protocolVersion"] as? String == "2025-11-25")
        #expect((responses[1]["error"] as? [String: Any])?["code"] as? Int == -32600)
        #expect((responses[2]["result"] as? [String: Any])?.isEmpty == true)
        #expect(diagnostics.fileHandleForReading.readDataToEndOfFile().isEmpty)
    }

    @Test("Bundled STDIO helper responds to fragmented requests before the client closes input")
    func bundledHelperRespondsOnOpenPipe() throws {
        let helper = try #require(Bundle.main.url(forAuxiliaryExecutable: "photo-agent-mcp"))
        let input = Pipe()
        let output = Pipe()
        let diagnostics = Pipe()
        let process = Process()
        process.executableURL = helper
        process.standardInput = input
        process.standardOutput = output
        process.standardError = diagnostics
        try process.run()
        defer {
            try? input.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
        }
        func response() throws -> [String: Any] {
            // A real client waits here with STDIN still open. EOF-only fixtures miss a
            // transport that buffers short requests until input closure or 16 KiB.
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(5))
            var data = Data()
            while !data.contains(0x0a) {
                try #require(clock.now < deadline && data.count < MCPServerConstants.maximumMessageBytes)
                var descriptor = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
                let ready = poll(&descriptor, 1, 100)
                if ready == 0 { continue }
                try #require(ready == 1 && descriptor.revents & Int16(POLLIN) != 0,
                             "Helper must respond while the client keeps STDIN open")
                var bytes = [UInt8](repeating: 0, count: 4096)
                let count = Darwin.read(descriptor.fd, &bytes, bytes.count)
                try #require(count > 0)
                data.append(contentsOf: bytes.prefix(count))
            }
            return try json(data)
        }
        let initialize = Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#.utf8)
        try input.fileHandleForWriting.write(contentsOf: initialize.prefix(12))
        try input.fileHandleForWriting.write(contentsOf: initialize.dropFirst(12) + Data([0x0a]))
        #expect(try response()["id"] as? Int == 1)
        try input.fileHandleForWriting.write(contentsOf: Data("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}\n".utf8))
        #expect(try response()["id"] as? Int == 2)
        try input.fileHandleForWriting.write(contentsOf: Data("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/list\"}\n".utf8))
        let discovery = try response()
        #expect(discovery["id"] as? Int == 3)
        let discoveredTools = try #require((discovery["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        let developPreview = try #require(discoveredTools.first { $0["name"] as? String == "preview_develop_template" })
        #expect((developPreview["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool == true)
        let developSchema = try #require(developPreview["inputSchema"] as? [String: Any])
        #expect(Set(developSchema["required"] as? [String] ?? []) == MCPDevelopTemplatePreview.argumentKeys)
        #expect(developSchema["additionalProperties"] as? Bool == false)
        let templatePreview = try #require(discoveredTools.first { $0["name"] as? String == "preview_metadata_template" })
        #expect((templatePreview["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool == true)
        let templateSchema = try #require(templatePreview["inputSchema"] as? [String: Any])
        #expect(Set(templateSchema["required"] as? [String] ?? []) == MCPMetadataTemplatePreview.argumentKeys)
        let batchPreview = try #require(discoveredTools.first { $0["name"] as? String == "preview_metadata_template_batch" })
        #expect((batchPreview["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool == true)
        let batchSchema = try #require(batchPreview["inputSchema"] as? [String: Any])
        #expect(Set(batchSchema["required"] as? [String] ?? []) == MCPMetadataTemplateBatchPreview.argumentKeys)

    }

    @Test("The app bundle contains a launchable signed MCP helper")
    func bundledHelperLaunches() throws {
        let helper = try #require(Bundle.main.url(forAuxiliaryExecutable: "photo-agent-mcp"))
        #expect(FileManager.default.isExecutableFile(atPath: helper.path))

        let input = Pipe()
        let output = Pipe()
        let diagnostics = Pipe()
        let process = Process()
        process.executableURL = helper
        process.standardInput = input
        process.standardOutput = output
        process.standardError = diagnostics
        try process.run()
        let request = #"{"jsonrpc":"2.0","id":"bundle","method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#
        try input.fileHandleForWriting.write(contentsOf: Data((request + "\n").utf8))
        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)

        let response = output.fileHandleForReading.readDataToEndOfFile()
        let error = diagnostics.fileHandleForReading.readDataToEndOfFile()
        let line = try #require(String(data: response, encoding: .utf8))
        #expect(line.hasSuffix("\n"))
        #expect(try json(Data(line.dropLast().utf8))["jsonrpc"] as? String == "2.0")
        #expect(error.isEmpty)

        let signature = Process()
        let signatureOutput = Pipe()
        signature.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        signature.arguments = ["--display", "--verbose=4", helper.path]
        signature.standardOutput = signatureOutput
        signature.standardError = signatureOutput
        try signature.run()
        signature.waitUntilExit()
        let signatureText = try #require(String(
            data: signatureOutput.fileHandleForReading.readDataToEndOfFile(),
            encoding: .utf8
        ))
        #expect(signature.terminationStatus == 0)
        if signatureText.contains("Signature=adhoc") {
            // Hosted CI has no distribution identity. Launch/protocol and signature
            // presence are still checked; the signed candidate must pass below.
            #expect(signatureText.contains("(adhoc)"))
            #expect(signatureText.contains("TeamIdentifier=not set"))
        } else {
            #expect(signatureText.contains("flags=0x10000(runtime)"))
            #expect(signatureText.contains("TeamIdentifier=3R5QGG9DW6"))
        }
    }

    @Test("Provider discovery reports app-session requirements without inventing readiness")
    func providerDiscoveryBoundaries() throws {
        let tools = MCPFoundationTools(authorizationStore: store())
        let result = try #require(tools.callTool(name: "list_transcription_providers", arguments: [:]).objectValue)
        #expect(result["isError"] == .bool(false))
        let catalog = try #require(result["structuredContent"]?.objectValue)
        #expect(catalog["scope"] == .string("provider-catalog-only"))
        #expect(catalog["transcriptionToolsAvailable"] == .bool(true))
        #expect(catalog["voiceTranscriptionHelperStartRequiresExactNativeGrant"] == .bool(true))
        #expect(catalog["automaticFallback"] == .bool(false))
        guard case .array(let providers) = catalog["providers"] else {
            Issue.record("Expected provider array")
            return
        }
        #expect(providers.compactMap { $0.objectValue?["id"]?.stringValue } ==
                VoiceMemoTranscriptionProviderChoice.allCases.map(\.rawValue))
        let managed = try #require(providers.compactMap(\.objectValue)
            .first { $0["id"] == .string("whisper") })
        #expect(managed["reason"] == .string("bundled-runtime-and-managed-model-require-app-session"))
        #expect(managed["nextAction"]?.stringValue?.contains("embedded FFmpeg") == true)
        #expect(managed["nextAction"]?.stringValue?.contains("explicitly download") == true)
        for value in providers {
            let provider = try #require(value.objectValue)
            #expect(provider["readiness"] == .string("application-session-required"))
            #expect(provider["runtimeAvailability"] == .string("unknown"))
            #expect(provider["languageAvailability"] == .string("unknown"))
            #expect(provider["modelAvailability"] == .string("unknown"))
            #expect(provider["transcriptionCallable"] == .bool(false))
            #expect(provider["reason"]?.stringValue?.isEmpty == false)
            #expect(provider["nextAction"]?.stringValue?.isEmpty == false)
            #expect(Set(provider.keys) == ["id", "name", "readiness", "runtimeAvailability",
                "languageAvailability", "modelAvailability", "transcriptionCallable", "reason", "nextAction"])
        }
        guard case .array(let content) = result["content"],
              let fallback = content.first?.objectValue?["text"]?.stringValue else {
            Issue.record("Missing text fallback")
            return
        }
        #expect(try JSONDecoder().decode(MCPJSONValue.self, from: Data(fallback.utf8)) == result["structuredContent"])
        #expect(fallback.utf8.count < 4096)
        #expect(!fallback.contains(NSHomeDirectory()))
    }

    @Test("Provider discovery has a closed read-only schema and rejects every argument")
    func providerDiscoveryRejectsArguments() throws {
        let tools = MCPFoundationTools(authorizationStore: store())
        let definition = try #require(tools.toolDefinitions(configuration: MCPAuthorizationConfiguration())
            .first { $0.objectValue?["name"] == .string("list_transcription_providers") }?.objectValue)
        #expect(definition["inputSchema"]?.objectValue?["properties"] == .object([:]))
        #expect(definition["inputSchema"]?.objectValue?["additionalProperties"] == .bool(false))
        #expect(definition["annotations"]?.objectValue?["readOnlyHint"] == .bool(true))
        #expect(definition["annotations"]?.objectValue?["openWorldHint"] == .bool(false))
        for key in ["path", "language", "provider", "download", "execute", "modelPath"] {
            let result = try #require(tools.callTool(name: "list_transcription_providers",
                                                    arguments: [key: .string("untrusted")]).objectValue)
            #expect(result["isError"] == .bool(true))
            #expect(result["structuredContent"]?.objectValue?["code"] == .string("invalid_arguments"))
        }
        let capabilities = tools.callTool(name: "get_server_capabilities", arguments: [:])
            .objectValue?["structuredContent"]?.objectValue
        guard case .array(let implemented) = capabilities?["implementedCapabilities"] else {
            Issue.record("Missing capability array")
            return
        }
        #expect(implemented.contains(.string("transcription-provider-discovery")))
    }

    private func json(_ data: Data) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

@Suite("Helper exact-plan native publication requirements")
struct MCPIPTCPatchPublicationRequirementsTests {
    private typealias Fixture = MCPIPTCPatchXMPPreflightServiceTests.Fixture
    private let name = "inspect_iptc_patch_publication_requirements"

    @Test("Requirements are bounded revision evidence with no write or consent authority",
          arguments: [false, true], [false, true])
    func reportsRequirements(pending: Bool, existingXMP: Bool) throws {
        let fixture = try Fixture(pending: pending, existingXMP: existingXMP)
        let before = try fixture.facade.withPhotoSnapshot(path: fixture.photo.path) { $0 }
        let tools = MCPFoundationTools(authorizationStore: fixture.facade.authorizationStore,
                                      patchPlans: fixture.plans)
        let result = tools.callTool(name: name, arguments: ["planID": .string(fixture.planID)])
        #expect(result.objectValue?["isError"] == .bool(false))
        let value = try #require(result.objectValue?["structuredContent"]?.objectValue)
        let binding = try fixture.plans.localApprovalBinding(planID: fixture.planID,
            facade: fixture.facade, now: Date())
        #expect(value["reviewBindingDigest"] == .string(binding.digest))
        #expect(value["previewID"] == binding.preview.objectValue?["previewID"])
        #expect(value["expiresAt"] == .string(binding.expiresAt.ISO8601Format()))
        #expect(value["targetPath"] == .string(fixture.root.appendingPathComponent("photo.xmp").path))
        #expect(value["sourceRevision"] == .string(before.sourceRevision))
        #expect(value["xmpSidecarRevision"] == .string(before.xmpSidecarRevision))
        #expect(value["appSidecarRevision"] == .string(before.appSidecarRevision))
        #expect(value["promotesPendingDraft"] == .bool(pending))
        #expect(value["xmpCarrierPresent"] == .bool(existingXMP))
        #expect(value["commitAvailable"] == .bool(false))
        #expect(value["nativePreflightEvaluated"] == .bool(false))
        #expect(value["publicationApprovalEvaluated"] == .bool(false))
        #expect(value["readOnly"] == .bool(true))
        #expect(value["mode"] == .string("xmp-sidecar"))
        #expect(Set(value.keys) == ["schemaVersion", "planID", "previewID", "reviewBindingDigest", "expiresAt",
            "canonicalPath", "targetPath", "sourceRevision", "xmpSidecarRevision", "appSidecarRevision",
            "xmpCarrierPresent", "promotesPendingDraft", "mode", "readOnly", "commitAvailable",
            "nativePreflightEvaluated", "publicationApprovalEvaluated", "approvalTransport", "requiredNativeGates", "consequences"])
        #expect(try JSONEncoder().encode(MCPJSONValue.object(value)).count <= MCPIPTCPatchPublicationRequirements.maximumResultBytes)
        let encoded = String(decoding: try JSONEncoder().encode(MCPJSONValue.object(value)), as: UTF8.self)
        #expect(encoded.contains("Pending unedited credit") == false)
        #expect(encoded.contains("Publication promotes every effective pending draft value") == pending)
        #expect(!encoded.contains("stagedSHA256"))
        #expect(!encoded.contains("approvalID"))
        #expect(!tools.supportsTool(named: "commit_iptc_patch"))
        let after = try fixture.facade.withPhotoSnapshot(path: fixture.photo.path) { $0 }
        #expect(before.sourceBytes == after.sourceBytes)
        #expect(before.xmpBytes == after.xmpBytes)
        #expect(before.appSidecarBytes == after.appSidecarBytes)
        #expect(before.sourceRevision == after.sourceRevision)
        #expect(before.xmpSidecarRevision == after.xmpSidecarRevision)
        #expect(before.appSidecarRevision == after.appSidecarRevision)
    }

    @Test("Discovery exposes only a read-only plan ID and refuses remote consent arguments")
    func discoveryAndArguments() throws {
        let fixture = try Fixture()
        let tools = MCPFoundationTools(authorizationStore: fixture.facade.authorizationStore,
                                      patchPlans: fixture.plans)
        let definition = try #require(tools.toolDefinitions(configuration: try fixture.facade.authorizationStore.load())
            .first { $0.objectValue?["name"] == .string(name) }?.objectValue)
        #expect(definition["annotations"]?.objectValue?["readOnlyHint"] == .bool(true))
        #expect(definition["annotations"]?.objectValue?["idempotentHint"] == .bool(true))
        #expect(definition["inputSchema"]?.objectValue?["additionalProperties"] == .bool(false))
        #expect(Set(try #require(definition["inputSchema"]?.objectValue?["properties"]?.objectValue).keys) == ["planID"])
        let bad: [[String: MCPJSONValue]] = [[:], ["planID": .null], ["planID": .integer(1)],
            ["planID": .string("../photo.jpg")], ["planID": .string(fixture.planID.uppercased())],
            ["planID": .string(fixture.planID), "approve": .bool(true)],
            ["planID": .string(fixture.planID), "path": .string(fixture.photo.path)],
            ["planID": .string(fixture.planID), "approvalID": .string(UUID().uuidString)],
            ["planID": .string(fixture.planID), "sourceRevision": .string("replacement")]]
        for arguments in bad {
            #expect(tools.callTool(name: name, arguments: arguments).objectValue?["structuredContent"]?.objectValue?["code"] == .string("invalid_arguments"))
        }
        #expect(tools.callTool(name: name, arguments: ["planID": .string(UUID().uuidString.lowercased())])
            .objectValue?["structuredContent"]?.objectValue?["code"] == .string("unknown_patch_plan"))
        try fixture.facade.authorizationStore.setEnabled(false)
        #expect(tools.callTool(name: name, arguments: ["planID": .string(fixture.planID)])
            .objectValue?["structuredContent"]?.objectValue?["code"] == .string("patch_plan_authority_changed"))
    }

    @Test("Same-byte source replacement during requirements inspection refuses the whole result")
    func sourceIdentityRace() throws {
        let fixture = try Fixture()
        let photo = fixture.photo
        let original = try Data(contentsOf: photo)
        #expect(throws: (any Error).self) {
            try MCPIPTCPatchPublicationRequirements.inspect(arguments: ["planID": .string(fixture.planID)],
                plans: fixture.plans, facade: fixture.facade,
                hooks: .init(afterCapture: { try original.write(to: photo, options: .atomic) }))
        }
    }

    @Test("A replaced absent XMP carrier during inspection refuses the whole result")
    func missingXMPRace() throws {
        let fixture = try Fixture(existingXMP: false)
        let xmp = fixture.photo.deletingPathExtension().appendingPathExtension("xmp")
        #expect(throws: (any Error).self) {
            try MCPIPTCPatchPublicationRequirements.inspect(arguments: ["planID": .string(fixture.planID)],
                plans: fixture.plans, facade: fixture.facade,
                hooks: .init(afterCapture: { try Data("<changed/>".utf8).write(to: xmp) }))
        }
    }

    @Test("Revoke and regrant during inspection invalidates the retained native binding")
    func authorizationRace() throws {
        let fixture = try Fixture()
        let authority = fixture.facade.authorizationStore
        #expect(throws: MCPIPTCPatchPlanStore.Failure.authorityChanged) {
            try MCPIPTCPatchPublicationRequirements.inspect(arguments: ["planID": .string(fixture.planID)],
                plans: fixture.plans, facade: fixture.facade,
                hooks: .init(afterCapture: { try authority.setEnabled(false); try authority.setEnabled(true) }))
        }
    }

    @Test("An operation reservation and exact plan expiry both gate requirements inspection")
    func busyAndExpiry() throws {
        let fixture = try Fixture()
        let reservation = try MCPProcessReservation.acquirePhoto(fixture.photo)
        #expect(throws: MCPProcessReservationError.busy) {
            try MCPIPTCPatchPublicationRequirements.inspect(arguments: ["planID": .string(fixture.planID)],
                plans: fixture.plans, facade: fixture.facade)
        }
        reservation.release()
        let binding = try fixture.plans.localApprovalBinding(planID: fixture.planID,
            facade: fixture.facade, now: Date())
        #expect(throws: MCPIPTCPatchPlanStore.Failure.expiredPlan) {
            try MCPIPTCPatchPublicationRequirements.inspect(arguments: ["planID": .string(fixture.planID)],
                plans: fixture.plans, facade: fixture.facade, now: binding.expiresAt)
        }
    }

    @Test("Private app storage denylist rejects alternate casing on case-insensitive volumes")
    func caseInsensitivePrivateAppStorageRejected() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mcp-case-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let suite = "com.aagedal.photo-agent.tests.mcp-case.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let store = MCPAuthorizationStore(preferencesSuiteName: suite)
        let photosRoot = root.appendingPathComponent("photos", isDirectory: true)
        try FileManager.default.createDirectory(at: photosRoot, withIntermediateDirectories: true)
        try store.setEnabled(true)
        _ = try store.addRoot(photosRoot)

        for privateName in [".face_data", ".photo_versions", ".photo_analysis", ".photo_metadata"] {
            let dir = photosRoot.appendingPathComponent(privateName, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let uppercasedPath = photosRoot.appendingPathComponent(privateName.uppercased()).path
            if FileManager.default.fileExists(atPath: uppercasedPath) {
                #expect(throws: MCPAuthorizationError.privateAppStorage) {
                    _ = try store.authorizeExistingPath(uppercasedPath)
                }
            }
        }
    }
}
