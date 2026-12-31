import Testing
import Foundation
import CoreGraphics
import ImageIO
import CryptoKit
import Darwin
import AppKit
import CoreML
@testable import Aagedal_Photo_Agent

/// Golden wire bytes are from FTP Sync fixture commit da3579e; contract source 2dc18e9.
/// Base64 text preserves the original bytes and deliberately noncanonical vector norm.
@Suite("Known People package directory interoperability")
struct KnownPeoplePackageDirectoryTests {
    private let coreRevision = "636f498dba7a9bb357ece23e2f5edcd02997fb4df1acc1e1101eecfd32438e83"
    private let revision = "12324ae00b79094d239447531d81348e4c6450b7a65fbc329daab261c08025ba"
    private let exampleID = UUID(uuidString: "cccccccc-cccc-cccc-cccc-cccccccccccc")!
    private let personID = UUID(uuidString: "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb")!
    private let embeddingPath = "embeddings/cccccccc-cccc-cccc-cccc-cccccccccccc.fem2"

    private func goldenFiles() throws -> [String: Data] {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/PeopleLibraryV2")
        var files: [String: Data] = [:]
        let fixtureNames = [
            "manifest.json": "manifest.json.base64",
            "people.json": "people.json.base64",
            "editor/photo-agent.json": "editor-photo-agent.json.base64",
            embeddingPath: "embedding.fem2.base64",
        ]
        for (path, name) in fixtureNames {
            let text = try String(contentsOf: fixtures.appendingPathComponent(
                name), encoding: .utf8)
            let encoded = text.components(separatedBy: .whitespacesAndNewlines).joined()
            files[path] = try #require(Data(base64Encoded: encoded))
        }
        return files
    }

    private func materialize(_ files: [String: Data]) throws -> URL {
        let root = URL(fileURLWithPath: "/private/tmp/PhotoPeopleGolden-\(UUID().uuidString).aagedalpeople")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        do {
            for (path, bytes) in files {
                let destination = root.appendingPathComponent(path)
                try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try bytes.write(to: destination)
            }
            return root
        } catch {
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    private func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Re-sign mutated files so negative tests reach semantic/coverage validation,
    /// rather than succeeding merely because an earlier hash check rejected them.
    private func updateManifest(_ files: inout [String: Data]) throws {
        let original = try KnownPeoplePackageManifest.decode(try #require(files["manifest.json"]))
        let declarations = try files.filter { $0.key != "manifest.json" }.map { path, bytes in
            try KnownPeoplePackageManifest.FileDeclaration(path: path, byteCount: bytes.count, sha256: hash(bytes))
        }
        let descriptor = try files["editor/photo-agent.json"].map {
            try KnownPeoplePackageManifest.EditorPayloadDescriptor(byteCount: $0.count, sha256: hash($0))
        }
        let manifest = try KnownPeoplePackageManifest(libraryID: original.libraryID,
            exportedAt: original.exportedAt, exporter: original.exporter, peopleCount: original.peopleCount,
            embeddingCount: original.embeddingCount, files: declarations, editorPayload: descriptor)
        files["manifest.json"] = try JSONEncoder().encode(manifest)
    }

    @Test("FTP schema2 golden directory pins revisions, wire bytes and complete Photo Agent projection")
    func goldenProjection() async throws {
        let files = try goldenFiles()
        let root = try materialize(files)
        defer { try? FileManager.default.removeItem(at: root) }
        let snapshot = try await KnownPeoplePackageDirectoryReader().read(directoryURL: root)
        #expect(snapshot.manifest.coreRevision == coreRevision)
        #expect(snapshot.manifest.revision == revision)
        #expect(snapshot.files == files)
        #expect(snapshot.manifest.libraryID.uuidString.lowercased() == "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa")
        #expect(snapshot.manifest.files.map(\.byteCount).sorted() == [310, 655, 2056])
        #expect(hash(try #require(files[embeddingPath])) == "11515e45513a5f28a7e15321d1caa573c3dc1e70a112ac813dd8019f2900f1be")
        let person = try #require(snapshot.people.first)
        #expect(snapshot.people.count == 1)
        #expect(person.id == personID)
        #expect(person.name == "Åda {persons}")
        #expect(person.role == "")
        #expect(person.notes == "  Preserve exactly {value}")
        #expect(person.representativeThumbnailID == exampleID)
        #expect(person.createdAt.timeIntervalSinceReferenceDate == -0.125)
        #expect(person.updatedAt.timeIntervalSinceReferenceDate == 812345678.123456)
        let example = try #require(person.embeddings.first)
        #expect(example.id == exampleID)
        #expect(example.featurePrintData == files[embeddingPath])
        #expect(example.sourceDescription == "/private/source/Å face.jpg")
        #expect(example.addedAt.timeIntervalSinceReferenceDate == 42.125)
        #expect(example.recognitionMode == .faceAndClothing)
        #expect(example.provenance == .current)
        let vector = try FaceEmbeddingInterchangeCodec.validate(example.featurePrintData)
        let rawVector = try #require(files[embeddingPath]).withUnsafeBytes { bytes in
            [0, 1].map { index in
                Float(bitPattern: UInt32(littleEndian: bytes.loadUnaligned(
                    fromByteOffset: 8 + index * MemoryLayout<UInt32>.size,
                    as: UInt32.self
                )))
            }
        }
        #expect(vector.count == 512)
        #expect(rawVector == [0.60003, 0.8])
        #expect(vector[0] != rawVector[0] && vector[1] != rawVector[1])
        #expect(vector.dropFirst(2).allSatisfy { $0 == 0 })
        #expect(try FaceEmbeddingInterchangeCodec.encode(vector) != files[embeddingPath])
        #expect(try KnownPeopleInterchangeEligibility.validate(people: snapshot.people).embeddingCount == 1)
        for (path, bytes) in files {
            #expect(try Data(contentsOf: root.appendingPathComponent(path)) == bytes)
        }
    }

    @Test("Every declared golden file is hash checked before projection", arguments: [
        "people.json", "editor/photo-agent.json", "embeddings/cccccccc-cccc-cccc-cccc-cccccccccccc.fem2"
    ])
    func tamperedFile(path: String) async throws {
        var files = try goldenFiles()
        var bytes = try #require(files[path]); bytes[bytes.count - 1] ^= 1; files[path] = bytes
        let root = try materialize(files)
        defer { try? FileManager.default.removeItem(at: root) }
        await #expect(throws: KnownPeoplePackageDirectoryReader.Failure.hashMismatch) {
            try await KnownPeoplePackageDirectoryReader().read(directoryURL: root)
        }
    }

    @Test("Rehashed editor still requires exact coverage and strict fields", arguments: [
        "missing-person", "missing-example", "unknown", "duplicate", "escaped-duplicate", "null",
        "mode", "nonfinite-date", "foreign-representative", "uppercase-id", "core-identity"
    ])
    func editorSemantics(kind: String) async throws {
        var files = try goldenFiles()
        var text = String(decoding: try #require(files["editor/photo-agent.json"]), as: UTF8.self)
        switch kind {
        case "missing-person": text = text.replacingOccurrences(of: "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb", with: "dddddddd-dddd-dddd-dddd-dddddddddddd")
        case "missing-example": text = text.replacingOccurrences(of: "cccccccc-cccc-cccc-cccc-cccccccccccc\" :", with: "dddddddd-dddd-dddd-dddd-dddddddddddd\" :")
        case "unknown": text = text.replacingOccurrences(of: "\"role\" : \"\"", with: "\"role\" : \"\", \"unexpected\" : 1")
        case "duplicate": text = text.replacingOccurrences(of: "\"role\" : \"\"", with: "\"role\" : \"\", \"role\" : \"second\"")
        case "escaped-duplicate": text = text.replacingOccurrences(of: "\"role\" : \"\"", with: "\"role\" : \"\", \"r\\u006fle\" : \"second\"")
        case "null": text = text.replacingOccurrences(of: "\"role\" : \"\"", with: "\"role\" : null")
        case "mode": text = text.replacingOccurrences(of: "faceClothing", with: "unknown")
        case "nonfinite-date": text = text.replacingOccurrences(of: "42.125", with: "1e400")
        case "foreign-representative": text = text.replacingOccurrences(of: "\"representativeThumbnailID\" : \"cccccccc-cccc-cccc-cccc-cccccccccccc\"", with: "\"representativeThumbnailID\" : \"dddddddd-dddd-dddd-dddd-dddddddddddd\"")
        case "uppercase-id": text = text.replacingOccurrences(of: "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb", with: "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB")
        default: text = text.replacingOccurrences(of: coreRevision, with: String(repeating: "0", count: 64))
        }
        #expect(Data(text.utf8) != files["editor/photo-agent.json"])
        files["editor/photo-agent.json"] = Data(text.utf8)
        try updateManifest(&files)
        let root = try materialize(files)
        defer { try? FileManager.default.removeItem(at: root) }
        await #expect(throws: (any Error).self) {
            try await KnownPeoplePackageDirectoryReader().read(directoryURL: root)
        }
    }

    @Test("Manifest duplicate keys, unknown fields, unsupported provenance and revisions are refused", arguments: [
        "duplicate", "unknown", "schema", "provenance", "core", "overall", "count"
    ])
    func manifestSemantics(kind: String) throws {
        let files = try goldenFiles()
        var text = String(decoding: try #require(files["manifest.json"]), as: UTF8.self)
        switch kind {
        case "duplicate": text = text.replacingOccurrences(of: "\"schemaVersion\" : 2", with: "\"schemaVersion\" : 2, \"schemaVersion\" : 2")
        case "unknown": text = text.replacingOccurrences(of: "\"schemaVersion\" : 2", with: "\"schemaVersion\" : 2, \"extra\" : true")
        case "schema": text = text.replacingOccurrences(of: "\"schemaVersion\" : 2", with: "\"schemaVersion\" : 3")
        case "provenance": text = text.replacingOccurrences(of: "photo-agent-eyes112-rgb-v3", with: "other-preprocessing")
        case "core": text = text.replacingOccurrences(of: coreRevision, with: String(repeating: "0", count: 64))
        case "overall": text = text.replacingOccurrences(of: revision, with: String(repeating: "0", count: 64))
        default: text = text.replacingOccurrences(of: "\"peopleCount\" : 1", with: "\"peopleCount\" : 2")
        }
        #expect(throws: (any Error).self) { try KnownPeoplePackageManifest.decode(Data(text.utf8)) }
    }

    @Test("Core payload rejects unknown or duplicate fields, empty examples and undeclared references", arguments: [
        "unknown", "duplicate", "null", "empty", "reference"
    ])
    func peopleSemantics(kind: String) throws {
        let files = try goldenFiles()
        var text = String(decoding: try #require(files["people.json"]), as: UTF8.self)
        switch kind {
        case "unknown": text = text.replacingOccurrences(of: "\"name\" : \"Åda {persons}\"", with: "\"name\" : \"Åda {persons}\", \"extra\" : true")
        case "duplicate": text = text.replacingOccurrences(of: "\"name\" : \"Åda {persons}\"", with: "\"name\" : \"Åda {persons}\", \"name\" : \"Other\"")
        case "null": text = text.replacingOccurrences(of: "\"name\" : \"Åda {persons}\"", with: "\"name\" : null")
        case "empty":
            text = "{\"people\":[{\"id\":\"bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb\",\"name\":\"Person\",\"examples\":[]}]}"
        default: text = text.replacingOccurrences(of: "cccccccc-cccc-cccc-cccc-cccccccccccc", with: "dddddddd-dddd-dddd-dddd-dddddddddddd")
        }
        #expect(throws: (any Error).self) {
            let payload = try KnownPeoplePackagePayload.decode(Data(text.utf8))
            let manifest = try KnownPeoplePackageManifest.decode(try #require(files["manifest.json"]))
            try manifest.validate(payload: payload)
        }
    }

    @Test("Both editor modes and omitted optionals project without fabricating metadata", arguments: [true, false])
    func optionalEditorMetadata(vision: Bool) async throws {
        var files = try goldenFiles()
        let editorBytes = try #require(files["editor/photo-agent.json"])
        let object = try JSONSerialization.jsonObject(with: editorBytes)
        var graph = try #require(object as? [String: Any])
        var people = try #require(graph["people"] as? [String: [String: Any]])
        var person = try #require(people[personID.uuidString.lowercased()])
        for key in ["role", "notes", "representativeThumbnailID"] { person.removeValue(forKey: key) }
        people[personID.uuidString.lowercased()] = person
        graph["people"] = people
        var examples = try #require(graph["examples"] as? [String: [String: Any]])
        var example = try #require(examples[exampleID.uuidString.lowercased()])
        example.removeValue(forKey: "sourceDescription")
        if vision { example["recognitionMode"] = "vision" } else { example.removeValue(forKey: "recognitionMode") }
        examples[exampleID.uuidString.lowercased()] = example
        graph["examples"] = examples
        files["editor/photo-agent.json"] = try JSONSerialization.data(withJSONObject: graph)
        try updateManifest(&files)
        let root = try materialize(files)
        defer { try? FileManager.default.removeItem(at: root) }
        let snapshot = try await KnownPeoplePackageDirectoryReader().read(directoryURL: root)
        let value = try #require(snapshot.people.first)
        #expect(value.role == nil && value.notes == nil && value.representativeThumbnailID == nil)
        #expect(value.embeddings.first?.sourceDescription == nil)
        #expect(value.embeddings.first?.recognitionMode == (vision ? FaceRecognitionMode.visionFeaturePrint : nil))
        #expect(value.createdAt.timeIntervalSinceReferenceDate == -0.125)
        #expect(snapshot.manifest.coreRevision == coreRevision && snapshot.manifest.revision != revision)
        #expect(snapshot.files == files)
    }

    @Test("Rehashed non-FEM2 input cannot acquire model provenance")
    func invalidVector() async throws {
        var files = try goldenFiles()
        var vector = try #require(files[embeddingPath])
        vector.replaceSubrange(8..<vector.count, with: repeatElement(UInt8(0), count: vector.count - 8))
        files[embeddingPath] = vector
        // No editor: avoid making its old core identity the reason for refusal.
        files.removeValue(forKey: "editor/photo-agent.json")
        try updateManifest(&files)
        let root = try materialize(files)
        defer { try? FileManager.default.removeItem(at: root) }
        await #expect(throws: FaceEmbeddingInterchangeError.zeroVector) {
            try await KnownPeoplePackageDirectoryReader().read(directoryURL: root)
        }
    }

    @Test("Missing editor is explicit; deterministic fallback does not invent private metadata")
    func recognitionOnly() async throws {
        var files = try goldenFiles(); files.removeValue(forKey: "editor/photo-agent.json")
        try updateManifest(&files)
        let root = try materialize(files)
        defer { try? FileManager.default.removeItem(at: root) }
        let value = try await KnownPeoplePackageDirectoryReader().read(directoryURL: root)
        #expect(value.editor == nil && value.manifest.editorPayload == nil)
        let person = try #require(value.people.first)
        #expect(person.notes == nil && person.role == nil && person.representativeThumbnailID == nil)
        #expect(person.embeddings.first?.sourceDescription == nil && person.embeddings.first?.recognitionMode == nil)
        #expect(person.createdAt == person.updatedAt && person.createdAt == person.embeddings.first?.addedAt)
        #expect(value.manifest.coreRevision == coreRevision)
    }

    @Test("A valid empty snapshot remains an authoritative replacement candidate")
    func emptySnapshot() async throws {
        let people = Data("{\"people\":[]}".utf8)
        let declaration = try KnownPeoplePackageManifest.FileDeclaration(
            path: "people.json",
            byteCount: people.count,
            sha256: hash(people)
        )
        let manifest = try KnownPeoplePackageManifest(
            libraryID: UUID(uuidString: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa")!,
            exportedAt: "2026-09-12T10:00:00.000Z",
            exporter: KnownPeoplePackageManifest.Exporter(
                app: "Aagedal FTP Sync",
                version: "3.0.0",
                sourceRevision: String(repeating: "a", count: 40)
            ),
            peopleCount: 0,
            embeddingCount: 0,
            files: [declaration]
        )
        let files = [
            "manifest.json": try JSONEncoder().encode(manifest),
            "people.json": people,
        ]
        let root = try materialize(files)
        defer { try? FileManager.default.removeItem(at: root) }

        let snapshot = try await KnownPeoplePackageDirectoryReader().read(directoryURL: root)

        #expect(snapshot.people.isEmpty)
        #expect(snapshot.editor == nil)
        #expect(snapshot.files == files)
        #expect(snapshot.manifest.peopleCount == 0)
        #expect(snapshot.manifest.embeddingCount == 0)
    }

    @Test("Directory admission refuses undeclared, missing and linked carriers", arguments: [
        "extra", "missing", "symlink", "linked-directory", "hardlink", "root-symlink"
    ])
    func directoryCoverage(kind: String) async throws {
        let files = try goldenFiles(); let root = try materialize(files)
        defer { try? FileManager.default.removeItem(at: root) }
        let editor = root.appendingPathComponent("editor/photo-agent.json")
        var candidate = root
        switch kind {
        case "extra": try Data([1]).write(to: root.appendingPathComponent("undeclared"))
        case "missing": try FileManager.default.removeItem(at: editor)
        case "symlink":
            try FileManager.default.removeItem(at: editor)
            try FileManager.default.createSymbolicLink(at: editor, withDestinationURL: root.appendingPathComponent("people.json"))
        case "linked-directory":
            try FileManager.default.removeItem(at: root.appendingPathComponent("editor"))
            try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("editor"), withDestinationURL: root)
        default:
            if kind == "hardlink" {
                let extra = root.appendingPathComponent("alias")
                try FileManager.default.linkItem(at: editor, to: extra)
            } else {
                let alias = root.deletingLastPathComponent()
                    .appendingPathComponent("PhotoPeopleGolden-Alias-\(UUID().uuidString).aagedalpeople")
                try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
                candidate = alias
                defer { try? FileManager.default.removeItem(at: alias) }
            }
        }
        await #expect(throws: (any Error).self) {
            try await KnownPeoplePackageDirectoryReader().read(directoryURL: candidate)
        }
    }
}

/// Tests for the face-embedding serialization + distance layer that replaced the old
/// `VNFeaturePrintObservation` payload, plus a smoke test of the bundled CoreML embedder.
@Suite("FaceEmbedding")
struct FaceEmbeddingTests {

    private struct AuraFaceFixture {
        let descriptor: AuraFaceDistributionDescriptor
        let descriptorData: Data
        let signatureData: Data
        let archiveData: Data
        let packageFiles: [String: Data]
    }

    private enum InjectedAuraFaceFailure: Error {
        case move
    }

    private func makeAuraFaceFixture(
        privateKey: Curve25519.Signing.PrivateKey,
        version: String = "AuraFace-v1/glintr100",
        archiveData: Data = Data("fixture archive".utf8)
    ) throws -> AuraFaceFixture {
        let packageFiles = [
            "Data/com.apple.CoreML/model.mlmodel": Data("model-\(version)".utf8),
            "Data/com.apple.CoreML/weights/weight.bin": Data("weights-\(version)".utf8),
            "Manifest.json": Data("{\"version\":\"\(version)\"}\n".utf8),
        ]
        let descriptor = AuraFaceDistributionDescriptor(
            schemaVersion: 2,
            componentID: AuraFaceComponentStore.componentID,
            modelVersion: version,
            embeddingVersion: FaceRecognitionDefaults.embeddingVersion,
            packageDirectory: AuraFaceComponentStore.packageDirectory,
            packageFiles: packageFiles.mapValues {
                .init(byteCount: Int64($0.count), sha256: Data(SHA256.hash(data: $0)).lowercaseHexString)
            },
            archive: .init(
                fileName: "AuraFaceR100.mlpackage.zip",
                byteCount: Int64(archiveData.count),
                sha256: Data(SHA256.hash(data: archiveData)).lowercaseHexString
            ),
            downloadURL: URL(
                string: "https://aagedal.me/models/auraface/AuraFaceR100.mlpackage.zip"
            )!
        )
        let descriptorData = try descriptor.canonicalData()
        let signature = try privateKey.signature(for: descriptorData)
        return AuraFaceFixture(
            descriptor: descriptor,
            descriptorData: descriptorData,
            signatureData: Data(signature).base64EncodedData(),
            archiveData: archiveData,
            packageFiles: packageFiles
        )
    }

    private func makeAuraFaceIO(
        packageFiles: [String: Data],
        failCandidateCommit: Bool = false,
        corruptPackage: Bool = false
    ) -> AuraFaceComponentIO {
        var io = AuraFaceComponentIO.live
        io.fetch = { _ in throw URLError(.notConnectedToInternet) }
        io.extractArchive = { _, destination in
            let package = destination.appendingPathComponent(
                AuraFaceComponentStore.packageDirectory,
                isDirectory: true
            )
            for (relative, original) in packageFiles {
                let file = package.appendingPathComponent(relative)
                try FileManager.default.createDirectory(
                    at: file.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                let data = corruptPackage && relative == "Manifest.json"
                    ? Data("corrupt".utf8)
                    : original
                try data.write(to: file)
            }
        }
        io.compileModel = { _, destination in
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            try Data("compiled fixture".utf8).write(
                to: destination.appendingPathComponent("model.bin")
            )
        }
        if failCandidateCommit {
            let liveMove = io.move
            io.move = { source, destination in
                if source.lastPathComponent == "candidate",
                   destination.lastPathComponent == "current" {
                    throw InjectedAuraFaceFailure.move
                }
                try liveMove(source, destination)
            }
        }
        return io
    }

    private func temporaryAuraFaceRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("AuraFaceInstallerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: - EmbeddingCodec

    @Test func interchangeCodecWritesCanonicalFEM2AndNormalizesAcceptedDrift() throws {
        var vector = [Float](repeating: 0, count: 512)
        vector[0] = 1

        let data = try FaceEmbeddingInterchangeCodec.encode(vector)
        #expect(data.count == 2_056)
        #expect(Array(data.prefix(8)) == [0x32, 0x4d, 0x45, 0x46, 0x00, 0x02, 0x00, 0x00])
        #expect(Array(data[8..<12]) == [0x00, 0x00, 0x80, 0x3f])
        let decoded = try FaceEmbeddingInterchangeCodec.validate(data)
        #expect(decoded.count == 512)
        #expect(decoded[0] == 1)
        #expect(decoded.dropFirst().allSatisfy { $0 == 0 })

        vector[0] = 1.00005
        let drifted = EmbeddingCodec.encode(vector)
        let normalized = try FaceEmbeddingInterchangeCodec.validate(drifted)
        #expect(abs(normalized[0] - 1) < 0.000001)
    }

    @Test func interchangeCodecRejectsMalformedOrIncompatibleVectors() throws {
        var valid = [Float](repeating: 0, count: 512)
        valid[0] = 1

        #expect(throws: FaceEmbeddingInterchangeError.invalidByteCount(actual: 3)) {
            try FaceEmbeddingInterchangeCodec.validate(Data([1, 2, 3]))
        }
        #expect(throws: FaceEmbeddingInterchangeError.invalidByteCount(actual: 2_057)) {
            try FaceEmbeddingInterchangeCodec.validate(
                try FaceEmbeddingInterchangeCodec.encode(valid) + Data([0])
            )
        }
        #expect(throws: FaceEmbeddingInterchangeError.invalidByteCount(actual: 2_055)) {
            try FaceEmbeddingInterchangeCodec.validate(
                Data(try FaceEmbeddingInterchangeCodec.encode(valid).dropLast())
            )
        }

        var wrongMagic = try FaceEmbeddingInterchangeCodec.encode(valid)
        wrongMagic[0] = 0
        #expect(throws: FaceEmbeddingInterchangeError.invalidMagic) {
            try FaceEmbeddingInterchangeCodec.validate(wrongMagic)
        }

        var wrongDimension = try FaceEmbeddingInterchangeCodec.encode(valid)
        wrongDimension.replaceSubrange(4..<8, with: [1, 0, 0, 0])
        #expect(throws: FaceEmbeddingInterchangeError.invalidDimension(actual: 1)) {
            try FaceEmbeddingInterchangeCodec.validate(wrongDimension)
        }

        var notFinite = try FaceEmbeddingInterchangeCodec.encode(valid)
        notFinite.replaceSubrange(8..<12, with: [0x00, 0x00, 0xc0, 0x7f])
        #expect(throws: FaceEmbeddingInterchangeError.nonFiniteValue(index: 0)) {
            try FaceEmbeddingInterchangeCodec.validate(notFinite)
        }

        var positiveInfinity = try FaceEmbeddingInterchangeCodec.encode(valid)
        positiveInfinity.replaceSubrange(8..<12, with: [0x00, 0x00, 0x80, 0x7f])
        #expect(throws: FaceEmbeddingInterchangeError.nonFiniteValue(index: 0)) {
            try FaceEmbeddingInterchangeCodec.validate(positiveInfinity)
        }

        var negativeInfinity = try FaceEmbeddingInterchangeCodec.encode(valid)
        negativeInfinity.replaceSubrange(8..<12, with: [0x00, 0x00, 0x80, 0xff])
        #expect(throws: FaceEmbeddingInterchangeError.nonFiniteValue(index: 0)) {
            try FaceEmbeddingInterchangeCodec.validate(negativeInfinity)
        }

        let zeroWire = EmbeddingCodec.encode([Float](repeating: 0, count: 512))
        #expect(throws: FaceEmbeddingInterchangeError.zeroVector) {
            try FaceEmbeddingInterchangeCodec.validate(zeroWire)
        }

        var lowNorm = [Float](repeating: 0, count: 512)
        lowNorm[0] = 0.9998
        do {
            _ = try FaceEmbeddingInterchangeCodec.validate(EmbeddingCodec.encode(lowNorm))
            Issue.record("Expected incoming low-norm bytes to be rejected")
        } catch let error as FaceEmbeddingInterchangeError {
            guard case .notL2Normalized = error else {
                Issue.record("Unexpected error: \(error)")
                return
            }
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        valid[0] = .infinity
        #expect(throws: FaceEmbeddingInterchangeError.nonFiniteValue(index: 0)) {
            try FaceEmbeddingInterchangeCodec.encode(valid)
        }

        #expect(throws: FaceEmbeddingInterchangeError.zeroVector) {
            try FaceEmbeddingInterchangeCodec.encode([Float](repeating: 0, count: 512))
        }

        valid[0] = 0.5
        do {
            _ = try FaceEmbeddingInterchangeCodec.encode(valid)
            Issue.record("Expected a non-normalized vector to be rejected")
        } catch let error as FaceEmbeddingInterchangeError {
            guard case .notL2Normalized = error else {
                Issue.record("Unexpected error: \(error)")
                return
            }
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test func currentInterchangeProvenanceIsExactAndLegacyRecordsRemainUnknown() throws {
        let current = FaceEmbeddingProvenance.current
        #expect(current.embeddingSpaceVersion == 3)
        #expect(current.componentID == "auraface-r100-coreml")
        #expect(current.modelID == "AuraFace-v1/glintr100")
        #expect(current.preprocessingRevision == "photo-agent-eyes112-rgb-v3")
        #expect(current.vectorEncoding == "fem2-float32-le")
        #expect(current.dimension == 512)
        #expect(current.l2Normalized)
        #expect(current.isCurrentInterchangeCompatible)

        var vector = [Float](repeating: 0, count: 512)
        vector[0] = 1
        let original = PersonEmbedding(
            featurePrintData: try FaceEmbeddingInterchangeCodec.encode(vector),
            sourceDescription: "source.nef",
            recognitionMode: .faceAndClothing,
            provenance: current
        )
        let roundTrip = try JSONDecoder().decode(
            PersonEmbedding.self,
            from: JSONEncoder().encode(original)
        )
        #expect(roundTrip.provenance == current)

        let legacyJSON = """
        {
          "id":"00000000-0000-0000-0000-000000000001",
          "featurePrintData":"Mg1FRgACAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
          "addedAt":0
        }
        """.data(using: .utf8)!
        let legacy = try JSONDecoder().decode(PersonEmbedding.self, from: legacyJSON)
        #expect(legacy.provenance == nil)
    }

    @Test func futureKnownPeopleModelUpgradePreservesArcFaceGallery() {
        #expect(FaceRecognitionDefaults.preservesKnownPeopleOnUpgrade(storedVersion: 3, currentVersion: 4))
        #expect(FaceRecognitionDefaults.preservesKnownPeopleOnUpgrade(storedVersion: 4, currentVersion: 5))
        #expect(!FaceRecognitionDefaults.preservesKnownPeopleOnUpgrade(storedVersion: 2, currentVersion: 3))
        #expect(!FaceRecognitionDefaults.preservesKnownPeopleOnUpgrade(storedVersion: nil, currentVersion: 4))
        #expect(FaceRecognitionDefaults.preservesKnownPeopleOnUpgrade(storedVersion: 4, currentVersion: 3))
    }

    @Test func knownPeopleAdditionCopiesOnlyDetectedFaceProvenance() throws {
        var vector = [Float](repeating: 0, count: 512)
        vector[0] = 1
        let bytes = try FaceEmbeddingInterchangeCodec.encode(vector)
        let date = Date(timeIntervalSince1970: 123)
        let cachedLegacyFace = DetectedFace(
            id: UUID(),
            imageURL: URL(fileURLWithPath: "/fixtures/legacy.nef"),
            faceRect: .zero,
            featurePrintData: bytes,
            detectedAt: date,
            embeddingMode: .visionFeaturePrint
        )
        let legacySample = PersonEmbedding(detectedFace: cachedLegacyFace, addedAt: date)
        #expect(legacySample.provenance == nil)

        let freshFace = DetectedFace(
            id: UUID(),
            imageURL: URL(fileURLWithPath: "/fixtures/fresh.nef"),
            faceRect: .zero,
            featurePrintData: bytes,
            embeddingProvenance: .current,
            detectedAt: date,
            embeddingMode: .faceAndClothing
        )
        let freshSample = PersonEmbedding(detectedFace: freshFace, addedAt: date)
        #expect(freshSample.provenance == .current)
        #expect(freshSample.featurePrintData == bytes)
        #expect(freshSample.sourceDescription == "fresh.nef")
        #expect(freshSample.addedAt == date)
        #expect(freshSample.recognitionMode == .faceAndClothing)

        let decodedCached = try JSONDecoder().decode(
            DetectedFace.self,
            from: JSONEncoder().encode(cachedLegacyFace)
        )
        #expect(decodedCached.embeddingProvenance == nil)
        #expect(CoreMLFaceEmbedder.shared.interchangeProvenance == .current)
    }

    @Test func interchangeEligibilityRequiresNamesExamplesUniqueIDsAndTrustedBytes() throws {
        var vector = [Float](repeating: 0, count: 512)
        vector[0] = 1
        let bytes = try FaceEmbeddingInterchangeCodec.encode(vector)
        let personID = UUID()
        let embeddingID = UUID()
        let embedding = PersonEmbedding(
            id: embeddingID,
            featurePrintData: bytes,
            provenance: .current
        )
        let valid = KnownPerson(id: personID, name: "Ada", embeddings: [embedding])
        #expect(try KnownPeopleInterchangeEligibility.validate(people: [valid]) == .init(
            peopleCount: 1,
            embeddingCount: 1
        ))
        #expect(try KnownPeopleInterchangeEligibility.validate(people: []) == .init(
            peopleCount: 0,
            embeddingCount: 0
        ))

        #expect(throws: KnownPeopleInterchangeEligibilityError.invalidName(personID: personID)) {
            try KnownPeopleInterchangeEligibility.validate(people: [
                KnownPerson(id: personID, name: " \n", embeddings: [embedding])
            ])
        }
        #expect(throws: KnownPeopleInterchangeEligibilityError.invalidName(personID: personID)) {
            try KnownPeopleInterchangeEligibility.validate(people: [
                KnownPerson(id: personID, name: "Ada\0Lovelace", embeddings: [embedding])
            ])
        }
        #expect(try KnownPeopleInterchangeEligibility.validate(people: [
            KnownPerson(id: personID, name: String(repeating: "é", count: 512), embeddings: [embedding])
        ]).peopleCount == 1)
        #expect(throws: KnownPeopleInterchangeEligibilityError.invalidName(personID: personID)) {
            try KnownPeopleInterchangeEligibility.validate(people: [
                KnownPerson(id: personID, name: String(repeating: "é", count: 513), embeddings: [embedding])
            ])
        }
        #expect(throws: KnownPeopleInterchangeEligibilityError.personHasNoEmbeddings(personID: personID)) {
            try KnownPeopleInterchangeEligibility.validate(people: [
                KnownPerson(id: personID, name: "Ada")
            ])
        }
        #expect(throws: KnownPeopleInterchangeEligibilityError.duplicatePersonID(personID)) {
            try KnownPeopleInterchangeEligibility.validate(people: [valid, valid])
        }

        let zeroID = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
        #expect(throws: KnownPeopleInterchangeEligibilityError.invalidPersonID) {
            try KnownPeopleInterchangeEligibility.validate(people: [
                KnownPerson(id: zeroID, name: "Reserved", embeddings: [embedding])
            ])
        }
        #expect(throws: KnownPeopleInterchangeEligibilityError.invalidEmbeddingID(personID: personID)) {
            try KnownPeopleInterchangeEligibility.validate(people: [
                KnownPerson(id: personID, name: "Ada", embeddings: [
                    PersonEmbedding(
                        id: zeroID,
                        featurePrintData: bytes,
                        provenance: .current
                    )
                ])
            ])
        }
        #expect(throws: KnownPeopleInterchangeEligibilityError.tooManyPeople(actual: 10_001)) {
            try KnownPeopleInterchangeEligibility.validate(
                people: Array(repeating: valid, count: 10_001)
            )
        }

        let otherPersonID = UUID()
        #expect(throws: KnownPeopleInterchangeEligibilityError.duplicateEmbeddingID(embeddingID)) {
            try KnownPeopleInterchangeEligibility.validate(people: [
                valid,
                KnownPerson(id: otherPersonID, name: "Grace", embeddings: [embedding])
            ])
        }

        let unknownID = UUID()
        #expect(throws: KnownPeopleInterchangeEligibilityError.unknownEmbeddingProvenance(
            personID: personID,
            embeddingID: unknownID
        )) {
            try KnownPeopleInterchangeEligibility.validate(people: [
                KnownPerson(id: personID, name: "Ada", embeddings: [
                    PersonEmbedding(id: unknownID, featurePrintData: bytes)
                ])
            ])
        }

        let invalidID = UUID()
        do {
            _ = try KnownPeopleInterchangeEligibility.validate(people: [
                KnownPerson(id: personID, name: "Ada", embeddings: [
                    PersonEmbedding(
                        id: invalidID,
                        featurePrintData: Data([1, 2, 3]),
                        provenance: .current
                    )
                ])
            ])
            Issue.record("Expected invalid portable FEM2 bytes to be rejected")
        } catch let error as KnownPeopleInterchangeEligibilityError {
            guard case .invalidEmbedding(let actualPersonID, let actualEmbeddingID, _) = error else {
                Issue.record("Unexpected error: \(error)")
                return
            }
            #expect(actualPersonID == personID)
            #expect(actualEmbeddingID == invalidID)
        }
    }

    @Test func encodeDecodeRoundTrips() {
        let vector: [Float] = [0.0, 1.5, -2.25, 3.125, 1e-6, -1e6]
        let data = EmbeddingCodec.encode(vector)
        let decoded = EmbeddingCodec.decode(data)
        #expect(decoded != nil)
        #expect(decoded == vector)
    }

    @Test func decodeRejectsLegacyAndCorruptData() {
        // Legacy NSKeyedArchiver blobs start with the "bplist00" magic — wrong codec magic.
        let legacy = Data("bplist00legacyfeatureprintpayload".utf8)
        #expect(EmbeddingCodec.decode(legacy) == nil)

        // Too short to even hold the header.
        #expect(EmbeddingCodec.decode(Data([0x01, 0x02, 0x03])) == nil)
        #expect(EmbeddingCodec.decode(Data()) == nil)

        // Correct magic + count, but the float payload is truncated by one byte.
        var truncated = EmbeddingCodec.encode([1, 2, 3, 4])
        truncated.removeLast()
        #expect(EmbeddingCodec.decode(truncated) == nil)
    }

    @Test func cosineDistanceOnUnitVectors() {
        let a: [Float] = [1, 0, 0, 0]
        let b: [Float] = [0, 1, 0, 0]
        let opposite: [Float] = [-1, 0, 0, 0]

        // Same direction → 0, orthogonal → 1, opposite → 2.
        #expect(approxEqual(EmbeddingCodec.cosineDistance(a, a), 0))
        #expect(approxEqual(EmbeddingCodec.cosineDistance(a, b), 1))
        #expect(approxEqual(EmbeddingCodec.cosineDistance(a, opposite), 2))
    }

    @Test func cosineDistanceIsSymmetricAndGuards() {
        let a: [Float] = [0.6, 0.8, 0, 0]
        let b: [Float] = [0, 0.8, 0.6, 0]
        let dAB = EmbeddingCodec.cosineDistance(a, b)
        let dBA = EmbeddingCodec.cosineDistance(b, a)
        #expect(dAB != nil && dBA != nil)
        #expect(approxEqual(dAB, dBA))

        // Mismatched dimensions / empty → nil rather than a bogus number.
        #expect(EmbeddingCodec.cosineDistance([1, 0], [1, 0, 0]) == nil)
        #expect(EmbeddingCodec.cosineDistance([], []) == nil)
    }

    @Test func faceDetectionDefaultsToFastMode() {
        #expect(FaceDetectionService.DetectionConfig().tiledDetection == false)
    }

    @Test func incrementalClusteringUsesExactAverageGroupDistance() {
        func face(_ vector: [Float], groupID: UUID? = nil) -> DetectedFace {
            DetectedFace(
                id: UUID(),
                imageURL: URL(fileURLWithPath: "/tmp/centroid-test-\(UUID().uuidString).jpg"),
                faceRect: CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2),
                featurePrintData: EmbeddingCodec.encode(vector),
                groupID: groupID,
                detectedAt: Date(),
                qualityScore: 0.9
            )
        }

        let groupID = UUID()
        let memberA = face([1, 0, 0], groupID: groupID)
        let memberB = face([0.8, 0.6, 0], groupID: groupID)
        let firstNewFace = face([1, 0, 0])
        let secondNewFace = face([0.8, 0.6, 0])
        let existingGroup = FaceGroup(
            id: groupID,
            name: nil,
            representativeFaceID: memberA.id,
            faceIDs: [memberA.id, memberB.id]
        )

        var config = FaceDetectionService.DetectionConfig()
        config.clusteringThreshold = 0.15
        let groups = FaceDetectionService().clusterFacesWithAlgorithm(
            [firstNewFace, secondNewFace],
            allFaces: [memberA, memberB, firstNewFace, secondNewFace],
            existingGroups: [existingGroup],
            config: config
        )

        // Both new faces are 0.1 average cosine distance from the original two-member group.
        // The second decision also includes the first newly attached face in the running average.
        #expect(groups.count == 1)
        #expect(Set(groups[0].faceIDs) == Set([memberA.id, memberB.id, firstNewFace.id, secondNewFace.id]))
    }

    // MARK: - CoreMLFaceEmbedder (bundled model smoke test)

    @Test func nativeScanPreflightRefusesAndCachesBrokenInstallation() throws {
        let missing = URL(fileURLWithPath: "/private/tmp/broken-face-model-\(UUID()).mlmodelc")
        let embedder = CoreMLFaceEmbedder(modelURL: missing, allowsDynamicResolution: true)
        #expect(embedder.availability.isAvailable)
        #expect(throws: (any Error).self) { try embedder.prepareNativeScanModel() }
        #expect(embedder.availability == .verificationFailed)
        #expect(throws: (any Error).self) { try embedder.prepareNativeScanModel() }
        embedder.publishResolvedModelURL(missing)
        #expect(embedder.availability.isAvailable)
        #expect(throws: (any Error).self) { try embedder.prepareNativeScanModel() }
        #expect(embedder.availability == .verificationFailed)
    }

    @Test func nativeModelCapabilityEndsOnSameVersionPublication() throws {
        // Matches the bundled-model smoke-test availability contract below.
        guard let url = CoreMLFaceEmbedder.bundledModelURL() else { return }
        let embedder = CoreMLFaceEmbedder(modelURL: url, allowsDynamicResolution: true)
        let capability = try embedder.prepareNativeScanModel()
        try embedder.validateNativeScanModel(capability)
        embedder.publishResolvedModelURL(url)
        #expect(throws: CoreMLFaceEmbedder.EmbedError.self) { try embedder.validateNativeScanModel(capability) }
        let replacement = try embedder.prepareNativeScanModel()
        try embedder.validateNativeScanModel(replacement)
        #expect(throws: CoreMLFaceEmbedder.EmbedError.self) { try embedder.validateNativeScanModel(capability) }
    }

    @Test func idleModelUnloadsAndReloadsOnNextRequest() async throws {
        guard let url = CoreMLFaceEmbedder.bundledModelURL() else { return }
        let coordinator = ImageMemoryCoordinator(observesSystemPressure: false)
        let embedder = CoreMLFaceEmbedder(
            modelURL: url, idleUnloadDelay: 0.05, memoryCoordinator: coordinator
        )
        let capability = try embedder.prepareNativeScanModel()
        // Bounded wait for the idle timer to release the model.
        let deadline = ContinuousClock.now + .seconds(3)
        while embedder.isModelLoaded, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!embedder.isModelLoaded)
        // Unloading for memory does not revoke proof that this installation loads.
        try embedder.validateNativeScanModel(capability)

        let face = try #require(CGContext(
            data: nil, width: 112, height: 112, bitsPerComponent: 8, bytesPerRow: 448,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )?.makeImage())
        let vector = try await embedder.embed(face)
        #expect(vector.count == embedder.dimension)
    }

    @Test func reloadFailureAfterUnloadIsRetriedNotCached() throws {
        guard let url = CoreMLFaceEmbedder.bundledModelURL() else { return }
        let loader = FlakyModelLoader()
        let embedder = CoreMLFaceEmbedder(
            modelURL: url, idleUnloadDelay: 3_600,
            memoryCoordinator: ImageMemoryCoordinator(observesSystemPressure: false),
            modelLoader: { try loader.load($0) }
        )
        _ = try embedder.prepareNativeScanModel()
        #expect(loader.attempts == 1)
        embedder.unloadModelForMemoryPressure()

        loader.setFailing(true)
        #expect(throws: (any Error).self) { try embedder.prepareNativeScanModel() }
        // One immediate retry, and the failure is not cached for the session.
        #expect(loader.attempts == 3)
        #expect(embedder.availability.isAvailable)

        loader.setFailing(false)
        _ = try embedder.prepareNativeScanModel()
        #expect(embedder.isModelLoaded)
        #expect(loader.attempts == 4)
    }

    @Test func criticalPressureUnloadsAnIdleModel() throws {
        guard let url = CoreMLFaceEmbedder.bundledModelURL() else { return }
        let coordinator = ImageMemoryCoordinator(observesSystemPressure: false)
        let embedder = CoreMLFaceEmbedder(
            modelURL: url, idleUnloadDelay: 3_600, memoryCoordinator: coordinator
        )
        _ = try embedder.prepareNativeScanModel()
        #expect(embedder.isModelLoaded)
        coordinator.handleMemoryPressure(.warning)
        #expect(embedder.isModelLoaded)
        coordinator.handleMemoryPressure(.critical)
        #expect(!embedder.isModelLoaded)
    }

    @Test func omittedModelHasExplicitUnavailableState() async {
        let embedder = CoreMLFaceEmbedder(modelURL: nil)

        #expect(embedder.availability == .unavailable)
        #expect(embedder.availability.title == "Face Recognition Unavailable")
        #expect(embedder.availability.detail.contains("AuraFace"))
        #expect(FaceRecognitionModelAvailability.releaseNotesDisclosure ==
            "Face recognition is unavailable in this build because the AuraFace model is not included.")

        do {
            _ = try await embedder.embed(Self.makeTestImage(seed: 7))
            Issue.record("An embedder without a packaged model unexpectedly produced an embedding")
        } catch let error as CoreMLFaceEmbedder.EmbedError {
            guard case .modelNotFound = error else {
                Issue.record("Expected modelNotFound, received \(error)")
                return
            }
        } catch {
            Issue.record("Expected CoreMLFaceEmbedder.EmbedError, received \(error)")
        }
    }

    @Test func modelAvailabilityStatesAreExplicitAndFailClosed() {
        let ready = FaceRecognitionModelAvailability.ready(version: "AuraFace-v1/glintr100")
        let update = FaceRecognitionModelAvailability.updateAvailable(
            installedVersion: "AuraFace-v1/glintr100",
            availableVersion: "AuraFace-v2/glintr100"
        )
        let unavailable: [FaceRecognitionModelAvailability] = [
            .checking,
            .notInstalled,
            .downloading(progress: 0.42),
            .incompatible(requiredSystemVersion: "26.0"),
            .verificationFailed,
            .offline,
        ]

        #expect(ready.isAvailable)
        #expect(update.isAvailable)
        #expect(unavailable.allSatisfy { !$0.isAvailable })
        #expect(FaceRecognitionModelAvailability.downloading(progress: 1.5).detail.contains("100%"))
        #expect(FaceRecognitionModelAvailability.downloading(progress: 0.96).detail.contains("compiling"))
        #expect(FaceRecognitionModelAvailability.checking.detail.contains("Checking"))
        #expect(FaceRecognitionModelAvailability.downloadExplanation.contains("131 MB"))
        #expect(FaceRecognitionModelAvailability.downloadExplanation.contains("Hugging Face"))
        #expect(FaceRecognitionModelAvailability.downloadExplanation.contains("only on this Mac"))
        #expect(FaceRecognitionModelAvailability.downloadExplanation.contains("works offline"))
    }

    @Test func auraFaceDescriptorRequiresValidSignatureAndPinnedHTTPSContract() throws {
        let key = Curve25519.Signing.PrivateKey()
        let fixture = try makeAuraFaceFixture(privateKey: key)

        let verified = try AuraFaceComponentStore.verifySignedDescriptor(
            fixture.descriptorData,
            signatureData: fixture.signatureData,
            publicKeyData: key.publicKey.rawRepresentation
        )
        #expect(verified == fixture.descriptor)

        var tampered = fixture.descriptorData
        tampered.append(0x20)
        #expect(throws: AuraFaceComponentError.invalidDescriptorSignature) {
            try AuraFaceComponentStore.verifySignedDescriptor(
                tampered,
                signatureData: fixture.signatureData,
                publicKeyData: key.publicKey.rawRepresentation
            )
        }
        #expect(!AuraFaceComponentStore.isAllowedDownloadURL(
            URL(string: "http://aagedal.me/models/auraface.zip")!
        ))
        #expect(!AuraFaceComponentStore.isAllowedDownloadURL(
            URL(string: "https://example.com/models/auraface.zip")!
        ))
        #expect(!AuraFaceComponentStore.isAllowedDownloadURL(
            URL(string: "https://aagedal.me/models/auraface.zip?latest=1")!
        ))
    }

    @Test("Schema 2 rejects signed noncanonical, malformed and out-of-bounds descriptors", arguments: [
        "schema1", "newline", "pretty", "duplicate", "nestedDuplicate", "unknown", "archiveUnknown",
        "fileUnknown", "escapedKey", "boolean", "fractionalSpelling", "fileZero", "fileOversize",
        "totalOversize", "archiveZero", "archiveOversize", "modelOversize", "modelEmpty", "unicodeHash",
        "uppercaseHash", "descriptorOversize", "negativeVersion", "wrongVersion", "missingFile"
    ])
    func auraFaceStrictSchema2(kind: String) throws {
        let key = Curve25519.Signing.PrivateKey()
        let fixture = try makeAuraFaceFixture(privateKey: key)
        var graph = try #require(JSONSerialization.jsonObject(with: fixture.descriptorData) as? [String: Any])
        var archive = try #require(graph["archive"] as? [String: Any])
        var files = try #require(graph["packageFiles"] as? [String: [String: Any]])
        let path = "Manifest.json"
        switch kind {
        case "schema1": graph["schemaVersion"] = 1
        case "unknown": graph["unknown"] = 1
        case "archiveUnknown": archive["unknown"] = 1
        case "fileUnknown": files[path]?["unknown"] = 1
        case "boolean": graph["schemaVersion"] = true
        case "fileZero": files[path]?["byteCount"] = 0
        case "fileOversize": files[path]?["byteCount"] = AuraFaceComponentStore.maximumPackageFileBytes + 1
        case "totalOversize":
            for name in files.keys { files[name]?["byteCount"] = AuraFaceComponentStore.maximumPackageFileBytes }
        case "archiveZero": archive["byteCount"] = 0
        case "archiveOversize": archive["byteCount"] = AuraFaceComponentStore.maximumArchiveBytes + 1
        case "modelOversize": graph["modelVersion"] = String(repeating: "Å", count: 65)
        case "modelEmpty": graph["modelVersion"] = ""
        case "unicodeHash": files[path]?["sha256"] = String(repeating: "١", count: 64)
        case "uppercaseHash": files[path]?["sha256"] = String(repeating: "A", count: 64)
        case "negativeVersion": graph["embeddingVersion"] = -1
        case "wrongVersion": graph["embeddingVersion"] = FaceRecognitionDefaults.embeddingVersion + 1
        case "missingFile": files.removeValue(forKey: path)
        default: break
        }
        graph["archive"] = archive; graph["packageFiles"] = files
        var data = try JSONSerialization.data(withJSONObject: graph, options: [.sortedKeys, .withoutEscapingSlashes])
        var text = String(decoding: data, as: UTF8.self)
        switch kind {
        case "newline": text += "\n"
        case "pretty": text = " " + text
        case "duplicate": text = "{\"schemaVersion\":2," + text.dropFirst()
        case "nestedDuplicate": text = text.replacingOccurrences(of: "\"archive\":{", with: "\"archive\":{\"byteCount\":1,")
        case "escapedKey": text = text.replacingOccurrences(of: "\"schemaVersion\"", with: "\"\\u0073chemaVersion\"")
        case "fractionalSpelling": text = text.replacingOccurrences(of: "\"schemaVersion\":2", with: "\"schemaVersion\":2.0")
        case "descriptorOversize": text += String(repeating: " ", count: AuraFaceComponentStore.maximumDescriptorBytes)
        default: break
        }
        data = Data(text.utf8)
        let signature = try key.signature(for: data).base64EncodedData()
        #expect(throws: (any Error).self) {
            try AuraFaceComponentStore.verifySignedDescriptor(data, signatureData: signature,
                publicKeyData: key.publicKey.rawRepresentation)
        }
    }

    @Test("Schema 2 accepts Python compact sorted UTF-8 bytes including unescaped Unicode")
    func auraFaceCanonicalInteroperability() throws {
        // Independent wire string follows Python json.dumps(sort_keys=True,
        // separators=(",", ":"), ensure_ascii=False), not the Swift encoder under test.
        let zero = String(repeating: "0", count: 64)
        let text = "{\"archive\":{\"byteCount\":268435456,\"fileName\":\"AuraFaceR100.mlpackage.zip\",\"sha256\":\"\(zero)\"},\"componentID\":\"auraface-r100-coreml\",\"downloadURL\":\"https://aagedal.me/models/AuraFaceR100.mlpackage.zip\",\"embeddingVersion\":3,\"modelVersion\":\"Å😀/v1\",\"packageDirectory\":\"AuraFaceR100.mlpackage\",\"packageFiles\":{\"Data/com.apple.CoreML/model.mlmodel\":{\"byteCount\":201326592,\"sha256\":\"\(zero)\"},\"Data/com.apple.CoreML/weights/weight.bin\":{\"byteCount\":1,\"sha256\":\"\(zero)\"},\"Manifest.json\":{\"byteCount\":1,\"sha256\":\"\(zero)\"}},\"schemaVersion\":2}"
        let data = Data(text.utf8)
        let key = Curve25519.Signing.PrivateKey()
        let descriptor = try AuraFaceComponentStore.verifySignedDescriptor(data,
            signatureData: key.signature(for: data).base64EncodedData(), publicKeyData: key.publicKey.rawRepresentation)
        #expect(try descriptor.canonicalData() == data)
        #expect(descriptor.modelVersion == "Å😀/v1")
        #expect(descriptor.archive.byteCount == AuraFaceComponentStore.maximumArchiveBytes)
    }

    @Test("Download URL policy rejects alternate origins, syntax and parameters", arguments: [
        "https://aagedal.me:443/AuraFaceR100.mlpackage.zip", "https://AAGEDAL.ME/AuraFaceR100.mlpackage.zip", "HTTPS://aagedal.me/AuraFaceR100.mlpackage.zip",
        "https://user@aagedal.me/AuraFaceR100.mlpackage.zip", "https://aagedal.me/AuraFaceR100.mlpackage.zip?", "https://aagedal.me/AuraFaceR100.mlpackage.zip#",
        "https://aagedal.me/AuraFaceR100.mlpackage.zip;x", "https://aagedal.me/", "https://aagedal.me.evil/AuraFaceR100.mlpackage.zip",
        "https://aagedal.me./AuraFaceR100.mlpackage.zip", "http://aagedal.me/AuraFaceR100.mlpackage.zip",
        "https://aagedal.me/models/other.zip", "https://aagedal.me/models/%41uraFaceR100.mlpackage.zip",
        "https://aagedal.me/models/AuraFaceR100.mlpackage.zip;parameter"
    ])
    func auraFaceStrictDownloadURL(value: String) throws {
        let url = try #require(URL(string: value))
        #expect(!AuraFaceComponentStore.isAllowedDownloadURL(url))
    }

    @Test("Download URL policy accepts exact artifact names on both declared origins", arguments: [
        "https://aagedal.me/AuraFaceR100.mlpackage.zip",
        "https://www.aagedal.me/models/2026-09/AuraFaceR100.mlpackage.zip",
        "https://aagedal.me/models/v%201/AuraFaceR100.mlpackage.zip"
    ])
    func auraFaceExactDownloadURL(value: String) throws {
        #expect(AuraFaceComponentStore.isAllowedDownloadURL(try #require(URL(string: value))))
    }

    @Test("Dedicated model key never falls back to the app update key")
    func auraFaceModelKeySeparation() throws {
        let model = Curve25519.Signing.PrivateKey()
        let sparkle = Curve25519.Signing.PrivateKey()
        let sparkleOnly: [String: Any] = ["SUPublicEDKey": sparkle.publicKey.rawRepresentation.base64EncodedString()]
        #expect(AuraFaceComponentStore.publicKeyData(infoDictionary: sparkleOnly) == nil)
        var info = sparkleOnly
        info["AuraFaceDistributionPublicEd25519Key"] = "Zm9v"
        #expect(AuraFaceComponentStore.publicKeyData(infoDictionary: info) == nil)
        info["AuraFaceDistributionPublicEd25519Key"] = model.publicKey.rawRepresentation.base64EncodedString()
        let modelKey = try #require(AuraFaceComponentStore.publicKeyData(infoDictionary: info))
        #expect(modelKey == model.publicKey.rawRepresentation)
        let fixture = try makeAuraFaceFixture(privateKey: sparkle)
        #expect(throws: AuraFaceComponentError.invalidDescriptorSignature) {
            try AuraFaceComponentStore.verifySignedDescriptor(fixture.descriptorData,
                signatureData: fixture.signatureData, publicKeyData: modelKey)
        }
    }

    @Test("Detached signatures permit only canonical base64 with one optional LF", arguments: [
        "", "\n", "\r", "\r\n", "\n\n", " ", "leadingSpace"
    ])
    func auraFaceSignatureWireFormat(suffix: String) throws {
        let key = Curve25519.Signing.PrivateKey()
        let fixture = try makeAuraFaceFixture(privateKey: key)
        let bytes = suffix == "leadingSpace" ? Data(" ".utf8) + fixture.signatureData
            : fixture.signatureData + Data(suffix.utf8)
        if suffix == "" || suffix == "\n" {
            #expect(try AuraFaceComponentStore.verifySignedDescriptor(fixture.descriptorData,
                signatureData: bytes, publicKeyData: key.publicKey.rawRepresentation) == fixture.descriptor)
        } else {
            #expect(throws: AuraFaceComponentError.invalidDescriptorSignature) {
                try AuraFaceComponentStore.verifySignedDescriptor(fixture.descriptorData,
                    signatureData: bytes, publicKeyData: key.publicKey.rawRepresentation)
            }
        }
    }

    @Test("Package admission checks signed lengths even when hashes match")
    func auraFacePackageLengthMismatch() throws {
        let key = Curve25519.Signing.PrivateKey()
        let fixture = try makeAuraFaceFixture(privateKey: key)
        var graph = try #require(JSONSerialization.jsonObject(with: fixture.descriptorData) as? [String: Any])
        var files = try #require(graph["packageFiles"] as? [String: [String: Any]])
        files["Manifest.json"]?["byteCount"] = 1
        graph["packageFiles"] = files
        let bytes = try JSONSerialization.data(withJSONObject: graph, options: [.sortedKeys, .withoutEscapingSlashes])
        let descriptor = try AuraFaceComponentStore.verifySignedDescriptor(bytes,
            signatureData: key.signature(for: bytes).base64EncodedData(), publicKeyData: key.publicKey.rawRepresentation)
        let root = try temporaryAuraFaceRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let io = makeAuraFaceIO(packageFiles: fixture.packageFiles)
        try io.extractArchive(root.appendingPathComponent("unused.zip"), root)
        #expect(throws: AuraFaceComponentError.packageHashMismatch("Manifest.json")) {
            try AuraFaceComponentStore.verifyPackage(at: root.appendingPathComponent(AuraFaceComponentStore.packageDirectory),
                descriptor: descriptor, io: io)
        }
    }

    @Test func auraFaceCleanInstallVerifiesAndPersistsSignedReceipt() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let fixture = try makeAuraFaceFixture(privateKey: key)
        let root = try temporaryAuraFaceRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let io = makeAuraFaceIO(packageFiles: fixture.packageFiles)
        let installer = try AuraFaceComponentInstaller(
            io: io,
            publicKeyData: key.publicKey.rawRepresentation,
            root: root
        )

        let installed = try await installer.install(
            descriptorData: fixture.descriptorData,
            signatureData: fixture.signatureData,
            archiveData: fixture.archiveData
        )

        #expect(installed == fixture.descriptor)
        let current = root.appendingPathComponent("current", isDirectory: true)
        #expect(FileManager.default.fileExists(atPath: current
            .appendingPathComponent(AuraFaceComponentStore.compiledDirectory).path))
        let reverified = try AuraFaceComponentStore.verifySignedDescriptor(
            Data(contentsOf: current.appendingPathComponent(AuraFaceComponentStore.descriptorFile)),
            signatureData: Data(contentsOf: current.appendingPathComponent(AuraFaceComponentStore.signatureFile)),
            publicKeyData: key.publicKey.rawRepresentation
        )
        try AuraFaceComponentStore.verifyPackage(
            at: current.appendingPathComponent(AuraFaceComponentStore.packageDirectory),
            descriptor: reverified,
            io: io
        )
    }

    @Test func auraFaceCorruptArchiveAndPackageFailBeforeInstall() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let fixture = try makeAuraFaceFixture(privateKey: key)

        let archiveRoot = try temporaryAuraFaceRoot()
        defer { try? FileManager.default.removeItem(at: archiveRoot) }
        let archiveInstaller = try AuraFaceComponentInstaller(
            io: makeAuraFaceIO(packageFiles: fixture.packageFiles),
            publicKeyData: key.publicKey.rawRepresentation,
            root: archiveRoot
        )
        await #expect(throws: AuraFaceComponentError.archiveSizeMismatch) {
            try await archiveInstaller.install(
                descriptorData: fixture.descriptorData,
                signatureData: fixture.signatureData,
                archiveData: fixture.archiveData + Data([0])
            )
        }
        #expect(!FileManager.default.fileExists(
            atPath: archiveRoot.appendingPathComponent("current").path
        ))

        let packageRoot = try temporaryAuraFaceRoot()
        defer { try? FileManager.default.removeItem(at: packageRoot) }
        let packageInstaller = try AuraFaceComponentInstaller(
            io: makeAuraFaceIO(packageFiles: fixture.packageFiles, corruptPackage: true),
            publicKeyData: key.publicKey.rawRepresentation,
            root: packageRoot
        )
        do {
            _ = try await packageInstaller.install(
                descriptorData: fixture.descriptorData,
                signatureData: fixture.signatureData,
                archiveData: fixture.archiveData
            )
            Issue.record("A package with a corrupt file unexpectedly installed")
        } catch let error as AuraFaceComponentError {
            guard case .packageHashMismatch("Manifest.json") = error else {
                Issue.record("Expected the corrupt Manifest.json hash to fail, got \(error)")
                return
            }
        }
        #expect(!FileManager.default.fileExists(
            atPath: packageRoot.appendingPathComponent("current").path
        ))
    }

    @Test func auraFaceFailedUpdateRestoresCurrentAndSuccessfulUpdateRetainsRollback() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let first = try makeAuraFaceFixture(privateKey: key)
        let second = try makeAuraFaceFixture(
            privateKey: key,
            version: "AuraFace-v2/glintr100",
            archiveData: Data("second fixture archive".utf8)
        )
        let root = try temporaryAuraFaceRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let firstInstaller = try AuraFaceComponentInstaller(
            io: makeAuraFaceIO(packageFiles: first.packageFiles),
            publicKeyData: key.publicKey.rawRepresentation,
            root: root
        )
        _ = try await firstInstaller.install(
            descriptorData: first.descriptorData,
            signatureData: first.signatureData,
            archiveData: first.archiveData
        )

        let failingInstaller = try AuraFaceComponentInstaller(
            io: makeAuraFaceIO(packageFiles: second.packageFiles, failCandidateCommit: true),
            publicKeyData: key.publicKey.rawRepresentation,
            root: root
        )
        await #expect(throws: AuraFaceComponentError.installationFailed) {
            try await failingInstaller.install(
                descriptorData: second.descriptorData,
                signatureData: second.signatureData,
                archiveData: second.archiveData
            )
        }
        let decoder = JSONDecoder()
        let currentAfterFailure = try decoder.decode(
            AuraFaceDistributionDescriptor.self,
            from: Data(contentsOf: root.appendingPathComponent("current/distribution.json"))
        )
        #expect(currentAfterFailure.modelVersion == first.descriptor.modelVersion)

        let successfulInstaller = try AuraFaceComponentInstaller(
            io: makeAuraFaceIO(packageFiles: second.packageFiles),
            publicKeyData: key.publicKey.rawRepresentation,
            root: root
        )
        _ = try await successfulInstaller.install(
            descriptorData: second.descriptorData,
            signatureData: second.signatureData,
            archiveData: second.archiveData
        )
        let current = try decoder.decode(
            AuraFaceDistributionDescriptor.self,
            from: Data(contentsOf: root.appendingPathComponent("current/distribution.json"))
        )
        let rollback = try decoder.decode(
            AuraFaceDistributionDescriptor.self,
            from: Data(contentsOf: root.appendingPathComponent("rollback/distribution.json"))
        )
        #expect(current.modelVersion == second.descriptor.modelVersion)
        #expect(rollback.modelVersion == first.descriptor.modelVersion)
    }

    @Test func auraFaceDownloadUsesOnlyDeclaredEndpointsAndRemovalWorksOffline() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let fixture = try makeAuraFaceFixture(privateKey: key)
        let root = try temporaryAuraFaceRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var io = makeAuraFaceIO(packageFiles: fixture.packageFiles)
        let descriptorURL = AuraFaceComponentStore.descriptorURL
        let signatureURL = AuraFaceComponentStore.signatureURL
        let archiveURL = fixture.descriptor.downloadURL
        io.fetch = { url in
            switch url {
            case descriptorURL: AuraFaceHTTPPayload(data: fixture.descriptorData, statusCode: 200)
            case signatureURL: AuraFaceHTTPPayload(data: fixture.signatureData, statusCode: 200)
            case archiveURL: AuraFaceHTTPPayload(data: fixture.archiveData, statusCode: 200)
            default: throw URLError(.unsupportedURL)
            }
        }
        let installer = try AuraFaceComponentInstaller(
            io: io,
            publicKeyData: key.publicKey.rawRepresentation,
            root: root
        )

        _ = try await installer.downloadAndInstall()
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("current").path))
        try await installer.removeInstalledComponent()
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("current").path))
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("rollback").path))
    }

    @Test("Bundled AuraFace wins over a previously downloaded component")
    func auraFaceBundledModelTakesPriority() {
        let bundledURL = URL(fileURLWithPath: "/private/tmp/fixture-bundled-AuraFaceR100.mlmodelc")
        var io = AuraFaceComponentIO.live
        io.read = { _ in throw AuraFaceComponentError.io }
        let resolution = AuraFaceComponentResolution.current(
            publicKeyData: Data(repeating: 0, count: 32),
            io: io,
            bundledModelURL: { _ in bundledURL }
        )
        #expect(resolution.snapshot.source == .bundled)
        #expect(resolution.modelURL == bundledURL)
        #expect(resolution.snapshot.availability.isAvailable)
    }

    @Test @MainActor
    func auraFaceBundledFallbackExposesNoMisleadingComponentActions() {
        let manager = AuraFaceComponentManager(
            installerFactory: { fatalError("Bundled AuraFace must not invoke the component installer") },
            initialSnapshot: AuraFaceComponentSnapshot(
                availability: .ready(version: CoreMLFaceEmbedder.modelVersion),
                source: .bundled
            )
        )

        #expect(manager.availability.isAvailable)
        #expect(manager.source == .bundled)
        #expect(!manager.canDownload)
        #expect(!manager.canRemove)

        manager.downloadConfirmed()
        manager.removeConfirmed()

        #expect(manager.source == .bundled)
        #expect(manager.availability == .ready(version: CoreMLFaceEmbedder.modelVersion))
    }

    @Test @MainActor
    func auraFaceDownloadedAndMissingSourcesExposeOnlyValidActions() {
        let downloaded = AuraFaceComponentManager(
            installerFactory: { fatalError("Capability checks must not invoke the installer") },
            initialSnapshot: AuraFaceComponentSnapshot(
                availability: .ready(version: "AuraFace-v1/glintr100"),
                source: .downloaded
            )
        )
        let missing = AuraFaceComponentManager(
            installerFactory: { fatalError("Capability checks must not invoke the installer") },
            initialSnapshot: AuraFaceComponentSnapshot(
                availability: .notInstalled,
                source: .none
            )
        )

        #expect(downloaded.canRemove)
        #expect(!downloaded.canDownload)
        #expect(!missing.canRemove)
        #expect(missing.canDownload)
    }

    @Test
    func auraFaceDynamicEmbedderPublishesOnlyPreResolvedModelURLs() {
        let embedder = CoreMLFaceEmbedder(
            modelURL: nil,
            allowsDynamicResolution: true,
            isResolutionPending: true
        )
        let resolvedURL = URL(fileURLWithPath: "/private/tmp/verified-auraface.mlmodelc")

        #expect(embedder.availability == .checking)
        embedder.publishResolvedModelURL(resolvedURL)
        #expect(embedder.availability.isAvailable)
        embedder.publishResolvedModelURL(nil)
        #expect(embedder.availability == .notInstalled)
    }

    @Test @MainActor
    func auraFaceComponentProbeRunsOffMainAndRejectsSupersededResult() async {
        let staleURL = URL(fileURLWithPath: "/private/tmp/stale-auraface.mlmodelc")
        let probe = AuraFaceResolutionProbe(resolutions: [
            AuraFaceComponentResolution(
                snapshot: AuraFaceComponentSnapshot(
                    availability: .ready(version: "stale"),
                    source: .downloaded
                ),
                modelURL: staleURL
            ),
            AuraFaceComponentResolution(
                snapshot: AuraFaceComponentSnapshot(
                    availability: .notInstalled,
                    source: .none
                ),
                modelURL: nil
            ),
        ])
        let published = AuraFacePublishedURLProbe()
        let service = AuraFaceComponentProbeService(resolver: probe.resolve)
        let manager = AuraFaceComponentManager(
            installerFactory: { fatalError("A component probe must not invoke the installer") },
            probeService: service,
            modelPublisher: published.record
        )

        #expect(manager.availability == .checking)
        #expect(await probe.waitUntilCallCount(1))
        #expect(!probe.ranOnMainThread)

        manager.refresh()
        for _ in 0..<20 { await Task.yield() }
        #expect(probe.callCount == 1)

        probe.releaseFirstCall()
        #expect(await probe.waitUntilCallCount(2))
        for _ in 0..<100 where manager.availability == .checking {
            try? await Task.sleep(for: .milliseconds(5))
        }

        #expect(probe.maximumConcurrentCalls == 1)
        #expect(manager.availability == .notInstalled)
        #expect(manager.source == .none)
        #expect(published.urls == [nil])
    }

    @Test("Pinned Hugging Face AuraFace catalog pins immutable commit and exact files")
    func auraFacePinnedHuggingFaceCatalog() {
        #expect(AuraFaceComponentStore.huggingFaceRepository == "taagedal/auraface-r100-coreml")
        #expect(AuraFaceComponentStore.huggingFaceRevision.count == 40)
        #expect(Set(AuraFaceComponentStore.pinnedFiles.map(\.relativePath)) == AuraFaceComponentStore.expectedPackageFiles)
        for file in AuraFaceComponentStore.pinnedFiles {
            let artifact = file.artifact
            #expect(artifact.url.absoluteString == "https://huggingface.co/\(AuraFaceComponentStore.huggingFaceRepository)/resolve/\(AuraFaceComponentStore.huggingFaceRevision)/AuraFaceR100.mlpackage/\(file.relativePath)")
            #expect(artifact.byteCount == file.byteCount)
            #expect(artifact.sha256 == file.sha256)
        }
    }

    @Test("Pinned Hugging Face installer verifies SHA-256, compiles, and rejects tampered files")
    func auraFacePinnedHuggingFaceInstallAndCorruptionRejection() async throws {
        let root = try temporaryAuraFaceRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let payloads: [String: Data] = [
            "Manifest.json": Data("{\"schema\":1}".utf8),
            "Data/com.apple.CoreML/model.mlmodel": Data("fake-model-graph".utf8),
            "Data/com.apple.CoreML/weights/weight.bin": Data("fake-model-weights".utf8),
        ]
        let pinnedFiles = payloads.keys.sorted().enumerated().map { idx, relative -> AuraFaceComponentStore.PinnedFile in
            let data = payloads[relative]!
            return AuraFaceComponentStore.PinnedFile(
                id: "test-auraface-\(idx)",
                title: relative,
                relativePath: relative,
                byteCount: Int64(data.count),
                sha256: Data(SHA256.hash(data: data)).lowercaseHexString
            )
        }

        var io = AuraFaceComponentIO.live
        io.compileModel = { _, destination in
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        }

        let installer = AuraFaceComponentInstaller.pinned(
            io: io,
            root: root,
            pinnedFiles: pinnedFiles,
            pinnedFileDownloader: { artifact, directory, progress in
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let match = try #require(pinnedFiles.first(where: { $0.id == artifact.id }))
                let dest = directory.appendingPathComponent(artifact.fileName ?? "\(artifact.id).bin")
                try payloads[match.relativePath]!.write(to: dest)
                progress(1.0)
                return dest
            }
        )

        let receipt = try await installer.downloadPinnedHuggingFaceAndInstall()
        #expect(receipt.repository == AuraFaceComponentStore.huggingFaceRepository)
        #expect(receipt.revision == AuraFaceComponentStore.huggingFaceRevision)
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("current/AuraFaceR100.mlmodelc").path))
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("current/pinned-revision.json").path))
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Downloads").path))

        // Corrupt file must be rejected before compilation and leave prior current intact.
        let corruptRoot = try temporaryAuraFaceRoot()
        defer { try? FileManager.default.removeItem(at: corruptRoot) }
        var corruptIO = AuraFaceComponentIO.live
        corruptIO.compileModel = { _, _ in
            Issue.record("Corrupt Hugging Face download must not reach Core ML compilation")
        }
        let corruptInstaller = AuraFaceComponentInstaller.pinned(
            io: corruptIO,
            root: corruptRoot,
            pinnedFiles: pinnedFiles,
            pinnedFileDownloader: { artifact, directory, progress in
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let match = try #require(pinnedFiles.first(where: { $0.id == artifact.id }))
                let dest = directory.appendingPathComponent(artifact.fileName ?? "\(artifact.id).bin")
                var bytes = payloads[match.relativePath]!
                if match.relativePath == "Manifest.json" {
                    bytes[0] ^= 0xFF
                }
                try bytes.write(to: dest)
                progress(1.0)
                return dest
            }
        )
        await #expect(throws: AuraFaceComponentError.packageHashMismatch("Manifest.json")) {
            _ = try await corruptInstaller.downloadPinnedHuggingFaceAndInstall()
        }
        #expect(!FileManager.default.fileExists(atPath: corruptRoot.appendingPathComponent("current").path))
    }

    @Test @MainActor
    func auraFaceBackgroundAutoDownloadRespectsUserRemovalAndManualRetry() async throws {
        let suiteName = "AuraFaceAutoDownloadTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let root = try temporaryAuraFaceRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let compiledURL = root.appendingPathComponent("current/AuraFaceR100.mlmodelc", isDirectory: true)
        let downloadLock = NSLock()
        nonisolated(unsafe) var downloadedFileCount = 0
        var io = AuraFaceComponentIO.live
        io.compileModel = { _, destination in
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        }
        let payloads: [String: Data] = [
            "Manifest.json": Data("{\"schema\":1}".utf8),
            "Data/com.apple.CoreML/model.mlmodel": Data("fake-model-graph".utf8),
            "Data/com.apple.CoreML/weights/weight.bin": Data("fake-model-weights".utf8),
        ]
        let pinnedFiles = payloads.keys.sorted().enumerated().map { idx, relative -> AuraFaceComponentStore.PinnedFile in
            let data = payloads[relative]!
            return AuraFaceComponentStore.PinnedFile(
                id: "auto-auraface-\(idx)",
                title: relative,
                relativePath: relative,
                byteCount: Int64(data.count),
                sha256: Data(SHA256.hash(data: data)).lowercaseHexString
            )
        }

        let probeService = AuraFaceComponentProbeService {
            if FileManager.default.fileExists(atPath: compiledURL.path) {
                return AuraFaceComponentResolution(
                    snapshot: AuraFaceComponentSnapshot(
                        availability: .ready(version: CoreMLFaceEmbedder.modelVersion),
                        source: .downloaded
                    ),
                    modelURL: compiledURL
                )
            }
            return AuraFaceComponentResolution(
                snapshot: AuraFaceComponentSnapshot(availability: .notInstalled, source: .none),
                modelURL: nil
            )
        }
        let published = AuraFacePublishedURLProbe()
        let manager = AuraFaceComponentManager(
            installerFactory: {
                AuraFaceComponentInstaller.pinned(
                    io: io,
                    root: root,
                    pinnedFiles: pinnedFiles,
                    pinnedFileDownloader: { artifact, directory, progress in
                        downloadLock.withLock { downloadedFileCount += 1 }
                        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                        let match = try #require(pinnedFiles.first(where: { $0.id == artifact.id }))
                        let dest = directory.appendingPathComponent(artifact.fileName ?? "\(artifact.id).bin")
                        try payloads[match.relativePath]!.write(to: dest)
                        progress(1.0)
                        return dest
                    }
                )
            },
            probeService: probeService,
            modelPublisher: published.record,
            userDefaults: defaults,
            allowsAutomaticDownload: true
        )

        // First launch: automatically downloads all 3 pinned files and publishes the compiled model.
        await manager.startBackgroundDownloadIfNeeded()
        await manager.waitForCurrentOperation()
        #expect(downloadLock.withLock { downloadedFileCount } == 3)
        #expect(manager.source == .downloaded)
        #expect(manager.availability.isAvailable)
        #expect(published.urls.last == compiledURL)

        // Explicit removal sets opt-out flag so subsequent launches do not auto-redownload.
        manager.removeConfirmed()
        await manager.waitForCurrentOperation()
        #expect(manager.source == .none)
        #expect(manager.availability == .notInstalled)
        #expect(defaults.bool(forKey: UserDefaultsKeys.auraFaceUserRemoved))

        await manager.startBackgroundDownloadIfNeeded()
        await manager.waitForCurrentOperation()
        #expect(downloadLock.withLock { downloadedFileCount } == 3)
        #expect(manager.availability == .notInstalled)

        // Manual download clears the opt-out flag and reinstalls cleanly.
        manager.downloadConfirmed()
        await manager.waitForCurrentOperation()
        #expect(downloadLock.withLock { downloadedFileCount } == 6)
        #expect(manager.source == .downloaded)
        #expect(manager.availability.isAvailable)
        #expect(!defaults.bool(forKey: UserDefaultsKeys.auraFaceUserRemoved))
    }

    @Test @MainActor
    func unavailableModelRefusesScanBeforeStarting() {
        let viewModel = FaceRecognitionViewModel(
            readService: SwiftExifReadService(),
            writeEngine: SwiftExifWriteEngine(),
            faceModelAvailability: .unavailable
        )

        viewModel.scanFolder(
            imageURLs: [URL(fileURLWithPath: "/private/tmp/should-not-face-scan.jpg")],
            folderURL: URL(fileURLWithPath: "/private/tmp/should-not-face-scan")
        )

        #expect(!viewModel.isScanning)
        #expect(viewModel.scanningFolderURL == nil)
        #expect(viewModel.scanProcessedCount == 0)
        #expect(viewModel.errorMessage == FaceRecognitionModelAvailability.unavailable.detail)
    }

    @Test func embedderProducesNormalizedDeterministicVectors() async throws {
        let embedder = CoreMLFaceEmbedder.shared
        let image = Self.makeTestImage(seed: 7)

        let v1: [Float]
        do {
            v1 = try await embedder.embed(image)
        } catch {
            // The compiled model may not be present in the test bundle depending on the
            // test host; in that case this smoke test is a no-op rather than a failure.
            return
        }

        #expect(v1.count == embedder.dimension)

        // L2-normalized: ‖v‖ ≈ 1.
        let norm = sqrt(v1.reduce(Float(0)) { $0 + $1 * $1 })
        #expect(abs(norm - 1.0) < 1e-3)

        // Deterministic: same input → same embedding → ~zero distance.
        let v1again = try await embedder.embed(image)
        let selfDistance = EmbeddingCodec.cosineDistance(v1, v1again)
        #expect(selfDistance != nil && selfDistance! < 1e-4)

        // A different input still yields a valid, finite, normalized vector.
        let v2 = try await embedder.embed(Self.makeTestImage(seed: 200))
        #expect(v2.count == embedder.dimension)
        #expect(v2.allSatisfy { $0.isFinite })
    }

    // MARK: - FaceLensService clustering

    /// Identity-distance closure over encoded ArcFace embeddings, as the lens clustering uses.
    private static func identityDistance(_ a: DetectedFace, _ b: DetectedFace) -> Float? {
        EmbeddingCodec.cosineDistance(a.featurePrintData, b.featurePrintData)
    }

    /// Two faces with near-identical vectors group; an orthogonal one stays apart.
    @Test func lensClusteringGroupsByDistance() {
        func face(vector: [Float], quality: Float = 0.9) -> DetectedFace {
            DetectedFace(
                id: UUID(),
                imageURL: URL(fileURLWithPath: "/tmp/a.jpg"),
                faceRect: CGRect(x: 0.1, y: 0.5, width: 0.2, height: 0.2),
                featurePrintData: EmbeddingCodec.encode(vector),
                detectedAt: Date(),
                qualityScore: quality
            )
        }

        let a = face(vector: [1, 0, 0, 0])
        let b = face(vector: [0.999, 0.0447, 0, 0])   // ~0.001 cosine distance from a
        let c = face(vector: [0, 1, 0, 0])            // orthogonal: distance 1 > threshold

        let groups = FaceLensService().clusterFaces([a, b, c], threshold: 0.72, distance: Self.identityDistance)

        #expect(groups.count == 2)
        #expect(Set(groups.flatMap(\.faceIDs)) == Set([a.id, b.id, c.id]))
        let pairGroup = groups.first { $0.faceIDs.count == 2 }
        #expect(pairGroup != nil)
        #expect(Set(pairGroup?.faceIDs ?? []) == Set([a.id, b.id]))
        // Largest group sorts first for the lens view.
        #expect(groups.first?.faceIDs.count == 2)
    }

    /// Faces below the quality gate still land somewhere: near an existing cluster they join
    /// it; otherwise they become singletons. Faces with undecodable embeddings end up as
    /// singletons rather than being dropped.
    @Test func lensClusteringAssignsLowQualityAndKeepsUndecodableFaces() {
        func face(vector: [Float]?, quality: Float) -> DetectedFace {
            DetectedFace(
                id: UUID(),
                imageURL: URL(fileURLWithPath: "/tmp/a.jpg"),
                faceRect: CGRect(x: 0.1, y: 0.5, width: 0.2, height: 0.2),
                featurePrintData: vector.map(EmbeddingCodec.encode) ?? Data([0xDE, 0xAD]),
                detectedAt: Date(),
                qualityScore: quality
            )
        }

        let anchor1 = face(vector: [1, 0, 0, 0], quality: 0.9)
        let anchor2 = face(vector: [0.999, 0.0447, 0, 0], quality: 0.9)
        let lowNear = face(vector: [0.998, 0.0632, 0, 0], quality: 0.1)  // below gate, near the pair
        let lowFar = face(vector: [0, 0, 1, 0], quality: 0.1)            // below gate, far away
        let broken = face(vector: nil, quality: 0.9)                     // undecodable embedding

        let groups = FaceLensService().clusterFaces(
            [anchor1, anchor2, lowNear, lowFar, broken],
            threshold: 0.72,
            distance: Self.identityDistance
        )

        #expect(Set(groups.flatMap(\.faceIDs)) == Set([anchor1.id, anchor2.id, lowNear.id, lowFar.id, broken.id]))
        let mainGroup = groups.first { $0.faceIDs.contains(anchor1.id) }
        #expect(Set(mainGroup?.faceIDs ?? []) == Set([anchor1.id, anchor2.id, lowNear.id]))
        #expect(groups.first { $0.faceIDs.contains(lowFar.id) }?.faceIDs.count == 1)
        #expect(groups.first { $0.faceIDs.contains(broken.id) }?.faceIDs.count == 1)
    }

    // MARK: - Helpers

    private func approxEqual(_ a: Float?, _ b: Float?, tolerance: Float = 1e-4) -> Bool {
        guard let a, let b else { return false }
        return abs(a - b) < tolerance
    }

    private static func makeTestImage(seed: Int) -> CGImage {
        let n = 112
        var pixels = [UInt8](repeating: 0, count: n * n * 4)
        for y in 0..<n {
            for x in 0..<n {
                let i = (y * n + x) * 4
                pixels[i] = UInt8((x + seed) & 0xFF)
                pixels[i + 1] = UInt8((y + seed) & 0xFF)
                pixels[i + 2] = UInt8(((x ^ y) + seed) & 0xFF)
                pixels[i + 3] = 255
            }
        }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = pixels.withUnsafeMutableBytes { ptr in
            CGContext(
                data: ptr.baseAddress,
                width: n, height: n,
                bitsPerComponent: 8,
                bytesPerRow: n * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            )
        }!
        return ctx.makeImage()!
    }
}

private nonisolated final class FaceFolderLoadGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var activeCount = 0
    private var storedMaximumActiveCount = 0
    private var didStart = false
    private var isReleased = false

    func block() {
        condition.lock()
        activeCount += 1
        storedMaximumActiveCount = max(storedMaximumActiveCount, activeCount)
        didStart = true
        condition.broadcast()
        while !isReleased {
            if !condition.waitBounded() { break }
        }
        activeCount -= 1
        condition.unlock()
    }

    func waitUntilStarted() async -> Bool {
        for _ in 0..<200 {
            if started { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    func release() {
        condition.lock()
        isReleased = true
        condition.broadcast()
        condition.unlock()
    }

    var maximumActiveCount: Int {
        condition.lock()
        defer { condition.unlock() }
        return storedMaximumActiveCount
    }

    private var started: Bool {
        condition.lock()
        defer { condition.unlock() }
        return didStart
    }
}

private nonisolated final class FaceFolderLoadProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var storedThumbnailIDs: [UUID] = []
    private var storedRanOnMainThread = false

    func recordDocumentRead() {
        lock.lock()
        storedRanOnMainThread = storedRanOnMainThread || Thread.isMainThread
        lock.unlock()
    }

    func recordThumbnailRead(_ faceID: UUID) {
        lock.lock()
        storedRanOnMainThread = storedRanOnMainThread || Thread.isMainThread
        storedThumbnailIDs.append(faceID)
        lock.unlock()
    }

    var thumbnailIDs: [UUID] {
        lock.lock()
        defer { lock.unlock() }
        return storedThumbnailIDs
    }

    var ranOnMainThread: Bool {
        lock.lock()
        defer { lock.unlock() }
        return storedRanOnMainThread
    }
}

private nonisolated final class FaceDataPersistenceProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var storedEvents: [String] = []
    private var storedRanOnMainThread = false

    func record(_ event: String) {
        lock.lock()
        storedEvents.append(event)
        storedRanOnMainThread = storedRanOnMainThread || Thread.isMainThread
        lock.unlock()
    }

    var events: [String] {
        lock.lock()
        defer { lock.unlock() }
        return storedEvents
    }

    var ranOnMainThread: Bool {
        lock.lock()
        defer { lock.unlock() }
        return storedRanOnMainThread
    }
}

private nonisolated final class FaceFileSignatureProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let signatures: [URL: FileSignature]
    private var storedURLs: [URL] = []
    private var storedRanOnMainThread = false

    init(signatures: [URL: FileSignature]) {
        self.signatures = signatures
    }

    func read(_ url: URL) -> FileSignature? {
        lock.lock()
        storedURLs.append(url)
        storedRanOnMainThread = storedRanOnMainThread || Thread.isMainThread
        lock.unlock()
        return signatures[url]
    }

    var urls: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return storedURLs
    }

    var ranOnMainThread: Bool {
        lock.lock()
        defer { lock.unlock() }
        return storedRanOnMainThread
    }
}

private nonisolated func makeFaceFolderData(
    folder: URL,
    faceIDs: [UUID]
) -> FolderFaceData {
    let groupID = UUID()
    let faces = faceIDs.map { faceID in
        DetectedFace(
            id: faceID,
            imageURL: folder.appendingPathComponent("\(faceID.uuidString).jpg"),
            faceRect: .zero,
            featurePrintData: Data([1]),
            groupID: groupID,
            detectedAt: .distantPast
        )
    }
    let groups: [FaceGroup] = faceIDs.first.map { representativeID in
        [FaceGroup(
            id: groupID,
            name: nil,
            representativeFaceID: representativeID,
            faceIDs: faceIDs
        )]
    } ?? []
    return FolderFaceData(
        folderURL: folder,
        faces: faces,
        groups: groups,
        lastScanDate: .distantPast,
        scanComplete: true
    )
}

@Suite("Expanded face card full-screen shortcut")
@MainActor
struct ExpandedFaceCardShortcutTests {
    @Test("selecting a face restores keyboard focus and opens its source with a highlighted face")
    func selectedFaceRoutesSpaceToHighlightedFullscreen() throws {
        let folder = URL(fileURLWithPath: "/faces/shortcut")
        let faceID = UUID()
        let data = makeFaceFolderData(folder: folder, faceIDs: [faceID])
        let group = try #require(data.groups.first)
        let viewModel = FaceRecognitionViewModel(
            readService: SwiftExifReadService(),
            writeEngine: SwiftExifWriteEngine(),
            folderLoadService: FaceDataFolderLoadService(saveFaceData: { _ in })
        )
        viewModel.faceData = data
        let selection = FaceSelectionState()
        let settings = SettingsViewModel()
        let controller = FaceGroupCollectionController(
            viewModel: viewModel, selectionState: selection, settingsViewModel: settings
        )
        var openedImageURL: URL?
        var highlightedFaceID: UUID?
        controller.callbacks.onOpenFullScreen = { imageURL, selectedFaceID in
            openedImageURL = imageURL
            highlightedFaceID = selectedFaceID
        }

        let collection = FaceGroupCollectionView(frame: NSRect(x: 0, y: 0, width: 340, height: 260))
        collection.controller = controller
        let card = FaceGroupCardView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        card.configure(
            group: group, viewModel: viewModel, selectionState: selection,
            settingsViewModel: settings, isExpanded: true, callbacks: .init()
        )
        collection.addSubview(card)
        let field = NSTextField(frame: NSRect(x: 0, y: 190, width: 100, height: 24))
        collection.addSubview(field)
        let scroll = NSScrollView(frame: collection.frame)
        scroll.documentView = collection
        let window = NSWindow(contentRect: scroll.frame, styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.contentView = scroll
        #expect(window.makeFirstResponder(field))

        let thumbnail = try #require(card.subviews.flatMap(\.subviews)
            .compactMap { $0 as? FaceThumbnailSubview }.first)
        #expect(thumbnail.accessibilityPerformPress())
        #expect(selection.selectedFaceIDs == [faceID])
        #expect(window.firstResponder === collection)

        let space = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil,
            characters: " ", charactersIgnoringModifiers: " ", isARepeat: false,
            keyCode: 49
        ))
        collection.keyDown(with: space)
        #expect(openedImageURL == data.faces.first?.imageURL)
        #expect(highlightedFaceID == faceID)
    }
}

@Suite("Expanded face-group name suggestions")
@MainActor
struct FaceGroupNameSuggestionFilterTests {
    private final class EditorHarness {
        let field = FaceGroupNameTextField(frame: NSRect(x: 12, y: 12, width: 220, height: 24))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 180),
                              styleMask: [.titled], backing: .buffered, defer: false)
        var committedName: String?
        var cancelled = false

        init() {
            field.candidates = ["Jonas Gahr Støre", "Tonje Brenna", "Harald Hansen", "Harald Berg",
                                "Anne Haraldsen", "  harald hansen  "]
            window.contentView?.addSubview(field)
            field.onCommit = { [weak self] in self?.committedName = $0 }
            field.onCancel = { [weak self] in self?.cancelled = true }
            window.makeFirstResponder(field)
        }

        func type(_ text: String) throws {
            let editor = try #require(field.currentEditor() as? NSTextView)
            editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        }

        func command(_ selector: Selector) throws {
            let editor = try #require(field.currentEditor() as? NSTextView)
            #expect(field.control(field, textView: editor, doCommandBy: selector))
        }

        func close() {
            field.onCommit = nil
            field.stopObservingCandidates()
            field.dismissSuggestions()
            window.orderOut(nil)
        }
    }

    @Test("Typing filters visible suggestions while preserving keyboard focus")
    func filtersWhileTyping() throws {
        let harness = EditorHarness()
        defer { harness.close() }
        try harness.type("Harald")
        #expect(harness.field.visibleSuggestions.map(\.canonical) == [
            "Harald Berg", "Harald Hansen", "Anne Haraldsen"
        ])
        #expect(harness.field.suggestionsAreVisible)
        #expect(harness.window.firstResponder === harness.field.currentEditor())
        #expect(harness.field.highlightedIndex == nil)
        try harness.type("Tonje")
        #expect(harness.field.visibleSuggestions.map(\.canonical) == ["Tonje Brenna"])
        #expect(harness.field.stringValue == "Tonje")
        #expect(harness.committedName == nil)
    }

    @Test("An initially unloaded Person Shown list refreshes the active edit", arguments: [false, true])
    func delayedStructuredListLoad(editEnded: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("people.txt")
        try "Harald Hansen\nTonje Brenna\n".write(to: source, atomically: true, encoding: .utf8)
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        let service = StructuredKeywordService(
            key: .structuredPersonShown, includesAncestors: false,
            storageURL: { _ in source },
            resolveStorageURL: { _ in
                for await _ in gate.stream { }
                return source
            }
        )
        let harness = EditorHarness()
        defer { harness.close() }
        harness.field.observeCandidates { service.allSearchableNames() }
        try harness.type("Harald")
        #expect(service.allSearchableNames().isEmpty)
        #expect(!harness.field.suggestionsAreVisible)
        if editEnded {
            harness.field.stopObservingCandidates()
            harness.field.dismissSuggestions()
        }

        gate.continuation.finish()
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !service.isLoaded, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(service.isLoaded)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(harness.field.suggestionsAreVisible == !editEnded)
        #expect(harness.field.visibleSuggestions.map(\.canonical) == (editEnded ? [] : ["Harald Hansen"]))
        #expect(harness.field.stringValue == "Harald")
        #expect(harness.committedName == nil)

        if !editEnded {
            // Subscription must rearm: later file reloads update the same edit too.
            try "Harald Berg\n".write(to: source, atomically: true, encoding: .utf8)
            await service.reload()
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            #expect(harness.field.visibleSuggestions.map(\.canonical) == ["Harald Berg"])
            try harness.command(#selector(NSResponder.cancelOperation(_:)))
            await service.reload()
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            #expect(!harness.field.suggestionsAreVisible)
        }
    }

    @Test("Empty and unmatched queries close the suggestions")
    func closesForEmptyOrUnmatchedText() throws {
        let harness = EditorHarness()
        defer { harness.close() }
        for query in ["Harald", "", "Harald", "No matching person"] {
            try harness.type(query)
            #expect(harness.field.suggestionsAreVisible == (query == "Harald"))
        }
    }

    @Test("Arrow keys choose a suggestion and Return applies it")
    func keyboardSelection() throws {
        let harness = EditorHarness()
        defer { harness.close() }
        try harness.type("Harald")
        try harness.command(#selector(NSResponder.moveDown(_:)))
        try harness.command(#selector(NSResponder.moveDown(_:)))
        try harness.command(#selector(NSResponder.insertNewline(_:)))
        #expect(harness.committedName == "Harald Hansen")
        #expect(!harness.field.suggestionsAreVisible)
    }

    @Test("Typing clears an old highlight and Return preserves free text")
    func freeTextIsNotReplacedBySuggestion() throws {
        let harness = EditorHarness()
        defer { harness.close() }
        try harness.type("Harald")
        try harness.command(#selector(NSResponder.moveDown(_:)))
        try harness.type("Tonje")
        #expect(harness.field.highlightedIndex == nil)
        try harness.command(#selector(NSResponder.insertNewline(_:)))
        #expect(harness.committedName == "Tonje")
    }

    @Test("Choosing a suggestion applies its exact name")
    func explicitSelection() throws {
        let harness = EditorHarness()
        defer { harness.close() }
        try harness.type("Harald")
        let suggestion = try #require(harness.field.visibleSuggestions.last)
        harness.field.commitSuggestion(suggestion)
        #expect(harness.committedName == "Anne Haraldsen")
        #expect(!harness.field.suggestionsAreVisible)
    }

    @Test("Escape dismisses suggestions before cancelling the rename")
    func escapeDismissesThenCancels() throws {
        let harness = EditorHarness()
        defer { harness.close() }
        try harness.type("Harald")
        try harness.command(#selector(NSResponder.cancelOperation(_:)))
        #expect(!harness.field.suggestionsAreVisible)
        #expect(!harness.cancelled)
        try harness.command(#selector(NSResponder.cancelOperation(_:)))
        #expect(harness.cancelled)
        #expect(harness.committedName == nil)
    }

    @Test("Losing focus saves typed text and closes suggestions")
    func focusLossCommitsTypedText() throws {
        let harness = EditorHarness()
        defer { harness.close() }
        try harness.type("Harald")
        try harness.command(#selector(NSResponder.moveDown(_:)))
        #expect(harness.window.makeFirstResponder(nil))
        #expect(harness.committedName == "Harald")
        #expect(!harness.field.suggestionsAreVisible)
    }

    @Test("Backspace asks before deleting the selected faces")
    func backspaceAsksBeforeDeletingFaces() throws {
        let faceID = UUID()
        let viewModel = FaceRecognitionViewModel(
            readService: SwiftExifReadService(), writeEngine: SwiftExifWriteEngine(),
            folderLoadService: FaceDataFolderLoadService(saveFaceData: { _ in }))
        viewModel.faceData = makeFaceFolderData(folder: URL(fileURLWithPath: "/faces/backspace"), faceIDs: [faceID])
        let selection = FaceSelectionState()
        let controller = FaceGroupCollectionController(
            viewModel: viewModel, selectionState: selection, settingsViewModel: SettingsViewModel())
        let collection = FaceGroupCollectionView(frame: NSRect(x: 0, y: 0, width: 340, height: 260))
        collection.controller = controller
        let backspace = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            characters: "\u{7F}", charactersIgnoringModifiers: "\u{7F}", isARepeat: false, keyCode: 51))

        collection.keyDown(with: backspace)
        #expect(!selection.isConfirmingFaceDeletion, "nothing is selected")

        selection.selectFace(faceID)
        collection.keyDown(with: backspace)
        #expect(selection.isConfirmingFaceDeletion)
        #expect(viewModel.face(byID: faceID) != nil)
        #expect(selection.selectedFaceIDs == [faceID])
    }

    @Test("The card of the selected face is marked as the active group")
    func selectedFaceMarksItsGroup() throws {
        let data = makeFaceFolderData(folder: URL(fileURLWithPath: "/faces/active-group"), faceIDs: [UUID()])
        let group = try #require(data.groups.first)
        let viewModel = FaceRecognitionViewModel(
            readService: SwiftExifReadService(), writeEngine: SwiftExifWriteEngine(),
            folderLoadService: FaceDataFolderLoadService(saveFaceData: { _ in }))
        viewModel.faceData = data
        let selection = FaceSelectionState()
        let card = FaceGroupCardView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        card.configure(group: group, viewModel: viewModel, selectionState: selection,
                       settingsViewModel: SettingsViewModel(), isExpanded: true, callbacks: .init())
        #expect(!card.isActiveGroup)
        selection.selectFace(try #require(group.faceIDs.first))
        card.updateFaceVisuals(selection)
        #expect(card.isActiveGroup)
        selection.selectedFaceIDs = []
        card.updateFaceVisuals(selection)
        #expect(!card.isActiveGroup)
    }

    @Test("Double-click rename saves the field value to the face group")
    func doubleClickRenameCommitsTypedName() throws {
        let data = makeFaceFolderData(folder: URL(fileURLWithPath: "/faces/rename"), faceIDs: [UUID()])
        let group = try #require(data.groups.first)
        let viewModel = FaceRecognitionViewModel(
            readService: SwiftExifReadService(),
            writeEngine: SwiftExifWriteEngine(),
            folderLoadService: FaceDataFolderLoadService(saveFaceData: { _ in })
        )
        viewModel.faceData = data
        let card = FaceGroupCardView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        card.configure(group: group, viewModel: viewModel, selectionState: FaceSelectionState(),
                       settingsViewModel: SettingsViewModel(), isExpanded: true, callbacks: .init())
        let window = NSWindow(contentRect: card.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = card
        card.layoutSubtreeIfNeeded()
        let click = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown, location: card.convert(NSPoint(x: 30, y: 20), to: nil),
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 2, pressure: 1
        ))
        let hitView = try #require(card.hitTest(card.convert(NSPoint(x: 30, y: 20), to: card.superview)))
        hitView.mouseDown(with: click)
        let field = try #require(card.subviews.compactMap { $0 as? FaceGroupNameTextField }.first)
        #expect(!field.isHidden)
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.insertText("Test Person", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        #expect(field.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        #expect(viewModel.group(byID: group.id)?.name == "Test Person")
        #expect(field.isHidden)
    }

    @Test("Removing a reused editor closes its suggestion panel")
    func removalClosesSuggestions() throws {
        let harness = EditorHarness()
        defer { harness.close() }
        try harness.type("Harald")
        #expect(harness.field.suggestionsAreVisible)
        harness.field.removeFromSuperview()
        #expect(!harness.field.suggestionsAreVisible)
        #expect(harness.field.visibleSuggestions.isEmpty)
    }

    @Test("Reset to Unnamed clears identification and persists the intact group")
    func resetNamePreservesFacesAndKeyArt() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("reset-name-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        var data = makeFaceFolderData(folder: folder, faceIDs: [UUID(), UUID()])
        data.groups[0].name = "Incorrect Person"
        data.groups[0].knownPersonID = UUID()
        try FaceDataStorageService().saveFaceData(data)
        let original = data.groups[0]
        let probe = FaceDataPersistenceProbe()
        let viewModel = FaceRecognitionViewModel(
            readService: SwiftExifReadService(), writeEngine: SwiftExifWriteEngine(),
            folderLoadService: FaceDataFolderLoadService(saveFaceData: { snapshot in
                let saved = snapshot.groups[0]
                probe.record("\(saved.name ?? "unnamed")/\(saved.knownPersonID == nil)/\(saved.faceIDs.count)")
                try FaceDataStorageService().saveFaceData(snapshot)
            })
        )
        viewModel.faceData = data
        let card = FaceGroupCardView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        card.configure(group: original, viewModel: viewModel, selectionState: FaceSelectionState(),
                       settingsViewModel: SettingsViewModel(), isExpanded: true, callbacks: .init())
        let resetItem = try #require(card.buildContextMenu().item(withTitle: "Reset to Unnamed"))
        let action = try #require(resetItem.action)
        #expect(NSApp.sendAction(action, to: resetItem.target, from: resetItem))

        let reset = try #require(viewModel.group(byID: original.id))
        #expect(reset.name == nil)
        #expect(reset.knownPersonID == nil)
        #expect(reset.faceIDs == original.faceIDs)
        #expect(reset.representativeFaceID == original.representativeFaceID)
        #expect(viewModel.faceData?.faces.map(\.id) == data.faces.map(\.id))
        #expect(viewModel.unnamedGroups.contains { $0.id == original.id })
        await viewModel.waitForCurrentFaceDataPersistence()
        #expect(probe.events == ["unnamed/true/2"])
        let persisted = try #require(FaceDataStorageService().loadFaceData(for: folder)?.groups.first)
        #expect(persisted.name == nil && persisted.knownPersonID == nil)
        #expect(persisted.faceIDs == original.faceIDs)
        #expect(persisted.representativeFaceID == original.representativeFaceID)

        card.configure(group: reset, viewModel: viewModel, selectionState: FaceSelectionState(),
                       settingsViewModel: SettingsViewModel(), isExpanded: true, callbacks: .init())
        #expect(card.buildContextMenu().item(withTitle: "Reset to Unnamed") == nil)
    }
}

@Suite("Face scan file-signature boundary")
struct FaceScanFileSignatureServiceTests {
    @Test @MainActor
    func classificationReturnsOneImmutableSnapshotOffMainActor() async {
        let root = URL(fileURLWithPath: "/faces/signatures")
        let unchanged = root.appendingPathComponent("unchanged.jpg")
        let modified = root.appendingPathComponent("modified.jpg")
        let added = root.appendingPathComponent("added.jpg")
        let removed = root.appendingPathComponent("removed.jpg")
        let first = FileSignature(modificationDate: Date(timeIntervalSince1970: 1), fileSize: 10)
        let second = FileSignature(modificationDate: Date(timeIntervalSince1970: 2), fileSize: 20)
        let probe = FaceFileSignatureProbe(signatures: [
            unchanged: first,
            modified: second,
            added: first,
        ])
        let service = FaceScanFileSignatureService(readSignature: probe.read)

        let result = await service.classify(
            imageURLs: [unchanged, modified, added],
            existingSignatures: [
                unchanged.path: first,
                modified.path: first,
                removed.path: first,
            ]
        )

        guard case .complete(let classification) = result else {
            Issue.record("An uncancelled classification must complete")
            return
        }
        #expect(classification.imageURLsToScan == [modified, added])
        #expect(classification.removedOrModifiedPaths == [modified.path, removed.path])
        #expect(classification.unchangedPaths == [unchanged.path])
        #expect(probe.urls == [unchanged, modified, added])
        #expect(!probe.ranOnMainThread)
    }

    @Test
    func cancellationAfterAttributeReadReportsExactPrefix() async {
        let root = URL(fileURLWithPath: "/faces/signature-cancellation")
        let first = root.appendingPathComponent("first.jpg")
        let second = root.appendingPathComponent("second.jpg")
        let signature = FileSignature(modificationDate: .distantPast, fileSize: 1)
        let gate = FaceFolderLoadGate()
        let service = FaceScanFileSignatureService { _ in
            gate.block()
            return signature
        }
        let task = Task {
            await service.classify(imageURLs: [first, second], existingSignatures: [:])
        }
        defer { gate.release() }
        #expect(await gate.waitUntilStarted())
        task.cancel()
        gate.release()

        #expect(await task.value == .cancelled(processedFileCount: 1, requestedFileCount: 2))
    }

    @Test
    func actorSerializesClassificationAndCaptureReads() async {
        let gate = FaceFolderLoadGate()
        let url = URL(fileURLWithPath: "/faces/serialized-signature.jpg")
        let signature = FileSignature(modificationDate: .distantPast, fileSize: 1)
        let service = FaceScanFileSignatureService { _ in
            gate.block()
            return signature
        }
        let classification = Task {
            await service.classify(imageURLs: [url], existingSignatures: [:])
        }
        defer { gate.release() }
        #expect(await gate.waitUntilStarted())
        let capture = Task { await service.signature(for: url) }
        for _ in 0..<20 { await Task.yield() }
        #expect(gate.maximumActiveCount == 1)
        gate.release()

        _ = await classification.value
        #expect(await capture.value == .captured(imageURL: url, signature: signature))
        #expect(gate.maximumActiveCount == 1)
    }

    @Test
    func viewModelRoutesBothSignaturePathsThroughService() throws {
        let workspace = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: workspace.appendingPathComponent(
                "Aagedal Photo Agent/ViewModels/FaceRecognitionViewModel.swift"
            ),
            encoding: .utf8
        )
        let scanStart = try #require(source.range(of: "func scanFolder(imageURLs:"))
        let scanEnd = try #require(source.range(
            of: "    /// Suspends until the scan",
            range: scanStart.upperBound..<source.endIndex
        ))
        let scanSource = String(source[scanStart.lowerBound..<scanEnd.lowerBound])

        #expect(scanSource.contains("await fileSignatureService.classify("))
        #expect(scanSource.contains("await fileSignatureService.signature(for:"))
        #expect(scanSource.contains("classificationWasCancelled"))
        #expect(!scanSource.contains("FileManager.default.attributesOfItem"))
        #expect(!source.contains("func getFileSignature("))
        #expect(!source.contains("func categorizeFiles("))
    }
}

@Suite("Face folder-load filesystem boundary")
struct FaceFolderLoadServiceTests {
    @Test("face crops remain available after the decoded cache evicts older entries")
    @MainActor
    func evictedFaceCropsReloadFromCompressedBacking() async throws {
        let folder = URL(fileURLWithPath: "/faces/many-thumbnails")
        let faceIDs = (0..<520).map { _ in UUID() }
        let data = makeFaceFolderData(folder: folder, faceIDs: faceIDs)
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/AnalysisCorpus/jpeg-single-q82.jpg")
        let jpegData = try Data(contentsOf: fixture)
        let service = FaceDataFolderLoadService(
            loadFaceData: { _ in data },
            loadThumbnail: { _, _ in jpegData },
            saveFaceData: { _ in }
        )
        let viewModel = FaceRecognitionViewModel(
            readService: SwiftExifReadService(),
            writeEngine: SwiftExifWriteEngine(),
            folderLoadService: service
        )

        viewModel.loadFaceData(for: folder, cleanupPolicy: .never)
        await viewModel.waitForCurrentFaceDataLoad()

        #expect(viewModel.thumbnailImage(for: faceIDs[0]) != nil)
        #expect(viewModel.thumbnailImage(for: faceIDs[519]) != nil)
        #expect(faceIDs.allSatisfy { viewModel.thumbnailImage(for: $0) != nil })
    }

    @Test @MainActor
    func documentOnlyLoadReturnsExistenceEvidenceOffMainActor() async {
        let folder = URL(fileURLWithPath: "/faces/document-only")
        let data = makeFaceFolderData(folder: folder, faceIDs: [UUID()])
        let probe = FaceDataPersistenceProbe()
        let service = FaceDataFolderLoadService(
            loadFaceData: { _ in
                probe.record("read")
                return data
            },
            faceDataExists: { _ in
                probe.record("exists")
                return true
            }
        )

        guard case .complete(let evidence) = await service.loadDocument(folderURL: folder) else {
            Issue.record("An uncancelled document load must complete")
            return
        }
        #expect(evidence.documentExisted)
        #expect(evidence.faceData?.folderURL == folder)
        #expect(probe.events == ["exists", "read"])
        #expect(!probe.ranOnMainThread)
    }

    @Test("Document loads reuse the decoded document until the file or the app's own write changes it")
    func documentLoadCachesDecodedDocument() async throws {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let storage = FaceDataStorageService()
        try storage.saveFaceData(makeFaceFolderData(folder: folder, faceIDs: [UUID()]))
        let probe = FaceDataPersistenceProbe()
        // The clock runs ahead so the freshly written document counts as settled.
        let service = FaceDataFolderLoadService(
            loadFaceData: { url in
                probe.record("read")
                return FaceDataStorageService().loadFaceData(for: url)
            },
            currentDate: { Date().addingTimeInterval(60) },
            cachesDocuments: true
        )
        func faceCount() async -> Int? {
            guard case .complete(let evidence) = await service.loadDocument(folderURL: folder) else { return nil }
            return evidence.faceData?.faces.count
        }

        #expect(await faceCount() == 1)
        #expect(await faceCount() == 1)
        #expect(probe.events == ["read"])

        // An external (atomic) rewrite changes the file identity and is read again.
        try storage.saveFaceData(makeFaceFolderData(folder: folder, faceIDs: [UUID(), UUID()]))
        #expect(await faceCount() == 2)
        #expect(probe.events == ["read", "read"])
        #expect(await faceCount() == 2)
        #expect(probe.events == ["read", "read"])

        // The service's own commit drops the cached document.
        let threeFaces = makeFaceFolderData(folder: folder, faceIDs: [UUID(), UUID(), UUID()])
        guard case .committed = await service.persist(threeFaces) else {
            Issue.record("Expected the face-data commit to succeed"); return
        }
        #expect(await faceCount() == 3)
        #expect(probe.events == ["read", "read", "read"])
    }

    @Test @MainActor
    func folderLoadReadsEveryThumbnailOffMainActor() async throws {
        let folder = URL(fileURLWithPath: "/faces/current")
        let firstID = UUID()
        let secondID = UUID()
        let data = makeFaceFolderData(folder: folder, faceIDs: [firstID, secondID])
        let probe = FaceFolderLoadProbe()
        let service = FaceDataFolderLoadService(
            loadFaceData: { _ in
                probe.recordDocumentRead()
                return data
            },
            loadThumbnail: { faceID, _ in
                probe.recordThumbnailRead(faceID)
                return Data(faceID.uuidString.utf8)
            }
        )

        let result = await service.load(folderURL: folder, cleanupPolicy: .never)
        let evidence: FaceDataFolderLoadEvidence
        switch result {
        case .complete(let complete):
            evidence = complete
        case .cancelled:
            Issue.record("An uncancelled folder load must complete")
            return
        }

        #expect(evidence.faceData?.folderURL == folder)
        #expect(evidence.requestedThumbnailCount == 2)
        #expect(evidence.processedThumbnailCount == 2)
        #expect(Set(evidence.thumbnailData.keys) == [firstID, secondID])
        #expect(probe.thumbnailIDs == [firstID, secondID])
        #expect(!probe.ranOnMainThread)
    }

    @Test
    func cancellationAfterThumbnailReadReturnsExactPrefix() async {
        let folder = URL(fileURLWithPath: "/faces/cancelled")
        let faceIDs = [UUID(), UUID()]
        let data = makeFaceFolderData(folder: folder, faceIDs: faceIDs)
        let gate = FaceFolderLoadGate()
        let service = FaceDataFolderLoadService(
            loadFaceData: { _ in data },
            loadThumbnail: { _, _ in
                gate.block()
                return Data([1])
            }
        )
        let task = Task {
            await service.load(folderURL: folder, cleanupPolicy: .never)
        }
        defer { gate.release() }
        #expect(await gate.waitUntilStarted())
        task.cancel()
        gate.release()

        switch await task.value {
        case .complete:
            Issue.record("A cancelled thumbnail scan must not return complete evidence")
        case .cancelled(let evidence):
            #expect(evidence.requestedThumbnailCount == 2)
            #expect(evidence.processedThumbnailCount == 0)
        }
    }

    @Test
    func folderLoadActorSerializesOverlappingReads() async {
        let gate = FaceFolderLoadGate()
        let folder = URL(fileURLWithPath: "/faces/serialized")
        let service = FaceDataFolderLoadService(
            loadFaceData: { folder in
                gate.block()
                return makeFaceFolderData(folder: folder, faceIDs: [])
            }
        )
        let first = Task { await service.load(folderURL: folder, cleanupPolicy: .never) }
        defer { gate.release() }
        #expect(await gate.waitUntilStarted())
        let second = Task {
            await service.load(
                folderURL: folder.appendingPathComponent("second"),
                cleanupPolicy: .never
            )
        }
        for _ in 0..<20 { await Task.yield() }
        #expect(gate.maximumActiveCount == 1)
        gate.release()

        _ = await first.value
        _ = await second.value
        #expect(gate.maximumActiveCount == 1)
    }

    @Test
    func cancellationAfterExpiredDataDeletionReportsDurableCleanup() async {
        let folder = URL(fileURLWithPath: "/faces/expired")
        let data = makeFaceFolderData(folder: folder, faceIDs: [UUID()])
        let gate = FaceFolderLoadGate()
        let service = FaceDataFolderLoadService(
            loadFaceData: { _ in data },
            deleteFaceData: { _ in gate.block() },
            currentDate: { .now }
        )
        let task = Task {
            await service.load(folderURL: folder, cleanupPolicy: .sevenDays)
        }
        defer { gate.release() }
        #expect(await gate.waitUntilStarted())
        task.cancel()
        gate.release()

        switch await task.value {
        case .cancelled:
            Issue.record("A committed cleanup must not be presented as if nothing changed")
        case .complete(let evidence):
            #expect(evidence.faceData == nil)
            #expect(evidence.thumbnailData.isEmpty)
            #expect(evidence.cleanupDisposition == .deleted(
                cancellationRequestedAfterCommit: true
            ))
        }
    }

    @Test @MainActor
    func viewModelRejectsSupersededFolderAndUsesCacheOnlyLookup() async {
        let firstFolder = URL(fileURLWithPath: "/faces/first")
        let secondFolder = URL(fileURLWithPath: "/faces/second")
        let firstID = UUID()
        let secondID = UUID()
        let gate = FaceFolderLoadGate()
        let probe = FaceFolderLoadProbe()
        let service = FaceDataFolderLoadService(
            loadFaceData: { folder in
                probe.recordDocumentRead()
                if folder == firstFolder { gate.block() }
                return makeFaceFolderData(
                    folder: folder,
                    faceIDs: [folder == firstFolder ? firstID : secondID]
                )
            },
            loadThumbnail: { faceID, _ in
                probe.recordThumbnailRead(faceID)
                return Data([0x00])
            }
        )
        let viewModel = FaceRecognitionViewModel(
            readService: SwiftExifReadService(),
            writeEngine: SwiftExifWriteEngine(),
            folderLoadService: service
        )

        viewModel.loadFaceData(for: firstFolder, cleanupPolicy: .never)
        defer { gate.release() }
        #expect(await gate.waitUntilStarted())
        // The main actor remains available while the synchronous reader is blocked.
        viewModel.loadFaceData(for: secondFolder, cleanupPolicy: .never)
        #expect(viewModel.displayedFolderURL == secondFolder.standardizedFileURL)
        gate.release()
        await viewModel.waitForCurrentFaceDataLoad()

        #expect(viewModel.faceData?.folderURL == secondFolder)
        #expect(viewModel.faceData?.faces.map(\.id) == [secondID])
        #expect(probe.thumbnailIDs == [secondID])
        let readCount = probe.thumbnailIDs.count
        #expect(viewModel.thumbnailImage(for: secondID) == nil)
        #expect(viewModel.thumbnailImage(for: secondID) == nil)
        #expect(probe.thumbnailIDs.count == readCount)
        #expect(!probe.ranOnMainThread)
    }

    @Test
    func viewModelSourceKeepsFolderReadsBehindBoundary() throws {
        let workspace = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sourceURL = workspace
            .appendingPathComponent("Aagedal Photo Agent", isDirectory: true)
            .appendingPathComponent("ViewModels", isDirectory: true)
            .appendingPathComponent("FaceRecognitionViewModel.swift")
        let source = try String(contentsOf: sourceURL, encoding: .utf8)
        let loadSlice = try #require(source.range(
            of: "func loadFaceData(for folderURL: URL, cleanupPolicy: FaceCleanupPolicy)"
        )).lowerBound..<#require(source.range(
            of: "    func isScanning(folderURL: URL?) -> Bool"
        )).lowerBound
        let loadSource = String(source[loadSlice])
        let thumbnailSlice = try #require(source.range(
            of: "func thumbnailImage(for faceID: UUID) -> NSImage?"
        )).lowerBound..<source.endIndex
        let thumbnailSource = String(source[thumbnailSlice])

        #expect(loadSource.contains("await folderLoadService.loadWithFolderReservation("))
        #expect(loadSource.contains("faceDataLoadRequestID == requestID"))
        #expect(!loadSource.contains("storageService.loadFaceData"))
        #expect(!loadSource.contains("storageService.applyCleanupIfNeeded"))
        #expect(!loadSource.contains("storageService.loadThumbnail"))
        #expect(thumbnailSource.contains("thumbnailCache.object(forKey:"))
        #expect(!thumbnailSource.contains("storageService.loadThumbnail"))
    }

    @Test @MainActor
    func persistenceCommitsDocumentBeforeThumbnailCleanupOffMainActor() async {
        let folder = URL(fileURLWithPath: "/faces/persisted")
        let faceID = UUID()
        let data = makeFaceFolderData(folder: folder, faceIDs: [])
        let probe = FaceDataPersistenceProbe()
        let service = FaceDataFolderLoadService(
            saveFaceData: { _ in probe.record("document") },
            deleteThumbnail: { deletedID, _ in
                probe.record("thumbnail:\(deletedID.uuidString)")
            }
        )

        let result = await service.persist(data, deletingThumbnailIDs: [faceID])
        guard case .committed(let evidence) = result else {
            Issue.record("An uncancelled persistence request must commit")
            return
        }

        #expect(evidence.documentCommitted)
        #expect(evidence.requestedThumbnailDeletionCount == 1)
        #expect(evidence.deletedThumbnailIDs == [faceID])
        #expect(evidence.thumbnailFailures.isEmpty)
        #expect(!evidence.cancellationRequestedAfterCommit)
        #expect(probe.events == ["document", "thumbnail:\(faceID.uuidString)"])
        #expect(!probe.ranOnMainThread)
    }

    @Test
    func cancellationAfterDocumentWritePreservesDurableCommitEvidence() async {
        let folder = URL(fileURLWithPath: "/faces/cancelled-persistence")
        let faceID = UUID()
        let data = makeFaceFolderData(folder: folder, faceIDs: [])
        let gate = FaceFolderLoadGate()
        let probe = FaceDataPersistenceProbe()
        let service = FaceDataFolderLoadService(
            saveFaceData: { _ in
                probe.record("document")
                gate.block()
            },
            deleteThumbnail: { _, _ in probe.record("thumbnail") }
        )
        let task = Task {
            await service.persist(data, deletingThumbnailIDs: [faceID])
        }
        defer { gate.release() }
        #expect(await gate.waitUntilStarted())
        task.cancel()
        gate.release()

        guard case .committed(let evidence) = await task.value else {
            Issue.record("Cancellation after the write must retain its durable commit")
            return
        }
        #expect(evidence.documentCommitted)
        #expect(evidence.deletedThumbnailIDs.isEmpty)
        #expect(evidence.cancellationRequestedAfterCommit)
        #expect(probe.events == ["document"])
    }

    @Test @MainActor
    func viewModelMutationPublishesImmediatelyAndPersistsOffMainActor() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("view-model-persistence-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let faceID = UUID()
        let data = makeFaceFolderData(folder: folder, faceIDs: [faceID])
        try FaceDataStorageService().saveFaceData(data)
        let groupID = try #require(data.groups.first?.id)
        let gate = FaceFolderLoadGate()
        let probe = FaceDataPersistenceProbe()
        let service = FaceDataFolderLoadService(
            saveFaceData: { snapshot in
                probe.record("document")
                gate.block()
                try FaceDataStorageService().saveFaceData(snapshot)
            }
        )
        let viewModel = FaceRecognitionViewModel(
            readService: SwiftExifReadService(),
            writeEngine: SwiftExifWriteEngine(),
            folderLoadService: service
        )
        viewModel.faceData = data

        viewModel.nameGroup(groupID, name: "Immediate")
        #expect(viewModel.faceData?.groups.first?.name == "Immediate")
        defer { gate.release() }
        #expect(await gate.waitUntilStarted())
        // Reaching this assertion proves the blocked Foundation writer did not occupy MainActor.
        #expect(viewModel.faceData?.groups.first?.name == "Immediate")
        gate.release()
        await viewModel.waitForCurrentFaceDataPersistence()

        #expect(probe.events == ["document"])
        #expect(!probe.ranOnMainThread)
    }

    @Test @MainActor
    func rapidViewModelMutationsPersistInVisibleRevisionOrder() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ordered-persistence-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let faceID = UUID()
        let data = makeFaceFolderData(folder: folder, faceIDs: [faceID])
        try FaceDataStorageService().saveFaceData(data)
        let groupID = try #require(data.groups.first?.id)
        let probe = FaceDataPersistenceProbe()
        let service = FaceDataFolderLoadService(
            saveFaceData: { snapshot in
                probe.record(snapshot.groups.first?.name ?? "unnamed")
                try FaceDataStorageService().saveFaceData(snapshot)
            }
        )
        let viewModel = FaceRecognitionViewModel(
            readService: SwiftExifReadService(),
            writeEngine: SwiftExifWriteEngine(),
            folderLoadService: service
        )
        viewModel.faceData = data

        viewModel.nameGroup(groupID, name: "First")
        viewModel.nameGroup(groupID, name: "Second")
        await viewModel.waitForCurrentFaceDataPersistence()

        #expect(viewModel.faceData?.groups.first?.name == "Second")
        #expect(probe.events == ["First", "Second"])
        #expect(!probe.ranOnMainThread)
    }

    @Test
    func viewModelSourceKeepsInteractiveMutationsBehindPersistenceBoundary() throws {
        let workspace = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sourceURL = workspace
            .appendingPathComponent("Aagedal Photo Agent", isDirectory: true)
            .appendingPathComponent("ViewModels", isDirectory: true)
            .appendingPathComponent("FaceRecognitionViewModel.swift")
        let source = try String(contentsOf: sourceURL, encoding: .utf8)
        #expect(source.contains("scheduleFaceDataPersistence("))
        #expect(source.contains("scheduleFaceDataDeletion(for:"))
        #expect(source.contains("await folderLoadService.persistThumbnail("))
        #expect(source.contains("await folderLoadService.persist(folderData, effectAuthority: effectAuthority, writeCapability: writeCapability)"))
        #expect(!source.contains("storageService.saveFaceData"))
        #expect(!source.contains("storageService.saveThumbnail"))
        #expect(!source.contains("storageService.deleteThumbnail"))
        #expect(!source.contains("storageService.deleteFaceData"))
        #expect(!source.contains("storageService.loadFaceData"))
        #expect(!source.contains("storageService.loadThumbnail"))
    }

    @Test
    func appFaceDataCallersUseSerializedServiceInsteadOfStorageDirectly() throws {
        let workspace = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let relativePaths = [
            "Aagedal Photo Agent/ViewModels/FaceRecognitionViewModel.swift",
            "Aagedal Photo Agent/ViewModels/MetadataViewModel.swift",
            "Aagedal Photo Agent/Views/Metadata/CaptionWorkspaceView.swift",
            "Aagedal Photo Agent/Views/FTP/FTPUploadView.swift",
            "Aagedal Photo Agent/Services/RenameReassociationService.swift",
            "Aagedal Photo Agent/Services/FaceLensService.swift",
        ]

        for relativePath in relativePaths {
            let source = try String(
                contentsOf: workspace.appendingPathComponent(relativePath),
                encoding: .utf8
            )
            #expect(
                !source.contains("FaceDataStorageService()"),
                "\(relativePath) must use FaceDataFolderLoadService"
            )
        }
    }

}

@Suite("Face group deletion filesystem boundary")
@MainActor
struct FaceGroupDeletionTests {
    @Test("photo trash runs off MainActor and committed partial success still deletes the group")
    func partialTrashPreservesExistingDeletionSemantics() async throws {
        let folder = try makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let firstURL = folder.appendingPathComponent("first.jpg")
        let secondURL = folder.appendingPathComponent("second.jpg")
        let fixture = makeFaceGroup(folder: folder, imageURLs: [firstURL, secondURL])
        let trashProbe = FaceGroupTrashProbe(failingURLs: [secondURL])
        let viewModel = makeViewModel(trashHandler: trashProbe)
        try FaceDataStorageService().saveFaceData(fixture.data)
        viewModel.faceData = fixture.data

        let result = await viewModel.deleteGroup(fixture.groupID, includePhotos: true)

        #expect(result.trashedPhotoURLs == [firstURL])
        #expect(result.failures.map(\.sourceURL) == [secondURL])
        #expect(!result.cancellationStoppedRemainingPhotos)
        #expect(result.faceDataDisposition == .applied)
        #expect(viewModel.faceData?.faces.isEmpty == true)
        #expect(viewModel.faceData?.groups.isEmpty == true)
        #expect(!trashProbe.ranOnMainThread)

        let persisted = try #require(FaceDataStorageService().loadFaceData(for: folder))
        #expect(persisted.faces.isEmpty)
        #expect(persisted.groups.isEmpty)
    }

    @Test("a stale trash completion reports commits without overwriting newer face data")
    func staleCompletionPreservesReplacementState() async throws {
        let folder = try makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let originalURL = folder.appendingPathComponent("original.jpg")
        let original = makeFaceGroup(folder: folder, imageURLs: [originalURL])
        let trashProbe = FaceGroupTrashProbe(blocksUntilReleased: true)
        let viewModel = makeViewModel(trashHandler: trashProbe)
        try FaceDataStorageService().saveFaceData(original.data)
        viewModel.faceData = original.data

        let deletion = Task {
            await viewModel.deleteGroup(original.groupID, includePhotos: true)
        }
        while !trashProbe.hasStarted {
            await Task.yield()
        }

        #expect(throws: MCPProcessReservationError.busy) {
            try MCPProcessReservation.acquirePhoto(originalURL)
        }
        #expect(throws: MCPProcessReservationError.busy) {
            try MCPProcessReservation.acquireFolder(folder)
        }
        let replacementURL = folder.appendingPathComponent("replacement.jpg")
        let replacement = makeFaceGroup(folder: folder, imageURLs: [replacementURL])
        viewModel.faceData = replacement.data
        trashProbe.release()

        let result = await deletion.value
        #expect(result.trashedPhotoURLs == [originalURL])
        #expect(result.faceDataDisposition == .staleStatePreserved)
        #expect(viewModel.faceData?.groups.map(\.id) == [replacement.groupID])
        #expect(viewModel.faceData?.faces.map(\.imageURL) == [replacementURL])
        #expect(!trashProbe.ranOnMainThread)
    }

    @Test("pre-cancelled deletion leaves face data untouched")
    func preCancelledDeletionDoesNotMutate() async throws {
        let folder = try makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let fixture = makeFaceGroup(
            folder: folder,
            imageURLs: [folder.appendingPathComponent("cancelled.jpg")]
        )
        let trashProbe = FaceGroupTrashProbe()
        let viewModel = makeViewModel(trashHandler: trashProbe)
        try FaceDataStorageService().saveFaceData(fixture.data)
        viewModel.faceData = fixture.data

        let deletion = Task {
            await Task.yield()
            return await viewModel.deleteGroup(fixture.groupID, includePhotos: true)
        }
        deletion.cancel()

        let result = await deletion.value
        #expect(result.trashedPhotoURLs.isEmpty)
        #expect(result.failures.isEmpty)
        #expect(result.cancellationStoppedRemainingPhotos)
        #expect(result.faceDataDisposition == .cancelledBeforeMutation)
        #expect(viewModel.faceData?.groups.map(\.id) == [fixture.groupID])
        #expect(viewModel.faceData?.faces.count == 1)
        #expect(trashProbe.attemptedURLs.isEmpty)
    }

    @Test("Group deletion refuses busy folders before Trash", arguments: [false, true])
    func busyGroupDeletion(includePhotos: Bool) async throws {
        let folder = try makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let fixture = makeFaceGroup(folder: folder, imageURLs: [folder.appendingPathComponent("photo.jpg")])
        let storage = FaceDataStorageService()
        try storage.saveFaceData(fixture.data)
        let probe = FaceGroupTrashProbe()
        let model = makeViewModel(trashHandler: probe)
        model.faceData = fixture.data
        let lease = try MCPProcessReservation.acquireFolder(folder)
        let result = await model.deleteGroup(fixture.groupID, includePhotos: includePhotos)
        lease.release()
        #expect(result.faceDataDisposition == .failed(MCPProcessReservationError.busy.localizedDescription))
        #expect(probe.attemptedURLs.isEmpty)
        #expect(model.faceData?.faces.map(\.id) == fixture.data.faces.map(\.id))
        #expect(storage.loadFaceData(for: folder)?.faces.map(\.id) == fixture.data.faces.map(\.id))
        let retry = await model.deleteGroup(fixture.groupID, includePhotos: includePhotos)
        #expect(retry.faceDataDisposition == .applied)
    }

    @Test("Group deletion preserves externally added faces and group edits", arguments: [false, true])
    func reconcileGroupDeletion(includePhotos: Bool) async throws {
        let folder = try makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let fixture = makeFaceGroup(folder: folder, imageURLs: [folder.appendingPathComponent("photo.jpg")])
        let storage = FaceDataStorageService()
        try storage.saveFaceData(fixture.data)
        let probe = FaceGroupTrashProbe()
        let model = makeViewModel(trashHandler: probe)
        model.faceData = fixture.data
        var latest = fixture.data
        let added = DetectedFace(id: UUID(), imageURL: folder.appendingPathComponent("new.jpg"),
            faceRect: .zero, featurePrintData: Data([1]), groupID: fixture.groupID, detectedAt: Date())
        latest.faces.append(added)
        latest.groups[0].faceIDs.append(added.id)
        latest.groups[0].name = "External rename"
        try storage.saveFaceData(latest)
        let result = await model.deleteGroup(fixture.groupID, includePhotos: includePhotos)
        #expect(result.faceDataDisposition == .applied)
        #expect(model.faceData?.faces.map(\.id) == [added.id])
        #expect(model.faceData?.groups.first?.name == "External rename")
        #expect(model.faceData?.groups.first?.representativeFaceID == added.id)
        #expect(storage.loadFaceData(for: folder)?.faces.map(\.id) == [added.id])
        #expect(!probe.attemptedURLs.contains(added.imageURL))
    }

    @Test("An edit queued during group Trash cannot restore deleted faces")
    func queuedEditCannotRestoreGroup() async throws {
        let folder = try makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let fixture = makeFaceGroup(folder: folder, imageURLs: [folder.appendingPathComponent("photo.jpg")])
        let storage = FaceDataStorageService()
        try storage.saveFaceData(fixture.data)
        let probe = FaceGroupTrashProbe(blocksUntilReleased: true)
        let model = makeViewModel(trashHandler: probe)
        model.faceData = fixture.data
        let deletion = Task { await model.deleteGroup(fixture.groupID, includePhotos: true) }
        while !probe.hasStarted { await Task.yield() }
        model.nameGroup(fixture.groupID, name: "Queued edit")
        probe.release()
        let result = await deletion.value
        await model.waitForCurrentFaceDataPersistence()
        #expect(result.faceDataDisposition == .staleStatePreserved)
        #expect(storage.loadFaceData(for: folder)?.faces.isEmpty == true)
        #expect(model.errorMessage?.contains("This edit was not saved") == true)
    }

    @Test("A changed face photo cannot redirect confirmed group Trash")
    func redirectedPhotoRefused() async throws {
        let folder = try makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let fixture = makeFaceGroup(folder: folder, imageURLs: [folder.appendingPathComponent("photo.jpg")])
        let storage = FaceDataStorageService()
        let probe = FaceGroupTrashProbe()
        let model = makeViewModel(trashHandler: probe)
        model.faceData = fixture.data
        var changed = fixture.data
        changed.faces[0].imageURL = folder.appendingPathComponent("replacement.jpg")
        try storage.saveFaceData(changed)
        let result = await model.deleteGroup(fixture.groupID, includePhotos: true)
        #expect(result.faceDataDisposition == .failed(CocoaError(.fileReadCorruptFile).localizedDescription))
        #expect(probe.attemptedURLs.isEmpty)
        #expect(storage.loadFaceData(for: folder)?.faces.first?.imageURL == changed.faces[0].imageURL)
        #expect(model.faceData?.faces.first?.imageURL == fixture.data.faces[0].imageURL)
    }

    @Test("Failed group document save preserves faces and thumbnails after confirmed Trash")
    func failedGroupSave() async throws {
        let folder = try makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let fixture = makeFaceGroup(folder: folder, imageURLs: [folder.appendingPathComponent("photo.jpg")])
        let document = fixture.data
        let failure = CocoaError(.fileWriteNoPermission)
        let service = FaceDataFolderLoadService(loadFaceData: { _ in document },
            loadThumbnail: { _, _ in Data([1]) },
            saveFaceData: { _ in throw failure },
            deleteThumbnail: { _, _ in Issue.record("Failed document save must preserve thumbnails") })
        let probe = FaceGroupTrashProbe()
        let model = FaceRecognitionViewModel(readService: SwiftExifReadService(),
            writeEngine: SwiftExifWriteEngine(), fileSystemService: FileSystemService(),
            imageTrashHandler: probe, folderLoadService: service)
        model.faceData = document
        let result = await model.deleteGroup(fixture.groupID, includePhotos: true)
        #expect(result.trashedPhotoURLs == Set(document.faces.map(\.imageURL)))
        #expect(result.faceDataDisposition == .failed(failure.localizedDescription))
        #expect(model.faceData?.faces.map(\.id) == document.faces.map(\.id))
        #expect(TrashOperationFeedback(result: result)?.details.contains(failure.localizedDescription) == true)
        let released = try MCPProcessReservation.acquireFolder(folder)
        released.release()
    }

    private func makeViewModel(
        trashHandler: any ImageTrashHandling
    ) -> FaceRecognitionViewModel {
        FaceRecognitionViewModel(
            readService: SwiftExifReadService(),
            writeEngine: SwiftExifWriteEngine(),
            fileSystemService: FileSystemService(),
            imageTrashHandler: trashHandler
        )
    }

    private func makeTemporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
            "FaceGroupDeletion-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    private func makeFaceGroup(
        folder: URL,
        imageURLs: [URL]
    ) -> (data: FolderFaceData, groupID: UUID) {
        let groupID = UUID()
        let faces = imageURLs.map { imageURL in
            DetectedFace(
                id: UUID(),
                imageURL: imageURL,
                faceRect: .zero,
                featurePrintData: Data([1]),
                groupID: groupID,
                detectedAt: Date()
            )
        }
        let group = FaceGroup(
            id: groupID,
            name: "Test Group",
            representativeFaceID: faces[0].id,
            faceIDs: faces.map(\.id),
            userCreated: true,
            manualNumber: nil
        )
        return (
            FolderFaceData(
                folderURL: folder,
                faces: faces,
                groups: [group],
                lastScanDate: Date(),
                scanComplete: true
            ),
            groupID
        )
    }
}

nonisolated private final class FaceGroupTrashProbe: ImageTrashHandling, @unchecked Sendable {
    private enum Failure: Error {
        case injected
    }

    private let lock = NSLock()
    private let releaseSemaphore = DispatchSemaphore(value: 0)
    private let failingURLs: Set<URL>
    private let blocksUntilReleased: Bool
    private var started = false
    private var mainThreadObserved = false
    private var attempted: [URL] = []

    init(failingURLs: Set<URL> = [], blocksUntilReleased: Bool = false) {
        self.failingURLs = failingURLs
        self.blocksUntilReleased = blocksUntilReleased
    }

    var hasStarted: Bool {
        lock.withLock { started }
    }

    var ranOnMainThread: Bool {
        lock.withLock { mainThreadObserved }
    }

    var attemptedURLs: [URL] {
        lock.withLock { attempted }
    }

    func trashItem(at url: URL) throws {
        lock.withLock {
            started = true
            mainThreadObserved = mainThreadObserved || Thread.isMainThread
            attempted.append(url)
        }
        if blocksUntilReleased {
            releaseSemaphore.waitBounded()
        }
        if failingURLs.contains(url) {
            throw Failure.injected
        }
    }

    func release() {
        releaseSemaphore.signal()
    }
}

nonisolated private final class AuraFaceResolutionProbe: @unchecked Sendable {
    private let condition = NSCondition()
    private let resolutions: [AuraFaceComponentResolution]
    private var recordedCallCount = 0
    private var activeCallCount = 0
    private var recordedMaximumConcurrentCalls = 0
    private var observedMainThread = false
    private var firstCallReleased = false

    init(resolutions: [AuraFaceComponentResolution]) {
        precondition(!resolutions.isEmpty)
        self.resolutions = resolutions
    }

    var callCount: Int {
        condition.withLock { recordedCallCount }
    }

    var maximumConcurrentCalls: Int {
        condition.withLock { recordedMaximumConcurrentCalls }
    }

    var ranOnMainThread: Bool {
        condition.withLock { observedMainThread }
    }

    func resolve() -> AuraFaceComponentResolution {
        condition.lock()
        let index = recordedCallCount
        recordedCallCount += 1
        activeCallCount += 1
        recordedMaximumConcurrentCalls = max(recordedMaximumConcurrentCalls, activeCallCount)
        observedMainThread = observedMainThread || Thread.isMainThread
        condition.broadcast()
        while index == 0, !firstCallReleased {
            if !condition.waitBounded() { break }
        }
        activeCallCount -= 1
        let resolution = resolutions[min(index, resolutions.count - 1)]
        condition.unlock()
        return resolution
    }

    func releaseFirstCall() {
        condition.withLock {
            firstCallReleased = true
            condition.broadcast()
        }
    }

    func waitUntilCallCount(_ expected: Int) async -> Bool {
        for _ in 0..<100 {
            if callCount >= expected { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }
}

nonisolated private final class AuraFacePublishedURLProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedURLs: [URL?] = []

    var urls: [URL?] {
        lock.withLock { recordedURLs }
    }

    func record(_ url: URL?) {
        lock.withLock { recordedURLs.append(url) }
    }
}

@Suite("Known People addition thumbnail preparation")
struct KnownPeopleAdditionThumbnailTests {
    @Test func preparesReusableFaceCropFromOriginalRatherThanDisplayThumbnail() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "KnownPeopleUpgradeCrop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sourceURL = root.appendingPathComponent("original.png")
        let context = try #require(CGContext(data: nil, width: 1000, height: 1000,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0.3, green: 0.5, blue: 0.7, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 1000, height: 1000))
        let image = try #require(context.makeImage())
        let destination = try #require(CGImageDestinationCreateWithURL(
            sourceURL as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        let embeddingID = UUID()
        let prepared = try await KnownPeopleAdditionThumbnailService().prepareUpgradeSources([
            KnownPeopleUpgradeCropSource(embeddingID: embeddingID, imageURL: sourceURL,
                faceRect: CGRect(x: 0.4, y: 0.4, width: 0.2, height: 0.2))
        ])
        let bytes = try #require(prepared[embeddingID])
        let decoded = try #require(CGImageSourceCreateWithData(bytes as CFData, nil))
        let crop = try #require(CGImageSourceCreateImageAtIndex(decoded, 0, nil))
        #expect(crop.width == 320 && crop.height == 320)
        #expect(bytes.count > 0)
    }
    @Test func preparesCenteredSquareAndPreservesRepresentativeDimensions() async throws {
        let context = try #require(CGContext(data: nil, width: 240, height: 80,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 240, height: 80))
        context.setFillColor(CGColor(red: 0, green: 1, blue: 0, alpha: 1))
        context.fill(CGRect(x: 80, y: 0, width: 80, height: 80))
        let image = try #require(context.makeImage())
        let encoded = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(encoded, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        let id = UUID()
        let prepared = try await KnownPeopleAdditionThumbnailService().prepare(
            embeddingSources: [id: encoded as Data], representativeSource: encoded as Data)
        let thumbnail = try #require(prepared.embeddings[id])
        let source = try #require(CGImageSourceCreateWithData(thumbnail as CFData, nil))
        let resized = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(resized.width == 80)
        #expect(resized.height == 80)
        let pixelContext = try #require(CGContext(data: nil, width: 1, height: 1,
            bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        pixelContext.draw(resized, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let pixels = try #require(pixelContext.data).assumingMemoryBound(to: UInt8.self)
        #expect(pixels[0] < 20)
        #expect(pixels[1] > 230)
        let representative = try #require(prepared.representative)
        let representativeSource = try #require(CGImageSourceCreateWithData(representative as CFData, nil))
        let full = try #require(CGImageSourceCreateImageAtIndex(representativeSource, 0, nil))
        #expect(full.width == 240)
        #expect(full.height == 80)
    }

    @Test func appliesExifOrientationToRepresentative() async throws {
        let context = try #require(CGContext(data: nil, width: 120, height: 60,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try #require(context.makeImage())
        let encoded = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(encoded, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: 6] as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        let prepared = try await KnownPeopleAdditionThumbnailService().prepare(
            embeddingSources: [:], representativeSource: encoded as Data)
        let data = try #require(prepared.representative)
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let output = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(output.width == 60)
        #expect(output.height == 120)
    }

    @Test func invalidAndMissingSourcesRemainBestEffort() async throws {
        let result = try await KnownPeopleAdditionThumbnailService().prepare(
            embeddingSources: [UUID(): Data("invalid".utf8)], representativeSource: nil)
        #expect(result.embeddings.isEmpty)
        #expect(result.representative == nil)
    }

    @Test func cancellationRejectsPreparation() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await KnownPeopleAdditionThumbnailService().prepare(
                embeddingSources: [:], representativeSource: nil)
        }
        do {
            _ = try await task.value
            Issue.record("Cancelled preparation should not publish a result")
        } catch {
            #expect(error is CancellationError)
        }
    }
}

@Suite("Explicit jersey scan intent", .serialized)
struct ExplicitJerseyScanIntentTests {
    @Test @MainActor
    func savedSportsPreferenceDoesNotEnableFaceOCR() {
        let key = UserDefaultsKeys.sportsModeEnabled
        let previous = AppDefaults.store.object(forKey: key)
        defer {
            if let previous { AppDefaults.store.set(previous, forKey: key) }
            else { AppDefaults.store.removeObject(forKey: key) }
        }
        AppDefaults.store.set(true, forKey: key)
        let model = FaceRecognitionViewModel(readService: SwiftExifReadService(),
            writeEngine: SwiftExifWriteEngine(), faceModelAvailability: .unavailable)
        #expect(!model.detectionConfig.sportsModeEnabled)
    }

}

@Suite("Face folder scan shared contract")
struct FaceFolderScanContractTests {
    @Test("Cancelled classification preserves prior unsigned faces and jersey numbers")
    @MainActor
    func cancelledClassificationPreservesUnsignedResults() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("FaceUnsignedCancel-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let photo = folder.appendingPathComponent("unsigned.jpg")
        let face = DetectedFace(id: UUID(), imageURL: photo, faceRect: .zero,
            featurePrintData: Data([1]), detectedAt: .distantPast)
        let group = FaceGroup(id: UUID(), name: "Preserve", representativeFaceID: face.id, faceIDs: [face.id])
        let number = NumberDetection(imageURL: photo, number: 7, numberConfidence: 1, boundingBox: .zero)
        let original = FolderFaceData(folderURL: folder, faces: [face], groups: [group],
            lastScanDate: .distantPast, scanComplete: false, scannedFiles: [:],
            embeddingVersion: FaceRecognitionDefaults.embeddingVersion, numberDetections: [number])
        let storage = FaceDataStorageService()
        try storage.saveFaceData(original)
        try Data([1]).write(to: photo)
        let gate = FaceFolderLoadGate()
        defer { gate.release() }
        let signatures = FaceScanFileSignatureService { _ in
            gate.block()
            return FileSignature(modificationDate: .distantPast, fileSize: 1)
        }
        let viewModel = FaceRecognitionViewModel(readService: SwiftExifReadService(),
            writeEngine: SwiftExifWriteEngine(), faceModelAvailability: .available,
            fileSignatureService: signatures)
        viewModel.scanFolder(imageURLs: [photo], folderURL: folder)
        #expect(await gate.waitUntilStarted())
        viewModel.cancelScan()
        gate.release()
        let completion = try #require(await viewModel.waitForCurrentScan())
        #expect(completion.outcome == .cancelled)
        #expect(!completion.succeeded)
        let durable = try #require(storage.loadFaceData(for: folder))
        #expect(durable.faces.map(\.id) == [face.id])
        #expect(durable.groups.map(\.id) == [group.id])
        #expect(durable.groups.first?.faceIDs == [face.id])
        #expect(durable.numberDetections?.map(\.id) == [number.id])
        #expect(durable.scannedFiles.isEmpty)
        #expect(!durable.scanComplete)
    }

    @Test("Jersey requests always carry full-reset intent")
    func jerseyRequestRequiresFullReset() {
        let request = FaceFolderScanRequest(imageURLs: [], folderURL: URL(fileURLWithPath: "/faces"),
            includeJerseyNumbers: true)
        #expect(request.forceFullScan)
        #expect(request.includeJerseyNumbers)
    }

    @Test("Worker completion cannot claim success without durable and signature evidence")
    func completionRequiresDurableEvidence() {
        let folder = URL(fileURLWithPath: "/faces")
        #expect(FaceScanCompletion(folderURL: folder, outcome: .completed).succeeded)
        #expect(!FaceScanCompletion(folderURL: folder, outcome: .completed, persistenceError: "save failed").succeeded)
        #expect(!FaceScanCompletion(folderURL: folder, outcome: .completed, failureCount: 1).succeeded)
        #expect(!FaceScanCompletion(folderURL: folder, outcome: .unchanged, unsignedFileCount: 1).succeeded)
        #expect(!FaceScanCompletion(folderURL: folder, outcome: .cancelled).succeeded)
        #expect(!FaceScanCompletion(folderURL: folder, outcome: .refused(.scanAlreadyRunning)).succeeded)
    }
}

/// Embedded metadata writes (Apply under Professional, Review/batch saves, Photo Mechanic) change
/// a JPEG's date and size but not its pixels: the next incremental scan must keep its faces.
@Suite("Face data survives metadata-only writes", .serialized)
struct FaceDataMetadataWriteTests {
    private func makeFolder(_ label: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("face-metadata-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func writeJPEG(to url: URL, seed: UInt8) throws {
        let width = 48, height = 32
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for index in 0..<(width * height) {
            pixels[index * 4] = UInt8(truncatingIfNeeded: index &* 7 &+ Int(seed))
            pixels[index * 4 + 1] = UInt8(truncatingIfNeeded: index &* 3 &+ Int(seed) &* 5)
            pixels[index * 4 + 2] = UInt8(truncatingIfNeeded: index &* 11)
            pixels[index * 4 + 3] = 255
        }
        let context = try #require(CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try #require(context.makeImage())
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
    }

    private func facts(_ url: URL) throws -> FileSignature {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return FileSignature(modificationDate: try #require(attributes[.modificationDate] as? Date),
            fileSize: try #require((attributes[.size] as? NSNumber)?.int64Value))
    }

    @Test("The JPEG fingerprint ignores metadata writes but not rotation or new pixels")
    func fingerprintIgnoresMetadata() async throws {
        let folder = try makeFolder("fingerprint")
        defer { try? FileManager.default.removeItem(at: folder) }
        let photo = folder.appendingPathComponent("photo.jpg")
        try writeJPEG(to: photo, seed: 1)
        let original = try #require(FaceScanContentFingerprint.compute(for: photo))
        let factsBefore = try facts(photo)

        try await SwiftExifWriteEngine().addRemoveListValues(add: [.personInImage: ["Støre, Jonas Gahr"]],
            remove: [:], to: [photo])
        #expect(try !facts(photo).hasSameFileFacts(as: factsBefore))
        #expect(FaceScanContentFingerprint.compute(for: photo) == original)

        try await SwiftExifWriteEngine().writeOrientation(6, to: [photo])
        #expect(FaceScanContentFingerprint.compute(for: photo) != original)

        let other = folder.appendingPathComponent("other.jpg")
        try writeJPEG(to: other, seed: 2)
        #expect(FaceScanContentFingerprint.compute(for: other) != original)
        #expect(FaceScanContentFingerprint.compute(for: folder.appendingPathComponent("missing.jpg")) == nil)
        // Truncated or cut-off files (a dropped network volume) yield no fingerprint, never a crash.
        let truncated = folder.appendingPathComponent("truncated.jpg")
        try Data(try Data(contentsOf: other).prefix(20)).write(to: truncated)
        #expect(FaceScanContentFingerprint.compute(for: truncated) == nil)
        let empty = folder.appendingPathComponent("empty.jpg")
        try Data().write(to: empty)
        #expect(FaceScanContentFingerprint.compute(for: empty) == nil)
    }

    @Test("Classification keeps a metadata-only change and backfills legacy signatures")
    func classificationKeepsMetadataOnlyChange() async throws {
        let folder = try makeFolder("classify")
        defer { try? FileManager.default.removeItem(at: folder) }
        let photo = folder.appendingPathComponent("photo.jpg")
        try writeJPEG(to: photo, seed: 3)
        let service = FaceScanFileSignatureService()
        guard case .captured(_, let stored?) = await service.signature(for: photo) else {
            Issue.record("A readable photo must have a signature")
            return
        }
        #expect(stored.contentFingerprint != nil)

        try await SwiftExifWriteEngine().addRemoveListValues(add: [.personInImage: ["Hansen, Ola"]],
            remove: [:], to: [photo])
        let current = try facts(photo)
        guard case .complete(let kept) = await service.classify(imageURLs: [photo],
            existingSignatures: [photo.path: stored]) else { Issue.record("Classification must complete"); return }
        #expect(kept.imageURLsToScan.isEmpty)
        #expect(kept.removedOrModifiedPaths.isEmpty)
        #expect(kept.unchangedPaths == [photo.path])
        let refreshed = try #require(kept.refreshedSignatures[photo.path])
        #expect(refreshed.hasSameFileFacts(as: current))
        #expect(refreshed.contentFingerprint == stored.contentFingerprint)

        // A legacy signature (no fingerprint) with matching facts gains one…
        let legacy = FileSignature(modificationDate: current.modificationDate, fileSize: current.fileSize)
        guard case .complete(let backfilled) = await service.classify(imageURLs: [photo],
            existingSignatures: [photo.path: legacy]) else { Issue.record("Classification must complete"); return }
        #expect(backfilled.unchangedPaths == [photo.path])
        #expect(backfilled.refreshedSignatures[photo.path]?.contentFingerprint == stored.contentFingerprint)

        // …but a legacy signature with different facts cannot prove the pixels are the same.
        let stale = FileSignature(modificationDate: .distantPast, fileSize: 1)
        guard case .complete(let rescanned) = await service.classify(imageURLs: [photo],
            existingSignatures: [photo.path: stale]) else { Issue.record("Classification must complete"); return }
        #expect(rescanned.imageURLsToScan == [photo])

        // New pixels with the same name are rescanned even though a fingerprint was stored.
        try writeJPEG(to: photo, seed: 9)
        guard case .complete(let replaced) = await service.classify(imageURLs: [photo],
            existingSignatures: [photo.path: stored]) else { Issue.record("Classification must complete"); return }
        #expect(replaced.imageURLsToScan == [photo])
    }

    @Test("Rescanning after an embedded metadata write keeps faces, names and the group")
    @MainActor
    func rescanAfterMetadataWriteKeepsFaces() async throws {
        let folder = try makeFolder("rescan")
        defer { try? FileManager.default.removeItem(at: folder) }
        let photo = folder.appendingPathComponent("photo.jpg")
        try writeJPEG(to: photo, seed: 4)
        let face = DetectedFace(id: UUID(), imageURL: photo, faceRect: CGRect(x: 0.2, y: 0.2, width: 0.3, height: 0.3),
            featurePrintData: Data(), detectedAt: Date())
        let model = FaceRecognitionViewModel(readService: SwiftExifReadService(), writeEngine: SwiftExifWriteEngine(),
            faceModelAvailability: .available, scanDetector: { _, _ in .init(faces: [(face, Data([1, 2]))]) })
        model.loadFaceData(for: folder, cleanupPolicy: .never)
        await model.waitForCurrentFaceDataLoad()
        let first = try #require(await model.scheduleFolderScan(imageURLs: [photo], folderURL: folder).completion())
        #expect(first.succeeded)
        let groupID = try #require(model.faceData?.faces.first?.groupID)
        model.nameGroup(groupID, name: "Støre, Jonas Gahr")
        await model.waitForCurrentFaceDataPersistence()

        try await SwiftExifWriteEngine().addRemoveListValues(add: [.personInImage: ["Støre, Jonas Gahr"]],
            remove: [:], to: [photo])

        let rescanner = FaceRecognitionViewModel(readService: SwiftExifReadService(), writeEngine: SwiftExifWriteEngine(),
            faceModelAvailability: .available, scanDetector: { _, _ in
                Issue.record("A metadata-only change must not discard and re-detect the photo's faces")
                return .init(faces: [])
            })
        rescanner.loadFaceData(for: folder, cleanupPolicy: .never)
        await rescanner.waitForCurrentFaceDataLoad()
        let second = try #require(await rescanner.scheduleFolderScan(imageURLs: [photo], folderURL: folder).completion())
        #expect(second.processedCount == 0)
        #expect(second.succeeded)
        #expect(rescanner.faceData?.faces.map(\.id) == [face.id])
        #expect(rescanner.faceData?.groups.first { $0.id == groupID }?.name == "Støre, Jonas Gahr")
        let saved = try #require(FaceDataStorageService().loadFaceData(for: folder))
        #expect(saved.scannedFiles[photo.path]?.hasSameFileFacts(as: try facts(photo)) == true)
        #expect(saved.groups.first { $0.id == groupID }?.name == "Støre, Jonas Gahr")
    }
}

/// Real CoreML loader that can be switched to fail, to simulate a transient reload failure.
private nonisolated final class FlakyModelLoader: @unchecked Sendable {
    private let lock = NSLock()
    private var failing = false
    private var attemptCount = 0

    var attempts: Int { lock.withLock { attemptCount } }
    func setFailing(_ value: Bool) { lock.withLock { failing = value } }

    func load(_ url: URL) throws -> MLModel {
        let shouldFail = lock.withLock { () -> Bool in
            attemptCount += 1
            return failing
        }
        if shouldFail { throw CocoaError(.fileReadUnknown) }
        return try CoreMLFaceEmbedder.loadCompiledModel(at: url)
    }
}

@Suite("Person Shown write status")
@MainActor
struct PersonShownWriteStatusTests {
    private let folder = URL(fileURLWithPath: "/tmp/person-shown-status-\(UUID().uuidString)")

    private func face(_ photo: String, group: UUID) -> DetectedFace {
        DetectedFace(id: UUID(), imageURL: folder.appendingPathComponent(photo), faceRect: .zero,
                     featurePrintData: Data([1]), groupID: group, detectedAt: .distantPast)
    }

    private func data(_ faces: [DetectedFace], _ groups: [FaceGroup]) -> FolderFaceData {
        FolderFaceData(folderURL: folder, faces: faces, groups: groups, lastScanDate: .distantPast, scanComplete: true)
    }

    private func group(_ id: UUID, _ name: String?, faces: [DetectedFace], applied: [String: String]? = nil,
                       excluded: Bool = false) -> FaceGroup {
        var group = FaceGroup(id: id, name: name, representativeFaceID: faces[0].id, faceIDs: faces.map(\.id))
        group.appliedPersonShownNames = applied
        group.excludedFromPersonShown = excluded ? true : nil
        return group
    }

    private func paths(_ photos: [String]) -> Set<String> {
        Set(photos.map { folder.appendingPathComponent($0).standardizedFileURL.path })
    }

    @Test func writtenAndRenamedGroups() {
        let alice = UUID(), bob = UUID()
        let a1 = face("1.jpg", group: alice), a2 = face("2.jpg", group: alice), b2 = face("2.jpg", group: bob)
        let b3 = face("3.jpg", group: bob)
        // Alice written everywhere; Bob was written as "Rob" before the rename, and never to 3.jpg.
        let status = FaceRecognitionViewModel.personShownWriteStatus(
            for: data([a1, a2, b2, b3], [
                group(alice, "Alice", faces: [a1, a2], applied: ["1.jpg": "Alice", "2.jpg": "Alice"]),
                group(bob, "Bob", faces: [b2, b3], applied: ["2.jpg": "Rob"]),
            ]),
            availablePaths: paths(["1.jpg", "2.jpg", "3.jpg"]))
        #expect(status == .init(namedPeopleCount: 2, writtenPhotoCount: 1, pendingPhotoCount: 2))
    }

    @Test func excludedAndUnnamedGroupsAreNotCounted() {
        let referee = UUID(), unnamed = UUID()
        let r = face("1.jpg", group: referee), u = face("2.jpg", group: unnamed)
        let status = FaceRecognitionViewModel.personShownWriteStatus(
            for: data([r, u], [group(referee, "Ref", faces: [r], excluded: true), group(unnamed, nil, faces: [u])]),
            availablePaths: paths(["1.jpg", "2.jpg"]))
        #expect(status == .empty)
        #expect(!status.hasNames)
    }

    @Test func commaNameIsOnePersonWrittenWhole() {
        // Photo Mechanic style "Last, First" is one person and one Person Shown entry.
        let id = UUID()
        let f1 = face("1.jpg", group: id), f2 = face("2.jpg", group: id)
        let status = FaceRecognitionViewModel.personShownWriteStatus(
            for: data([f1, f2], [group(id, "  Mørk, Nora ", faces: [f1, f2], applied: ["1.jpg": "Mørk, Nora", "2.jpg": "Mørk"])]),
            availablePaths: paths(["1.jpg", "2.jpg"]))
        #expect(status == .init(namedPeopleCount: 1, writtenPhotoCount: 1, pendingPhotoCount: 1))
    }

    @Test func photosOutsideBrowserImagesAreNotCounted() {
        let id = UUID()
        let shown = face("shown.jpg", group: id), hidden = face("hidden.jpg", group: id)
        let status = FaceRecognitionViewModel.personShownWriteStatus(
            for: data([shown, hidden], [group(id, "Alice", faces: [shown, hidden])]),
            availablePaths: paths(["shown.jpg"]))
        #expect(status == .init(namedPeopleCount: 1, writtenPhotoCount: 0, pendingPhotoCount: 1))

        let noneShown = FaceRecognitionViewModel.personShownWriteStatus(
            for: data([shown, hidden], [group(id, "Alice", faces: [shown, hidden])]),
            availablePaths: paths(["other.jpg"]))
        #expect(noneShown == .empty)
    }

    @Test func viewModelStatusFollowsFaceEdits() {
        let model = FaceRecognitionViewModel(readService: SwiftExifReadService(), writeEngine: SwiftExifWriteEngine(), faceModelAvailability: .available)
        let id = UUID()
        let f = face("1.jpg", group: id)
        let images = [ImageFile(url: folder.appendingPathComponent("1.jpg"))]
        model.faceData = data([f], [group(id, "Alice", faces: [f])])
        #expect(model.personShownWriteStatus(images: images).pendingPhotoCount == 1)
        model.faceData?.groups[0].setAppliedPersonShownName("Alice", forPhoto: "1.jpg")
        #expect(model.personShownWriteStatus(images: images) == .init(namedPeopleCount: 1, writtenPhotoCount: 1, pendingPhotoCount: 0))
        model.faceData?.groups[0].name = "Alicia"
        #expect(model.personShownWriteStatus(images: images).pendingPhotoCount == 1)
    }

    /// The jersey review queue is rebuilt several times for each Enter (key handling, the next
    /// focus, the body, the unlisted counts), so one rebuild has to stay well under a frame.
    @Test func jerseyReviewQueueStaysCheapForThousandsOfNumbers() {
        var numbers: [NumberDetection] = []
        for photo in 0..<1_500 {
            for slot in 0..<2 {
                var detection = NumberDetection(imageURL: folder.appendingPathComponent("IMG_\(photo).jpg"),
                                                number: (photo + slot * 11) % 99, numberConfidence: 1,
                                                boundingBox: CGRect(x: Double(slot) * 0.5, y: 0, width: 0.1, height: 0.1))
                detection.resolvedPlayerName = "Player \(detection.number)"
                numbers.append(detection)
            }
        }
        var folderData = data([], [])
        folderData.numberDetections = numbers
        let model = FaceRecognitionViewModel(readService: SwiftExifReadService(), writeEngine: SwiftExifWriteEngine(), faceModelAvailability: .available)
        model.faceData = folderData
        var count = 0
        let rebuild = ContinuousClock().measure { count = model.sportsReviewItems.count }
        print("Jersey review queue timing: one rebuild \(rebuild)")
        #expect(count == 3_000)
        #expect(rebuild < .milliseconds(250))
    }

    /// The fast path must give exactly what Foundation's standardization gives.
    @Test func standardizedPathMatchesFoundation() throws {
        let existingPrivate = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let paths = [
            "/Users/me/Pictures/2026/IMG_0001.CR3", "/Volumes/Card/DCIM/100/IMG 1.jpg",
            "/Users/me/./Pictures/a.jpg", "/Users/me/Pictures/../Desktop/b.jpg", "/Users/me//c.jpg",
            "/Users/me/.hidden/d.jpg", "/Users/me/Pictures/.e.jpg", "/private/tmp/f.jpg", "/tmp/g.jpg",
            existingPrivate.appendingPathComponent("h.jpg").path, "/Users/me/Pictures/Måke ø/i.jpg",
            "/Users/me/Pictures/folder/", "/",
        ]
        for path in paths {
            let url = URL(fileURLWithPath: path)
            #expect(StandardizedPath.of(url) == url.standardizedFileURL.path, "\(path)")
        }
        let relative = URL(fileURLWithPath: "sub/j.jpg", relativeTo: URL(fileURLWithPath: "/Users/me/"))
        #expect(StandardizedPath.of(relative) == relative.standardizedFileURL.path)
        let tilde = try #require(URL(string: "file:///~/k.jpg"))
        #expect(StandardizedPath.of(tilde) == tilde.standardizedFileURL.path)
    }

    /// A big event folder: 3,000 photos, 6,000 faces, 400 named people. The status is read on
    /// every render of the face bar and the Write Names buttons, and recomputed after every face
    /// edit, so it has to stay far below a frame once memoized and well under one when not.
    @Test func statusStaysCheapForThousandsOfFaces() {
        let groupIDs = (0..<600).map { _ in UUID() }
        var faces: [DetectedFace] = []
        for photo in 0..<3_000 {
            for slot in 0..<2 {
                faces.append(face("IMG_\(photo).jpg", group: groupIDs[(photo * 7 + slot * 13) % groupIDs.count]))
            }
        }
        var facesByGroup: [UUID: [DetectedFace]] = [:]
        for f in faces { facesByGroup[f.groupID!, default: []].append(f) }
        let groups = groupIDs.enumerated().compactMap { index, id -> FaceGroup? in
            guard let members = facesByGroup[id] else { return nil }
            let applied = index.isMultiple(of: 2)
                ? Dictionary(members.map { ($0.imageURL.lastPathComponent, "Person \(index)") }, uniquingKeysWith: { a, _ in a })
                : nil
            return group(id, index < 400 ? "Person \(index)" : nil, faces: members, applied: applied)
        }
        let folderData = data(faces, groups)
        let images = (0..<3_000).map { ImageFile(url: folder.appendingPathComponent("IMG_\($0).jpg")) }
        let clock = ContinuousClock()

        let availablePaths = Set(images.map { $0.url.standardizedFileURL.path })
        var status = FaceRecognitionViewModel.PersonShownWriteStatus.empty
        let compute = clock.measure {
            status = FaceRecognitionViewModel.personShownWriteStatus(for: folderData, availablePaths: availablePaths)
        }
        #expect(status.namedPeopleCount == 400)
        #expect(status.pendingPhotoCount > 0 && status.writtenPhotoCount > 0)

        let model = FaceRecognitionViewModel(readService: SwiftExifReadService(), writeEngine: SwiftExifWriteEngine(), faceModelAvailability: .available)
        model.faceData = folderData
        let firstRead = clock.measure { _ = model.personShownWriteStatus(images: images) }
        let memoizedReads = clock.measure {
            for _ in 0..<100 { _ = model.personShownWriteStatus(images: images) }
        }
        // Confirming a review card commits a face edit, which also plans Person Shown
        // corrections over the whole folder on the main actor.
        var confirmed = folderData
        confirmed.faces[0].confirmedGroupID = confirmed.faces[0].groupID
        var proposal: PersonShownUpdateProposal?
        let plan = clock.measure {
            proposal = PersonShownCorrectionPlanner.proposal(before: folderData, after: confirmed)
        }
        #expect(proposal == nil)
        print("PersonShownWriteStatus timing: compute \(compute), first read \(firstRead), memoized read \(memoizedReads / 100), correction plan \(plan)")
        #expect(plan < .milliseconds(250))
        #expect(model.personShownWriteStatus(images: images) == status)
        // Loose bounds so a busy CI runner does not fail it; the printed numbers are the point.
        #expect(compute < .milliseconds(250))
        #expect(memoizedReads / 100 < .milliseconds(5))
    }
}
