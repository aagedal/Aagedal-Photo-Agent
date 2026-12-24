import Testing
import Foundation
@testable import Aagedal_Photo_Agent

@Suite("Raw Metadata app-sidecar filesystem boundary")
struct RawMetadataSidecarLoadServiceTests {
    @Test("a complete immutable snapshot is read away from the main actor")
    @MainActor
    func completeSnapshotRunsOffMainActor() async throws {
        let imageURL = URL(fileURLWithPath: "/virtual/photo.raw")
        let folderURL = URL(fileURLWithPath: "/virtual/folder", isDirectory: true)
        let requestID = UUID()
        let bytes = Data("{\n  \"title\" : \"News\"\n}".utf8)
        let probe = RawMetadataSidecarAccessProbe(data: bytes)
        let queue = DispatchSerialQueue(label: "test.raw-metadata.completeSnapshotRunsOffMainActor")
        let service = RawMetadataSidecarLoadService(access: RawMetadataSidecarAccess(
            readEncodedSidecar: { image, folder in
                #expect(queue.isIsolatingCurrentContext() == true)
                #expect(!Thread.isMainThread)
                #expect(RawMetadataReadExecutorContext.marker == imageURL)
                return try probe.read(imageURL: image, folderURL: folder)
            }
        ), filesystemQueue: queue)

        let result = try await Task {
            try await RawMetadataReadExecutorContext.$marker.withValue(imageURL) {
                try await service.load(
                    imageURL: imageURL,
                    folderURL: folderURL,
                    requestID: requestID
                )
            }
        }.value

        #expect(result == .loaded(RawMetadataSidecarSnapshot(
            requestID: requestID,
            imageURL: imageURL,
            folderURL: folderURL,
            text: String(decoding: bytes, as: UTF8.self),
            byteCount: bytes.count
        )))
        #expect(probe.invocationCount == 1)
        #expect(!probe.ranOnMainThread)
    }

    @Test("pre-cancellation performs no synchronous read")
    func preCancellation() async throws {
        let requestID = UUID()
        let probe = RawMetadataSidecarAccessProbe(data: Data("unused".utf8))
        let service = RawMetadataSidecarLoadService(access: RawMetadataSidecarAccess(
            readEncodedSidecar: probe.read
        ))
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await service.load(
                imageURL: URL(fileURLWithPath: "/virtual/cancelled.raw"),
                folderURL: URL(fileURLWithPath: "/virtual/folder"),
                requestID: requestID
            )
        }
        task.cancel()

        #expect(try await task.value == .cancelledBeforeRead(requestID: requestID))
        #expect(probe.invocationCount == 0)
    }

    @Test("cancellation during a non-preemptible read is explicit")
    func cancellationAfterRead() async throws {
        let imageURL = URL(fileURLWithPath: "/virtual/slow.raw")
        let bytes = Data("{}".utf8)
        let requestID = UUID()
        let queue = DispatchSerialQueue(label: "test.raw-metadata.cancellationAfterRead")
        let service = RawMetadataSidecarLoadService(access: RawMetadataSidecarAccess { _, _ in
            #expect(queue.isIsolatingCurrentContext() == true)
            #expect(!Thread.isMainThread)
            #expect(RawMetadataReadExecutorContext.marker == imageURL)
            withUnsafeCurrentTask { $0?.cancel() }
            return bytes
        }, filesystemQueue: queue)

        let result = try await Task {
            try await RawMetadataReadExecutorContext.$marker.withValue(imageURL) {
                try await service.load(
                    imageURL: imageURL,
                    folderURL: URL(fileURLWithPath: "/virtual/folder"),
                    requestID: requestID
                )
            }
        }.value

        #expect(result == .cancelledAfterRead(
            requestID: requestID,
            imageURL: imageURL,
            byteCount: bytes.count
        ))
    }

    @Test("Raw Metadata awaits the service and rejects stale publication")
    func rawMetadataViewSourceContract() throws {
        let workspace = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: workspace.appendingPathComponent(
                "Aagedal Photo Agent/Views/Metadata/RawMetadataView.swift"
            ),
            encoding: .utf8
        )
        let functionStart = try #require(source.range(of: "private func loadAppSidecar() async"))
        let functionSource = String(source[functionStart.lowerBound...])

        #expect(functionSource.contains("try await RawMetadataSidecarLoadService.shared.load("))
        #expect(functionSource.contains("guard appSidecarRequestID == requestID else { return }"))
        #expect(!functionSource.contains("MetadataSidecarService().loadSidecar"))
    }

    @Test("XMP presentation is read away from the main actor")
    @MainActor
    func xmpSnapshotRunsOffMainActor() async {
        let imageURL = URL(fileURLWithPath: "/virtual/xmp-photo.raw")
        let requestID = UUID()
        let text = "<x:xmpmeta>News</x:xmpmeta>"
        let probe = RawMetadataXMPAccessProbe(text: text)
        let queue = DispatchSerialQueue(label: "test.raw-metadata.xmpSnapshotRunsOffMainActor")
        let service = RawMetadataXMPSidecarLoadService(access: .init(
            readPrettyPrintedSidecar: { image in
                #expect(queue.isIsolatingCurrentContext() == true)
                #expect(!Thread.isMainThread)
                #expect(RawMetadataReadExecutorContext.marker == imageURL)
                return probe.read(imageURL: image)
            }
        ), filesystemQueue: queue)

        let result = await Task {
            await RawMetadataReadExecutorContext.$marker.withValue(imageURL) {
                await service.load(imageURL: imageURL, requestID: requestID)
            }
        }.value

        #expect(result == .loaded(RawMetadataXMPSidecarSnapshot(
            requestID: requestID,
            imageURL: imageURL,
            text: text
        )))
        #expect(probe.invocationCount == 1)
        #expect(!probe.ranOnMainThread)
    }

    @Test("XMP pre-cancellation performs no synchronous read")
    func xmpPreCancellation() async {
        let requestID = UUID()
        let probe = RawMetadataXMPAccessProbe(text: "unused")
        let service = RawMetadataXMPSidecarLoadService(access: .init(
            readPrettyPrintedSidecar: probe.read
        ))
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await service.load(
                imageURL: URL(fileURLWithPath: "/virtual/cancelled.raw"),
                requestID: requestID
            )
        }
        task.cancel()

        #expect(await task.value == .cancelledBeforeRead(requestID: requestID))
        #expect(probe.invocationCount == 0)
    }

    @Test("XMP cancellation after a non-preemptible read is explicit")
    func xmpCancellationAfterRead() async {
        let imageURL = URL(fileURLWithPath: "/virtual/slow.raw")
        let requestID = UUID()
        let queue = DispatchSerialQueue(label: "test.raw-metadata.xmpCancellationAfterRead")
        let service = RawMetadataXMPSidecarLoadService(access: .init { _ in
            #expect(queue.isIsolatingCurrentContext() == true)
            #expect(!Thread.isMainThread)
            #expect(RawMetadataReadExecutorContext.marker == imageURL)
            withUnsafeCurrentTask { $0?.cancel() }
            return "<x:xmpmeta/>"
        }, filesystemQueue: queue)

        let result = await Task {
            await RawMetadataReadExecutorContext.$marker.withValue(imageURL) {
                await service.load(imageURL: imageURL, requestID: requestID)
            }
        }.value

        #expect(result == .cancelledAfterRead(requestID: requestID, imageURL: imageURL))
    }

    @Test("Raw Metadata XMP awaits the actor and rejects stale publication")
    func rawMetadataXMPSourceContract() throws {
        let workspace = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: workspace.appendingPathComponent(
                "Aagedal Photo Agent/Views/Metadata/RawMetadataView.swift"
            ),
            encoding: .utf8
        )
        let functionStart = try #require(source.range(of: "private func loadXMPSidecar() async"))
        let functionEnd = try #require(source.range(
            of: "    private func loadAppSidecar() async",
            range: functionStart.upperBound..<source.endIndex
        ))
        let functionSource = String(source[functionStart.lowerBound..<functionEnd.lowerBound])

        #expect(functionSource.contains("await RawMetadataXMPSidecarLoadService.shared.load("))
        #expect(functionSource.contains("guard !Task.isCancelled, xmpSidecarRequestID == requestID else { return }"))
        #expect(functionSource.contains("snapshot.imageURL == imageURL"))
        #expect(!functionSource.contains("Task.detached"))
        #expect(!functionSource.contains("XMPSidecarService()"))
    }
}

private nonisolated final class RawMetadataSidecarAccessProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let data: Data?
    private var count = 0
    private var observedMainThread = false

    init(data: Data?) {
        self.data = data
    }

    func read(imageURL: URL, folderURL: URL) throws -> Data? {
        _ = imageURL
        _ = folderURL
        lock.withLock {
            count += 1
            observedMainThread = observedMainThread || Thread.isMainThread
        }
        return data
    }

    var invocationCount: Int { lock.withLock { count } }
    var ranOnMainThread: Bool { lock.withLock { observedMainThread } }
}

private nonisolated final class RawMetadataXMPAccessProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let text: String?
    private var count = 0
    private var observedMainThread = false

    init(text: String?) {
        self.text = text
    }

    func read(imageURL: URL) -> String? {
        _ = imageURL
        lock.withLock {
            count += 1
            observedMainThread = observedMainThread || Thread.isMainThread
        }
        return text
    }

    var invocationCount: Int { lock.withLock { count } }
    var ranOnMainThread: Bool { lock.withLock { observedMainThread } }
}

private actor FolderEventProbe {
    private var eventCount = 0

    func recordEvent() {
        eventCount += 1
    }

    func waitForEvent(timeout: Duration = .seconds(3)) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while eventCount == 0, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(25))
        }
        return eventCount > 0
    }
}

@Suite("Folder change monitor setup boundary")
struct FolderChangeMonitorServiceTests {
    @Test("monitor setup runs away from the main actor")
    @MainActor
    func setupRunsOffMainActor() async {
        let probe = FolderChangeMonitorFactoryProbe()
        let service = FolderChangeMonitorService(factory: probe.makeUnavailableMonitor)

        let result = await service.createMonitor(FolderChangeMonitorRequest(
            folderURL: URL(fileURLWithPath: "/virtual/slow-volume", isDirectory: true),
            onChange: { _ in }
        ))

        guard case .unavailable = result else {
            Issue.record("Expected an unavailable monitor result")
            return
        }
        #expect(probe.invocationCount == 1)
        #expect(!probe.ranOnMainThread)
    }

    @Test("pre-cancellation skips synchronous monitor setup")
    func preCancellationSkipsSetup() async {
        let probe = FolderChangeMonitorFactoryProbe()
        let service = FolderChangeMonitorService(factory: probe.makeUnavailableMonitor)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await service.createMonitor(FolderChangeMonitorRequest(
                folderURL: URL(fileURLWithPath: "/virtual/cancelled", isDirectory: true),
                onChange: { _ in }
            ))
        }

        let result = await task.value
        guard case .cancelledBeforeSetup = result else {
            Issue.record("Expected cancellation before monitor setup")
            return
        }
        #expect(probe.invocationCount == 0)
    }

    @Test("cancellation observed after synchronous setup is explicit")
    func postSetupCancellationIsExplicit() async {
        let service = FolderChangeMonitorService { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return nil
        }

        let task = Task {
            await service.createMonitor(FolderChangeMonitorRequest(
                folderURL: URL(fileURLWithPath: "/virtual/post-cancelled", isDirectory: true),
                onChange: { _ in }
            ))
        }
        let result = await task.value

        guard case .cancelledAfterSetup = result else {
            Issue.record("Expected cancellation after synchronous monitor setup")
            return
        }
    }

    @Test("Browser monitor installation awaits the actor and identity-gates publication")
    func browserCoordinatorSourceContract() throws {
        let workspace = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: workspace.appendingPathComponent(
                "Aagedal Photo Agent/Services/BrowserAutoRefreshCoordinator.swift"
            ),
            encoding: .utf8
        )

        #expect(source.contains("await monitorService.createMonitor(request)"))
        #expect(source.contains("monitorRequestIDs[paneID] == requestID"))
        #expect(source.contains("monitoredURLs[paneID] == folderURL"))
        #expect(source.contains("monitorSetupTasks.removeValue(forKey: paneID)?.cancel()"))
        #expect(!source.contains("FolderChangeMonitor(url: folderURL)"))
        // A loaded pending draft sets `hasChanges`; only unpersisted editor edits can be
        // disturbed by a refresh, so they alone may defer showing new files.
        #expect(source.contains("|| metadataViewModel.hasUnpersistedEditorChanges"))
        #expect(!source.contains("metadataViewModel.hasChanges"))
        // An import folder is throttled (not frozen) and never shows unfinished copies.
        #expect(source.contains("importRefreshThrottle.remainingDelay(for: paneID)"))
        #expect(source.contains("excludingNewURLs: isImportDeferred ? unfinishedImportURLs : nil"))
    }

    @Test("Import folder refreshes are throttled to one per interval per pane, not frozen")
    func importRefreshThrottle() {
        final class Pane {}
        let first = Pane(), second = Pane()
        let firstID = ObjectIdentifier(first), secondID = ObjectIdentifier(second)
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        var throttle = ImportRefreshThrottle()
        #expect(throttle.interval == 2.5)

        // The first refresh during an import runs at once.
        #expect(throttle.remainingDelay(for: firstID, now: start) == 0)
        throttle.recordRefresh(for: firstID, at: start)

        // Arrivals within the interval wait out the rest of it instead of rescanning.
        #expect(throttle.remainingDelay(for: firstID, now: start.addingTimeInterval(0.5)) == 2.0)
        #expect(throttle.remainingDelay(for: firstID, now: start.addingTimeInterval(2.4)) > 0)
        #expect(throttle.remainingDelay(for: firstID, now: start.addingTimeInterval(2.5)) == 0)
        // Panes are throttled independently.
        #expect(throttle.remainingDelay(for: secondID, now: start.addingTimeInterval(0.5)) == 0)

        // Ending the import clears the throttle; the final refresh is never delayed.
        throttle.reset()
        #expect(throttle.remainingDelay(for: firstID, now: start.addingTimeInterval(0.1)) == 0)
        withExtendedLifetime((first, second)) {}
    }

    @Test("Mid-import refreshes skip unfinished copies but never drop rows already shown")
    @MainActor
    func refreshExcludesUnfinishedImportCopies() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("import-refresh-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let shown = folder.appendingPathComponent("A.jpg")
        let finished = folder.appendingPathComponent("B.jpg")
        let unfinished = folder.appendingPathComponent("C.jpg")
        try Data("x".utf8).write(to: shown)

        let model = BrowserViewModel()
        model.currentFolderURL = folder
        func refresh(excluding excluded: Set<URL>?) async {
            // A refresh is refused while the previous one's metadata pass runs; retry (bounded).
            var exclusion: (@MainActor () -> Set<URL>)?
            if let excluded { exclusion = { excluded } }
            for _ in 0..<200 {
                let started: Bool = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                    let didStart = model.refreshCurrentFolderIfNeeded(
                        onComplete: { _ in continuation.resume(returning: true) },
                        excludingNewURLs: exclusion
                    )
                    if !didStart { continuation.resume(returning: false) }
                }
                if started { return }
                try? await Task.sleep(for: .milliseconds(10))
            }
            Issue.record("Refresh never started")
        }
        // The row already shown comes from an ordinary scan.
        await refresh(excluding: nil)
        #expect(model.images.map(\.url.lastPathComponent) == ["A.jpg"])

        for url in [finished, unfinished] { try Data("x".utf8).write(to: url) }
        await refresh(excluding: [unfinished.standardizedFileURL, shown.standardizedFileURL])
        #expect(Set(model.images.map(\.url.lastPathComponent)) == ["A.jpg", "B.jpg"])

        // Once finished (exclusion lifted), the copy appears.
        await refresh(excluding: nil)
        #expect(Set(model.images.map(\.url.lastPathComponent)) == ["A.jpg", "B.jpg", "C.jpg"])
    }
}

@Suite("Photo drag pasteboard sidecars")
struct PhotoDragPasteboardURLsTests {
    @Test("Only dragged RAW files carry their XMP sidecar, once per RAW+JPEG pair")
    func ownedSidecars() {
        let folder = URL(fileURLWithPath: "/virtual/drag", isDirectory: true)
        let raw = folder.appendingPathComponent("IMG_1.CR3")
        let pairedJPEG = folder.appendingPathComponent("IMG_1.JPG")
        let loneJPEG = folder.appendingPathComponent("IMG_2.jpg")
        let rawWithoutSidecar = folder.appendingPathComponent("IMG_3.NEF")
        let withSidecar: Set<URL> = [raw, pairedJPEG, loneJPEG]
        func sidecars(_ urls: [URL]) -> [String] {
            PhotoDragPasteboardURLs.ownedSidecars(
                for: urls,
                hasSidecar: { withSidecar.contains($0) }
            ).map(\.lastPathComponent)
        }

        #expect(sidecars([raw]) == ["IMG_1.xmp"])
        #expect(sidecars([pairedJPEG, raw]) == ["IMG_1.xmp"])
        // JPEGs carry embedded metadata; an extra .xmp would break Mail/web-upload drops.
        #expect(sidecars([pairedJPEG]).isEmpty)
        #expect(sidecars([loneJPEG]).isEmpty)
        #expect(sidecars([rawWithoutSidecar]).isEmpty)
    }

    @Test("In-app folder drops skip a dragged sidecar whose photo is moved with it")
    func removesCompanionSidecars() {
        let folder = URL(fileURLWithPath: "/virtual/drag", isDirectory: true)
        let raw = folder.appendingPathComponent("IMG_1.CR3")
        let sidecar = folder.appendingPathComponent("IMG_1.xmp")
        let strayXMP = folder.appendingPathComponent("Other.xmp")
        #expect(PhotoDragPasteboardURLs.removingCompanionSidecars(from: [raw, sidecar, strayXMP])
            == [raw, strayXMP])
    }
}

private nonisolated final class FolderChangeMonitorFactoryProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var observedMainThread = false

    func makeUnavailableMonitor(_ request: FolderChangeMonitorRequest) -> FolderChangeMonitor? {
        _ = request
        lock.withLock {
            count += 1
            observedMainThread = observedMainThread || Thread.isMainThread
        }
        return nil
    }

    var invocationCount: Int { lock.withLock { count } }
    var ranOnMainThread: Bool { lock.withLock { observedMainThread } }
}

@Suite("MetadataSidecarService")
struct MetadataSidecarServiceTests {

    @Test("Shared sidecar copy failure or destination race never publishes partial bytes", arguments: [false, true])
    func stagedSharedSidecarCopy(racingDestination: Bool) throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("photo.xmp")
        let destination = folder.appendingPathComponent("moved.xmp")
        let original = Data("original source".utf8)
        let other = Data("unrelated destination".utf8)
        try original.write(to: source)
        #expect(throws: (any Error).self) {
            try PhotoSidecarOwnership.copyPreservingSource(from: source, to: destination) { _, staged in
                try Data("partial copy".utf8).write(to: staged)
                if racingDestination {
                    try other.write(to: destination)
                } else {
                    throw CocoaError(.fileWriteOutOfSpace)
                }
            }
        }
        #expect(try Data(contentsOf: source) == original)
        if racingDestination { #expect(try Data(contentsOf: destination) == other) }
        else { #expect(!FileManager.default.fileExists(atPath: destination.path)) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix(".photo-agent-sidecar-") }.isEmpty)
    }

    @Test("Move and Reject preserve a sibling's shared XMP and declared legacy metadata", arguments: [false, true], [false, true])
    func movePreservesSiblingCarriers(reject: Bool, hasCurrent: Bool) async throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let raw = folder.appendingPathComponent("photo.ARW")
        let jpeg = folder.appendingPathComponent("photo.JPG")
        try Data("raw".utf8).write(to: raw)
        try Data("jpeg".utf8).write(to: jpeg)
        let service = MetadataSidecarService()
        let xmp = XMPSidecarService()
        try xmp.saveSidecar(metadata: IPTCMetadata(description: "Shared caption"), for: raw)
        let xmpURL = xmp.sidecarURL(for: raw)
        let originalXMP = try Data(contentsOf: xmpURL)
        let metadataFolder = folder.appendingPathComponent(".photo_metadata")
        try FileManager.default.createDirectory(at: metadataFolder, withIntermediateDirectories: true)
        let legacy = metadataFolder.appendingPathComponent("photo.meta.json")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let legacyData = try encoder.encode(makeSidecar(filename: "photo.JPG", metadata: IPTCMetadata(description: "JPEG pending"), pendingChanges: true))
        try legacyData.write(to: legacy)
        if hasCurrent {
            try service.saveSidecar(makeSidecar(filename: "photo.ARW", metadata: IPTCMetadata(description: "RAW pending")), for: raw, in: folder)
            // saveSidecar migration cleanup is a separate boundary; recreate the sibling's
            // legacy record to test the exact pre-existing two-carrier move state.
            try legacyData.write(to: legacy)
        }
        let destination: URL
        if reject {
            let result = await FileSystemService().moveRejectedItems([raw], in: folder)
            #expect(result.failedFiles.isEmpty)
            destination = try #require(result.movedFiles.first)
        } else {
            let target = folder.appendingPathComponent("Moved")
            let result = try await FileSystemService().moveImageItems([raw], into: target, createDestinationIfNeeded: true, xmpSidecarService: xmp, metadataSidecarService: service)
            #expect(result.failures.isEmpty)
            #expect(result.movedSourceURLs == [raw])
            destination = target.appendingPathComponent(raw.lastPathComponent)
        }
        #expect(try Data(contentsOf: jpeg) == Data("jpeg".utf8))
        #expect(try Data(contentsOf: xmpURL) == originalXMP)
        #expect(try Data(contentsOf: xmp.sidecarURL(for: destination)) == originalXMP)
        #expect(try Data(contentsOf: legacy) == legacyData)
        #expect(service.loadSidecar(for: jpeg, in: folder)?.metadata.description == "JPEG pending")
        let relocated = service.loadSidecar(for: destination, in: destination.deletingLastPathComponent())
        #expect(relocated?.metadata.description == (hasCurrent ? "RAW pending" : nil))
    }

    @Test("Moving a legacy-only record retains exact source bytes for a surviving stem sibling", arguments: [false, true])
    func movingOwnedLegacyRetainsSharedSource(relocate: Bool) throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("photo.ARW")
        try Data("jpeg".utf8).write(to: folder.appendingPathComponent("photo.JPG"))
        let directory = folder.appendingPathComponent(".photo_metadata")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let legacy = directory.appendingPathComponent("photo.meta.json")
        let bytes = Data("{\"schemaVersion\":999,\"sourceFile\":\"photo.ARW\",\"future\":{\"keep\":true}}".utf8)
        try bytes.write(to: legacy)
        let target = folder.appendingPathComponent("Moved")
        let destination = target.appendingPathComponent(relocate ? "renamed.ARW" : "photo.ARW")
        let service = MetadataSidecarService()
        if relocate {
            try service.relocateSidecar(for: image, to: destination, from: folder, to: target)
        } else {
            try service.moveSidecar(for: image, from: folder, to: target)
        }
        #expect(try Data(contentsOf: legacy) == bytes)
        let moved = target.appendingPathComponent(".photo_metadata/\(destination.lastPathComponent).meta.json")
        let object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: moved)) as? [String: Any])
        #expect(object["sourceFile"] as? String == destination.lastPathComponent)
        #expect((object["future"] as? [String: Bool])?["keep"] == true)
    }

    // MARK: - Helpers

    private func makeTempFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SidecarTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeImageURL(in folder: URL, name: String = "photo.jpg") -> URL {
        folder.appendingPathComponent(name)
    }

    private func makeSidecar(
        filename: String = "photo.jpg",
        metadata: IPTCMetadata = IPTCMetadata(),
        snapshot: IPTCMetadata? = nil,
        pendingChanges: Bool = false
    ) -> MetadataSidecar {
        MetadataSidecar(
            sourceFile: filename,
            pendingChanges: pendingChanges,
            metadata: metadata,
            imageMetadataSnapshot: snapshot
        )
    }

    @Test("post-write cleanup captures and removes unchanged sidecars off MainActor")
    @MainActor
    func postWriteCleanup() async throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = makeImageURL(in: folder)
        let service = MetadataSidecarService()
        try service.saveSidecar(makeSidecar(pendingChanges: true), for: image, in: folder)
        let snapshot = try await service.captureWriteCleanupSnapshot(for: image, in: folder) {
            #expect(!Thread.isMainThread)
        }
        let cleared = try await service.deleteSidecarAfterWriteSerialized(snapshot) {
            #expect(!Thread.isMainThread)
        }
        #expect(cleared)
        #expect(service.loadSidecar(for: image, in: folder) == nil)
    }

    @Test("post-write cleanup retains changed current or legacy bytes and newly created records")
    func postWriteCleanupRetainsNewerData() async throws {
        for candidate in ["photo.jpg.meta.json", "photo.meta.json"] {
            let folder = try makeTempFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let image = makeImageURL(in: folder)
            let service = MetadataSidecarService()
            try service.saveSidecar(makeSidecar(pendingChanges: true), for: image, in: folder)
            let snapshot = try await service.captureWriteCleanupSnapshot(for: image, in: folder)
            let changed = folder.appendingPathComponent(".photo_metadata").appendingPathComponent(candidate)
            let bytes = Data("new external data".utf8)
            #expect(try await !service.deleteSidecarAfterWriteSerialized(snapshot) {
                try bytes.write(to: changed)
            })
            #expect(try Data(contentsOf: changed) == bytes)
        }
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = makeImageURL(in: folder)
        let service = MetadataSidecarService()
        let snapshot = try await service.captureWriteCleanupSnapshot(for: image, in: folder)
        try service.saveSidecar(makeSidecar(pendingChanges: true), for: image, in: folder)
        #expect(try await !service.deleteSidecarAfterWriteSerialized(snapshot))
        #expect(service.loadSidecar(for: image, in: folder)?.pendingChanges == true)
    }

    @Test("batch write preflight rejects stale records and unreadable sidecars without moving them")
    func postWritePreflightValidation() async throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = makeImageURL(in: folder)
        let service = MetadataSidecarService()
        let expected = makeSidecar(pendingChanges: true)
        try service.saveSidecar(expected, for: image, in: folder)
        _ = try await service.captureWriteCleanupSnapshot(for: image, in: folder, expected: expected)
        var changed = expected
        changed.metadata.title = "Newer pending title"
        try service.saveSidecar(changed, for: image, in: folder)
        do {
            _ = try await service.captureWriteCleanupSnapshot(for: image, in: folder, expected: expected)
            Issue.record("Stale batch snapshot was accepted")
        } catch { #expect((error as NSError).code == CocoaError.fileWriteFileExists.rawValue) }
        let current = folder.appendingPathComponent(".photo_metadata/photo.jpg.meta.json")
        let corrupt = Data("invalid JSON".utf8)
        try corrupt.write(to: current)
        do {
            _ = try await service.captureWriteCleanupSnapshot(for: image, in: folder)
            Issue.record("Unreadable sidecar was accepted")
        } catch { }
        #expect(try Data(contentsOf: current) == corrupt)
    }

    @Test("single-write cleanup never adopts a newer sidecar already present at preflight")
    func postWritePreflightRetainsNewerEditorRecord() async throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = makeImageURL(in: folder)
        let service = MetadataSidecarService()
        let editor = makeSidecar(pendingChanges: true)
        var newer = editor
        newer.metadata.title = "Saved elsewhere before preflight"
        try service.saveSidecar(newer, for: image, in: folder)
        let snapshot = try await service.captureWriteCleanupSnapshot(
            for: image, in: folder, editorRecord: editor
        )
        #expect(try await !service.deleteSidecarAfterWriteSerialized(snapshot))
        #expect(service.loadSidecar(for: image, in: folder)?.metadata.title == newer.metadata.title)
    }

    @Test("post-write cleanup cancellation and storage failure retain the record")
    func postWriteCleanupFailure() async throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = makeImageURL(in: folder)
        let service = MetadataSidecarService()
        try service.saveSidecar(makeSidecar(pendingChanges: true), for: image, in: folder)
        let snapshot = try await service.captureWriteCleanupSnapshot(for: image, in: folder)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await service.deleteSidecarAfterWriteSerialized(snapshot) {
                Issue.record("Cancelled cleanup entered storage")
            }
        }
        do { _ = try await task.value; Issue.record("Expected cancellation") }
        catch { #expect(error is CancellationError) }
        do {
            _ = try await service.deleteSidecarAfterWriteSerialized(snapshot) {
                throw CocoaError(.fileWriteNoPermission)
            }
            Issue.record("Expected storage failure")
        } catch { #expect((error as NSError).code == CocoaError.fileWriteNoPermission.rawValue) }
        #expect(service.loadSidecar(for: image, in: folder)?.pendingChanges == true)
    }

    @Test("explicit discard removes current and legacy pending sidecars off MainActor")
    @MainActor
    func explicitDiscard() async throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = makeImageURL(in: folder)
        let service = MetadataSidecarService()
        try service.saveSidecar(makeSidecar(pendingChanges: true), for: image, in: folder)
        let directory = folder.appendingPathComponent(".photo_metadata")
        let current = directory.appendingPathComponent("photo.jpg.meta.json")
        let legacy = directory.appendingPathComponent("photo.meta.json")
        try FileManager.default.copyItem(at: current, to: legacy)
        let unrelated = directory.appendingPathComponent("other.jpg.meta.json")
        try Data("keep".utf8).write(to: unrelated)
        try await service.deleteSidecarSerialized(for: image, in: folder) {
            #expect(!Thread.isMainThread)
        }
        #expect(!FileManager.default.fileExists(atPath: current.path))
        #expect(!FileManager.default.fileExists(atPath: legacy.path))
        #expect(try Data(contentsOf: unrelated) == Data("keep".utf8))
        try await service.deleteSidecarSerialized(for: image, in: folder)
    }

    @Test("explicit discard cancellation and failures retain pending data")
    func explicitDiscardFailure() async throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = makeImageURL(in: folder)
        let service = MetadataSidecarService()
        try service.saveSidecar(makeSidecar(pendingChanges: true), for: image, in: folder)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await service.deleteSidecarSerialized(for: image, in: folder) {
                Issue.record("Cancelled discard entered transaction")
            }
        }
        do {
            try await task.value
            Issue.record("Expected cancellation")
        } catch { #expect(error is CancellationError) }
        do {
            try await service.deleteSidecarSerialized(for: image, in: folder) {
                throw CocoaError(.fileWriteNoPermission)
            }
            Issue.record("Expected deletion failure")
        } catch { #expect((error as NSError).code == CocoaError.fileWriteNoPermission.rawValue) }
        #expect(service.loadSidecar(for: image, in: folder)?.pendingChanges == true)
    }

    @Test("refresh cleanup deletes only empty committed sidecars off MainActor")
    @MainActor
    func cleanupEmptySidecar() async throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = makeImageURL(in: folder)
        let service = MetadataSidecarService()
        try service.saveSidecar(makeSidecar(), for: image, in: folder)
        let deleted = try await service.deleteUnneededSidecarSerialized(
            for: image, in: folder,
            beforeRevisionCheck: { _ in #expect(!Thread.isMainThread) }
        )
        #expect(deleted)
        #expect(service.loadSidecar(for: image, in: folder) == nil)
        #expect(try await !service.deleteUnneededSidecarSerialized(for: image, in: folder))
    }

    @Test("refresh cleanup preserves pending edits and history that arrived after its snapshot")
    func cleanupPreservesNewEdits() async throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = makeImageURL(in: folder)
        let service = MetadataSidecarService()
        for pending in [false, true] {
            try service.saveSidecar(makeSidecar(), for: image, in: folder)
            var changed = makeSidecar(metadata: IPTCMetadata(title: "New edit"), pendingChanges: pending)
            if !pending {
                changed.history = [.init(timestamp: Date(), fieldName: "Title", oldValue: nil, newValue: "New edit")]
            }
            let newerRecord = changed
            let deleted = try await service.deleteUnneededSidecarSerialized(
                for: image, in: folder,
                beforeRevisionCheck: { attempt in
                    if attempt == 0 {
                        do { try service.saveSidecar(newerRecord, for: image, in: folder) }
                        catch { Issue.record(error) }
                    }
                }
            )
            #expect(!deleted)
            #expect(service.loadSidecar(for: image, in: folder)?.metadata.title == "New edit")
        }
    }

    @Test("refresh cleanup preserves unreadable, newer-schema, and meaningful legacy sidecars")
    func cleanupProtectsLegacyAndUnreadableRecords() async throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = makeImageURL(in: folder)
        let service = MetadataSidecarService()
        try service.saveSidecar(makeSidecar(), for: image, in: folder)
        let directory = folder.appendingPathComponent(".photo_metadata")
        let legacy = directory.appendingPathComponent("photo.meta.json")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var future = try #require(JSONSerialization.jsonObject(with: encoder.encode(makeSidecar())) as? [String: Any])
        future["schemaVersion"] = MetadataSidecar.currentSchemaVersion + 1
        let protectedRecords = [
            Data("broken JSON".utf8),
            try JSONSerialization.data(withJSONObject: future),
            try encoder.encode(makeSidecar(pendingChanges: true))
        ]
        for bytes in protectedRecords {
            try bytes.write(to: legacy)
            #expect(try await !service.deleteUnneededSidecarSerialized(for: image, in: folder))
            #expect(try Data(contentsOf: legacy) == bytes)
            #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("photo.jpg.meta.json").path))
        }
    }

    @Test("pre-cancelled refresh cleanup leaves the sidecar intact")
    func cleanupCancellation() async throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = makeImageURL(in: folder)
        let service = MetadataSidecarService()
        try service.saveSidecar(makeSidecar(), for: image, in: folder)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await service.deleteUnneededSidecarSerialized(for: image, in: folder)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(service.loadSidecar(for: image, in: folder) != nil)
    }

    // MARK: - Save & Load

    @Test("save then load returns equivalent sidecar")
    func saveAndLoadRoundtrip() throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let service = MetadataSidecarService()
        let imageURL = makeImageURL(in: folder)
        let metadata = IPTCMetadata(
            title: "Test Photo",
            keywords: ["nature"],
            creator: "Photographer",
            imageSupplierImageID: "AGENCY-2026-0042"
        )
        let sidecar = makeSidecar(filename: "photo.jpg", metadata: metadata)

        try service.saveSidecar(sidecar, for: imageURL, in: folder)
        let loaded = try #require(service.loadSidecar(for: imageURL, in: folder))

        #expect(loaded.metadata.title == "Test Photo")
        #expect(loaded.metadata.keywords == ["nature"])
        #expect(loaded.metadata.creator == "Photographer")
        #expect(loaded.metadata.imageSupplierImageID == "AGENCY-2026-0042")
        #expect(loaded.sourceFile == "photo.jpg")
    }

    @Test("structured editorial metadata survives the sidecar service roundtrip")
    func structuredEditorialMetadataRoundtrip() throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let service = MetadataSidecarService()
        let imageURL = makeImageURL(in: folder)
        let contact = CreatorContactInfo(
            addressLines: ["News House", "1 Example Street"],
            city: "Oslo",
            country: "Norway",
            emails: ["desk@example.test"],
            phoneNumbers: ["+47 22 00 00 00"],
            webURLs: ["https://example.test/contact"]
        )
        let created = EditorialLocation(
            name: "City Hall",
            city: "Oslo",
            countryName: "Norway",
            countryCode: "NOR"
        )
        let shown = EditorialLocation(
            identifiers: ["https://example.test/places/harbor"],
            name: "Harbor",
            latitude: 59.90,
            longitude: 10.75
        )
        let sidecar = makeSidecar(
            metadata: IPTCMetadata(
                creatorContactInfo: contact,
                locationsCreated: [created],
                locationsShown: [shown]
            )
        )

        try service.saveSidecar(sidecar, for: imageURL, in: folder)
        let loaded = try #require(service.loadSidecar(for: imageURL, in: folder))

        #expect(loaded.metadata.creatorContactInfo == contact)
        #expect(loaded.metadata.locationsCreated == [created])
        #expect(loaded.metadata.locationsShown == [shown])
    }

    @Test("legacy version-key sidecars migrate with defaults and save using schemaVersion")
    func legacySidecarMigration() throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let metadataDirectory = folder.appendingPathComponent(".photo_metadata")
        try FileManager.default.createDirectory(at: metadataDirectory, withIntermediateDirectories: true)
        let sidecarURL = metadataDirectory.appendingPathComponent("photo.jpg.meta.json")
        let legacyData = Data(
            #"{"version":1,"sourceFile":"photo.jpg","metadata":{"title":"Legacy headline"}}"#.utf8
        )
        try legacyData.write(to: sidecarURL)

        let service = MetadataSidecarService()
        let imageURL = makeImageURL(in: folder)
        let loaded = try #require(service.loadSidecar(for: imageURL, in: folder))
        #expect(loaded.schemaVersion == MetadataSidecar.currentSchemaVersion)
        #expect(loaded.metadata.title == "Legacy headline")
        #expect(loaded.pendingChanges == false)
        #expect(loaded.history.isEmpty)

        try service.saveSidecar(loaded, for: imageURL, in: folder)
        let savedObject = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: sidecarURL)) as? [String: Any]
        )
        #expect(savedObject["schemaVersion"] as? Int == MetadataSidecar.currentSchemaVersion)
        // Mirrored for 2.x, which requires `version` and quarantines sidecars without it.
        #expect(savedObject["version"] as? Int == MetadataSidecar.currentSchemaVersion)
    }

    @Test("newer sidecars remain in place and cannot be overwritten")
    func newerSidecarIsReadOnly() throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let metadataDirectory = folder.appendingPathComponent(".photo_metadata")
        try FileManager.default.createDirectory(at: metadataDirectory, withIntermediateDirectories: true)
        let sidecarURL = metadataDirectory.appendingPathComponent("photo.jpg.meta.json")
        let futureData = Data(
            #"{"schemaVersion":2,"sourceFile":"photo.jpg","future":{"keep":true}}"#.utf8
        )
        try futureData.write(to: sidecarURL)

        let service = MetadataSidecarService()
        let imageURL = makeImageURL(in: folder)
        #expect(service.loadSidecar(for: imageURL, in: folder) == nil)
        #expect(try Data(contentsOf: sidecarURL) == futureData)

        #expect(throws: EditorialJSONSchemaError.newerSchemaRequiresReadOnly(
            document: "metadata sidecar",
            found: 2,
            supported: MetadataSidecar.currentSchemaVersion
        )) {
            try service.saveSidecar(makeSidecar(), for: imageURL, in: folder)
        }
        #expect(try Data(contentsOf: sidecarURL) == futureData)
        let files = try FileManager.default.contentsOfDirectory(
            at: metadataDirectory,
            includingPropertiesForKeys: nil
        )
        #expect(!files.contains { $0.lastPathComponent.contains(".corrupt.") })
    }

    @Test("same-schema unknown fields survive edits while known fields can be cleared")
    func unknownFieldsSurviveCurrentSchemaSave() throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let metadataDirectory = folder.appendingPathComponent(".photo_metadata")
        try FileManager.default.createDirectory(at: metadataDirectory, withIntermediateDirectories: true)
        let sidecarURL = metadataDirectory.appendingPathComponent("photo.jpg.meta.json")
        try Data(
            #"{"schemaVersion":1,"sourceFile":"photo.jpg","metadata":{"title":"Before","description":"Clear me","extensionField":{"value":7}},"sidecarExtension":["keep"]}"#.utf8
        ).write(to: sidecarURL)

        let service = MetadataSidecarService()
        let imageURL = makeImageURL(in: folder)
        var sidecar = try #require(service.loadSidecar(for: imageURL, in: folder))
        sidecar.metadata.title = "After"
        sidecar.metadata.description = nil
        try service.saveSidecar(sidecar, for: imageURL, in: folder)

        let object = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: sidecarURL)) as? [String: Any]
        )
        #expect(object["sidecarExtension"] as? [String] == ["keep"])
        let metadata = try #require(object["metadata"] as? [String: Any])
        #expect(metadata["title"] as? String == "After")
        #expect(metadata["description"] == nil)
        let extensionField = try #require(metadata["extensionField"] as? [String: Any])
        #expect(extensionField["value"] as? Int == 7)
    }

    @Test("load returns nil for non-existent sidecar")
    func loadNonExistentReturnsNil() throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let service = MetadataSidecarService()
        let imageURL = makeImageURL(in: folder)
        #expect(service.loadSidecar(for: imageURL, in: folder) == nil)
    }

    @Test("save updates lastModified timestamp")
    func saveUpdatesLastModified() throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let service = MetadataSidecarService()
        let imageURL = makeImageURL(in: folder)
        let before = Date()
        let sidecar = makeSidecar()
        try service.saveSidecar(sidecar, for: imageURL, in: folder)
        let after = Date()

        let loaded = try #require(service.loadSidecar(for: imageURL, in: folder))
        // Sidecar JSON uses .iso8601 encoding (whole-second precision), so floor `before` to seconds before comparing.
        let beforeFloor = Date(timeIntervalSince1970: before.timeIntervalSince1970.rounded(.down))
        #expect(loaded.lastModified >= beforeFloor)
        #expect(loaded.lastModified <= after)
    }

    @Test("save creates .photo_metadata directory")
    func saveCreatesMetadataDirectory() throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let service = MetadataSidecarService()
        let imageURL = makeImageURL(in: folder)
        try service.saveSidecar(makeSidecar(), for: imageURL, in: folder)

        let metaDir = folder.appendingPathComponent(".photo_metadata")
        #expect(FileManager.default.fileExists(atPath: metaDir.path))
    }

    @Test("sidecar file named after image with .meta.json suffix")
    func sidecarFileNaming() throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let service = MetadataSidecarService()
        let imageURL = makeImageURL(in: folder, name: "DSC_0042.CR3")
        try service.saveSidecar(makeSidecar(filename: "DSC_0042.CR3"), for: imageURL, in: folder)

        let expectedPath = folder
            .appendingPathComponent(".photo_metadata")
            .appendingPathComponent("DSC_0042.CR3.meta.json")
            .path
        #expect(FileManager.default.fileExists(atPath: expectedPath))
    }

    @Test("cameraRaw not persisted to sidecar JSON")
    func cameraRawNotPersisted() throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let service = MetadataSidecarService()
        let imageURL = makeImageURL(in: folder)
        var crs = CameraRawSettings()
        crs.exposure2012 = 1.5
        let metadata = IPTCMetadata(title: "RAW Photo", cameraRaw: crs)
        try service.saveSidecar(makeSidecar(metadata: metadata), for: imageURL, in: folder)

        let loaded = try #require(service.loadSidecar(for: imageURL, in: folder))
        #expect(loaded.metadata.cameraRaw == nil)
        #expect(loaded.metadata.title == "RAW Photo")
    }

    // MARK: - Pending Changes

    @Test("pendingFieldNames returns changed field names")
    func pendingFieldNamesReturnsChangedFields() throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let service = MetadataSidecarService()
        let imageURL = makeImageURL(in: folder)

        let original = IPTCMetadata(
            title: "Original",
            creator: "Original Creator",
            creatorJobTitle: "Photographer",
            descriptionWriter: "Day Desk"
        )
        let edited = IPTCMetadata(
            title: "Edited Title",
            creator: "Original Creator",
            creatorJobTitle: "Staff Photographer",
            descriptionWriter: "Night Desk"
        )
        let sidecar = MetadataSidecar(
            sourceFile: "photo.jpg",
            pendingChanges: true,
            metadata: edited,
            imageMetadataSnapshot: original
        )
        try service.saveSidecar(sidecar, for: imageURL, in: folder)

        let names = service.pendingFieldNames(for: imageURL, in: folder)
        #expect(names.contains("Headline"))
        #expect(names.contains("Creator Job Title"))
        #expect(names.contains("Description Writer"))
        #expect(!names.contains("Creator"))
    }

    @Test("changedFieldNames includes all extended and structured IPTC fields")
    func changedFieldNamesCoversExtendedFields() {
        let original = IPTCMetadata()
        var edited = IPTCMetadata()
        edited.organisationsShownNames = ["Acme"]
        edited.organisationsShownCodes = ["ACME-1"]
        edited.subjectCodes = ["01000000"]
        edited.mediaTopics = [IPTCControlledVocabularyTerm(termIdentifier: "medtop:01000000", name: "Arts")]
        edited.genres = [IPTCControlledVocabularyTerm(termIdentifier: "genre:1", name: "News")]
        edited.dateCreated = "2026-12-24"
        edited.localizedTitles = [LocalizedMetadataText(languageTag: "nb", value: "Tittel")]
        edited.locationsCreated = [EditorialLocation(name: "Oslo")]
        edited.locationsShown = [EditorialLocation(name: "Bergen")]
        edited.creatorContactInfo = CreatorContactInfo(emails: ["desk@example.test"])
        edited.exifOrientation = 6

        let names = edited.changedFieldNames(from: original, includeOrientation: true)
        for expected in [
            "Organisation Shown Name", "Organisation Shown Code", "Subject Code",
            "Media Topic", "Genre", "Date Created", "Localized Titles",
            "Location Created", "Location Shown", "Creator Contact Info", "Orientation",
        ] {
            #expect(names.contains(expected), "Missing field: \(expected)")
        }
    }

    @Test("pendingFieldNames returns empty when no pending changes")
    func pendingFieldNamesEmptyWhenNoPending() throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let service = MetadataSidecarService()
        let imageURL = makeImageURL(in: folder)
        let metadata = IPTCMetadata(title: "Test")
        let sidecar = MetadataSidecar(
            sourceFile: "photo.jpg",
            pendingChanges: false,
            metadata: metadata,
            imageMetadataSnapshot: metadata
        )
        try service.saveSidecar(sidecar, for: imageURL, in: folder)

        let names = service.pendingFieldNames(for: imageURL, in: folder)
        #expect(names.isEmpty)
    }

    @Test("pendingFieldNames returns empty when no snapshot")
    func pendingFieldNamesEmptyWhenNoSnapshot() throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let service = MetadataSidecarService()
        let imageURL = makeImageURL(in: folder)
        let sidecar = MetadataSidecar(
            sourceFile: "photo.jpg",
            pendingChanges: true,
            metadata: IPTCMetadata(title: "Test"),
            imageMetadataSnapshot: nil
        )
        try service.saveSidecar(sidecar, for: imageURL, in: folder)

        let names = service.pendingFieldNames(for: imageURL, in: folder)
        #expect(names.isEmpty)
    }

    @Test("imagesWithPendingChanges returns only pending image URLs")
    func imagesWithPendingChangesReturnsOnlyPending() async throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let service = MetadataSidecarService()
        let pendingURL = folder.appendingPathComponent("pending.jpg")
        let cleanURL = folder.appendingPathComponent("clean.jpg")

        let editedMeta = IPTCMetadata(title: "Edited")
        let originalMeta = IPTCMetadata(title: "Original")

        try service.saveSidecar(MetadataSidecar(
            sourceFile: "pending.jpg",
            pendingChanges: true,
            metadata: editedMeta,
            imageMetadataSnapshot: originalMeta
        ), for: pendingURL, in: folder)

        try service.saveSidecar(MetadataSidecar(
            sourceFile: "clean.jpg",
            pendingChanges: false,
            metadata: originalMeta,
            imageMetadataSnapshot: originalMeta
        ), for: cleanURL, in: folder)

        let pending = await service.imagesWithPendingChanges(in: folder)
        #expect(pending.contains(pendingURL))
        #expect(!pending.contains(cleanURL))
    }

    // MARK: - Delete

    @Test("deleteSidecar removes the sidecar file")
    func deleteSidecarRemovesFile() throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let service = MetadataSidecarService()
        let imageURL = makeImageURL(in: folder)
        try service.saveSidecar(makeSidecar(), for: imageURL, in: folder)

        #expect(service.loadSidecar(for: imageURL, in: folder) != nil)
        try service.deleteSidecar(for: imageURL, in: folder)
        #expect(service.loadSidecar(for: imageURL, in: folder) == nil)
    }

    @Test("deleteAllSidecars removes the entire .photo_metadata directory")
    func deleteAllSidecarsRemovesDirectory() throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let service = MetadataSidecarService()
        let imageURL1 = makeImageURL(in: folder, name: "photo1.jpg")
        let imageURL2 = makeImageURL(in: folder, name: "photo2.jpg")
        try service.saveSidecar(makeSidecar(filename: "photo1.jpg"), for: imageURL1, in: folder)
        try service.saveSidecar(makeSidecar(filename: "photo2.jpg"), for: imageURL2, in: folder)

        try service.deleteAllSidecars(in: folder)
        let metaDir = folder.appendingPathComponent(".photo_metadata")
        #expect(!FileManager.default.fileExists(atPath: metaDir.path))
    }

    @Test("deleteSidecar on non-existent is no-op")
    func deleteSidecarNonExistentIsNoOp() throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let service = MetadataSidecarService()
        let imageURL = makeImageURL(in: folder)
        // Should not throw
        try service.deleteSidecar(for: imageURL, in: folder)
    }

    // MARK: - Rename

    @Test("renameSidecar updates sourceFile and creates sidecar at new path")
    func renameSidecarUpdatesSourceFile() throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let service = MetadataSidecarService()
        let oldURL = makeImageURL(in: folder, name: "old.jpg")
        let newURL = makeImageURL(in: folder, name: "new.jpg")
        let metadata = IPTCMetadata(title: "Renamed Photo")
        try service.saveSidecar(makeSidecar(filename: "old.jpg", metadata: metadata), for: oldURL, in: folder)

        try service.renameSidecar(from: oldURL, to: newURL, in: folder)

        let loaded = try #require(service.loadSidecar(for: newURL, in: folder))
        #expect(loaded.sourceFile == "new.jpg")
        #expect(loaded.metadata.title == "Renamed Photo")
        #expect(service.loadSidecar(for: oldURL, in: folder) == nil)
    }

    @Test("renameSidecar on non-existent is no-op")
    func renameSidecarNonExistentIsNoOp() throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let service = MetadataSidecarService()
        let oldURL = makeImageURL(in: folder, name: "nonexistent.jpg")
        let newURL = makeImageURL(in: folder, name: "also_nonexistent.jpg")
        // Should not throw
        try service.renameSidecar(from: oldURL, to: newURL, in: folder)
    }

    @Test("rename preserves unknown fields in a newer sidecar")
    func renameNewerSidecarPreservesUnknownFields() throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let metadataDirectory = folder.appendingPathComponent(".photo_metadata")
        try FileManager.default.createDirectory(at: metadataDirectory, withIntermediateDirectories: true)
        let oldSidecarURL = metadataDirectory.appendingPathComponent("old.jpg.meta.json")
        let futureData = Data(
            #"{"schemaVersion":2,"sourceFile":"old.jpg","future":{"nested":[1,2,3]}}"#.utf8
        )
        try futureData.write(to: oldSidecarURL)

        let service = MetadataSidecarService()
        let oldImageURL = makeImageURL(in: folder, name: "old.jpg")
        let newImageURL = makeImageURL(in: folder, name: "new.jpg")
        try service.renameSidecar(from: oldImageURL, to: newImageURL, in: folder)

        let newSidecarURL = metadataDirectory.appendingPathComponent("new.jpg.meta.json")
        #expect(!FileManager.default.fileExists(atPath: oldSidecarURL.path))
        let object = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: newSidecarURL)) as? [String: Any]
        )
        #expect(object["schemaVersion"] as? Int == 2)
        #expect(object["sourceFile"] as? String == "new.jpg")
        let future = try #require(object["future"] as? [String: Any])
        #expect(future["nested"] as? [Int] == [1, 2, 3])
    }

    // MARK: - Corrupt File Handling

    @Test("corrupt sidecar is preserved in place and load returns nil")
    func corruptSidecarPreservedInPlace() throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let service = MetadataSidecarService()
        let imageURL = makeImageURL(in: folder)

        // Create the .photo_metadata directory and write corrupt JSON
        let metaDir = folder.appendingPathComponent(".photo_metadata")
        try FileManager.default.createDirectory(at: metaDir, withIntermediateDirectories: true)
        let sidecarURL = metaDir.appendingPathComponent("photo.jpg.meta.json")
        let corruptData = "{ this is not valid json }".data(using: .utf8)!
        try corruptData.write(to: sidecarURL)

        // Should return nil (not crash) and move the file aside
        let result = service.loadSidecar(for: imageURL, in: folder)
        #expect(result == nil)
        #expect(FileManager.default.fileExists(atPath: sidecarURL.path))

        #expect(try Data(contentsOf: sidecarURL) == corruptData)
        // Reading does not quarantine or replace an ambiguous carrier.
        let files = try FileManager.default.contentsOfDirectory(at: metaDir, includingPropertiesForKeys: nil)
        let backupFiles = files.filter { $0.lastPathComponent.contains(".corrupt.") }
        #expect(backupFiles.isEmpty)
    }

    // MARK: - loadAllSidecars

    @Test("loadAllSidecars returns all saved sidecars")
    func loadAllSidecarsReturnsAll() async throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let service = MetadataSidecarService()
        let url1 = folder.appendingPathComponent("photo1.jpg")
        let url2 = folder.appendingPathComponent("photo2.CR3")

        try service.saveSidecar(makeSidecar(filename: "photo1.jpg", metadata: IPTCMetadata(title: "Photo 1")), for: url1, in: folder)
        try service.saveSidecar(makeSidecar(filename: "photo2.CR3", metadata: IPTCMetadata(title: "Photo 2")), for: url2, in: folder)

        let all = await service.loadAllSidecars(in: folder)
        #expect(all.count == 2)
        #expect(all[url1]?.metadata.title == "Photo 1")
        #expect(all[url2]?.metadata.title == "Photo 2")
    }

    @Test("loadAllSidecars returns empty dict when no metadata directory")
    func loadAllSidecarsEmptyWhenNoDirectory() async throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let service = MetadataSidecarService()
        let all = await service.loadAllSidecars(in: folder)
        #expect(all.isEmpty)
    }

    @Test("folder monitor observes nested sidecar writes")
    func folderMonitorObservesNestedSidecarWrite() async throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let probe = FolderEventProbe()
        let monitor = try #require(FolderChangeMonitor(url: folder) { _ in
            Task { await probe.recordEvent() }
        })
        defer { monitor.cancel() }

        // Give the dispatch-backed stream a moment to begin delivery before mutating
        // the directory. The production path naturally has this gap while a folder loads.
        try await Task.sleep(for: .milliseconds(100))
        let metadataFolder = folder.appendingPathComponent(".photo_metadata")
        try FileManager.default.createDirectory(at: metadataFolder, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: metadataFolder.appendingPathComponent("photo.jpg.meta.json"))

        #expect(await probe.waitForEvent())
    }

    @Test("folder change routing separates hidden 2.3 stores from browser content")
    func folderChangeRouting() {
        let root = URL(fileURLWithPath: "/tmp/photo-agent-routing", isDirectory: true)
        let analysis = root.appendingPathComponent(
            ".photo_analysis/cases/case.analysis.json"
        )
        let versions = root.appendingPathComponent(
            ".photo_versions/catalogs/source.versions.json"
        )
        let metadata = root.appendingPathComponent(
            ".photo_metadata/photo.jpg.meta.json"
        )
        let image = root.appendingPathComponent("photo.jpg")
        let finderState = root.appendingPathComponent(".DS_Store")

        #expect(impact(paths: [analysis], root: root) == .analysisStore)
        #expect(impact(paths: [versions], root: root) == .versionStore)
        #expect(impact(paths: [metadata], root: root) == .browserContent)
        #expect(impact(paths: [image], root: root) == .browserContent)
        #expect(impact(paths: [finderState], root: root).isEmpty)
        #expect(
            impact(paths: [analysis, versions, image], root: root) == .all
        )
    }

    @Test("dropped folder events conservatively invalidate every store")
    func droppedFolderEventsInvalidateEverything() {
        let root = URL(fileURLWithPath: "/tmp/photo-agent-routing", isDirectory: true)
        let batch = FolderChangeBatch(paths: [], requiresFullRescan: true)

        #expect(
            BrowserFolderChangeImpact.classify(batch, monitoredRoot: root) == .all
        )
    }

    private func impact(
        paths: Set<URL>,
        root: URL
    ) -> BrowserFolderChangeImpact {
        BrowserFolderChangeImpact.classify(
            FolderChangeBatch(paths: paths, requiresFullRescan: false),
            monitoredRoot: root
        )
    }

    // MARK: - Unicode / Special Characters

    @Test("Nordic characters in metadata survive roundtrip")
    func nordicCharactersRoundtrip() throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let service = MetadataSidecarService()
        let imageURL = makeImageURL(in: folder)
        let metadata = IPTCMetadata(
            title: "Ærø ø Ålesund",
            description: "Bøkenøst i Östersund",
            creator: "Ingvild Ström",
            city: "Tromsø",
            country: "Norge"
        )
        try service.saveSidecar(makeSidecar(metadata: metadata), for: imageURL, in: folder)
        let loaded = try #require(service.loadSidecar(for: imageURL, in: folder))
        #expect(loaded.metadata.title == "Ærø ø Ålesund")
        #expect(loaded.metadata.description == "Bøkenøst i Östersund")
        #expect(loaded.metadata.creator == "Ingvild Ström")
        #expect(loaded.metadata.city == "Tromsø")
    }
}

@Suite("Embedded metadata existing-sidecar mirror")
struct MetadataSidecarMirrorTests {
    @Test("Existence preflight preserves ordering and runs off MainActor")
    @MainActor
    func preflight() async throws {
        let urls = ["one", "absent", "two"].map { URL(fileURLWithPath: "/virtual/\($0).jpg") }
        let service = MetadataSidecarMirrorPreflight { url in
            #expect(!Thread.isMainThread)
            return url != urls[1]
        }
        let result = try await service.existingImageURLs(urls)
        #expect(result == [urls[0], urls[2]])
    }

    @Test("Cancelled preflight performs no existence probes")
    func cancelledPreflight() async {
        let service = MetadataSidecarMirrorPreflight { _ in
            Issue.record("Cancelled preflight touched storage")
            return true
        }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await service.existingImageURLs([URL(fileURLWithPath: "/virtual/photo.jpg")])
        }
        do {
            _ = try await task.value
            Issue.record("Expected cancellation")
        } catch {
            #expect(error is CancellationError)
        }
    }

    @Test("Cancellation during a probe does not return a partial preflight")
    func cancellationDuringPreflight() async {
        let service = MetadataSidecarMirrorPreflight { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return true
        }
        let task = Task {
            try await service.existingImageURLs([URL(fileURLWithPath: "/virtual/photo.jpg")])
        }
        do {
            _ = try await task.value
            Issue.record("Expected cancellation instead of a usable partial result")
        } catch {
            #expect(error is CancellationError)
        }
    }

    @Test("Mirror preserves sidecar edits and uses its orientation only when embedded orientation is absent")
    func preservesDevelopAndOrientation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("photo.jpg")
        let service = XMPSidecarService()
        var baseline = IPTCMetadata(title: "Old")
        baseline.exifOrientation = 6
        var edits = CameraRawSettings()
        edits.exposure2012 = 1.25
        baseline.cameraRaw = edits
        try service.saveSidecar(metadata: baseline, for: source)
        var embedded = IPTCMetadata(title: "Read back")
        var embeddedEdits = CameraRawSettings()
        embeddedEdits.exposure2012 = -2
        embedded.cameraRaw = embeddedEdits
        try await service.saveSidecarPreservingDevelopSettingsSerialized(
            metadata: embedded, for: source, onlyIfExisting: true,
            preserveExistingOrientationIfMissing: true
        )
        let first = try #require(service.loadSidecar(for: source))
        #expect(first.title == "Read back")
        #expect(first.exifOrientation == 6)
        #expect(first.cameraRaw?.exposure2012 == 1.25)
        embedded.exifOrientation = 3
        try await service.saveSidecarPreservingDevelopSettingsSerialized(
            metadata: embedded, for: source, onlyIfExisting: true,
            preserveExistingOrientationIfMissing: true
        )
        #expect(service.loadSidecar(for: source)?.exifOrientation == 3)
    }

    @Test("Mirror retry obtains fallback orientation from the latest sidecar revision")
    func retryUsesCurrentOrientation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("photo.jpg")
        let service = XMPSidecarService()
        var baseline = IPTCMetadata(title: "Old")
        baseline.exifOrientation = 6
        try service.saveSidecar(metadata: baseline, for: source)
        try await service.saveSidecarPreservingDevelopSettingsSerialized(
            metadata: IPTCMetadata(title: "Read back"), for: source, onlyIfExisting: true,
            preserveExistingOrientationIfMissing: true,
            beforeRevisionCheck: { attempt in
                guard attempt == 0 else { return }
                var replacement = IPTCMetadata(title: "External")
                replacement.exifOrientation = 8
                try? service.saveSidecar(metadata: replacement, for: source)
            }
        )
        let result = try #require(service.loadSidecar(for: source))
        #expect(result.exifOrientation == 8)
        #expect(result.title == "Read back")
    }

    @Test("Sidecars deleted after preflight are not recreated")
    func deletionAfterPreflight() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("photo.jpg")
        let service = XMPSidecarService()
        try service.saveSidecar(metadata: IPTCMetadata(title: "Old"), for: source)
        let candidates = try await MetadataSidecarMirrorPreflight.shared.existingImageURLs([source])
        #expect(candidates == [source])
        try FileManager.default.removeItem(at: service.sidecarURL(for: source))
        let installed = try await service.saveSidecarPreservingDevelopSettingsSerialized(
            metadata: IPTCMetadata(title: "Read back"), for: source, onlyIfExisting: true,
            preserveExistingOrientationIfMissing: true
        )
        #expect(!installed)
        #expect(!service.sidecarExists(for: source))
    }
}

@Suite("Batch metadata baseline transactions")
struct BatchMetadataBaselineTransactionTests {
    @Test("Pre-cancelled batch transactions neither mutate nor create sidecars")
    func preCancelledTransactions() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("cancelled.raw")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await XMPSidecarService().updateSidecarSerialized(
                    for: source, fallback: IPTCMetadata(),
                    mutation: { _ in Issue.record("Cancelled XMP mutation ran") }
                )
                Issue.record("Cancelled XMP transaction succeeded")
            } catch is CancellationError {
            } catch {
                Issue.record("Unexpected XMP error: \(error)")
            }
            do {
                _ = try await MetadataSidecarService().updateMetadataSerialized(
                    for: source, in: directory, fallback: IPTCMetadata(), pendingChanges: true,
                    mutation: { _ in Issue.record("Cancelled JSON mutation ran") }
                )
                Issue.record("Cancelled JSON transaction succeeded")
            } catch is CancellationError {
            } catch {
                Issue.record("Unexpected JSON error: \(error)")
            }
        }
        await task.value
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    @Test("XMP retry reapplies only the requested edit to latest metadata and Develop settings")
    @MainActor
    func xmpRevisionRetry() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("batch.raw")
        let service = XMPSidecarService()
        try service.saveSidecar(metadata: IPTCMetadata(title: "Before"), for: source)
        let installed = try await service.updateSidecarSerialized(
            for: source, fallback: IPTCMetadata(title: "Stale UI"),
            beforeRevisionCheck: { attempt in
                #expect(!Thread.isMainThread)
                guard attempt == 0 else { return }
                var replacement = IPTCMetadata(title: "External")
                replacement.keywords = ["External keyword"]
                var settings = CameraRawSettings()
                settings.exposure2012 = 1.5
                replacement.cameraRaw = settings
                try? service.saveSidecar(metadata: replacement, for: source)
            },
            mutation: { $0.keywords.append("Batch keyword") }
        )
        #expect(installed.title == "External")
        #expect(installed.keywords == ["External keyword", "Batch keyword"])
        #expect(installed.cameraRaw?.exposure2012 == 1.5)
        #expect(service.loadSidecar(for: source)?.keywords == installed.keywords)
    }

    @Test("JSON retry derives history and preserved snapshot from the latest record")
    @MainActor
    func jsonRevisionRetry() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("batch.raw")
        let service = MetadataSidecarService()
        let initial = MetadataSidecar(sourceFile: "batch.raw", metadata: IPTCMetadata(title: "Before"))
        try service.saveSidecar(initial, for: source, in: directory)
        let installed = try await service.updateMetadataSerialized(
            for: source, in: directory, fallback: IPTCMetadata(title: "Stale UI"),
            pendingChanges: true,
            beforeRevisionCheck: { attempt in
                #expect(!Thread.isMainThread)
                guard attempt == 0 else { return }
                let replacement = MetadataSidecar(
                    sourceFile: "batch.raw",
                    metadata: IPTCMetadata(title: "External"),
                    imageMetadataSnapshot: IPTCMetadata(title: "Embedded"),
                    history: [MetadataHistoryEntry(timestamp: Date(timeIntervalSince1970: 1),
                        fieldName: "Headline", oldValue: "Before", newValue: "External")]
                )
                try? service.saveSidecar(replacement, for: source, in: directory)
            },
            mutation: { $0.title = "Batch" }
        )
        #expect(installed.metadata.title == "Batch")
        #expect(installed.imageMetadataSnapshot?.title == "Embedded")
        #expect(installed.history.count == 2)
        #expect(installed.history.last?.oldValue == "External")
        #expect(installed.history.last?.newValue == "Batch")
    }

    @Test("JSON without a sidecar uses resolved per-photo fallback and commits its new snapshot")
    func missingJSONBaseline() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("batch.raw")
        let service = MetadataSidecarService()
        var fallback = IPTCMetadata(title: "Unique title")
        fallback.keywords = ["Unique keyword"]
        let installed = try await service.updateMetadataSerialized(
            for: source, in: directory, fallback: fallback, pendingChanges: false,
            mutation: { $0.keywords.append("Batch keyword") }
        )
        #expect(installed.metadata.title == "Unique title")
        #expect(installed.metadata.keywords == ["Unique keyword", "Batch keyword"])
        #expect(installed.imageMetadataSnapshot?.keywords == installed.metadata.keywords)
        #expect(!installed.pendingChanges)
    }
}

private nonisolated enum RawMetadataReadExecutorContext {
    @TaskLocal static var marker: URL?
}

@Suite("Metadata carrier ownership")
struct MetadataCarrierOwnershipTests {
    private func root() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".photo_metadata"), withIntermediateDirectories: true)
        return root
    }

    private func bytes(owner: String, title: String, version: Int = 1, extensionValue: String = "opaque") -> Data {
        Data("{\"schemaVersion\":\(version),\"sourceFile\":\"\(owner)\",\"metadata\":{\"title\":\"\(title)\"},\"opaqueExtension\":\"\(extensionValue)\"}".utf8)
    }

    @Test("Reading saving clearing and discarding RAW never adopts or consumes JPEG-owned legacy", arguments: [false, true], [1, 99])
    func foreignLegacyRemainsUntouched(hasCurrent: Bool, version: Int) async throws {
        let folder = try root()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("photo.ARW")
        let legacy = folder.appendingPathComponent(".photo_metadata/photo.meta.json")
        let foreign = bytes(owner: "photo.JPG", title: "JPEG private caption", version: version, extensionValue: "JPEG only")
        try foreign.write(to: legacy)
        let service = MetadataSidecarService()
        if hasCurrent {
            try service.saveSidecar(.init(sourceFile: "photo.ARW", metadata: .init(title: "RAW")), for: image, in: folder)
        }
        #expect(service.loadSidecar(for: image, in: folder)?.metadata.title == (hasCurrent ? "RAW" : nil))
        let selected = await service.loadSidecars(for: [image], in: folder)
        #expect(selected[image]?.metadata.title == (hasCurrent ? "RAW" : nil))
        let installed = try await service.updateMetadataSerialized(for: image, in: folder,
            fallback: .init(title: "Fallback"), pendingChanges: true, mutation: { $0.title = "Edited RAW" })
        #expect(installed.sourceFile == "photo.ARW")
        #expect(installed.metadata.title == "Edited RAW")
        let current = folder.appendingPathComponent(".photo_metadata/photo.ARW.meta.json")
        let graph = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: current)) as? [String: Any])
        #expect(graph["opaqueExtension"] == nil)
        _ = try await service.saveSidecarReplacingHistorySerialized(installed, for: image, in: folder)
        #expect(try Data(contentsOf: legacy) == foreign)
        try await service.deleteSidecarSerialized(for: image, in: folder)
        #expect(!FileManager.default.fileExists(atPath: current.path))
        #expect(try Data(contentsOf: legacy) == foreign)
    }

    @Test("Current and legacy belonging to the same photo retain distinct opaque bytes with deterministic current preference")
    func bothOwnedCarriers() async throws {
        let folder = try root()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("photo.JPG")
        let current = folder.appendingPathComponent(".photo_metadata/photo.JPG.meta.json")
        let legacy = folder.appendingPathComponent(".photo_metadata/photo.meta.json")
        try bytes(owner: "photo.JPG", title: "Current", extensionValue: "current extension").write(to: current)
        let oldBytes = bytes(owner: "photo.JPG", title: "Legacy", extensionValue: "legacy extension")
        try oldBytes.write(to: legacy)
        let service = MetadataSidecarService()
        let loaded = try #require(service.loadSidecar(for: image, in: folder))
        #expect(loaded.metadata.title == "Current")
        for _ in 0..<3 { #expect(await service.loadAllSidecars(in: folder)[image]?.metadata.title == "Current") }
        var edit = loaded
        edit.metadata.title = "Edited current"
        try service.saveSidecar(edit, for: image, in: folder)
        #expect(try Data(contentsOf: legacy) == oldBytes)
        let graph = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: current)) as? [String: Any])
        #expect(graph["opaqueExtension"] as? String == "current extension")
        #expect(await service.loadAllSidecars(in: folder)[image]?.metadata.title == "Edited current")
    }

    @Test("Owned legacy migration preserves opaque data and changes only its carrier name")
    func ownedLegacyMigration() throws {
        let folder = try root()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("photo.JPG")
        let legacy = folder.appendingPathComponent(".photo_metadata/photo.meta.json")
        try bytes(owner: "photo.JPG", title: "Before", extensionValue: "future transcript").write(to: legacy)
        let service = MetadataSidecarService()
        var record = try #require(service.loadSidecar(for: image, in: folder))
        record.metadata.title = "After"
        try service.saveSidecar(record, for: image, in: folder)
        let graph = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent(".photo_metadata/photo.JPG.meta.json"))) as? [String: Any])
        #expect(graph["opaqueExtension"] as? String == "future transcript")
        #expect(!FileManager.default.fileExists(atPath: legacy.path))
    }

    @Test("Mismatched or ambiguous carriers fail closed without quarantine fallback writes deletes or renames", arguments: 0..<4)
    func invalidOwnershipStopsAllMutations(kind: Int) async throws {
        let folder = try root()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("photo.ARW")
        let current = folder.appendingPathComponent(".photo_metadata/photo.ARW.meta.json")
        let legacy = folder.appendingPathComponent(".photo_metadata/photo.meta.json")
        let invalid: Data
        switch kind {
        case 0: invalid = bytes(owner: "photo.JPG", title: "Foreign current")
        case 1: invalid = Data("malformed".utf8)
        case 2: invalid = Data(#"{"schemaVersion":99,"metadata":{}}"#.utf8)
        default: invalid = bytes(owner: "photo.ARW", title: "Future current", version: 99)
        }
        let bad = kind == 2 ? legacy : current
        if bad == legacy { try bytes(owner: "photo.ARW", title: "Current").write(to: current) }
        else { try bytes(owner: "photo.ARW", title: "Legacy fallback").write(to: legacy) }
        try invalid.write(to: bad)
        let currentBefore = try Data(contentsOf: current)
        let legacyBefore = try Data(contentsOf: legacy)
        let service = MetadataSidecarService()
        #expect(service.loadSidecar(for: image, in: folder) == nil)
        #expect(await service.loadSidecars(for: [image], in: folder)[image] == nil)
        #expect(throws: (any Error).self) {
            try service.saveSidecar(.init(sourceFile: "photo.ARW", metadata: .init(title: "Wrong overwrite")), for: image, in: folder)
        }
        #expect(throws: (any Error).self) { try service.deleteSidecar(for: image, in: folder) }
        if kind != 3 { // Association-only relocation of proven future schemas remains supported.
            #expect(throws: (any Error).self) {
                try service.renameSidecar(from: image, to: folder.appendingPathComponent("renamed.ARW"), in: folder)
            }
        }
        #expect(try Data(contentsOf: current) == currentBefore)
        #expect(try Data(contentsOf: legacy) == legacyBefore)
        #expect(!(try FileManager.default.contentsOfDirectory(atPath: current.deletingLastPathComponent().path)).contains { $0.contains(".corrupt.") })
    }

    @Test("Incoming owner mismatch cannot write a current record or change latest history")
    func incomingMismatchRejected() async throws {
        let folder = try root()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("photo.ARW")
        let current = folder.appendingPathComponent(".photo_metadata/photo.ARW.meta.json")
        let original = bytes(owner: "photo.ARW", title: "Original")
        try original.write(to: current)
        let wrong = MetadataSidecar(sourceFile: "photo.JPG", metadata: .init(title: "Foreign"))
        let service = MetadataSidecarService()
        #expect(throws: (any Error).self) { try service.saveSidecar(wrong, for: image, in: folder) }
        do {
            _ = try await service.saveSidecarReplacingHistorySerialized(wrong, for: image, in: folder)
            Issue.record("Foreign incoming history was admitted")
        } catch { }
        #expect(try Data(contentsOf: current) == original)
    }

    @Test("Carrier and metadata-directory links are never read adopted or mutated", arguments: 0..<3)
    func linkedCarriersAreRejected(kind: Int) async throws {
        let folder = try root()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("photo.JPG")
        let current = folder.appendingPathComponent(".photo_metadata/photo.JPG.meta.json")
        let external = folder.appendingPathComponent("external.json")
        let original = bytes(owner: "photo.JPG", title: "External")
        try original.write(to: external)
        if kind == 2 {
            let directory = current.deletingLastPathComponent()
            try FileManager.default.removeItem(at: directory)
            let target = folder.appendingPathComponent("External Metadata")
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            try original.write(to: target.appendingPathComponent("photo.JPG.meta.json"))
            try FileManager.default.createSymbolicLink(at: directory, withDestinationURL: target)
        } else {
            try FileManager.default.createSymbolicLink(at: current, withDestinationURL: kind == 0 ? external : folder.appendingPathComponent("missing"))
        }
        let service = MetadataSidecarService()
        #expect(service.loadSidecar(for: image, in: folder) == nil)
        #expect(await service.loadAllSidecars(in: folder).isEmpty)
        #expect(throws: (any Error).self) { try service.saveSidecar(.init(sourceFile: "photo.JPG"), for: image, in: folder) }
        #expect(throws: (any Error).self) { try service.deleteSidecar(for: image, in: folder) }
        #expect(try Data(contentsOf: external) == original)
    }

    @Test("Raw metadata copy preserves both owned opaque graphs and future schemas", arguments: [1, 99])
    func opaqueCopyPreservesBothCarriers(version: Int) throws {
        let folder = try root()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("photo.JPG")
        let target = folder.appendingPathComponent("copy.JPG")
        let service = MetadataSidecarService()
        for (name, value) in [("photo.JPG.meta.json", "current"), ("photo.meta.json", "legacy")] {
            let source = folder.appendingPathComponent(".photo_metadata/\(name)")
            let original = bytes(owner: "photo.JPG", title: value, version: version, extensionValue: value)
            try original.write(to: source)
        }
        try service.copySidecarsPreservingOpaqueFields(for: image, to: target, in: folder)
        for (name, value) in [("copy.JPG.meta.json", "current"), ("copy.meta.json", "legacy")] {
            let graph = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent(".photo_metadata/\(name)"))) as? [String: Any])
            #expect(graph["sourceFile"] as? String == "copy.JPG")
            #expect(graph["schemaVersion"] as? Int == version)
            #expect(graph["opaqueExtension"] as? String == value)
        }
    }

    @Test("Raw copy rejects ownership races and destination arrivals without deleting any original", arguments: [false, true])
    func copyPreparationRace(destinationArrives: Bool) throws {
        let folder = try root()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("photo.JPG")
        let target = folder.appendingPathComponent("copy.JPG")
        let source = folder.appendingPathComponent(".photo_metadata/photo.JPG.meta.json")
        let destination = folder.appendingPathComponent(".photo_metadata/copy.JPG.meta.json")
        let original = bytes(owner: "photo.JPG", title: "Original")
        let changed = bytes(owner: destinationArrives ? "unrelated.JPG" : "photo.JPG", title: "External change")
        try original.write(to: source)
        let racedURL = destinationArrives ? destination : source
        let service = MetadataSidecarService()
        #expect(throws: (any Error).self) {
            try service.copySidecarsPreservingOpaqueFields(for: image, to: target, in: folder, beforeInstall: {
                try changed.write(to: racedURL)
            })
        }
        #expect(try Data(contentsOf: racedURL) == changed)
        if destinationArrives { #expect(try Data(contentsOf: source) == original) }
        else { #expect(!FileManager.default.fileExists(atPath: destination.path)) }
    }

    @Test("Raw copy installation failure rolls back its completed prefix and retains both sources", arguments: [false, true])
    func copyInstallationFailure(afterRename: Bool) throws {
        let folder = try root()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("photo.JPG")
        let target = folder.appendingPathComponent("copy.JPG")
        for name in ["photo.JPG.meta.json", "photo.meta.json"] {
            try bytes(owner: "photo.JPG", title: name).write(to: folder.appendingPathComponent(".photo_metadata/\(name)"))
        }
        let service = MetadataSidecarService()
        #expect(throws: (any Error).self) {
            try service.copySidecarsPreservingOpaqueFields(for: image, to: target, in: folder, install: { staged, destination in
                if destination.lastPathComponent == "copy.meta.json" {
                    if afterRename { try FileManager.default.moveItem(at: staged, to: destination) }
                    throw CocoaError(.fileWriteUnknown)
                }
                try FileManager.default.moveItem(at: staged, to: destination)
            })
        }
        for name in ["photo.JPG.meta.json", "photo.meta.json"] {
            #expect(try Data(contentsOf: folder.appendingPathComponent(".photo_metadata/\(name)")) == bytes(owner: "photo.JPG", title: name))
        }
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent(".photo_metadata/copy.JPG.meta.json").path))
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent(".photo_metadata/copy.meta.json").path))
    }
}

extension MetadataCarrierOwnershipTests {
    @Test("Raw copy without source metadata still rejects an orphan destination")
    func emptySourceCopyRejectsDestination() throws {
        let folder = try root()
        defer { try? FileManager.default.removeItem(at: folder) }
        let orphan = folder.appendingPathComponent(".photo_metadata/copy.JPG.meta.json")
        let original = bytes(owner: "copy.JPG", title: "Orphan")
        try original.write(to: orphan)
        #expect(throws: (any Error).self) {
            try MetadataSidecarService().copySidecarsPreservingOpaqueFields(
                for: folder.appendingPathComponent("photo.JPG"), to: folder.appendingPathComponent("copy.JPG"), in: folder)
        }
        #expect(try Data(contentsOf: orphan) == original)
    }

    @Test("History merge preserves same-second event order and opaque event data without duplicate-id traps", arguments: [false, true])
    func historyIdentityAndStableOrder(hasPersistentIDs: Bool) async throws {
        let folder = try root()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("photo.JPG")
        let current = folder.appendingPathComponent(".photo_metadata/photo.JPG.meta.json")
        let firstID = hasPersistentIDs ? #""eventID":"z-first","# : ""
        let secondID = hasPersistentIDs ? #""eventID":"a-second","# : ""
        let data = Data("""
        {"schemaVersion":1,"sourceFile":"photo.JPG","metadata":{"title":"C"},"history":[
          {\(firstID)"timestamp":"2026-09-10T00:00:00Z","fieldName":"Title","oldValue":"A","newValue":"B","futureEvent":{"sequence":1}},
          {\(secondID)"timestamp":"2026-09-10T00:00:00Z","fieldName":"Title","oldValue":"B","newValue":"C","futureEvent":{"sequence":2}}
        ]}
        """.utf8)
        try data.write(to: current)
        let service = MetadataSidecarService()
        var draft = try #require(service.loadSidecar(for: image, in: folder))
        #expect(draft.history.map(\.newValue) == ["B", "C"])
        draft.metadata.title = "D"
        draft.history.append(MetadataHistoryEntry(timestamp: Date(timeIntervalSince1970: 1_789_009_200),
            fieldName: "Title", oldValue: "C", newValue: "D"))
        let saved = try await service.saveSidecarMergingHistorySerialized(draft, for: image, in: folder)
        #expect(saved.metadata.title == "D")
        #expect(saved.history.map(\.newValue) == ["B", "C", "D"])
        let again = try await service.saveSidecarMergingHistorySerialized(draft, for: image, in: folder)
        #expect(again.history.map(\.newValue) == ["B", "C", "D"])
        let graph = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: current)) as? [String: Any])
        let events = try #require(graph["history"] as? [[String: Any]])
        #expect((events[0]["futureEvent"] as? [String: Int])?["sequence"] == 1)
        #expect((events[1]["futureEvent"] as? [String: Int])?["sequence"] == 2)
    }

    @Test("A legacy owner changing during a serialized edit is retried without adopting the new owner")
    func serializedOwnershipRace() async throws {
        let folder = try root()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("photo.ARW")
        let legacy = folder.appendingPathComponent(".photo_metadata/photo.meta.json")
        try bytes(owner: "photo.ARW", title: "Old RAW").write(to: legacy)
        let changed = bytes(owner: "photo.JPG", title: "New JPEG", extensionValue: "JPEG only")
        let service = MetadataSidecarService()
        let result = try await service.updateMetadataSerialized(for: image, in: folder,
            fallback: .init(title: "RAW fallback"), pendingChanges: true,
            beforeRevisionCheck: { attempt in
                if attempt == 0 { try? changed.write(to: legacy) }
            }, mutation: { $0.keywords = ["RAW keyword"] })
        #expect(result.metadata.title == "RAW fallback")
        #expect(result.metadata.keywords == ["RAW keyword"])
        #expect(try Data(contentsOf: legacy) == changed)
    }
}

@Suite("Automatic metadata lifecycle", .serialized)
struct MetadataAutomaticSaveBoundaryTests {
    @Test("Metadata Review lifecycle captures its owned buffers without embedding the sidebar editor")
    @MainActor
    func reviewLifecycleUsesSharedDraftBoundary() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        fixture.model.editingMetadata.title = "Unrelated sidebar buffer"
        fixture.model.markChanged()
        var captures = 0
        var physicalCommits = 0
        for trigger in [MetadataAutomaticSaveBoundary.Trigger.selectionChange, .deactivation] {
            MetadataAutomaticSaveBoundary.perform(trigger, in: .metadataReview,
                viewModel: fixture.model, captionFlush: { captures += 1 },
                commitConfigured: { physicalCommits += 1 })
        }
        #expect(captures == 1)
        #expect(physicalCommits == 0)
        #expect(fixture.model.editingMetadata.title == "Unrelated sidebar buffer")
    }

    @MainActor
    private func fixture() async throws -> (folder: URL, image: URL, model: MetadataViewModel) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LifecycleMetadata-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = folder.appendingPathComponent("photo.JPG")
        try Data("immutable image fixture".utf8).write(to: image)
        let pending = IPTCMetadata(title: "Pending B", description: "Pending caption")
        try MetadataSidecarService().saveSidecar(.init(sourceFile: "photo.JPG", pendingChanges: true,
            metadata: pending, imageMetadataSnapshot: .init(title: "Original A")), for: image, in: folder)
        try XMPSidecarService().saveSidecar(metadata: pending, for: image)
        let boundary = MetadataEditorReadService(access: .init(read: { url, folder, _, _ in
            MetadataEditorReadAccess.systemRead(imageURL: url, folderURL: folder,
                embedded: nil, reconciles: false)
        }))
        let model = MetadataViewModel(readService: SwiftExifReadService(), writeEngine: SwiftExifWriteEngine(),
            editorReadService: boundary)
        model.loadMetadata(for: [ImageFile(url: image)], folderURL: folder)
        let deadline = ContinuousClock.now + .seconds(5)
        while model.isLoading, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!model.isLoading)
        return (folder, image, model)
    }

    @Test("Navigation backgrounding and termination preserve already-saved pending and restored drafts", arguments: [false, true], [false, true])
    @MainActor
    func persistedDraftLifecycleDoesNotWrite(restored: Bool, isCaption: Bool) async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        if restored {
            await fixture.model.restoreToOriginal()?.value
            #expect(fixture.model.saveError == nil)
        }
        #expect(fixture.model.hasChanges)
        #expect(!fixture.model.hasUnpersistedEditorChanges)
        let metadataURL = fixture.folder.appendingPathComponent(".photo_metadata/photo.JPG.meta.json")
        let imageBefore = try Data(contentsOf: fixture.image)
        let metadataBefore = try Data(contentsOf: metadataURL)
        let xmpURL = XMPSidecarService().sidecarURL(for: fixture.image)
        let xmpBefore = try Data(contentsOf: xmpURL)
        var configuredCommits = 0
        let coordinator = CaptionWorkspaceFlushCoordinator()
        coordinator.register(owner: UUID(), capturePersistence: {
            try fixture.model.captureCaptionDraftPersistence()
        }, handler: {})
        for trigger in [MetadataAutomaticSaveBoundary.Trigger.selectionChange, .deactivation] {
            try MetadataAutomaticSaveBoundary.perform(trigger, in: isCaption ? .caption : .browser,
                viewModel: fixture.model, captionFlush: { try coordinator.enqueueFlush() },
                commitConfigured: { configuredCommits += 1 })
        }
        try await CaptionWorkspaceTerminationFlushOperation(coordinator: coordinator).flush()
        #expect(configuredCommits == 0)
        #expect(try Data(contentsOf: fixture.image) == imageBefore)
        #expect(try Data(contentsOf: metadataURL) == metadataBefore)
        #expect(try Data(contentsOf: xmpURL) == xmpBefore)
        #expect(MetadataSidecarService().loadSidecar(for: fixture.image, in: fixture.folder)?.pendingChanges == true)
    }

    @Test("Actual browser edits still enter their configured automatic-save destination", arguments: [false, true])
    @MainActor
    func actualEditsStillCommit(onDeactivation: Bool) async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        fixture.model.editingMetadata.title = "New editor change"
        fixture.model.markChanged()
        #expect(fixture.model.hasUnpersistedEditorChanges)
        var configuredCommits = 0
        MetadataAutomaticSaveBoundary.perform(onDeactivation ? .deactivation : .selectionChange,
            in: .browser, viewModel: fixture.model, captionFlush: {}, commitConfigured: { configuredCommits += 1 })
        #expect(configuredCommits == 1)
    }

    @Test("Caption backgrounding captures buffered text through its FIFO without any configured embed")
    @MainActor
    func captionDeactivationUsesDraftBoundary() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let imageBefore = try Data(contentsOf: fixture.image)
        #expect(!fixture.model.hasUnpersistedEditorChanges)
        let coordinator = CaptionWorkspaceFlushCoordinator()
        coordinator.register(owner: UUID(), capturePersistence: {
            try fixture.model.captureCaptionDraftPersistence()
        }, handler: {
            // AppKit can hold a newer value before the published model has become dirty.
            fixture.model.editingMetadata.title = "Buffered Caption edit"
            fixture.model.markChanged()
        })
        try MetadataAutomaticSaveBoundary.perform(.deactivation, in: .caption, viewModel: fixture.model,
            captionFlush: { try coordinator.enqueueFlush() },
            commitConfigured: { Issue.record("Caption deactivation entered configured image write") })
        try await CaptionWorkspaceTerminationFlushOperation(coordinator: coordinator).flush()
        let saved = try #require(MetadataSidecarService().loadSidecar(for: fixture.image, in: fixture.folder))
        #expect(saved.metadata.title == "Buffered Caption edit")
        #expect(saved.pendingChanges)
        #expect(saved.imageMetadataSnapshot?.title == "Original A")
        #expect(try Data(contentsOf: fixture.image) == imageBefore)
    }

    @Test("Editorial workspace capture failure surfaces instead of falling back to image write", arguments: [false, true])
    @MainActor
    func captionFailureDoesNotEmbed(isReview: Bool) async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        fixture.model.editingMetadata.title = "New Caption edit"
        fixture.model.markChanged()
        #expect(throws: CaptionWorkspaceFlushError.handlerUnavailable) {
            try MetadataAutomaticSaveBoundary.perform(.deactivation, in: isReview ? .metadataReview : .caption, viewModel: fixture.model,
                captionFlush: { throw CaptionWorkspaceFlushError.handlerUnavailable },
                commitConfigured: { Issue.record("Failed Caption flush fell back to image write") })
        }
        #expect(fixture.model.hasUnpersistedEditorChanges)
    }
}

@Suite("Explicit metadata replay and write completion")
struct MetadataReplayIntentTests {
    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ReplayIntent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data("immutable image bytes".utf8).write(to: url.appendingPathComponent("photo.JPG"))
        return url
    }

    private func request(in folder: URL, baseline: MetadataSidecar?, edited: IPTCMetadata,
                         timestamp: Date = Date(timeIntervalSince1970: 200),
                         original: IPTCMetadata? = .init(title: "Embedded original")) -> MetadataSidecarReplayRequest {
        let previous = baseline?.metadata ?? .init(title: "A")
        let changes = MetadataHistoryEntry.changes(from: previous, to: edited, timestamp: timestamp)
        var history = (baseline?.history ?? []) + changes
        history.trimToHistoryLimit()
        return .init(sidecar: .init(sourceFile: "photo.JPG", lastModified: timestamp,
            pendingChanges: true, metadata: edited, imageMetadataSnapshot: original, history: history),
            baselineMetadata: previous, baselineHistory: baseline?.history ?? [], baselineRecordExisted: baseline != nil, changes: changes,
            imageURL: folder.appendingPathComponent("photo.JPG"), folderURL: folder)
    }

    private func jsonURL(_ folder: URL) -> URL { folder.appendingPathComponent(".photo_metadata/photo.JPG.meta.json") }

    @Test("A transcript-only carrier does not conflict with the first Caption edit", arguments: [false, true])
    func captionAfterTranscript(editorialChange: Bool) async throws {
        let folder = try root()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("photo.JPG")
        let service = MetadataSidecarService()
        let replay = request(in: folder, baseline: nil, edited: .init(title: "A", description: "Transcript words"))
        let transcript = VoiceMemoTranscriptRecord(sourceImageFilename: "photo.JPG", sourceMemoFilename: "photo.WAV",
            memoByteCount: 42, memoSHA256: String(repeating: "a", count: 64), associationProfileIdentifier: "test",
            localeIdentifier: "en-US", provider: "Apple", providerModel: "System", generatedAt: .distantPast,
            generatedText: "Transcript words", reviewedText: "Transcript words")
        _ = try await service.saveVoiceMemoTranscriptSerialized(transcript, for: image, in: folder)
        if editorialChange {
            var newer = try #require(service.loadSidecar(for: image, in: folder))
            newer.metadata.description = "External caption"
            try service.saveSidecar(newer, for: image, in: folder)
        }
        let result = await service.replayHistoryAndMirrorXMP(replay)
        #expect(result.completed == !editorialChange)
        #expect(service.loadSidecar(for: image, in: folder)?.metadata.description ==
            (editorialChange ? "External caption" : "Transcript words"))
        #expect(try service.loadVoiceMemoTranscript(for: image, in: folder) == transcript)
        if !editorialChange {
            #expect(result.installedSidecar?.metadata.title == "A")
            #expect(result.installedSidecar?.imageMetadataSnapshot == replay.sidecar.imageMetadataSnapshot)
        }
    }

    @Test("A JSON-committed retry preserves newer fields, status, absent baseline, and technical XMP", arguments: [false, true])
    func retryAfterIndependentEdit(sameField: Bool) async throws {
        let folder = try root()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("photo.JPG")
        let service = MetadataSidecarService()
        let replay = request(in: folder, baseline: nil, edited: .init(title: "B"))
        let first = await service.replayHistoryAndMirrorXMP(replay, beforeXMPCommit: { throw CocoaError(.fileWriteUnknown) })
        #expect(first.installedSidecar?.metadata.title == "B")
        #expect(first.failure?.stage == .xmpSidecar)
        var newer = try #require(first.installedSidecar)
        let previous = newer.metadata
        newer.metadata.credit = "Credit C"
        if sameField { newer.metadata.title = "C" }
        newer.history += MetadataHistoryEntry.changes(from: previous, to: newer.metadata, timestamp: Date(timeIntervalSince1970: 300))
        newer.pendingChanges = false
        newer.imageMetadataSnapshot = nil
        try service.saveSidecar(newer, for: image, in: folder)
        var technical = newer.metadata
        var settings = CameraRawSettings()
        settings.exposure2012 = 1.25
        technical.cameraRaw = settings
        technical.exifOrientation = 6
        try XMPSidecarService().saveSidecar(metadata: technical, for: image)
        var graph = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: jsonURL(folder))) as? [String: Any])
        graph["vendorExtension"] = ["opaque": "retained"]
        try JSONSerialization.data(withJSONObject: graph, options: [.sortedKeys]).write(to: jsonURL(folder))
        let jsonBefore = try Data(contentsOf: jsonURL(folder))
        let imageBefore = try Data(contentsOf: image)
        let retried = await service.replayHistoryAndMirrorXMP(replay)
        #expect(retried.completed)
        #expect(retried.installedSidecar?.metadata.credit == "Credit C")
        #expect(retried.installedSidecar?.metadata.title == (sameField ? "C" : "B"))
        #expect(retried.installedSidecar?.pendingChanges == false)
        #expect(retried.installedSidecar?.imageMetadataSnapshot == nil)
        #expect(try Data(contentsOf: jsonURL(folder)) == jsonBefore)
        #expect(try Data(contentsOf: image) == imageBefore)
        let xmp = try #require(XMPSidecarService().loadSidecar(for: image))
        #expect(xmp.title == (sameField ? "C" : "B"))
        #expect(xmp.credit == "Credit C")
        #expect(xmp.exifOrientation == 6)
        #expect(xmp.cameraRaw?.exposure2012 == 1.25)
    }

    @Test("Disjoint queued deltas merge while overlapping edits conflict", arguments: [false, true])
    func newDeltaConflict(overlap: Bool) async throws {
        let folder = try root()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("photo.JPG")
        let service = MetadataSidecarService()
        let anchor = MetadataHistoryEntry(timestamp: Date(timeIntervalSince1970: 100), fieldName: "Headline", oldValue: nil, newValue: "A")
        let baseline = MetadataSidecar(sourceFile: "photo.JPG", pendingChanges: true,
            metadata: .init(title: "A"), imageMetadataSnapshot: nil, history: [anchor])
        try service.saveSidecar(baseline, for: image, in: folder)
        let replay = request(in: folder, baseline: baseline, edited: .init(title: "B"))
        _ = try await service.updateMetadataSerialized(for: image, in: folder, fallback: baseline.metadata,
            pendingChanges: true, timestamp: Date(timeIntervalSince1970: 150)) {
                if overlap { $0.title = "C" } else { $0.credit = "C" }
            }
        let before = try Data(contentsOf: jsonURL(folder))
        let result = await service.replayHistoryAndMirrorXMP(replay)
        if overlap {
            #expect(result.failure != nil)
            #expect(try Data(contentsOf: jsonURL(folder)) == before)
            #expect(!FileManager.default.fileExists(atPath: image.deletingPathExtension().appendingPathExtension("xmp").path))
        } else {
            #expect(result.completed)
            #expect(result.installedSidecar?.metadata.title == "B")
            #expect(result.installedSidecar?.metadata.credit == "C")
            #expect(result.installedSidecar?.imageMetadataSnapshot == nil)
        }
    }

    @Test("A trimmed ABA replay fails closed even when an old field value returns", arguments: [false, true])
    func trimmedABA(withReceipt: Bool) async throws {
        let folder = try root()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("photo.JPG")
        let service = MetadataSidecarService()
        let baseline = MetadataSidecar(sourceFile: "photo.JPG", metadata: .init(title: "A"), history: [
            .init(timestamp: Date(timeIntervalSince1970: 100), fieldName: "Headline", oldValue: nil, newValue: "A")])
        try service.saveSidecar(baseline, for: image, in: folder)
        let replay = request(in: folder, baseline: baseline, edited: .init(title: "B"))
        #expect(await service.replayHistoryAndMirrorXMP(replay).completed)
        for index in 0..<25 {
            _ = try await service.updateMetadataSerialized(for: image, in: folder, fallback: .init(), pendingChanges: true,
                timestamp: Date(timeIntervalSince1970: Double(300 + index))) { metadata in
                    metadata.credit = "Credit \(index)"
                    if index == 24 { metadata.title = "A" }
                }
        }
        let retry = withReceipt ? replay : MetadataSidecarReplayRequest(sidecar: replay.sidecar,
            baselineMetadata: replay.baselineMetadata, baselineHistory: replay.baselineHistory, baselineRecordExisted: replay.baselineRecordExisted, changes: replay.changes,
            imageURL: image, folderURL: folder)
        let before = try Data(contentsOf: jsonURL(folder))
        let result = await service.replayHistoryAndMirrorXMP(retry)
        #expect(result.failure != nil)
        #expect(try Data(contentsOf: jsonURL(folder)) == before)
        #expect(service.loadSidecar(for: image, in: folder)?.metadata.title == "A")
    }

    @Test("Commit receipt survives failed readback and prevents resurrection after discard", arguments: [false, true])
    func discardAfterPartialCommit(readbackFailure: Bool) async throws {
        let folder = try root()
        defer { try? FileManager.default.removeItem(at: folder) }
        let service = MetadataSidecarService()
        let replay = request(in: folder, baseline: nil, edited: .init(title: "B"))
        let result = await service.replayHistoryAndMirrorXMP(replay,
            afterJSONCommit: { if readbackFailure { throw CocoaError(.fileReadUnknown) } },
            beforeXMPCommit: { throw CocoaError(.fileWriteUnknown) })
        #expect(replay.receipt.hasCommitted)
        #expect(readbackFailure ? result.committedButUnverifiedSidecarURL != nil : result.installedSidecar != nil)
        try await service.deleteSidecarSerialized(for: replay.imageURL, in: folder)
        let retried = await service.replayHistoryAndMirrorXMP(replay)
        #expect(retried.failure != nil)
        #expect(!FileManager.default.fileExists(atPath: jsonURL(folder).path))
    }

    @Test("A backward-clock edit cannot leave its anchor as false replay evidence")
    func backwardClock() async throws {
        let folder = try root()
        defer { try? FileManager.default.removeItem(at: folder) }
        let service = MetadataSidecarService()
        let baseline = MetadataSidecar(sourceFile: "photo.JPG", metadata: .init(title: "A"), history: [
            .init(timestamp: Date(timeIntervalSince1970: 900), fieldName: "Headline", oldValue: nil, newValue: "A")])
        let image = folder.appendingPathComponent("photo.JPG")
        try service.saveSidecar(baseline, for: image, in: folder)
        let before = try Data(contentsOf: jsonURL(folder))
        let replay = request(in: folder, baseline: baseline, edited: .init(title: "B"), timestamp: Date(timeIntervalSince1970: 200))
        #expect(await service.replayHistoryAndMirrorXMP(replay).failure != nil)
        #expect(try Data(contentsOf: jsonURL(folder)) == before)
    }

    @Test("A full multi-field mutation survives history truncation and partial-commit retry")
    func moreThanHistoryLimit() async throws {
        let folder = try root()
        defer { try? FileManager.default.removeItem(at: folder) }
        var edited = IPTCMetadata(title: "B")
        for field in MetadataFieldID.allCases where !field.isRepeatable {
            field.setHistoryValue("Value for \(field.rawValue)", in: &edited)
        }
        let replay = request(in: folder, baseline: nil, edited: edited)
        #expect(replay.changes.count > 20)
        let service = MetadataSidecarService()
        let first = await service.replayHistoryAndMirrorXMP(replay, beforeXMPCommit: { throw CocoaError(.fileWriteUnknown) })
        #expect(first.installedSidecar != nil)
        #expect(first.installedSidecar?.history.count == 20)
        #expect(first.installedSidecar?.metadata == edited)
        let before = try Data(contentsOf: jsonURL(folder))
        let second = await service.replayHistoryAndMirrorXMP(replay)
        #expect(second.completed)
        #expect(try Data(contentsOf: jsonURL(folder)) == before)
    }

    @Test("JSON changes after embedded write admission preserve the newer draft and XMP")
    func completionCASConflict() async throws {
        let folder = try root()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("photo.JPG")
        let service = MetadataSidecarService()
        let draft = MetadataSidecar(sourceFile: "photo.JPG", pendingChanges: true, metadata: .init(title: "B"), imageMetadataSnapshot: .init(title: "A"))
        try service.saveSidecar(draft, for: image, in: folder)
        try XMPSidecarService().saveSidecar(metadata: draft.metadata, for: image)
        let snapshot = try await service.captureWriteCompletionSnapshot(for: image, in: folder, expectedSidecar: draft, expectedTechnicalMetadata: nil)
        _ = try await service.updateMetadataSerialized(for: image, in: folder, fallback: draft.metadata,
            pendingChanges: true) { $0.credit = "Newer credit" }
        let jsonBefore = try Data(contentsOf: jsonURL(folder))
        let xmpBefore = try Data(contentsOf: image.deletingPathExtension().appendingPathExtension("xmp"))
        var completion = draft
        completion.pendingChanges = false
        completion.imageMetadataSnapshot = draft.metadata
        let result = await service.completeSidecarAndMirrorXMP(completion, snapshot: snapshot)
        #expect(result.failure != nil)
        #expect(!result.wroteXMPSidecar)
        #expect(try Data(contentsOf: jsonURL(folder)) == jsonBefore)
        #expect(try Data(contentsOf: image.deletingPathExtension().appendingPathExtension("xmp")) == xmpBefore)
        #expect(service.loadSidecar(for: image, in: folder)?.pendingChanges == true)
    }

    @Test("Completion never clears pending before XMP success and reports later JSON failure", arguments: [false, true])
    func completionPartialFailure(afterXMP: Bool) async throws {
        let folder = try root()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("photo.JPG")
        let service = MetadataSidecarService()
        let draft = MetadataSidecar(sourceFile: "photo.JPG", pendingChanges: true, metadata: .init(title: "B"), imageMetadataSnapshot: .init(title: "A"))
        try service.saveSidecar(draft, for: image, in: folder)
        let snapshot = try await service.captureWriteCompletionSnapshot(for: image, in: folder, expectedSidecar: draft, expectedTechnicalMetadata: nil)
        var completion = draft
        completion.pendingChanges = false
        completion.imageMetadataSnapshot = draft.metadata
        let before = try Data(contentsOf: jsonURL(folder))
        let result = await service.completeSidecarAndMirrorXMP(completion, snapshot: snapshot,
            beforeXMPCommit: { if !afterXMP { throw CocoaError(.fileWriteUnknown) } },
            beforeJSONCommit: { if afterXMP { throw CocoaError(.fileWriteUnknown) } })
        #expect(result.failure?.stage == (afterXMP ? .metadataSidecar : .xmpSidecar))
        #expect(result.wroteXMPSidecar == afterXMP)
        #expect(try Data(contentsOf: jsonURL(folder)) == before)
        #expect(service.loadSidecar(for: image, in: folder)?.pendingChanges == true)
    }

    @Test("Explicit technical completion carries Develop intent without a fake editorial delta")
    func technicalCompletion() async throws {
        let folder = try root()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("photo.JPG")
        let service = MetadataSidecarService()
        let draft = MetadataSidecar(sourceFile: "photo.JPG", pendingChanges: true, metadata: .init(title: "A"), imageMetadataSnapshot: nil)
        try service.saveSidecar(draft, for: image, in: folder)
        var existing = draft.metadata
        existing.exifOrientation = 8
        try XMPSidecarService().saveSidecar(metadata: existing, for: image)
        let snapshot = try await service.captureWriteCompletionSnapshot(for: image, in: folder, expectedSidecar: draft, expectedTechnicalMetadata: existing)
        var technical = draft
        var crs = CameraRawSettings()
        crs.exposure2012 = 2.0
        technical.metadata.cameraRaw = crs
        technical.metadata.exifOrientation = 3
        let result = await service.completeSidecarAndMirrorXMP(technical, snapshot: snapshot, replaceDevelopSettings: true)
        #expect(result.completed)
        #expect(result.installedSidecar?.pendingChanges == true)
        #expect(result.installedSidecar?.imageMetadataSnapshot == nil)
        #expect(result.installedSidecar?.history.isEmpty == true)
        let xmp = try #require(XMPSidecarService().loadSidecar(for: image))
        #expect(xmp.cameraRaw?.exposure2012 == 2.0)
        #expect(xmp.exifOrientation == 8)
    }

    @Test("An embedded-only completion with no XMP has an explicit successful skip")
    func skippedMirrorCompletion() async throws {
        let folder = try root()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("photo.JPG")
        let service = MetadataSidecarService()
        let snapshot = try await service.captureWriteCompletionSnapshot(for: image, in: folder, expectedSidecar: nil, expectedTechnicalMetadata: nil)
        let completion = MetadataSidecar(sourceFile: "photo.JPG", pendingChanges: false, metadata: .init(title: "A"), imageMetadataSnapshot: .init(title: "A"))
        let result = await service.completeSidecarAndMirrorXMP(completion, snapshot: snapshot, mirrorOnlyIfExisting: true)
        #expect(result.completed)
        #expect(result.skippedXMPSidecar)
        #expect(!result.wroteXMPSidecar)
        #expect(result.installedSidecar?.pendingChanges == false)
    }
}

extension MetadataReplayIntentTests {
    @Test("An external JSON edit at the mirror boundary is reported without stale XMP installation")
    func externalWriteBeforeMirror() async throws {
        let folder = try root()
        defer { try? FileManager.default.removeItem(at: folder) }
        let service = MetadataSidecarService()
        let replay = request(in: folder, baseline: nil, edited: .init(title: "B"))
        let xmp = XMPSidecarService()
        try xmp.saveSidecar(metadata: .init(title: "A"), for: replay.imageURL)
        let xmpURL = xmp.sidecarURL(for: replay.imageURL)
        let before = try Data(contentsOf: xmpURL)
        let result = await service.replayHistoryAndMirrorXMP(replay, beforeXMPCommit: {
            var newer = try #require(service.loadSidecar(for: replay.imageURL, in: folder))
            newer.metadata.credit = "Outside writer"
            try service.saveSidecar(newer, for: replay.imageURL, in: folder)
        })
        #expect(result.failure?.stage == .xmpSidecar)
        #expect(!result.wroteXMPSidecar)
        #expect(try Data(contentsOf: xmpURL) == before)
        let retry = await service.replayHistoryAndMirrorXMP(replay)
        #expect(retry.completed)
        #expect(xmp.loadSidecar(for: replay.imageURL)?.credit == "Outside writer")
    }

    @Test("Completion rejects an independently changed XMP revision before clearing pending")
    func completionXMPConflict() async throws {
        let folder = try root()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("photo.JPG")
        let service = MetadataSidecarService()
        let draft = MetadataSidecar(sourceFile: "photo.JPG", pendingChanges: true, metadata: .init(title: "B"))
        try service.saveSidecar(draft, for: image, in: folder)
        let xmp = XMPSidecarService()
        try xmp.saveSidecar(metadata: draft.metadata, for: image)
        let snapshot = try await service.captureWriteCompletionSnapshot(for: image, in: folder, expectedSidecar: draft, expectedTechnicalMetadata: nil)
        var changed = draft.metadata
        changed.exifOrientation = 6
        try xmp.saveSidecar(metadata: changed, for: image)
        let before = try Data(contentsOf: xmp.sidecarURL(for: image))
        var completion = draft
        completion.pendingChanges = false
        let result = await service.completeSidecarAndMirrorXMP(completion, snapshot: snapshot)
        #expect(result.failure != nil)
        #expect(!result.wroteXMPSidecar)
        #expect(try Data(contentsOf: xmp.sidecarURL(for: image)) == before)
        #expect(service.loadSidecar(for: image, in: folder)?.pendingChanges == true)
    }
}

@Suite("Voice-memo transcript sidecar extension")
struct VoiceMemoTranscriptSidecarTests {
    @Test("legacy approval markers load but are removed on the next transcript save", arguments: [false, true])
    func legacyApprovalRemoval(hasMarker: Bool) async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("photo.JPG")
        let service = MetadataSidecarService()
        let transcript = record(reviewedText: "Saved text")
        _ = try await service.saveVoiceMemoTranscriptSerialized(transcript, for: image, in: folder)
        let carrier = jsonURL(for: image)
        var graph = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: carrier)) as? [String: Any])
        var legacy = try #require(graph[MetadataSidecarService.voiceMemoTranscriptFieldName] as? [String: Any])
        if hasMarker { legacy["approvedAt"] = "2026-10-02T20:00:00Z" }
        legacy["futureField"] = "preserve"
        graph[MetadataSidecarService.voiceMemoTranscriptFieldName] = legacy
        try JSONSerialization.data(withJSONObject: graph).write(to: carrier, options: .atomic)
        #expect(try service.loadVoiceMemoTranscript(for: image, in: folder) == transcript)
        _ = try await service.saveVoiceMemoTranscriptSerialized(transcript, for: image, in: folder)
        let savedGraph = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: carrier)) as? [String: Any])
        let saved = try #require(savedGraph[MetadataSidecarService.voiceMemoTranscriptFieldName] as? [String: Any])
        #expect(saved["approvedAt"] == nil)
        #expect(saved["futureField"] as? String == "preserve")
    }

    @Test("review state round-trips without erasing editorial or unknown extension fields")
    func roundTripAndOpaquePreservation() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("photo.JPG")
        let service = MetadataSidecarService()
        try service.saveSidecar(
            MetadataSidecar(
                sourceFile: image.lastPathComponent,
                pendingChanges: true,
                metadata: IPTCMetadata(title: "Editorial title")
            ),
            for: image,
            in: folder
        )
        let editorialBefore = try #require(service.loadSidecar(for: image, in: folder))
        let original = record(reviewedText: "First review")
        _ = try await service.saveVoiceMemoTranscriptSerialized(original, for: image, in: folder)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        #expect(try encoder.encode(service.loadSidecar(for: image, in: folder)) == encoder.encode(Optional(editorialBefore)))

        let carrier = jsonURL(for: image)
        var graph = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: carrier)) as? [String: Any]
        )
        var transcript = try #require(graph[MetadataSidecarService.voiceMemoTranscriptFieldName] as? [String: Any])
        transcript["futureNestedField"] = ["keep": true]
        graph[MetadataSidecarService.voiceMemoTranscriptFieldName] = transcript
        graph["futureTopLevelField"] = "keep"
        try JSONSerialization.data(withJSONObject: graph).write(to: carrier, options: .atomic)

        var approved = record(reviewedText: "Human-reviewed text")
        let saved = try await service.saveVoiceMemoTranscriptSerialized(approved, for: image, in: folder)

        #expect(saved == approved)
        #expect(try service.loadVoiceMemoTranscript(for: image, in: folder) == approved)
        #expect(service.loadSidecar(for: image, in: folder)?.metadata.title == "Editorial title")
        let result = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: carrier)) as? [String: Any]
        )
        #expect(result["futureTopLevelField"] as? String == "keep")
        let savedTranscript = try #require(result[MetadataSidecarService.voiceMemoTranscriptFieldName] as? [String: Any])
        #expect((savedTranscript["futureNestedField"] as? [String: Bool])?["keep"] == true)
    }

    @Test("ordinary metadata save and cleanup retain reviewed transcript provenance")
    func ordinarySaveAndCleanup() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("photo.JPG")
        let service = MetadataSidecarService()
        var approved = record(reviewedText: "Approved transcript")
        _ = try await service.saveVoiceMemoTranscriptSerialized(approved, for: image, in: folder)

        let edited = try #require(service.loadSidecar(for: image, in: folder))
        var pending = edited
        pending.pendingChanges = true
        pending.metadata.title = "Written title"
        try service.saveSidecar(pending, for: image, in: folder)
        #expect(try service.loadVoiceMemoTranscript(for: image, in: folder) == approved)

        guard let pendingOnDisk = service.loadSidecar(for: image, in: folder) else {
            Issue.record("Expected the pending editorial sidecar")
            return
        }
        let snapshot = try await service.captureWriteCleanupSnapshot(
            for: image,
            in: folder,
            expected: pendingOnDisk
        )
        #expect(try await service.deleteSidecarAfterWriteSerialized(snapshot))
        #expect(try service.loadVoiceMemoTranscript(for: image, in: folder) == approved)
        #expect(service.loadSidecar(for: image, in: folder)?.pendingChanges == false)
        #expect(try await !service.deleteUnneededSidecarSerialized(for: image, in: folder))
        #expect(try service.loadVoiceMemoTranscript(for: image, in: folder) == approved)
    }

    @Test("fractional dates return the canonical verified ISO-8601 record")
    func fractionalDateReadBack() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("photo.JPG")
        let service = MetadataSidecarService()
        var transcript = VoiceMemoTranscriptRecord(
            sourceImageFilename: "photo.JPG",
            sourceMemoFilename: "photo.WAV",
            memoByteCount: 42,
            memoSHA256: String(repeating: "a", count: 64),
            associationProfileIdentifier: "sony-test",
            localeIdentifier: "en-US",
            provider: "Apple on-device speech",
            providerModel: "System managed; exact version unavailable",
            generatedAt: Date(timeIntervalSince1970: 100.875),
            generatedText: "Generated transcript",
            reviewedText: "Human-reviewed text"
        )

        let saved = try await service.saveVoiceMemoTranscriptSerialized(
            transcript,
            for: image,
            in: folder
        )

        #expect(saved.generatedAt == Date(timeIntervalSince1970: 100))
        #expect(try service.loadVoiceMemoTranscript(for: image, in: folder) == saved)
    }

    @Test("copy and relocation carry the exact transcript extension")
    func copyAndRelocation() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = try makeFolder()
        defer { try? FileManager.default.removeItem(at: target) }
        let source = folder.appendingPathComponent("photo.JPG")
        let duplicate = folder.appendingPathComponent("copy.JPG")
        let moved = target.appendingPathComponent("renamed.JPG")
        let service = MetadataSidecarService()
        let transcript = record(reviewedText: "Portable review")
        _ = try await service.saveVoiceMemoTranscriptSerialized(transcript, for: source, in: folder)

        try service.copySidecarsPreservingOpaqueFields(
            for: source,
            to: duplicate,
            in: folder
        )
        #expect(try service.loadVoiceMemoTranscript(for: duplicate, in: folder) == transcript)
        try service.relocateSidecar(
            for: duplicate,
            to: moved,
            from: folder,
            to: target
        )
        #expect(try service.loadVoiceMemoTranscript(for: moved, in: target) == transcript)
    }

    @Test("Reset removes only the transcript and permits a new draft without changing editorial fields")
    func resetTranscriptPreservesEditorial() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("photo.JPG")
        let service = MetadataSidecarService()
        _ = try service.saveSidecar(MetadataSidecar(sourceFile: image.lastPathComponent,
            pendingChanges: true, metadata: IPTCMetadata(description: "Text already inserted")), for: image, in: folder)
        _ = try await service.saveVoiceMemoTranscriptSerialized(record(reviewedText: "Original"), for: image, in: folder)
        let carrier = jsonURL(for: image)
        var graph = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: carrier)) as? [String: Any])
        graph["futureTopLevel"] = ["preserved": true]
        try JSONSerialization.data(withJSONObject: graph).write(to: carrier, options: .atomic)
        let before = try Data(contentsOf: carrier)
        try await service.resetVoiceMemoTranscriptSerialized(for: image, in: folder)
        #expect(try service.loadVoiceMemoTranscript(for: image, in: folder) == nil)
        var expected = try #require(JSONSerialization.jsonObject(with: before) as? [String: Any])
        expected.removeValue(forKey: MetadataSidecarService.voiceMemoTranscriptFieldName)
        let after = try JSONSerialization.jsonObject(with: Data(contentsOf: carrier)) as? NSDictionary
        #expect(after == expected as NSDictionary)
        _ = try await service.saveVoiceMemoTranscriptSerialized(record(reviewedText: "New"),
            for: image, in: folder, createOnly: true)
        #expect(try service.loadVoiceMemoTranscript(for: image, in: folder)?.reviewedText == "New")
        #expect(service.loadSidecar(for: image, in: folder)?.metadata.description == "Text already inserted")
    }

    @Test("Reset refuses an external sidecar change without erasing it")
    func resetDetectsConcurrentChange() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("photo.JPG"), service = MetadataSidecarService()
        _ = try await service.saveVoiceMemoTranscriptSerialized(record(reviewedText: "Original"), for: image, in: folder)
        let carrier = jsonURL(for: image)
        await #expect(throws: VoiceMemoTranscriptionError.sourceChanged) {
            try await service.resetVoiceMemoTranscriptSerialized(for: image, in: folder, beforeCommit: {
                var object = try JSONSerialization.jsonObject(with: Data(contentsOf: carrier)) as! [String: Any]
                object["externalChange"] = "retained"
                try JSONSerialization.data(withJSONObject: object).write(to: carrier, options: .atomic)
            })
        }
        #expect(try service.loadVoiceMemoTranscript(for: image, in: folder)?.reviewedText == "Original")
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: carrier)) as? [String: Any]
        #expect(object?["externalChange"] as? String == "retained")
    }

    @Test("a newer nested transcript schema is left byte-for-byte read-only")
    func newerNestedSchema() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("photo.JPG")
        let service = MetadataSidecarService()
        let transcript = record(reviewedText: "Current")
        _ = try await service.saveVoiceMemoTranscriptSerialized(transcript, for: image, in: folder)
        let carrier = jsonURL(for: image)
        var graph = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: carrier)) as? [String: Any]
        )
        var nested = try #require(graph[MetadataSidecarService.voiceMemoTranscriptFieldName] as? [String: Any])
        nested["schemaVersion"] = VoiceMemoTranscriptRecord.currentSchemaVersion + 1
        nested["future"] = "untouched"
        graph[MetadataSidecarService.voiceMemoTranscriptFieldName] = nested
        let futureBytes = try JSONSerialization.data(withJSONObject: graph, options: [.prettyPrinted, .sortedKeys])
        try futureBytes.write(to: carrier, options: .atomic)

        #expect(throws: (any Error).self) {
            _ = try service.loadVoiceMemoTranscript(for: image, in: folder)
        }
        await #expect(throws: (any Error).self) {
            _ = try await service.saveVoiceMemoTranscriptSerialized(transcript, for: image, in: folder)
        }
        await #expect(throws: (any Error).self) {
            try await service.resetVoiceMemoTranscriptSerialized(for: image, in: folder)
        }
        #expect(try Data(contentsOf: carrier) == futureBytes)
    }

    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("VoiceMemoTranscriptSidecarTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func jsonURL(for image: URL) -> URL {
        image.deletingLastPathComponent()
            .appendingPathComponent(MetadataSidecarService.sidecarDirectoryName)
            .appendingPathComponent("\(image.lastPathComponent).meta.json")
    }

    private func record(reviewedText: String) -> VoiceMemoTranscriptRecord {
        VoiceMemoTranscriptRecord(
            sourceImageFilename: "photo.JPG",
            sourceMemoFilename: "photo.WAV",
            memoByteCount: 42,
            memoSHA256: String(repeating: "a", count: 64),
            associationProfileIdentifier: "sony-test",
            localeIdentifier: "en-US",
            provider: "Apple on-device speech",
            providerModel: "System managed; exact version unavailable",
            generatedAt: Date(timeIntervalSince1970: 100),
            generatedText: "Generated transcript",
            reviewedText: reviewedText
        )
    }
}

extension MetadataReplayIntentTests {
    @Test("Ordinary legacy-nil titles preserve the existing localized XMP title", arguments: [false, true])
    func legacyTitlePreserved(completion: Bool) async throws {
        let folder = try root()
        defer { try? FileManager.default.removeItem(at: folder) }
        let service = MetadataSidecarService()
        let image = folder.appendingPathComponent("photo.JPG")
        let xmp = XMPSidecarService()
        var original = IPTCMetadata(title: "A")
        original.localizedTitles = [.init(languageTag: "x-default", value: "Unmodeled legacy title"), .init(languageTag: "fr", value: "Titre conservé")]
        try xmp.saveSidecar(metadata: original, for: image)
        let result: MetadataSidecarPersistenceResult
        if completion {
            let snapshot = try await service.captureWriteCompletionSnapshot(for: image, in: folder, expectedSidecar: nil, expectedTechnicalMetadata: nil)
            let sidecar = MetadataSidecar(sourceFile: "photo.JPG", pendingChanges: false, metadata: .init(title: "B"))
            result = await service.completeSidecarAndMirrorXMP(sidecar, snapshot: snapshot)
        } else {
            result = await service.replayHistoryAndMirrorXMP(request(in: folder, baseline: nil, edited: .init(title: "B")))
        }
        #expect(result.completed)
        #expect(xmp.loadSidecar(for: image)?.localizedTitles == original.localizedTitles)
        #expect(xmp.loadSidecar(for: image)?.title == "B")
    }

    @Test("A post-mirror external XMP change prevents pending finalization", arguments: [false, true])
    func externalXMPBeforeJSON(technicalOnly: Bool) async throws {
        let folder = try root()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("photo.JPG")
        let service = MetadataSidecarService()
        let draft = MetadataSidecar(sourceFile: "photo.JPG", pendingChanges: true, metadata: .init(title: "B"), imageMetadataSnapshot: .init(title: "A"))
        try service.saveSidecar(draft, for: image, in: folder)
        let snapshot = try await service.captureWriteCompletionSnapshot(for: image, in: folder, expectedSidecar: draft, expectedTechnicalMetadata: nil)
        var completion = draft
        completion.pendingChanges = false
        completion.imageMetadataSnapshot = draft.metadata
        let jsonBefore = try Data(contentsOf: jsonURL(folder))
        let result = await service.completeSidecarAndMirrorXMP(completion, snapshot: snapshot, beforeJSONCommit: {
            var external = draft.metadata
            if technicalOnly { external.exifOrientation = 8 } else { external.title = "External title" }
            try XMPSidecarService().saveSidecar(metadata: external, for: image)
        })
        #expect(result.failure?.stage == .metadataSidecar)
        #expect(result.wroteXMPSidecar)
        #expect(!result.completed)
        #expect(try Data(contentsOf: jsonURL(folder)) == jsonBefore)
        let current = try #require(XMPSidecarService().loadSidecar(for: image))
        #expect(technicalOnly ? current.exifOrientation == 8 : current.title == "External title")
    }
}

extension MetadataReplayIntentTests {
    @Test("Technical changes before write admission cannot be adopted as the editor baseline")
    func technicalPreAdmissionConflict() async throws {
        let folder = try root()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("photo.JPG")
        let service = MetadataSidecarService()
        let draft = MetadataSidecar(sourceFile: "photo.JPG", pendingChanges: true, metadata: .init(title: "A"))
        try service.saveSidecar(draft, for: image, in: folder)
        var independent = draft.metadata
        independent.exifOrientation = 6
        try XMPSidecarService().saveSidecar(metadata: independent, for: image)
        let jsonBefore = try Data(contentsOf: jsonURL(folder))
        await #expect(throws: (any Error).self) {
            _ = try await service.captureWriteCompletionSnapshot(for: image, in: folder,
                expectedSidecar: draft, expectedTechnicalMetadata: nil)
        }
        #expect(try Data(contentsOf: jsonURL(folder)) == jsonBefore)
    }
}

extension MetadataReplayIntentTests {
    @Test("An existing empty-history draft discarded before first replay remains absent")
    func deletedBaselineBeforeFirstAttempt() async throws {
        let folder = try root()
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("photo.JPG")
        let service = MetadataSidecarService()
        let baseline = MetadataSidecar(sourceFile: "photo.JPG", pendingChanges: true, metadata: .init(title: "A"), history: [])
        try service.saveSidecar(baseline, for: image, in: folder)
        let replay = request(in: folder, baseline: baseline, edited: .init(title: "B"))
        try await service.deleteSidecarSerialized(for: image, in: folder)
        let result = await service.replayHistoryAndMirrorXMP(replay)
        #expect(result.failure != nil)
        #expect(!replay.receipt.hasCommitted)
        #expect(!FileManager.default.fileExists(atPath: jsonURL(folder).path))
        #expect(!FileManager.default.fileExists(atPath: XMPSidecarService().sidecarURL(for: image).path))
    }
}

@Suite("Browser metadata-batch sidecar reads")
struct BrowserBatchSidecarReadTests {
    private nonisolated final class ReadCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var urls: [URL] = []
        func record(_ url: URL) { lock.withLock { urls.append(url) } }
        var readURLs: [URL] { lock.withLock { urls } }
    }

    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("browser-batch-sidecars-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func pending(_ name: String, title: String) -> MetadataSidecar {
        MetadataSidecar(sourceFile: name, pendingChanges: true, metadata: IPTCMetadata(title: title),
            imageMetadataSnapshot: IPTCMetadata(title: "Original"), history: [])
    }

    @Test("a folder without .photo_metadata yields an authoritative empty result without per-photo reads")
    func missingDirectoryMeansNoSidecars() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let images = (0..<20).map { folder.appendingPathComponent("IMG_\($0).jpg") }
        let counter = ReadCounter()
        let result = await MetadataSidecarService().loadSidecarsForBrowserBatch(
            images, in: folder, beforeRead: { counter.record($0) })
        #expect(result.isEmpty)
        #expect(counter.readURLs.isEmpty)
    }

    @Test("only listed carriers are read; a missing entry means no sidecar")
    func onlyListedCarriersAreRead() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let images = ["a.jpg", "b.jpg", "c.CR3", "d.jpg"].map { folder.appendingPathComponent($0) }
        let service = MetadataSidecarService()
        try service.saveSidecar(pending("a.jpg", title: "A"), for: images[0], in: folder)
        try service.saveSidecar(pending("c.CR3", title: "C"), for: images[2], in: folder)

        let counter = ReadCounter()
        let result = await service.loadSidecarsForBrowserBatch(images, in: folder, beforeRead: { counter.record($0) })
        #expect(Set(result.keys) == [images[0], images[2]])
        #expect(result[images[0]]?.metadata.title == "A")
        #expect(result[images[2]]?.metadata.title == "C")
        #expect(Set(counter.readURLs) == [images[0], images[2]])
        // Identical to the per-photo answer for every requested URL.
        for image in images {
            #expect(result[image]?.metadata.title == service.loadSidecar(for: image, in: folder)?.metadata.title)
        }
    }

    @Test("cached records are reused, sidecars written after the cache are read, deleted ones vanish")
    func cacheStaysAuthoritativeAcrossWrites() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let images = ["a.jpg", "b.jpg", "c.jpg"].map { folder.appendingPathComponent($0) }
        let service = MetadataSidecarService()
        try service.saveSidecar(pending("a.jpg", title: "A"), for: images[0], in: folder)
        try service.saveSidecar(pending("b.jpg", title: "B"), for: images[1], in: folder)
        let cache = await service.loadAllSidecars(in: folder)
        #expect(Set(cache.keys) == [images[0], images[1]])

        // After the cache was built: c gains a sidecar, b's is deleted.
        try service.saveSidecar(pending("c.jpg", title: "C new"), for: images[2], in: folder)
        try service.deleteSidecar(for: images[1], in: folder)

        let counter = ReadCounter()
        let result = await service.loadSidecarsForBrowserBatch(
            images, in: folder, reusing: cache, beforeRead: { counter.record($0) })
        #expect(result[images[0]]?.metadata.title == "A")
        #expect(result[images[1]] == nil)
        #expect(result[images[2]]?.metadata.title == "C new")
        // Only the newly written carrier needed a disk read.
        #expect(counter.readURLs == [images[2]])
    }
}
