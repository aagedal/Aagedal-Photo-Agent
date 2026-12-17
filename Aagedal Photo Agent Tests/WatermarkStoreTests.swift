import Testing
import Foundation
import AppKit
@testable import Aagedal_Photo_Agent

/// Tests for the per-item-folder library store in `WatermarkStore`.
///
/// The service is `@MainActor`, so the suite is `@MainActor` and `.serialized`. Each test uses
/// an independently injected storage root, preventing parallel Metal suites from observing or
/// replacing its library while an asynchronous import is suspended.
@Suite("WatermarkStore", .serialized)
@MainActor
struct WatermarkStoreTests {

    private func makeTempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("WatermarkStoreTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func activate(_ dir: URL) async -> WatermarkStore {
        WatermarkStore.deletionIO = .live
        let store = WatermarkStore(storageRoot: dir)
        await store.reloadAfterStorageChange()
        return store
    }

    private func teardown(_ dir: URL) {
        WatermarkStore.deletionIO = .live
        try? FileManager.default.removeItem(at: dir)
    }

    /// A tiny in-process PNG so tests don't need a binary fixture on disk.
    private func makeTempPNG(width: Int = 32, height: Int = 16) throws -> URL {
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        ), let data = rep.representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("apa-watermark-src-\(UUID().uuidString).png")
        try data.write(to: url)
        return url
    }

    @Test("text overlays contain visible glyphs and transparent padding")
    func textOverlayTransparency() async throws {
        let data = try await TextWatermarkRenderer.shared.renderPNG(
            configuration: TextWatermarkConfiguration(text: "© Photographer", fontSize: 48)
        )
        let bitmap = try #require(NSBitmapImageRep(data: data))
        #expect(bitmap.hasAlpha)
        #expect(bitmap.pixelsWide <= 4_096 && bitmap.pixelsHigh <= 4_096)
        #expect(bitmap.colorAt(x: 0, y: 0)?.alphaComponent == 0)
        var hasVisibleGlyph = false
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide where (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0 {
                hasVisibleGlyph = true
                break
            }
            if hasVisibleGlyph { break }
        }
        #expect(hasVisibleGlyph)
    }

    @Test("multiline Unicode text has additional vertical space")
    func textOverlayMultiline() async throws {
        let singleData = try await TextWatermarkRenderer.shared.renderPNG(
            configuration: TextWatermarkConfiguration(text: "Åagedal 東京", fontSize: 48)
        )
        let multilineData = try await TextWatermarkRenderer.shared.renderPNG(
            configuration: TextWatermarkConfiguration(text: "Åagedal 東京\n© 2026", fontFamily: .serif,
                                                     fontSize: 48, bold: true, italic: true)
        )
        let single = try #require(NSBitmapImageRep(data: singleData))
        let multiline = try #require(NSBitmapImageRep(data: multilineData))
        #expect(multiline.pixelsHigh > single.pixelsHigh)
    }

    @Test("text overlays reject invalid inputs before allocating a bitmap")
    func textOverlayBounds() async throws {
        await #expect(throws: TextWatermarkError.emptyText) {
            try await TextWatermarkRenderer.shared.renderPNG(configuration: TextWatermarkConfiguration(text: " \n "))
        }
        await #expect(throws: TextWatermarkError.textTooLong) {
            try await TextWatermarkRenderer.shared.renderPNG(configuration: TextWatermarkConfiguration(text: String(repeating: "a", count: 2_049)))
        }
        await #expect(throws: TextWatermarkError.invalidFontSize) {
            try await TextWatermarkRenderer.shared.renderPNG(configuration: TextWatermarkConfiguration(text: "Text", fontSize: .nan))
        }
        await #expect(throws: TextWatermarkError.invalidColor) {
            try await TextWatermarkRenderer.shared.renderPNG(configuration: TextWatermarkConfiguration(text: "Text", color: TextWatermarkColor(alpha: 0)))
        }
        await #expect(throws: TextWatermarkError.canvasTooLarge) {
            try await TextWatermarkRenderer.shared.renderPNG(configuration: TextWatermarkConfiguration(text: String(repeating: "W", count: 100), fontSize: 512))
        }
    }

    @Test("created text overlays persist through reload and clean up their temporary PNG")
    func textOverlayPersistence() async throws {
        let root = makeTempDir()
        defer { teardown(root) }
        let store = await activate(root)
        let requestID = UUID()
        let result = try await store.createTextOverlay(
            configuration: TextWatermarkConfiguration(text: "© Åagedal"), name: "Signature", requestID: requestID
        )
        guard case .committed(let commit) = result else {
            Issue.record("Expected a durable text overlay import")
            return
        }
        #expect(commit.requestID == requestID)
        #expect(commit.asset.name == "Signature")
        #expect(FileManager.default.fileExists(atPath: commit.imageURL.path))
        #expect(!FileManager.default.fileExists(atPath: commit.sourceURL.deletingLastPathComponent().path))
        let reloaded = await activate(root)
        #expect(reloaded.assets.contains(where: { $0.id == commit.asset.id }))
        #expect(reloaded.imageData(forAssetID: commit.asset.id) == commit.imageData)
    }

    @Test("cancelled text creation does not publish an asset")
    func textOverlayCancelledBeforeRender() async throws {
        let root = makeTempDir()
        defer { teardown(root) }
        let store = await activate(root)
        let requestID = UUID()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await store.createTextOverlay(
                configuration: TextWatermarkConfiguration(text: "Cancelled"), name: "Cancelled", requestID: requestID
            )
        }
        #expect(try await task.value == .cancelledBeforeAccess(requestID: requestID))
        #expect(store.assets.isEmpty)
    }

    @Test("an old-root import returns its durable commit without repopulating the replacement")
    func oldRootImportCannotPublish() async throws {
        let oldRoot = makeTempDir()
        let replacement = makeTempDir()
        let source = try makeTempPNG()
        defer { teardown(oldRoot); teardown(replacement); try? FileManager.default.removeItem(at: source) }
        let gate = LibraryRootWriteGate()
        defer { gate.release() }
        let access = WatermarkLibraryFileAccess(
            startAccessing: { _ in false },
            stopAccessing: { _ in },
            readData: { try Data(contentsOf: $0) },
            writeData: { data, url in
                if url.lastPathComponent == "meta.json" { gate.block() }
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
            },
            removeItem: { try FileManager.default.removeItem(at: $0) },
            ensureDirectory: { try FileManager.default.createDirectory(at: $0, withIntermediateDirectories: true) },
            contentsOfDirectory: { try FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil) },
            isDirectory: { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        )
        let store = WatermarkStore(storageRoot: oldRoot, persistence: WatermarkLibraryPersistenceService(access: access))
        await store.loadIfNeeded()
        let requestID = UUID()
        let mutation = Task { try await store.importPNG(from: source, name: "Old root", requestID: requestID) }
        try await gate.waitUntilBlocked()
        store.invalidateStorageCache(resolvedStorageURL: replacement)
        gate.release()
        let result = try await mutation.value
        guard case .committed(let commit) = result else {
            Issue.record("The original-root import must remain a durable commit")
            return
        }
        #expect(commit.requestID == requestID)
        #expect(commit.metadataURL.path.hasPrefix(oldRoot.path + "/"))
        #expect(FileManager.default.fileExists(atPath: commit.metadataURL.path))
        #expect(FileManager.default.fileExists(atPath: commit.imageURL.path))
        #expect(store.shouldSkipRemoteReload(path: commit.metadataURL.path, contentChangeDate: nil))
        #expect(store.assets.isEmpty)
        await store.loadIfNeeded()
        #expect(store.assets.isEmpty)
        #expect(store.imageData(forAssetID: commit.asset.id) == nil)
        #expect(store.imageURL(forAssetID: commit.asset.id) == nil)
    }

    @Test("importing a PNG creates a co-located meta.json + image.png and lists the asset")
    func importCreatesItemFolder() async throws {
        let dir = makeTempDir()
        let store = await activate(dir)
        defer { teardown(dir) }

        let pngURL = try makeTempPNG(width: 64, height: 32)
        defer { try? FileManager.default.removeItem(at: pngURL) }

        let asset = try await store.importPNG(from: pngURL, name: "Studio Logo")
        #expect(asset.pixelWidth == 64)
        #expect(asset.pixelHeight == 32)

        let itemDir = dir.appendingPathComponent("items/\(asset.id.uuidString)", isDirectory: true)
        #expect(FileManager.default.fileExists(atPath: itemDir.appendingPathComponent("meta.json").path))
        #expect(FileManager.default.fileExists(atPath: itemDir.appendingPathComponent("image.png").path))

        let listed = store.allAssets()
        #expect(listed.count == 1)
        #expect(listed.first?.name == "Studio Logo")
        #expect(store.imageData(forAssetID: asset.id)?.isEmpty == false)
    }

    @Test("importing a non-image file throws notAPNG")
    func importRejectsNonImage() async throws {
        let dir = makeTempDir()
        let store = await activate(dir)
        defer { teardown(dir) }

        let badURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("apa-watermark-bad-\(UUID().uuidString).png")
        try Data("not a png".utf8).write(to: badURL)
        defer { try? FileManager.default.removeItem(at: badURL) }

        await #expect(throws: WatermarkImportError.self) {
            try await store.importPNG(from: badURL, name: "Bad")
        }
        #expect(store.allAssets().isEmpty)
    }

    @Test("rename updates the listed name and persists it")
    func renamePersists() async throws {
        let dir = makeTempDir()
        let store = await activate(dir)
        defer { teardown(dir) }

        let pngURL = try makeTempPNG()
        defer { try? FileManager.default.removeItem(at: pngURL) }
        let asset = try await store.importPNG(from: pngURL, name: "Old Name")

        try await store.rename(asset.id, to: "New Name")
        #expect(store.asset(byID: asset.id)?.name == "New Name")

        // Reload from disk to prove the rename was actually persisted, not just cached.
        await store.reloadAfterStorageChange()
        #expect(store.asset(byID: asset.id)?.name == "New Name")
    }

    @Test("delete removes the item folder and drops it from the listing")
    func deleteRemovesItemFolder() async throws {
        let dir = makeTempDir()
        let store = await activate(dir)
        defer { teardown(dir) }

        let pngURL = try makeTempPNG()
        defer { try? FileManager.default.removeItem(at: pngURL) }
        let asset = try await store.importPNG(from: pngURL, name: "To Delete")
        let itemDir = dir.appendingPathComponent("items/\(asset.id.uuidString)", isDirectory: true)
        #expect(FileManager.default.fileExists(atPath: itemDir.path))

        try await store.delete(id: asset.id)
        #expect(store.allAssets().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: itemDir.path))

        // A tombstone must survive so a stale remote copy can't resurrect the deleted item.
        let tombstone = dir.appendingPathComponent("items/\(asset.id.uuidString).deleted")
        #expect(FileManager.default.fileExists(atPath: tombstone.path))

        // Simulate a stale peer returning the complete item folder. Reload must
        // honor the marker and clean the resurrected copy back up.
        try FileManager.default.createDirectory(at: itemDir, withIntermediateDirectories: true)
        try JSONEncoder().encode(asset).write(
            to: itemDir.appendingPathComponent("meta.json"), options: .atomic
        )
        try Data(contentsOf: pngURL).write(
            to: itemDir.appendingPathComponent("image.png"), options: .atomic
        )
        await store.reloadAfterStorageChange()
        #expect(store.allAssets().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: itemDir.path))
    }

    @Test("failed marker persistence preserves the watermark folder and library entry")
    func failedMarkerPersistencePreservesWatermark() async throws {
        let dir = makeTempDir()
        let store = await activate(dir)
        defer { teardown(dir) }

        let pngURL = try makeTempPNG()
        defer { try? FileManager.default.removeItem(at: pngURL) }
        let asset = try await store.importPNG(from: pngURL, name: "Preserved")
        let itemDir = dir.appendingPathComponent("items/\(asset.id.uuidString)", isDirectory: true)
        WatermarkStore.deletionIO = DurableDeletionIO(
            writeData: { _, _ in throw CocoaError(.fileWriteNoPermission) },
            readData: { try CloudCoordinatedIO.readData(at: $0) },
            removeItem: { try CloudCoordinatedIO.removeItem(at: $0) }
        )

        await #expect(throws: DurableDeletionError.self) {
            try await store.delete(id: asset.id)
        }

        #expect(store.asset(byID: asset.id)?.name == "Preserved")
        #expect(FileManager.default.fileExists(atPath: itemDir.appendingPathComponent("meta.json").path))
        #expect(FileManager.default.fileExists(atPath: itemDir.appendingPathComponent("image.png").path))
        #expect(!FileManager.default.fileExists(
            atPath: dir.appendingPathComponent("items/\(asset.id.uuidString).deleted").path
        ))
    }

    /// Regression test: `meta.json` written before `defaultSizeDimension`/`defaultSizeUnit`/
    /// `defaultSizeValue`/`defaultMarginUnit`/`defaultMarginValue` existed must still decode —
    /// a missing-key decode failure would otherwise make an already-imported watermark
    /// silently vanish from the library the first time it's loaded after this update.
    @Test("a legacy meta.json without the default-placement fields still decodes, with fallback defaults")
    func legacyMetaJSONDecodesWithDefaults() async throws {
        let dir = makeTempDir()
        let store = await activate(dir)
        defer { teardown(dir) }

        let id = UUID()
        let itemDir = dir.appendingPathComponent("items/\(id.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: itemDir, withIntermediateDirectories: true)

        // Shape of a meta.json written by the original (pre-default-placement) WatermarkAsset.
        let legacyJSON = """
        {
            "id": "\(id.uuidString)",
            "name": "Legacy Watermark",
            "pixelWidth": 400,
            "pixelHeight": 100,
            "createdAt": 758000000,
            "updatedAt": 758000000
        }
        """
        try Data(legacyJSON.utf8).write(to: itemDir.appendingPathComponent("meta.json"))

        let pngURL = try makeTempPNG()
        defer { try? FileManager.default.removeItem(at: pngURL) }
        try Data(contentsOf: pngURL).write(to: itemDir.appendingPathComponent("image.png"))

        await store.reloadAfterStorageChange()
        let loaded = try #require(store.asset(byID: id))
        #expect(loaded.name == "Legacy Watermark")
        #expect(loaded.pixelWidth == 400)
        #expect(loaded.defaultSizeDimension == .width)
        #expect(loaded.defaultSizeUnit == .percent)
        #expect(loaded.defaultSizeValue == 20)
        #expect(loaded.defaultMarginUnit == .percent)
        #expect(loaded.defaultMarginValue == 10)
    }
}

@Suite("Watermark library persistence filesystem boundary")
struct WatermarkLibraryPersistenceServiceTests {
    @Test("library load returns one metadata-and-image snapshot away from MainActor")
    @MainActor
    func libraryLoadRunsOffMainActor() async throws {
        let asset = WatermarkAsset(name: "Published", pixelWidth: 80, pixelHeight: 20)
        let imageData = Data("cached-png".utf8)
        let queue = DispatchSerialQueue(label: "test.watermark.load")
        let probe = WatermarkLibraryImportAccessProbe(
            readData: Data(),
            libraryAsset: asset,
            libraryImageData: imageData, checkContext: contextCheck(queue, requestID: asset.id)
        )
        let service = WatermarkLibraryPersistenceService(access: probe.fileAccess, filesystemQueue: queue)
        let requestID = UUID()

        let result = await WatermarkExecutorContext.$marker.withValue(asset.id) {
            await service.load(
                from: URL(fileURLWithPath: "/virtual/watermarks", isDirectory: true),
                requestID: requestID
            )
        }

        guard case .loaded(let snapshot) = result else {
            Issue.record("Expected a complete Watermark snapshot")
            return
        }
        #expect(snapshot.requestID == requestID)
        #expect(snapshot.assets.map(\.id) == [asset.id])
        #expect(snapshot.imageDataByAssetID[asset.id] == imageData)
        #expect(snapshot.inspectedEntryCount == 1)
        #expect(!probe.ranOnMainThread)
    }

    @Test("pre-cancelled library load performs no filesystem access")
    func preCancelledLibraryLoad() async {
        let probe = WatermarkLibraryImportAccessProbe(readData: Data())
        let service = WatermarkLibraryPersistenceService(access: probe.fileAccess)
        let requestID = UUID()

        let result = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await service.load(
                from: URL(fileURLWithPath: "/virtual/watermarks", isDirectory: true),
                requestID: requestID
            )
        }.value

        guard case .cancelledBeforeAccess(let resultID) = result else {
            Issue.record("Expected cancellation before Watermark library access")
            return
        }
        #expect(resultID == requestID)
        #expect(probe.filesystemCallCount == 0)
    }

    @Test("PNG import preserves task context and cancellation on its Dispatch worker",
          arguments: ["none", "read", "image.png", "meta.json"])
    @MainActor
    func importRunsOffMainActor(cancellationPoint: String) async throws {
        let pngData = try makePNGData(width: 18, height: 9)
        let requestID = UUID()
        let queue = DispatchSerialQueue(label: "test.watermark.import.\(cancellationPoint)")
        let probe = WatermarkLibraryImportAccessProbe(
            readData: pngData, checkContext: contextCheck(queue, requestID: requestID),
            cancellationPoint: cancellationPoint
        )
        let service = WatermarkLibraryPersistenceService(access: probe.fileAccess, filesystemQueue: queue)
        let source = URL(fileURLWithPath: "/virtual/source.png")
        let items = URL(fileURLWithPath: "/virtual/items", isDirectory: true)

        let result = try await Task {
            try await WatermarkExecutorContext.$marker.withValue(requestID) {
                try await service.importPNG(from: source, name: "Desk", into: items, requestID: requestID)
            }
        }.value

        if cancellationPoint == "read" {
            #expect(result == .cancelledAfterRead(requestID: requestID, sourceURL: source, byteCount: pngData.count))
            #expect(probe.writtenFilenames.isEmpty)
            return
        }

        guard case .committed(let commit) = result else {
            Issue.record("Expected a durable watermark import")
            return
        }
        #expect(commit.requestID == requestID)
        #expect(commit.asset.name == "Desk")
        #expect(commit.cancellationRequestedAfterCommit == (cancellationPoint != "none"))
        #expect(commit.asset.pixelWidth == 18)
        #expect(commit.asset.pixelHeight == 9)
        #expect(commit.byteCount == pngData.count)
        #expect(probe.writtenFilenames == ["image.png", "meta.json"])
        #expect(!probe.ranOnMainThread)
    }

    @Test("metadata updates retain a durable commit and caller context after cancellation")
    @MainActor
    func metadataUpdatePreservesTaskContext() async throws {
        let requestID = UUID()
        let queue = DispatchSerialQueue(label: "test.watermark.metadata")
        let probe = WatermarkLibraryImportAccessProbe(
            readData: Data(), checkContext: contextCheck(queue, requestID: requestID),
            cancellationPoint: "meta.json"
        )
        let service = WatermarkLibraryPersistenceService(access: probe.fileAccess, filesystemQueue: queue)
        let root = URL(fileURLWithPath: "/virtual/watermarks")
        let asset = WatermarkAsset(name: "Renamed", pixelWidth: 20, pixelHeight: 10)
        let result = try await Task {
            try await WatermarkExecutorContext.$marker.withValue(requestID) {
                try await service.upsertMetadata(asset, in: root, requestID: requestID)
            }
        }.value
        guard case .committed(let commit) = result else {
            Issue.record("A completed metadata write must preserve its durable result")
            return
        }
        #expect(commit.requestID == requestID)
        #expect(commit.asset == asset)
        #expect(commit.cancellationRequestedAfterCommit)
        #expect(probe.writtenFilenames == ["meta.json"])
    }

    @Test("deletion verifies its marker and removes its record on the worker after cancellation")
    @MainActor
    func deleteTransactionPreservesTaskContext() async throws {
        let requestID = UUID()
        let assetID = UUID()
        let queue = DispatchSerialQueue(label: "test.watermark.delete")
        let check = contextCheck(queue, requestID: requestID)
        let probe = WatermarkLibraryImportAccessProbe(readData: Data(), checkContext: check)
        let root = URL(fileURLWithPath: "/virtual/watermarks")
        let markerURL = root.appendingPathComponent("items/\(assetID.uuidString).deleted")
        let recordURL = root.appendingPathComponent("items/\(assetID.uuidString)", isDirectory: true)
        let markerData = try JSONEncoder().encode(WatermarkTombstone(id: assetID, deletedAt: Date()))
        let io = DurableDeletionIO(
            writeData: { @Sendable data, url in
                check()
                #expect(url == markerURL)
                let decoded = try JSONDecoder().decode(WatermarkTombstone.self, from: data)
                #expect(decoded.id == assetID)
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
        let service = WatermarkLibraryPersistenceService(access: probe.fileAccess, filesystemQueue: queue)
        let result = try await Task {
            try await WatermarkExecutorContext.$marker.withValue(requestID) {
                try await service.delete(assetID: assetID, in: root, requestID: requestID, deletionIO: io)
            }
        }.value
        guard case .committed(let commit) = result else {
            Issue.record("A completed deletion must preserve its durable result")
            return
        }
        #expect(commit.requestID == requestID)
        #expect(commit.assetID == assetID)
        #expect(commit.markerURL == markerURL)
        #expect(commit.cancellationRequestedAfterCommit)
    }

    @Test("a pre-cancelled import performs no source or destination access")
    func preCancelledImport() async throws {
        let probe = WatermarkLibraryImportAccessProbe(readData: Data())
        let service = WatermarkLibraryPersistenceService(access: probe.fileAccess)
        let requestID = UUID()
        let task = Task {
            await Task.yield()
            return try await service.importPNG(
                from: URL(fileURLWithPath: "/virtual/cancelled.png"),
                name: "Cancelled",
                into: URL(fileURLWithPath: "/virtual/items", isDirectory: true),
                requestID: requestID
            )
        }
        task.cancel()

        let result = try await task.value

        #expect(result == .cancelledBeforeAccess(requestID: requestID))
        #expect(probe.readCount == 0)
        #expect(probe.writtenFilenames.isEmpty)
    }

    @Test("Settings library awaits imports and gates presentation by request identity")
    func viewSourceContract() throws {
        let workspace = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: workspace.appendingPathComponent(
                "Aagedal Photo Agent/Views/Watermarks/WatermarksLibraryView.swift"
            ),
            encoding: .utf8
        )

        #expect(source.contains("let result = try await store.importPNG("))
        #expect(source.contains("guard importRequestID == requestID else { return }"))
        #expect(source.contains("importTask?.cancel()"))
        #expect(!source.contains("url.startAccessingSecurityScopedResource()"))
        #expect(!source.contains("try store.importPNG(from:"))

        let storeSource = try String(
            contentsOf: workspace.appendingPathComponent(
                "Aagedal Photo Agent/Services/WatermarkStore.swift"
            ),
            encoding: .utf8
        )
        let ownerStart = try #require(storeSource.range(of: "final class WatermarkStore"))
        let ownerSource = storeSource[ownerStart.lowerBound...]
        #expect(storeSource.contains("actor WatermarkLibraryPersistenceService"))
        #expect(ownerSource.contains("await persistence.load("))
        #expect(ownerSource.contains("try await persistence.upsertMetadata("))
        #expect(ownerSource.contains("try await persistence.delete("))
        #expect(ownerSource.contains("return imageDataByAssetID[id]"))
        #expect(!ownerSource.contains("CloudCoordinatedIO."))
        #expect(!ownerSource.contains("Data(contentsOf:"))
        #expect(!ownerSource.contains("NSFileVersion."))
    }

    private func contextCheck(_ queue: DispatchSerialQueue, requestID: UUID) -> @Sendable () -> Void {
        {
            #expect(queue.isIsolatingCurrentContext() == true)
            #expect(!Thread.isMainThread)
            #expect(WatermarkExecutorContext.marker == requestID)
        }
    }

    @MainActor
    private func makePNGData(width: Int, height: Int) throws -> Data {
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let data = rep.representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return data
    }
}

private nonisolated enum WatermarkExecutorContext {
    @TaskLocal static var marker: UUID?
}

private nonisolated final class WatermarkLibraryImportAccessProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let storedReadData: Data
    private let libraryAsset: WatermarkAsset?
    private let libraryImageData: Data?
    private let checkContext: @Sendable () -> Void
    private let cancellationPoint: String
    private var observedMainThread = false
    private var storedReadCount = 0
    private var storedFilesystemCallCount = 0
    private var storedWrittenFilenames: [String] = []

    init(
        readData: Data,
        libraryAsset: WatermarkAsset? = nil,
        libraryImageData: Data? = nil,
        checkContext: @escaping @Sendable () -> Void = {},
        cancellationPoint: String = "none"
    ) {
        storedReadData = readData
        self.libraryAsset = libraryAsset
        self.libraryImageData = libraryImageData
        self.checkContext = checkContext
        self.cancellationPoint = cancellationPoint
    }

    var fileAccess: WatermarkLibraryFileAccess {
        WatermarkLibraryFileAccess(
            startAccessing: { [self] _ in
                checkContext()
                lock.withLock {
                    storedFilesystemCallCount += 1
                    observedMainThread = observedMainThread || Thread.isMainThread
                }
                return true
            },
            stopAccessing: { [self] _ in
                checkContext()
                lock.withLock {
                    storedFilesystemCallCount += 1
                    observedMainThread = observedMainThread || Thread.isMainThread
                }
            },
            readData: { [self] url in
                checkContext()
                lock.withLock {
                    storedFilesystemCallCount += 1
                    storedReadCount += 1
                    observedMainThread = observedMainThread || Thread.isMainThread
                }
                if cancellationPoint == "read" { withUnsafeCurrentTask { $0?.cancel() } }
                if url.lastPathComponent == "meta.json", let libraryAsset {
                    return try JSONEncoder().encode(libraryAsset)
                }
                if url.lastPathComponent == "image.png", let libraryImageData {
                    return libraryImageData
                }
                return storedReadData
            },
            writeData: { [self] _, url in
                checkContext()
                lock.withLock {
                    storedFilesystemCallCount += 1
                    storedWrittenFilenames.append(url.lastPathComponent)
                    observedMainThread = observedMainThread || Thread.isMainThread
                }
                if cancellationPoint == url.lastPathComponent { withUnsafeCurrentTask { $0?.cancel() } }
            },
            removeItem: { [self] _ in recordFilesystemCall() },
            ensureDirectory: { [self] _ in recordFilesystemCall() },
            contentsOfDirectory: { [self] directory in
                recordFilesystemCall()
                guard let libraryAsset else { return [] }
                return [directory.appendingPathComponent(
                    libraryAsset.id.uuidString,
                    isDirectory: true
                )]
            },
            isDirectory: { [self] url in
                recordFilesystemCall()
                return url.lastPathComponent == libraryAsset?.id.uuidString
            }
        )
    }

    private func recordFilesystemCall() {
        checkContext()
        lock.withLock {
            storedFilesystemCallCount += 1
            observedMainThread = observedMainThread || Thread.isMainThread
        }
    }

    var ranOnMainThread: Bool { lock.withLock { observedMainThread } }
    var readCount: Int { lock.withLock { storedReadCount } }
    var filesystemCallCount: Int { lock.withLock { storedFilesystemCallCount } }
    var writtenFilenames: [String] { lock.withLock { storedWrittenFilenames } }
}

@Suite("Teams and Watermark cloud watcher lifecycle", .serialized)
@MainActor
struct LibraryCloudWatcherLifecycleTests {
    @Test("A changed root replaces the query; the same root preserves it", arguments: [false, true])
    func replacesChangedRoot(watermarks: Bool) {
        var enabled = true
        var started: [NSMetadataQuery] = []
        var stopped: [NSMetadataQuery] = []
        let watcher = makeWatcher(
            watermarks: watermarks,
            isEnabled: { enabled },
            resolveRoot: { nil },
            start: { started.append($0) },
            stop: { stopped.append($0) }
        )
        let first = URL(fileURLWithPath: "/test/cloud-first")
        let second = URL(fileURLWithPath: "/test/cloud-second")
        watcher.refresh(first)
        watcher.refresh(first)
        #expect(started.count == 1)
        #expect(stopped.isEmpty)
        #expect(watcher.root() == first)

        watcher.refresh(second)
        #expect(started.count == 2)
        #expect(stopped.count == 1)
        #expect(stopped.first === started.first)
        #expect(watcher.root() == second)

        enabled = false
        watcher.refresh(nil)
        #expect(stopped.count == 2)
        #expect(watcher.root() == nil)
    }

    @Test("A supplied root cancels a suspended older lookup", arguments: [false, true])
    func suppliedRootSupersedesLookup(watermarks: Bool) async {
        var enabled = true
        var starts = 0
        let gate = LibraryCloudWatcherResolutionGate()
        let watcher = makeWatcher(
            watermarks: watermarks,
            isEnabled: { enabled },
            resolveRoot: { await gate.resolve() },
            start: { _ in starts += 1 },
            stop: { _ in }
        )
        watcher.refresh(nil)
        await gate.waitUntilRequested()
        let replacement = URL(fileURLWithPath: "/test/replacement")
        watcher.refresh(replacement)
        await gate.release(URL(fileURLWithPath: "/test/stale"))
        let wasCancelled = await gate.waitForCancellationEvidence()
        #expect(wasCancelled)
        #expect(watcher.root() == replacement)
        #expect(starts == 1)
        enabled = false
        watcher.refresh(nil)
    }

    @Test("Disabling cancels a suspended lookup without starting a query", arguments: [false, true])
    func disableCancelsLookup(watermarks: Bool) async {
        var enabled = true
        var starts = 0
        let gate = LibraryCloudWatcherResolutionGate()
        let watcher = makeWatcher(
            watermarks: watermarks,
            isEnabled: { enabled },
            resolveRoot: { await gate.resolve() },
            start: { _ in starts += 1 },
            stop: { _ in }
        )
        watcher.refresh(nil)
        await gate.waitUntilRequested()
        enabled = false
        watcher.refresh(nil)
        await gate.release(URL(fileURLWithPath: "/test/stale"))
        let wasCancelled = await gate.waitForCancellationEvidence()
        #expect(wasCancelled)
        #expect(starts == 0)
        #expect(watcher.root() == nil)
    }

    @Test("Queued old-query callbacks are discarded after replacement and disable", arguments: [false, true])
    func staleCallbacksAreDiscarded(watermarks: Bool) async {
        var enabled = true
        var queries: [LibraryCloudCallbackCountingQuery] = []
        let watcher = makeWatcher(
            watermarks: watermarks,
            isEnabled: { enabled },
            resolveRoot: { nil },
            makeQuery: {
                let query = LibraryCloudCallbackCountingQuery()
                queries.append(query)
                return query
            },
            start: { _ in },
            stop: { _ in }
        )
        watcher.refresh(URL(fileURLWithPath: "/test/first"))
        NotificationCenter.default.post(name: .NSMetadataQueryDidUpdate, object: queries[0])
        watcher.refresh(URL(fileURLWithPath: "/test/replacement"))
        // Let the previously enqueued MainActor observer callback finish.
        await Task { @MainActor in }.value
        #expect(queries[0].readCount == 0)
        #expect(queries[1].readCount == 0)

        NotificationCenter.default.post(name: .NSMetadataQueryDidFinishGathering, object: queries[1])
        await Task { @MainActor in }.value
        #expect(queries[1].readCount == 1)

        NotificationCenter.default.post(name: .NSMetadataQueryDidUpdate, object: queries[1])
        enabled = false
        watcher.refresh(nil)
        await Task { @MainActor in }.value
        #expect(queries[1].readCount == 1)
    }

    private func makeWatcher(
        watermarks: Bool,
        isEnabled: @escaping () -> Bool,
        resolveRoot: @escaping @Sendable () async -> URL?,
        makeQuery: @escaping () -> NSMetadataQuery = { NSMetadataQuery() },
        start: @escaping (NSMetadataQuery) -> Void,
        stop: @escaping (NSMetadataQuery) -> Void
    ) -> (refresh: (URL?) -> Void, root: () -> URL?) {
        if watermarks {
            let watcher = WatermarkCloudCoordinator(
                isEnabled: isEnabled, resolveRoot: resolveRoot, makeMetadataQuery: makeQuery,
                startMetadataQuery: start, stopMetadataQuery: stop
            )
            return ({ watcher.refresh(resolvedRoot: $0) }, { watcher.monitoredRoot })
        }
        let watcher = RosterCloudCoordinator(
            isEnabled: isEnabled, resolveRoot: resolveRoot, makeMetadataQuery: makeQuery,
            startMetadataQuery: start, stopMetadataQuery: stop
        )
        return ({ watcher.refresh(resolvedRoot: $0) }, { watcher.monitoredRoot })
    }
}

private actor LibraryCloudWatcherResolutionGate {
    private var rootContinuation: CheckedContinuation<URL?, Never>?
    private var requestedContinuation: CheckedContinuation<Void, Never>?
    private var cancellationContinuation: CheckedContinuation<Bool, Never>?
    private var cancellationEvidence: Bool?

    func resolve() async -> URL? {
        let result: URL? = await withCheckedContinuation { continuation in
            rootContinuation = continuation
            requestedContinuation?.resume()
            requestedContinuation = nil
        }
        let cancelled = Task.isCancelled
        cancellationEvidence = cancelled
        cancellationContinuation?.resume(returning: cancelled)
        cancellationContinuation = nil
        return result
    }

    func waitUntilRequested() async {
        if rootContinuation != nil { return }
        await withCheckedContinuation { requestedContinuation = $0 }
    }

    func release(_ root: URL) {
        rootContinuation?.resume(returning: root)
        rootContinuation = nil
    }

    func waitForCancellationEvidence() async -> Bool {
        if let cancellationEvidence { return cancellationEvidence }
        return await withCheckedContinuation { cancellationContinuation = $0 }
    }
}

/// Count actual observer admissions without querying an iCloud provider.
nonisolated private final class LibraryCloudCallbackCountingQuery: NSMetadataQuery {
    private let lock = NSLock()
    private var storedReadCount = 0
    var readCount: Int { lock.withLock { storedReadCount } }
    override var results: [Any] {
        lock.withLock { storedReadCount += 1 }
        return []
    }
}

@Suite("Watermark conflict persistence")
struct WatermarkConflictPersistenceTests {
    @Test("Unreadable or mismatched inputs preserve all conflict versions", arguments: [
        "corrupt-current", "missing-current", "wrong-current", "corrupt-conflict",
        "missing-conflict", "wrong-conflict"
    ])
    func preservesUnsafeInputs(problem: String) async throws {
        let fixture = try WatermarkConflictFixture(problem: problem)
        let result = await fixture.service.load(from: fixture.root, requestID: UUID())
        guard case .loaded(let snapshot) = result else {
            Issue.record("Expected a completed load")
            return
        }
        #expect(snapshot.assets == (problem.hasSuffix("current") ? [] : [fixture.current]))
        #expect(snapshot.cleanupCommitURLs.isEmpty)
        #expect(fixture.events.isEmpty)
        #expect(fixture.currentData == fixture.initialCurrentData)
    }

    @Test("Failed conflict writes keep the durable current record visible")
    func failedWrite() async throws {
        let fixture = try WatermarkConflictFixture(failWrite: true)
        let result = await fixture.service.load(from: fixture.root, requestID: UUID())
        guard case .loaded(let snapshot) = result else {
            Issue.record("Expected a completed load")
            return
        }
        #expect(snapshot.assets == [fixture.current])
        #expect(snapshot.cleanupCommitURLs.isEmpty)
        #expect(fixture.events == ["write"])
        #expect(fixture.currentData == fixture.initialCurrentData)
    }

    @Test("Only captured versions are resolved after the merged metadata is durable")
    func successfulWrite() async throws {
        let fixture = try WatermarkConflictFixture()
        let result = await fixture.service.load(from: fixture.root, requestID: UUID())
        guard case .loaded(let snapshot) = result else {
            Issue.record("Expected a completed load")
            return
        }
        #expect(snapshot.assets == [fixture.newest])
        #expect(snapshot.cleanupCommitURLs == [fixture.metadataURL])
        let durableData = try #require(fixture.currentData)
        #expect(try JSONDecoder().decode(WatermarkAsset.self, from: durableData) == fixture.newest)
        #expect(fixture.events == ["write", "resolve-first", "resolve-second"])
        #expect(fixture.remainingVersions == ["late"])
    }

    @Test("Cancellation during conflict reads preserves metadata and every version")
    func cancellationDuringConflictRead() async throws {
        let fixture = try WatermarkConflictFixture(cancelDuringConflictRead: true)
        let requestID = UUID()
        let service = fixture.service
        // Cancel only the load task, keeping the test's own task available for assertions.
        let result = await Task {
            await service.load(from: fixture.root, requestID: requestID)
        }.value
        guard case .cancelledAfterPrefix(let returnedID, let inspected, let cleanupURLs) = result else {
            Issue.record("Expected cancellation evidence after the conflict read")
            return
        }
        #expect(returnedID == requestID)
        #expect(inspected == 1)
        #expect(cleanupURLs.isEmpty)
        #expect(fixture.events.isEmpty)
        #expect(fixture.currentData == fixture.initialCurrentData)
        #expect(fixture.remainingVersions == ["first", "second"])
    }

    @Test("Cleanup failures still publish the already durable merge")
    func failedCleanup() async throws {
        let fixture = try WatermarkConflictFixture(failCleanup: true)
        let result = await fixture.service.load(from: fixture.root, requestID: UUID())
        guard case .loaded(let snapshot) = result else {
            Issue.record("Expected a completed load")
            return
        }
        #expect(snapshot.assets == [fixture.newest])
        #expect(snapshot.cleanupCommitURLs == [fixture.metadataURL])
        #expect(fixture.events == ["write", "resolve-first"])
        #expect(fixture.remainingVersions == ["first", "second", "late"])
    }

    @Test("Ordinary loads reject metadata belonging to a different item directory")
    func rejectsMismatchedIdentityWithoutConflicts() async throws {
        let fixture = try WatermarkConflictFixture(problem: "wrong-current", hasConflicts: false)
        let result = await fixture.service.load(from: fixture.root, requestID: UUID())
        guard case .loaded(let snapshot) = result else {
            Issue.record("Expected a completed load")
            return
        }
        #expect(snapshot.assets.isEmpty)
        #expect(snapshot.imageDataByAssetID.isEmpty)
        #expect(fixture.events.isEmpty)
    }

    @Test("Directory enumeration failure returns .failed instead of caching an empty library")
    func enumerationFailureReturnsFailed() async {
        let system = WatermarkLibraryFileAccess.system
        let access = WatermarkLibraryFileAccess(
            startAccessing: system.startAccessing,
            stopAccessing: system.stopAccessing,
            readData: system.readData,
            writeData: system.writeData,
            removeItem: system.removeItem,
            ensureDirectory: { _ in },
            contentsOfDirectory: { _ in throw CocoaError(.fileReadNoPermission) },
            isDirectory: system.isDirectory
        )
        let service = WatermarkLibraryPersistenceService(access: access)
        let requestID = UUID()
        let result = await service.load(from: URL(fileURLWithPath: "/virtual/watermarks"), requestID: requestID)
        guard case .failed(let returnedID) = result else {
            Issue.record("Expected .failed on enumeration error, got \(result)")
            return
        }
        #expect(returnedID == requestID)
    }
}

/// Lock-protected in-memory filesystem and version inventory shared with the persistence actor.
nonisolated private final class WatermarkConflictFixture: @unchecked Sendable {
    let root = URL(fileURLWithPath: "/watermark-conflict-tests")
    let current: WatermarkAsset
    let newest: WatermarkAsset
    let initialCurrentData: Data?
    private let lock = NSLock()
    private var storedData: Data?
    private let versionData: Data?
    private let failWrite: Bool
    private let failCleanup: Bool
    private let cancelDuringConflictRead: Bool
    private var storedEvents: [String] = []
    private var versionNames: [String]

    init(
        problem: String = "", failWrite: Bool = false,
        failCleanup: Bool = false, hasConflicts: Bool = true,
        cancelDuringConflictRead: Bool = false
    ) throws {
        let id = UUID()
        current = WatermarkAsset(id: id, name: "Current", pixelWidth: 2, pixelHeight: 2,
                                 updatedAt: Date(timeIntervalSince1970: 1))
        newest = WatermarkAsset(id: id, name: "Newest", pixelWidth: 2, pixelHeight: 2,
                                updatedAt: Date(timeIntervalSince1970: 2))
        let wrong = WatermarkAsset(name: "Wrong identity", pixelWidth: 2, pixelHeight: 2)
        let encoder = JSONEncoder()
        switch problem {
        case "corrupt-current": initialCurrentData = Data("broken".utf8)
        case "missing-current": initialCurrentData = nil
        case "wrong-current": initialCurrentData = try encoder.encode(wrong)
        default: initialCurrentData = try encoder.encode(current)
        }
        storedData = initialCurrentData
        switch problem {
        case "corrupt-conflict": versionData = Data("broken".utf8)
        case "missing-conflict": versionData = nil
        case "wrong-conflict": versionData = try encoder.encode(wrong)
        default: versionData = try encoder.encode(newest)
        }
        self.failWrite = failWrite
        self.failCleanup = failCleanup
        self.cancelDuringConflictRead = cancelDuringConflictRead
        versionNames = hasConflicts ? ["first", "second"] : []
    }

    var metadataURL: URL {
        root.appendingPathComponent("items").appendingPathComponent(current.id.uuidString)
            .appendingPathComponent("meta.json")
    }
    var events: [String] { lock.withLock { storedEvents } }
    var currentData: Data? { lock.withLock { storedData } }
    var remainingVersions: [String] { lock.withLock { versionNames } }

    var service: WatermarkLibraryPersistenceService {
        WatermarkLibraryPersistenceService(
            access: WatermarkLibraryFileAccess(
                startAccessing: { _ in false }, stopAccessing: { _ in },
                readData: { [self] url in
                    guard url == metadataURL, let data = currentData else {
                        throw CocoaError(.fileReadNoSuchFile)
                    }
                    return data
                },
                writeData: { [self] data, _ in
                    try lock.withLock {
                        storedEvents.append("write")
                        if failWrite { throw CocoaError(.fileWriteUnknown) }
                        storedData = data
                        versionNames.append("late")
                    }
                },
                removeItem: { _ in Issue.record("Unexpected record removal") },
                ensureDirectory: { _ in },
                contentsOfDirectory: { [self] directory in
                    [directory.appendingPathComponent(current.id.uuidString)]
                },
                isDirectory: { _ in true }
            ),
            conflictAccess: WatermarkLibraryConflictAccess(
                versions: { [self] _ in
                    remainingVersions.map { name in
                        WatermarkLibraryConflictVersion(url: root.appendingPathComponent(name)) { [self] in
                            try lock.withLock {
                                storedEvents.append("resolve-\(name)")
                                if failCleanup { throw CocoaError(.fileWriteUnknown) }
                                versionNames.removeAll { $0 == name }
                            }
                        }
                    }
                },
                readVersion: { [self] url in
                    // The second captured version exercises all-or-nothing validation even
                    // after the first newer record has already decoded successfully.
                    if url.lastPathComponent == "first" { return try JSONEncoder().encode(newest) }
                    guard let versionData else { throw CocoaError(.fileReadNoSuchFile) }
                    if cancelDuringConflictRead {
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                    return versionData
                }
            )
        )
    }
}
