import AppKit
import Foundation
import Testing
import SwiftMediaMetadata
@testable import Aagedal_Photo_Agent

@Suite("Verified field mutation writes", .serialized)
struct MetadataFieldMutationWriteServiceTests {
    private func fixture() async throws -> (URL, URL, IPTCMetadata) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("FieldMutation-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = folder.appendingPathComponent("photo.png")
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: image)
        try await SwiftExifWriteEngine().writeFields([.headline: "Embedded A", .description: "Original caption"], to: [image])
        let metadata = try await read(image)
        return (folder, image, metadata)
    }
    private nonisolated func read(_ image: URL) async throws -> IPTCMetadata {
        guard let value = try await SwiftExifReadService().readBatchFullMetadata(urls: [image])[image] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return value
    }
    private func worker(hooks: MetadataFieldMutationWriteHooks = .init(), engine: any MetadataWriteEngine = SwiftExifWriteEngine()) -> MetadataFieldMutationWriteService {
        .init(writeEngine: engine, readEmbedded: { try await read($0) }, hooks: hooks)
    }
    private func request(_ image: URL, mode: MetadataWriteMode = .writeToFile, mutation: MetadataPhysicalFieldMutation) -> MetadataFieldMutationWriteRequest {
        .init(imageURL: image, folderURL: image.deletingLastPathComponent(), requestedMode: mode, mutation: mutation)
    }
    private func json(_ image: URL) -> URL {
        image.deletingLastPathComponent().appendingPathComponent(".photo_metadata/\(image.lastPathComponent).meta.json")
    }

    @Test("History-only rotation survives reload and consecutive turns without changing physical bytes")
    func durableOrientationChain() async throws {
        let (folder, image, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let original = try Data(contentsOf: image)
        let first = await worker().write(request(image, mode: .historyOnly, mutation: .orientation(expected: 1, new: 6)))
        #expect(first.completed)
        let firstDraft = try #require(first.installedSidecar?.orientationDraft)
        let second = await worker().write(request(image, mode: .historyOnly, mutation: .orientation(expected: 6, new: 3)))
        #expect(second.completed)
        let reloaded = try #require(MetadataSidecarService().loadSidecar(for: image, in: folder))
        #expect(reloaded.orientationDraft?.expectedOrientation == 1)
        #expect(reloaded.orientationDraft?.targetOrientation == 3)
        #expect(reloaded.orientationDraft?.id != firstDraft.id)
        #expect(reloaded.pendingChanges)
        #expect(reloaded.metadata.exifOrientation == nil) // The technical payload has its own carrier.
        #expect(reloaded.history.filter { $0.fieldName == "Orientation" }.map(\.newValue) == ["6", "3"])
        #expect(try Data(contentsOf: image) == original)
        #expect(!FileManager.default.fileExists(atPath: XMPSidecarService().sidecarURL(for: image).path))
        let beforeStale = try Data(contentsOf: json(image))
        let stale = await worker().write(request(image, mode: .historyOnly, mutation: .orientation(expected: 6, new: 8)))
        #expect(stale.failure?.kind == .conflict)
        #expect(try Data(contentsOf: json(image)) == beforeStale)
    }

    @Test("Physical rotation touches only orientation and retains unrelated pending captions and nil snapshots",
        arguments: [MetadataWriteMode.writeToFile, .writeToXMPSidecar, .writeToFileAndXMPSidecar], [false, true])
    func orientationPhysicalDestinations(mode: MetadataWriteMode, nilSnapshot: Bool) async throws {
        let (folder, image, embedded) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        var draft = embedded; draft.title = "Pending caption"
        try MetadataSidecarService().saveSidecar(.init(sourceFile: image.lastPathComponent, pendingChanges: true,
            metadata: draft, imageMetadataSnapshot: nilSnapshot ? nil : embedded), for: image, in: folder)
        var graph = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: json(image))) as? [String: Any])
        graph["opaque"] = ["keep": true]
        try JSONSerialization.data(withJSONObject: graph).write(to: json(image))
        var xmp = XMPData(); xmp.headline = "Physical XMP caption"
        xmp.tiffOrientation = "1"
        xmp.setValue(.simple("1"), namespace: XMPNamespace.exif, property: "Orientation")
        xmp.setValue(.simple("1.25"), namespace: XMPNamespace.crs, property: "Exposure2012")
        xmp.setValue(.simple("untouched"), namespace: "https://example.test/opaque/", property: "Value")
        let xmpURL = XMPSidecarService().sidecarURL(for: image)
        try Data(XMPWriter.generateXML(xmp).utf8).write(to: xmpURL)
        let before = try Data(contentsOf: image)
        let result = await worker().write(request(image, mode: mode, mutation: .orientation(expected: 1, new: 6)))
        #expect(result.completed)
        #expect(result.installedSidecar?.orientationDraft == nil)
        #expect(result.installedSidecar?.pendingChanges == true)
        #expect(result.installedSidecar?.metadata.title == "Pending caption")
        #expect(result.installedSidecar?.imageMetadataSnapshot?.title == (nilSnapshot ? nil : "Embedded A"))
        let physical = try ImageMetadata.read(from: image)
        #expect(try await read(image).title == "Embedded A")
        if mode.writesEmbedded {
            #expect(physical.exif?.orientation == 6)
            #expect(physical.xmp?.tiffOrientation == "6")
            #expect(physical.xmp?.simpleValue(namespace: XMPNamespace.exif, property: "Orientation") == "6")
        } else { #expect(try Data(contentsOf: image) == before) }
        let mirrored = try XMPReader.readFromXML(Data(contentsOf: xmpURL))
        #expect(mirrored.tiffOrientation == "6")
        #expect(mirrored.simpleValue(namespace: XMPNamespace.exif, property: "Orientation") == "6")
        #expect(mirrored.headline == "Physical XMP caption")
        #expect(mirrored.simpleValue(namespace: XMPNamespace.crs, property: "Exposure2012") == "1.25")
        #expect(mirrored.simpleValue(namespace: "https://example.test/opaque/", property: "Value") == "untouched")
        let saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: json(image))) as? [String: Any])
        #expect((saved["opaque"] as? [String: Bool])?["keep"] == true)
    }

    @Test("Same-target apply acknowledges a pending rotation without an extra turn after partial embedded commit")
    func orientationRetryAfterEmbeddedCommit() async throws {
        let (folder, image, embedded) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        var xmp = embedded; xmp.exifOrientation = 1
        try XMPSidecarService().saveSidecar(metadata: xmp, for: image)
        let failed = await worker(hooks: .init(afterEmbeddedWrite: { throw CocoaError(.fileWriteNoPermission) }))
            .write(request(image, mode: .writeToFileAndXMPSidecar, mutation: .orientation(expected: 1, new: 6)))
        #expect(failed.didWriteEmbedded)
        #expect(!failed.completed)
        #expect(failed.installedSidecar?.orientationDraft?.targetOrientation == 6)
        #expect(try ImageMetadata.read(from: image).exif?.orientation == 6)
        #expect(XMPSidecarService().loadSidecar(for: image)?.exifOrientation == 1)
        let retry = await worker().write(request(image, mode: .writeToFileAndXMPSidecar,
            mutation: .orientation(expected: 6, new: 6)))
        #expect(retry.completed)
        #expect(!retry.didWriteEmbedded)
        #expect(retry.installedSidecar?.orientationDraft == nil)
        #expect(retry.installedSidecar?.pendingChanges == false)
        #expect(XMPSidecarService().loadSidecar(for: image)?.exifOrientation == 6)
    }

    @Test("A new turn after a partial dual write captures each actual destination baseline and remains retryable")
    func orientationNewTurnAfterPartialCommit() async throws {
        let (folder, image, embedded) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        var xmp = embedded; xmp.exifOrientation = 1
        try XMPSidecarService().saveSidecar(metadata: xmp, for: image)
        let partial = await worker(hooks: .init(afterEmbeddedWrite: { throw CocoaError(.fileWriteNoPermission) }))
            .write(request(image, mode: .writeToFileAndXMPSidecar, mutation: .orientation(expected: 1, new: 6)))
        #expect(partial.didWriteEmbedded)
        let next = await worker(hooks: .init(afterPrepare: { throw CancellationError() }))
            .write(request(image, mode: .writeToFileAndXMPSidecar, mutation: .orientation(expected: 6, new: 3)))
        #expect(!next.completed)
        #expect(next.wasCancelled)
        #expect(try ImageMetadata.read(from: image).exif?.orientation == 6)
        #expect(next.installedSidecar?.orientationDraft?.expectedEmbeddedOrientation == 6)
        #expect(next.installedSidecar?.orientationDraft?.expectedXMPSidecarOrientation == 1)
        let applied = await worker().write(request(image, mode: .writeToFileAndXMPSidecar,
            mutation: .orientation(expected: 3, new: 3)))
        #expect(applied.completed)
        #expect(applied.installedSidecar?.orientationDraft == nil)
        #expect(try ImageMetadata.read(from: image).exif?.orientation == 3)
        #expect(XMPSidecarService().loadSidecar(for: image)?.exifOrientation == 3)
    }

    @Test("A conflicting physical rotation is not adopted by pending apply")
    func orientationExternalConflict() async throws {
        let (folder, image, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = await worker().write(request(image, mode: .historyOnly, mutation: .orientation(expected: 1, new: 6)))
        try await SwiftExifWriteEngine().writeOrientation(3, to: [image])
        let before = try Data(contentsOf: image)
        let jsonBefore = try Data(contentsOf: json(image))
        let result = await worker().write(request(image, mutation: .orientation(expected: 6, new: 6)))
        #expect(result.failure?.kind == .conflict)
        #expect(try Data(contentsOf: image) == before)
        #expect(try Data(contentsOf: json(image)) == jsonBefore)
    }

    @Test("Ordinary saves and Caption replay retain technical intent, while complete-record admission fails before writing")
    func orientationSurvivesEditorialSaves() async throws {
        let (folder, image, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let result = await worker().write(request(image, mode: .historyOnly, mutation: .orientation(expected: 1, new: 6)))
        let initial = try #require(result.installedSidecar)
        let service = MetadataSidecarService()
        var incoming = MetadataSidecar(sourceFile: image.lastPathComponent, pendingChanges: false,
            metadata: initial.metadata, imageMetadataSnapshot: initial.imageMetadataSnapshot, history: initial.history)
        incoming.metadata.credit = "Independent credit"
        let saved = try service.saveSidecar(incoming, for: image, in: folder)
        #expect(saved.orientationDraft == initial.orientationDraft)
        #expect(saved.pendingChanges)
        let current = try #require(service.loadSidecar(for: image, in: folder))
        var edited = current.metadata; edited.title = "Caption after rotation"
        let now = Date().addingTimeInterval(1)
        let changes = MetadataHistoryEntry.changes(from: current.metadata, to: edited, timestamp: now)
        let replay = MetadataSidecarReplayRequest(sidecar: .init(sourceFile: image.lastPathComponent,
            lastModified: now, pendingChanges: true, metadata: edited, imageMetadataSnapshot: current.imageMetadataSnapshot,
            history: current.history + changes), baselineMetadata: current.metadata, baselineHistory: current.history,
            baselineRecordExisted: true, changes: changes, imageURL: image, folderURL: folder)
        let caption = await service.replayHistoryAndMirrorXMP(replay)
        #expect(caption.completed)
        #expect(caption.installedSidecar?.orientationDraft == initial.orientationDraft)
        #expect(caption.installedSidecar?.metadata.title == "Caption after rotation")
        let latest = try #require(caption.installedSidecar)
        await #expect(throws: PendingOrientationWriteError.self) {
            try await service.requireNoPendingOrientation(for: image, in: folder)
        }
        await #expect(throws: PendingOrientationWriteError.self) {
            _ = try await service.captureWriteCleanupSnapshot(for: image, in: folder)
        }
        let technical = XMPSidecarService().loadSidecar(for: image)
        await #expect(throws: PendingOrientationWriteError.self) {
            _ = try await service.captureWriteCompletionSnapshot(for: image, in: folder,
                expectedSidecar: latest, expectedTechnicalMetadata: technical)
        }
        let allowed = try await service.captureWriteCompletionSnapshot(for: image, in: folder,
            expectedSidecar: latest, expectedTechnicalMetadata: technical, allowPendingOrientation: true)
        var next = latest; next.orientationDraft = nil; next.metadata.credit = "Saved editorial draft"
        let persistence = await service.completeSidecarAndMirrorXMP(next, snapshot: allowed)
        #expect(persistence.completed)
        #expect(persistence.installedSidecar?.orientationDraft == initial.orientationDraft)
        #expect(persistence.installedSidecar?.pendingChanges == true)
        #expect(persistence.installedSidecar?.metadata.credit == "Saved editorial draft")
    }

    @Test("Invalid injected embedded facts masked by a valid XMP baseline cannot commit an unreadable draft")
    func invalidPhysicalOrientationBaseline() async throws {
        let (folder, image, embedded) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        // The dependency's setOrientation refuses values outside 1...8. Supply corrupt read
        // facts at the existing boundary instead of pretending that writer can construct them.
        let actualSource = try ImageMetadata.read(from: image)
        try #require(actualSource.exif?.orientation != 9)
        var xmp = embedded; xmp.exifOrientation = 1
        try XMPSidecarService().saveSidecar(metadata: xmp, for: image)
        try MetadataSidecarService().saveSidecar(.init(sourceFile: image.lastPathComponent,
            pendingChanges: true, metadata: embedded), for: image, in: folder)
        let before = try Data(contentsOf: json(image))
        let source = try Data(contentsOf: image)
        let malformedReader = MetadataFieldMutationWriteService(writeEngine: SwiftExifWriteEngine(),
            readEmbedded: { _ in
                var metadata = embedded; metadata.exifOrientation = 9
                return metadata
            })
        let result = await malformedReader.write(request(image, mutation: .orientation(expected: 1, new: 6)))
        #expect(!result.completed)
        #expect(!result.didWriteEmbedded)
        #expect(try Data(contentsOf: json(image)) == before)
        #expect(try Data(contentsOf: image) == source)
    }

    @Test("RAW rotation uses XMP even when an embedded mode is requested")
    func rawOrientation() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("RawRotation-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("photo.ARW")
        let source = Data("opaque RAW fixture".utf8); try source.write(to: image)
        let writer = MetadataFieldMutationWriteService(writeEngine: SwiftExifWriteEngine(),
            readEmbedded: { _ in IPTCMetadata(exifOrientation: 1) })
        let result = await writer.write(request(image, mutation: .orientation(expected: 1, new: 6)))
        #expect(result.completed)
        #expect(result.didWriteXMP)
        #expect(!result.didWriteEmbedded)
        #expect(result.installedSidecar?.orientationDraft == nil)
        #expect(XMPSidecarService().loadSidecar(for: image)?.exifOrientation == 6)
        #expect(try Data(contentsOf: image) == source)
    }

    @Test("Invalid technical draft values fail before any replacement and malformed persisted carriers fail closed")
    func invalidOrientationDraft() async throws {
        let (folder, image, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let before = try Data(contentsOf: image)
        let invalid = await worker().write(request(image, mutation: .orientation(expected: 1, new: 9)))
        #expect(!invalid.completed)
        #expect(!FileManager.default.fileExists(atPath: json(image).path))
        let valid = await worker().write(request(image, mode: .historyOnly, mutation: .orientation(expected: 1, new: 6)))
        #expect(valid.completed)
        var graph = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: json(image))) as? [String: Any])
        graph["orientationDraft"] = ["id": UUID().uuidString, "expectedOrientation": 1, "targetOrientation": 9]
        try JSONSerialization.data(withJSONObject: graph).write(to: json(image))
        let corrupt = try Data(contentsOf: json(image))
        let retry = await worker().write(request(image, mutation: .orientation(expected: 6, new: 6)))
        #expect(!retry.completed)
        #expect(try Data(contentsOf: json(image)) == corrupt)
        #expect(try Data(contentsOf: image) == before)
    }

    @Test("Rating and label success preserve unrelated pending captions and absent original snapshots", arguments: [false, true], [false, true])
    func unrelatedPending(nilSnapshot: Bool, label: Bool) async throws {
        let (folder, image, embedded) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        var draft = embedded
        draft.title = "Pending B"
        let sidecar = MetadataSidecar(sourceFile: image.lastPathComponent, pendingChanges: true,
            metadata: draft, imageMetadataSnapshot: nilSnapshot ? nil : embedded)
        try MetadataSidecarService().saveSidecar(sidecar, for: image, in: folder)
        var graph = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: json(image))) as? [String: Any])
        graph["futureExtension"] = ["opaque": "keep"]
        try JSONSerialization.data(withJSONObject: graph).write(to: json(image))
        let result = await worker().write(request(image, mutation: label ? .label(ColorLabel.red.xmpLabelValue) : .rating(4)))
        #expect(result.completed)
        #expect(result.didWriteEmbedded)
        #expect(result.installedSidecar?.metadata.title == "Pending B")
        #expect(result.installedSidecar?.pendingChanges == true)
        #expect(result.installedSidecar?.imageMetadataSnapshot?.title == (nilSnapshot ? nil : "Embedded A"))
        let actual = try await read(image)
        #expect(actual.title == "Embedded A")
        #expect(label ? actual.label == ColorLabel.red.xmpLabelValue : actual.rating == 4)
        let saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: json(image))) as? [String: Any])
        #expect((saved["futureExtension"] as? [String: String])?["opaque"] == "keep")
    }

    @Test("A sole completed field updates its snapshot and clears only proven pending state")
    func soleFieldCompletion() async throws {
        let (folder, image, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let result = await worker().write(request(image, mutation: .rating(3)))
        #expect(result.completed)
        #expect(result.installedSidecar?.pendingChanges == false)
        #expect(result.installedSidecar?.imageMetadataSnapshot?.rating == 3)
        #expect(result.installedSidecar?.metadata.rating == 3)
    }

    @Test("Person append preserves each destination and does not embed pending additions or removals")
    func physicalPersonsStayIndependent() async throws {
        let (folder, image, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        try await SwiftExifWriteEngine().addRemoveListValues(add: [.personInImage: ["Source Only", "Existing, Exact"]], remove: [:], to: [image])
        let embedded = try await read(image)
        var draft = embedded
        draft.personShown = ["Pending Only", "Existing, Exact"]
        try MetadataSidecarService().saveSidecar(.init(sourceFile: image.lastPathComponent, pendingChanges: true,
            metadata: draft, imageMetadataSnapshot: embedded), for: image, in: folder)
        let result = await worker().write(request(image, mutation: .addPersons(["Added; Exact", "existing, exact"])))
        #expect(result.completed)
        #expect(try await read(image).personShown == ["Source Only", "Existing, Exact", "Added; Exact"])
        #expect(result.installedSidecar?.metadata.personShown == ["Pending Only", "Existing, Exact", "Added; Exact"])
        #expect(result.installedSidecar?.imageMetadataSnapshot?.personShown == ["Source Only", "Existing, Exact", "Added; Exact"])
        #expect(result.installedSidecar?.pendingChanges == true)
    }

    @Test("Names listed twice in the photo are saved once", arguments: [
        MetadataPhysicalFieldMutation.addPersons(["Kari"]), .addPersons(["Nora"]),
        .replacePersons([.init(old: "Ola", new: "Nora", keepsOld: false)]),
    ])
    func duplicateNamesInPhoto(mutation: MetadataPhysicalFieldMutation) async throws {
        let (folder, image, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        var physical = try ImageMetadata.read(from: image)
        if physical.xmp == nil { physical.xmp = XMPData() }
        physical.xmp?.setValue(.array(["Kari", "Kari", "Ola"]), namespace: XMPNamespace.iptcExt, property: "PersonInImage")
        try physical.write(to: image)
        try #require(try ImageMetadata.read(from: image).xmp?.personInImage == ["Kari", "Kari", "Ola"])

        let result = await worker().write(request(image, mutation: mutation))
        #expect(result.failure == nil)
        #expect(result.completed)
        #expect(result.installedSidecar?.pendingChanges == false)
        let expected = mutation.persons(applyingTo: ["Kari", "Ola"])
        #expect(try ImageMetadata.read(from: image).xmp?.personInImage == expected)
        #expect(result.installedSidecar?.metadata.personShown == expected)
    }

    @Test("Person replacement rewrites only the exact applied name, embedded and in a RAW sidecar")
    func exactPersonReplacement() async throws {
        let (folder, image, embedded) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        try await SwiftExifWriteEngine().addRemoveListValues(add: [.personInImage: ["Store", "Hansen, Ola", "Manual Entry"]],
            remove: [:], to: [image])
        let renamed = await worker().write(request(image, mutation: .replacePersons([.init(old: "Store", new: "Støre")])))
        #expect(renamed.completed)
        #expect(try await read(image).personShown == ["Støre", "Hansen, Ola", "Manual Entry"])
        // A photo that no longer carries the applied name is left as it is.
        let absent = await worker().write(request(image, mutation: .replacePersons([.init(old: "Ann", new: nil)])))
        #expect(absent.completed)
        #expect(try await read(image).personShown == ["Støre", "Hansen, Ola", "Manual Entry"])
        let removed = await worker().write(request(image, mutation: .replacePersons([.init(old: "Hansen, Ola", new: nil)])))
        #expect(removed.completed)
        #expect(try await read(image).personShown == ["Støre", "Manual Entry"])

        let raw = folder.appendingPathComponent("raw.ARW")
        try Data("opaque RAW".utf8).write(to: raw)
        var rawBaseline = embedded
        rawBaseline.personShown = ["Store", "Hansen, Ola"]
        let rawEmbedded = rawBaseline
        let service = MetadataFieldMutationWriteService(writeEngine: SwiftExifWriteEngine(), readEmbedded: { _ in rawEmbedded })
        let rawBefore = try Data(contentsOf: raw)
        let rawResult = await service.write(request(raw, mode: .writeToFileAndXMPSidecar,
            mutation: .replacePersons([.init(old: "Store", new: "Støre")])))
        #expect(rawResult.completed)
        #expect(!rawResult.didWriteEmbedded)
        #expect(rawResult.didWriteXMP)
        #expect(try Data(contentsOf: raw) == rawBefore)
        #expect(XMPSidecarService().loadSidecar(for: raw)?.personShown == ["Støre", "Hansen, Ola"])
    }

    @Test("An unchanged draft value still repairs the physical destination")
    func noDeltaRepair() async throws {
        let (folder, image, embedded) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        var draft = embedded; draft.rating = 5
        try MetadataSidecarService().saveSidecar(.init(sourceFile: image.lastPathComponent, pendingChanges: true,
            metadata: draft, imageMetadataSnapshot: embedded), for: image, in: folder)
        let result = await worker().write(request(image, mutation: .rating(5)))
        #expect(result.completed)
        #expect(result.didWriteEmbedded)
        #expect(try await read(image).rating == 5)
        #expect(result.installedSidecar?.pendingChanges == false)
    }

    @Test("Newer JSON before engine admission prevents a stale physical write")
    func newerIntentBeforeWrite() async throws {
        let (folder, image, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let before = try Data(contentsOf: image)
        let hooks = MetadataFieldMutationWriteHooks(afterPrepare: {
            _ = try await MetadataSidecarService().updateMetadataSerialized(for: image, in: folder,
                fallback: .init(), pendingChanges: true) { $0.rating = 2; $0.credit = "Newer writer" }
        })
        let result = await worker(hooks: hooks).write(request(image, mutation: .rating(5)))
        #expect(result.failure?.kind == .conflict)
        #expect(!result.didWriteEmbedded)
        #expect(try Data(contentsOf: image) == before)
        let saved = try #require(MetadataSidecarService().loadSidecar(for: image, in: folder))
        #expect(saved.metadata.rating == 2)
        #expect(saved.metadata.credit == "Newer writer")
        #expect(saved.pendingChanges)
    }

    @Test("Newer metadata after an embedded commit survives without stale XMP mirroring", arguments: [false, true])
    func conflictAfterEmbedded(sameField: Bool) async throws {
        let (folder, image, embedded) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let xmp = XMPSidecarService()
        try xmp.saveSidecar(metadata: embedded, for: image)
        let xmpBefore = try Data(contentsOf: xmp.sidecarURL(for: image))
        let hooks = MetadataFieldMutationWriteHooks(afterEmbeddedWrite: {
            _ = try await MetadataSidecarService().updateMetadataSerialized(for: image, in: folder,
                fallback: embedded, pendingChanges: true) { metadata in
                    if sameField { metadata.rating = 2 } else { metadata.credit = "Independent" }
                }
        })
        let result = await worker(hooks: hooks).write(request(image, mode: .writeToFileAndXMPSidecar, mutation: .rating(5)))
        #expect(result.didWriteEmbedded)
        #expect(!result.didWriteXMP)
        #expect(result.failure?.kind == .conflict)
        #expect(try await read(image).rating == 5)
        #expect(try Data(contentsOf: xmp.sidecarURL(for: image)) == xmpBefore)
        let saved = try #require(MetadataSidecarService().loadSidecar(for: image, in: folder))
        #expect(saved.pendingChanges)
        #expect(sameField ? saved.metadata.rating == 2 : saved.metadata.credit == "Independent")
    }

    @Test("An admitted engine error reports possible physical commit and never acknowledges pending")
    func ambiguousEmbeddedFailure() async throws {
        let (folder, image, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let result = await worker(engine: ThrowAfterFieldCommitWriter()).write(request(image, mutation: .rating(4)))
        #expect(!result.completed)
        #expect(result.embeddedWriteMayHaveOccurred)
        #expect(result.installedSidecar?.pendingChanges == true)
        #expect(try await read(image).rating == 4)
    }

    @Test("XMP failure leaves pending intent and all unrelated physical values intact")
    func xmpFailure() async throws {
        let (folder, image, embedded) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let sourceBefore = try Data(contentsOf: image)
        try XMPSidecarService().saveSidecar(metadata: embedded, for: image)
        let xmpURL = XMPSidecarService().sidecarURL(for: image)
        let xmpBefore = try Data(contentsOf: xmpURL)
        let hooks = MetadataFieldMutationWriteHooks(beforeXMPWrite: { throw CocoaError(.fileWriteNoPermission) })
        let result = await worker(hooks: hooks).write(request(image, mode: .writeToXMPSidecar, mutation: .label("Blue")))
        #expect(result.failure != nil)
        #expect(result.installedSidecar?.pendingChanges == true)
        #expect(try Data(contentsOf: image) == sourceBefore)
        #expect(try Data(contentsOf: xmpURL) == xmpBefore)
    }

    @Test("XMP rating and label clears override embedded values without rewriting the image")
    func xmpClearSemantics() async throws {
        let (folder, image, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        try await SwiftExifWriteEngine().writeFields([.rating: "5", .label: "Red"], to: [image])
        let sourceBytes = try Data(contentsOf: image)
        let beforeRating = try await read(image)
        try #require(beforeRating.label == ColorLabel.red.xmpLabelValue)
        let first = await worker().write(request(image, mode: .writeToXMPSidecar, mutation: .rating(nil)))
        #expect(first.completed)
        #expect(XMPSidecarService().loadSidecar(for: image)?.rating == 0)
        let beforeClear = try await read(image)
        try #require(beforeClear.label == ColorLabel.red.xmpLabelValue)
        let second = await worker().write(request(image, mode: .writeToXMPSidecar, mutation: .label(nil)))
        #expect(second.completed)
        #expect(second.didWriteXMP)
        #expect(!second.didWriteEmbedded)
        #expect(second.installedSidecar?.pendingChanges == false)
        #expect(second.installedSidecar?.metadata.label == "")
        #expect(second.installedSidecar?.imageMetadataSnapshot?.label == "")
        let xmp = try #require(XMPSidecarService().loadSidecar(for: image))
        #expect(xmp.label == "")
        #expect(beforeClear.merged(preferring: xmp).label == "")
        #expect(beforeClear.replacingDescriptiveFields(from: xmp).label == "")
        #expect(try await read(image).label == ColorLabel.red.xmpLabelValue)
        #expect(try Data(contentsOf: image) == sourceBytes)
    }


    @Test("XMP label clear retains unrelated pending metadata, opaque carriers and exact snapshot presence", arguments: [false, true])
    func labelClearPreservesPending(nilSnapshot: Bool) async throws {
        let (folder, image, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        try await SwiftExifWriteEngine().writeFields([.label: "Select"], to: [image])
        let embedded = try await read(image)
        var draft = embedded; draft.title = "Pending caption"
        try MetadataSidecarService().saveSidecar(.init(sourceFile: image.lastPathComponent,
            pendingChanges: true, metadata: draft, imageMetadataSnapshot: nilSnapshot ? nil : embedded),
            for: image, in: folder)
        var graph = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: json(image))) as? [String: Any])
        graph["opaqueExtension"] = ["keep": [1, 2, 3]]
        try JSONSerialization.data(withJSONObject: graph).write(to: json(image))
        var xmp = XMPData()
        xmp.label = "Select"
        xmp.setValue(.simple("keep me"), namespace: "https://example.test/opaque/", property: "Value")
        xmp.setValue(.simple("1.5"), namespace: XMPNamespace.crs, property: "Exposure2012")
        xmp.tiffOrientation = "6"
        let xmpURL = XMPSidecarService().sidecarURL(for: image)
        try Data(XMPWriter.generateXML(xmp).utf8).write(to: xmpURL)
        let sourceBytes = try Data(contentsOf: image)
        let result = await worker().write(request(image, mode: .writeToXMPSidecar, mutation: .label(nil)))
        #expect(result.completed)
        #expect(result.installedSidecar?.pendingChanges == true)
        let reloaded = try #require(MetadataSidecarService().loadSidecar(for: image, in: folder))
        #expect(reloaded.metadata.label == "")
        #expect(reloaded.metadata.title == "Pending caption")
        #expect(reloaded.imageMetadataSnapshot?.label == (nilSnapshot ? nil : ""))
        #expect(reloaded.imageMetadataSnapshot?.title == (nilSnapshot ? nil : "Embedded A"))
        let raw = try XMPReader.readFromXML(Data(contentsOf: xmpURL))
        #expect(raw.label == "")
        #expect(raw.simpleValue(namespace: "https://example.test/opaque/", property: "Value") == "keep me")
        #expect(raw.simpleValue(namespace: XMPNamespace.crs, property: "Exposure2012") == "1.5")
        #expect(raw.tiffOrientation == "6")
        let saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: json(image))) as? [String: Any])
        #expect((saved["opaqueExtension"] as? [String: [Int]])?["keep"] == [1, 2, 3])
        #expect(try Data(contentsOf: image) == sourceBytes)
        // A later descriptive serializer must retain the explicit clear rather than resurrecting red.
        try XMPSidecarService().saveSidecar(metadata: reloaded.metadata, for: image)
        let afterResave = try #require(XMPSidecarService().loadSidecar(for: image))
        #expect(embedded.merged(preferring: afterResave).label == "")
    }

    @Test("An XMP label clear followed by finalization failure retains a visible pending receipt")
    func labelClearFinalizeFailure() async throws {
        let (folder, image, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        try await SwiftExifWriteEngine().writeFields([.label: "Select"], to: [image])
        let sourceBytes = try Data(contentsOf: image)
        let result = await worker(hooks: .init(beforeFinalize: { throw CocoaError(.fileWriteNoPermission) }))
            .write(request(image, mode: .writeToXMPSidecar, mutation: .label(nil)))
        #expect(!result.completed)
        #expect(result.didWriteXMP)
        #expect(result.failure != nil)
        #expect(result.installedSidecar?.pendingChanges == true)
        #expect(result.installedSidecar?.metadata.label == "")
        // A Bridge "Select" in the file reads back as the red label's current written name.
        #expect(result.installedSidecar?.imageMetadataSnapshot?.label == ColorLabel.red.xmpLabelValue)
        #expect(XMPSidecarService().loadSidecar(for: image)?.label == "")
        #expect(try Data(contentsOf: image) == sourceBytes)
    }

    @Test("XMP field mutation preserves opaque Develop, localized title and unrelated names")
    func xmpPreservation() async throws {
        let (folder, image, embedded) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        var xmp = embedded
        xmp.personShown = ["XMP Only"]
        xmp.localizedTitles = [.init(languageTag: "x-default", value: "Localized title")]
        var crs = CameraRawSettings(); crs.exposure2012 = 1.5
        xmp.cameraRaw = crs; xmp.exifOrientation = 6
        try XMPSidecarService().saveSidecar(metadata: xmp, for: image)
        let before = try Data(contentsOf: image)
        let result = await worker().write(request(image, mode: .writeToXMPSidecar, mutation: .addPersons(["Added"])))
        #expect(result.completed)
        let actual = try #require(XMPSidecarService().loadSidecar(for: image))
        #expect(actual.personShown == ["XMP Only", "Added"])
        #expect(actual.title == "Embedded A")
        #expect(actual.localizedTitles == xmp.localizedTitles)
        #expect(actual.cameraRaw?.exposure2012 == 1.5)
        #expect(actual.exifOrientation == 6)
        #expect(try Data(contentsOf: image) == before)
    }

    @Test("RAW embedded requests resolve to XMP and history-only creates no physical write")
    func targetModes() async throws {
        let (folder, image, embedded) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let raw = folder.appendingPathComponent("raw.ARW")
        try Data("opaque RAW".utf8).write(to: raw)
        let service = MetadataFieldMutationWriteService(writeEngine: SwiftExifWriteEngine(), readEmbedded: { _ in embedded })
        let rawBefore = try Data(contentsOf: raw)
        let result = await service.write(request(raw, mode: .writeToFileAndXMPSidecar, mutation: .rating(3)))
        #expect(result.completed)
        #expect(!result.didWriteEmbedded)
        #expect(result.didWriteXMP)
        #expect(try Data(contentsOf: raw) == rawBefore)
        let imageBefore = try Data(contentsOf: image)
        let history = await worker().write(request(image, mode: .historyOnly, mutation: .rating(2)))
        #expect(history.completed)
        #expect(history.installedSidecar?.pendingChanges == true)
        #expect(!history.didWriteEmbedded && !history.didWriteXMP)
        #expect(try Data(contentsOf: image) == imageBefore)
    }

    @Test("Cancellation after embedded write reports that commit and leaves intent pending")
    func cancellationAfterCommit() async throws {
        let (folder, image, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let hooks = MetadataFieldMutationWriteHooks(afterEmbeddedWrite: { throw CancellationError() })
        let result = await worker(hooks: hooks).write(request(image, mode: .writeToFileAndXMPSidecar, mutation: .rating(2)))
        #expect(result.wasCancelled)
        #expect(result.didWriteEmbedded)
        #expect(!result.didWriteXMP)
        #expect(result.installedSidecar?.pendingChanges == true)
        #expect(try await read(image).rating == 2)
    }
}

private nonisolated final class ThrowAfterFieldCommitWriter: MetadataWriteEngine, MetadataFieldMutationWriting {
    private let cancelled: Bool
    private let commits: Bool
    init(cancelled: Bool = false, commits: Bool = true) {
        self.cancelled = cancelled; self.commits = commits
    }
    func writeFieldMutation(_ mutation: MetadataPhysicalFieldMutation, to url: URL,
        validatePreparedIntent: @escaping @Sendable () async throws -> Void) async throws -> MetadataFieldMutationPhysicalReceipt {
        if commits {
            _ = try await SwiftExifWriteEngine().writeFieldMutation(mutation, to: url, validatePreparedIntent: validatePreparedIntent)
        }
        throw MetadataFieldMutationPhysicalError(message: "Injected physical operation failure",
            mayHaveWritten: commits, wasCancelled: cancelled)
    }
    func writeFields(_ fields: [MetadataFieldKey: String], to urls: [URL], structuredData: StructuredWriteData) async throws {}
    func writeFieldsToRenderedFiles(_ fields: [MetadataFieldKey: String], to urls: [URL], structuredData: StructuredWriteData) async throws {}
    func addRemoveListValues(add: [MetadataFieldKey: [String]], remove: [MetadataFieldKey: [String]], to urls: [URL]) async throws {}
    func writeRating(_ rating: StarRating, to urls: [URL]) async throws {}
    func writeLabel(_ label: ColorLabel, to urls: [URL]) async throws {}
    func writeOrientation(_ orientation: Int, to urls: [URL]) async throws {}
    func stripIPTCAndXMP(from urls: [URL]) async throws {}
    func copyMetadataToRenderedFile(from source: URL, to destination: URL, bakedCameraRaw: CameraRawSettings?) async throws {}
}

extension MetadataFieldMutationWriteServiceTests {
    @Test("A prepare JSON commit followed by readback failure reports its durable unverified path")
    func prepareReadbackFailure() async throws {
        let (folder, image, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let before = try Data(contentsOf: image)
        let hooks = MetadataFieldMutationWriteHooks(afterPrepareJSONCommit: { throw CocoaError(.fileReadUnknown) })
        let result = await worker(hooks: hooks).write(request(image, mutation: .rating(3)))
        #expect(result.installedSidecar == nil)
        #expect(result.committedButUnverifiedSidecarURL == json(image))
        #expect(!result.didWriteEmbedded && !result.didWriteXMP)
        #expect(result.failure?.stage == .prepare)
        #expect(try Data(contentsOf: image) == before)
        let saved = try #require(MetadataSidecarService().loadSidecar(for: image, in: folder))
        #expect(saved.metadata.rating == 3)
        #expect(saved.pendingChanges)
    }

    @Test("A shared photo reservation refuses a GUI field write before changing any carrier")
    func sharedReservationRefusal() async throws {
        let (folder, image, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let before = try Data(contentsOf: image)
        let lease = try MCPProcessReservation.acquirePhoto(image)
        defer { lease.release() }
        let result = await worker().write(request(image, mutation: .rating(5)))
        #expect(result.failure?.stage == .prepare)
        #expect(result.failure?.kind == .conflict)
        #expect(!result.didWriteEmbedded && !result.didWriteXMP)
        #expect(result.installedSidecar == nil)
        #expect(try Data(contentsOf: image) == before)
        #expect(!FileManager.default.fileExists(atPath: json(image).path))
    }
}

extension MetadataFieldMutationWriteServiceTests {
    @Test("Physical cancellation preserves cancellation and possible-commit evidence", arguments: [false, true])
    func physicalCancellationMapping(afterPossibleWrite: Bool) async throws {
        let (folder, image, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let before = try Data(contentsOf: image)
        let writer = ThrowAfterFieldCommitWriter(cancelled: true, commits: afterPossibleWrite)
        let result = await worker(engine: writer).write(request(image, mode: .writeToFileAndXMPSidecar, mutation: .rating(4)))
        #expect(result.wasCancelled)
        #expect(!result.completed)
        #expect(result.failure == nil)
        #expect(!result.didWriteEmbedded) // No verified receipt was returned.
        #expect(result.embeddedWriteMayHaveOccurred == afterPossibleWrite)
        #expect(!result.didWriteXMP)
        #expect(result.installedSidecar?.pendingChanges == true)
        if afterPossibleWrite { #expect(try await read(image).rating == 4) }
        else { #expect(try Data(contentsOf: image) == before) }
    }

    @Test("addRemoveListValues preserves XMP-only keywords/creators and clears XMP when emptied")
    func addRemoveListValuesPreservesAndClearsXMPOnlyLists() async throws {
        let (folder, image, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }

        // Seed XMP-only dc:subject and dc:creator with empty IPTC-IIM (matches Lightroom / non-IIM files).
        var metadata = try SwiftMediaMetadata.readMetadata(from: image)
        metadata.iptc.removeAll(for: .keywords)
        metadata.iptc.bylines = []
        var xmp = metadata.xmp ?? XMPData()
        xmp.setValue(.array(["existing-xmp-kw"]), namespace: XMPNamespace.dc, property: "subject")
        xmp.setValue(.array(["XMP Photographer"]), namespace: XMPNamespace.dc, property: "creator")
        metadata.xmp = xmp
        _ = try metadata.write(to: image)

        let engine = SwiftExifWriteEngine()
        try await engine.addRemoveListValues(
            add: [.subject: ["added-kw"], .creator: ["Second Creator"]],
            remove: [:],
            to: [image]
        )
        let afterAdd = try await read(image)
        #expect(afterAdd.keywords.contains("existing-xmp-kw"))
        #expect(afterAdd.keywords.contains("added-kw"))
        #expect(afterAdd.creators == ["XMP Photographer", "Second Creator"])

        // Removing all values must also clear dc:subject / dc:creator so they do not resurrect.
        try await engine.addRemoveListValues(
            add: [:],
            remove: [
                .subject: ["existing-xmp-kw", "added-kw"],
                .creator: ["XMP Photographer", "Second Creator"]
            ],
            to: [image]
        )
        let afterRemove = try await read(image)
        #expect(afterRemove.keywords.isEmpty)
        #expect(afterRemove.creators.isEmpty)
    }
}
