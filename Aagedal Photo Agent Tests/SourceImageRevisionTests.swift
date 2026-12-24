import Foundation
import os
import AVFoundation
import SwiftMediaMetadata
import Testing
@testable import Aagedal_Photo_Agent

@Suite("Source image revision")
struct SourceImageRevisionTests {
    @Test("capture streams an exact SHA-256 revision with source facts")
    func capturesExactRevision() async throws {
        let fixture = try TemporaryFixture(contents: Data("abc".utf8), extension: "jpg")
        defer { fixture.remove() }

        let revision = try await SourceImageRevision.capture(
            at: fixture.fileURL,
            pixelWidth: 42,
            pixelHeight: 24,
            exifOrientation: 6
        )

        #expect(revision.canonicalURL == fixture.fileURL.standardizedFileURL)
        #expect(revision.filenameAtCreation == fixture.fileURL.lastPathComponent)
        #expect(revision.byteCount == 3)
        #expect(revision.pixelWidth == 42)
        #expect(revision.pixelHeight == 24)
        #expect(revision.exifOrientation == 6)
        #expect(revision.sha256 == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(revision.sha256.count == 64)
        #expect(revision.hashCompletedAt >= revision.contentModificationDate)
    }

    @Test("capture resolves symbolic links to the canonical source URL")
    func resolvesSymbolicLink() async throws {
        let fixture = try TemporaryFixture(contents: Data("source".utf8), extension: "raw")
        defer { fixture.remove() }
        let linkURL = fixture.directoryURL.appendingPathComponent("linked.raw")
        try FileManager.default.createSymbolicLink(
            at: linkURL,
            withDestinationURL: fixture.fileURL
        )

        let revision = try await SourceImageRevision.capture(at: linkURL)

        #expect(revision.canonicalURL == fixture.fileURL.standardizedFileURL)
        #expect(revision.filenameAtCreation == fixture.fileURL.lastPathComponent)
    }

    @Test("revision survives JSON round-trip without weakening identity")
    func codableRoundTrip() async throws {
        let fixture = try TemporaryFixture(contents: Data("round trip".utf8))
        defer { fixture.remove() }
        let original = try await SourceImageRevision.capture(at: fixture.fileURL)

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(SourceImageRevision.self, from: data)

        #expect(decoded == original)
        #expect(decoded.relationship(to: original) == .exactRevision)
    }

    @Test("content hash is authoritative across moves and copies")
    func exactRevisionAcrossDifferentFiles() async throws {
        let first = try TemporaryFixture(contents: Data("same bytes".utf8))
        let second = try TemporaryFixture(contents: Data("same bytes".utf8))
        defer {
            first.remove()
            second.remove()
        }

        let firstRevision = try await SourceImageRevision.capture(at: first.fileURL)
        let secondRevision = try await SourceImageRevision.capture(at: second.fileURL)

        #expect(firstRevision.canonicalURL != secondRevision.canonicalURL)
        #expect(firstRevision.relationship(to: secondRevision) == .exactRevision)
    }

    @Test("same path with different bytes is marked changed")
    func detectsChangedSourceAtSamePath() async throws {
        let fixture = try TemporaryFixture(contents: Data("before".utf8))
        defer { fixture.remove() }
        let before = try await SourceImageRevision.capture(at: fixture.fileURL)

        try Data("after, with a different size".utf8).write(to: fixture.fileURL)
        let after = try await SourceImageRevision.capture(at: fixture.fileURL)

        #expect(before.relationship(to: after) == .sameFileChanged)
        #expect(before.sha256 != after.sha256)
    }

    @Test("directory capture fails before hashing")
    func rejectsDirectories() async throws {
        let fixture = try TemporaryFixture(contents: Data())
        defer { fixture.remove() }

        await #expect(throws: SourceImageRevisionError.notARegularFile) {
            try await SourceImageRevision.capture(at: fixture.directoryURL)
        }
    }

    @Test("a pre-cancelled hash exits before file I/O")
    func hashHonorsPreCancellation() async throws {
        let fixture = try TemporaryFixture(contents: Data("cancel".utf8))
        defer { fixture.remove() }

        let task = Task {
            // Give the test a deterministic point at which to mark this task cancelled,
            // then call the hasher itself so its entry check is what throws.
            await Task.yield()
            return try await HashStream.hashFile(at: fixture.fileURL)
        }
        task.cancel()

        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
    }

    @Test("revision stat and hash primitives leave the main actor")
    @MainActor
    func capturePrimitivesRunOffMainActor() async throws {
        let probe = SourceRevisionCaptureProbe()
        let source = URL(fileURLWithPath: "/virtual/source.jpg")
        let service = SourceImageRevisionCaptureService(io: probe.io)

        let revision = try await service.capture(
            at: source,
            pixelWidth: 40,
            pixelHeight: 30,
            exifOrientation: 6
        )

        #expect(revision.canonicalURL == source.standardizedFileURL)
        #expect(revision.byteCount == 12)
        #expect(revision.pixelWidth == 40)
        #expect(revision.pixelHeight == 30)
        #expect(revision.exifOrientation == 6)
        #expect(revision.sha256 == String(repeating: "ab", count: 32))
        #expect(probe.snapshotURLs == [source.standardizedFileURL, source.standardizedFileURL])
        #expect(probe.hashURLs == [source.standardizedFileURL])
        #expect(!probe.ranOnMainThread)
    }

    @Test("revision captures retain task context on the Dispatch filesystem worker")
    @MainActor
    func captureUsesDispatchExecutor() async throws {
        let queue = DispatchSerialQueue(label: "test.source-revision.filesystem")
        let source = URL(fileURLWithPath: "/virtual/worker.jpg")
        let check: @Sendable () -> Void = {
            #expect(queue.isIsolatingCurrentContext() == true)
            #expect(!Thread.isMainThread)
            #expect(SourceRevisionExecutorContext.marker == source)
        }
        let io = SourceImageRevisionCaptureIO(
            canonicalURL: { check(); return $0 },
            snapshot: { _ in
                check()
                return .init(isRegularFile: true, byteCount: 12,
                             contentModificationDate: Date(timeIntervalSince1970: 0),
                             fileResourceIdentifier: nil)
            },
            hash: { _ in check(); return Data(repeating: 0xab, count: 32) },
            now: { check(); return Date() }
        )
        let service = SourceImageRevisionCaptureService(io: io, filesystemQueue: queue)
        let revision = try await SourceRevisionExecutorContext.$marker.withValue(source) {
            try await service.capture(at: source)
        }
        #expect(revision.sha256 == String(repeating: "ab", count: 32))
    }

    @Test("capture cancellation after a non-preemptible stat stops before hashing")
    func captureCancellationAfterStat() async throws {
        let probe = SourceRevisionCaptureProbe(blockFirstSnapshot: true)
        let service = SourceImageRevisionCaptureService(io: probe.io)
        let task = Task {
            try await service.capture(at: URL(fileURLWithPath: "/virtual/cancelled.jpg"))
        }
        #expect(await probe.waitUntilFirstSnapshotStarts())
        task.cancel()
        probe.releaseFirstSnapshot()

        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
        #expect(probe.snapshotURLs.count == 1)
        #expect(probe.hashURLs.isEmpty)
    }

    @Test("overlapping revision captures remain one serialized transaction")
    func capturesAreSerialized() async throws {
        let probe = SourceRevisionCaptureProbe(blockFirstSnapshot: true)
        let service = SourceImageRevisionCaptureService(io: probe.io)
        let firstURL = URL(fileURLWithPath: "/virtual/first.jpg").standardizedFileURL
        let secondURL = URL(fileURLWithPath: "/virtual/second.jpg").standardizedFileURL
        let first = Task { try await service.capture(at: firstURL) }
        #expect(await probe.waitUntilFirstSnapshotStarts())
        let second = Task { try await service.capture(at: secondURL) }
        await Task.yield()
        probe.releaseFirstSnapshot()

        _ = try await first.value
        _ = try await second.value

        #expect(probe.snapshotURLs == [firstURL, firstURL, secondURL, secondURL])
        #expect(probe.hashURLs == [firstURL, secondURL])
    }

    @Test("an unchanged file reuses its memoized digest without re-reading bytes")
    func unchangedFileHitsDigestCache() async throws {
        let fixture = try TemporaryFixture(contents: Data("abc".utf8), extension: "jpg")
        defer { fixture.remove() }
        let counter = HashCallCounter()
        let service = SourceImageRevisionCaptureService(io: counter.io)

        let first = try await service.capture(at: fixture.fileURL)
        let second = try await service.capture(at: fixture.fileURL, pixelWidth: 7)

        #expect(counter.count == 1)
        #expect(first.sha256 == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(second.sha256 == first.sha256)
        #expect(second.pixelWidth == 7)
        #expect(second.relationship(to: first) == .exactRevision)
    }

    @Test("a file written moments ago is re-hashed until its timestamps settle")
    func freshlyWrittenFileIsNotCached() async throws {
        let fixture = try TemporaryFixture(contents: Data("abc".utf8), extension: "jpg")
        defer { fixture.remove() }
        let counter = HashCallCounter(clockOffset: 0)
        let service = SourceImageRevisionCaptureService(io: counter.io)

        _ = try await service.capture(at: fixture.fileURL)
        _ = try await service.capture(at: fixture.fileURL)

        #expect(counter.count == 2)
    }

    @Test("same-size in-place rewrite with a restored mtime misses the digest cache")
    func restoredModificationDateStillMisses() async throws {
        let fixture = try TemporaryFixture(contents: Data("aaaa".utf8), extension: "jpg")
        defer { fixture.remove() }
        let counter = HashCallCounter()
        let service = SourceImageRevisionCaptureService(io: counter.io)
        let before = try await service.capture(at: fixture.fileURL)
        // Restore the exact nanosecond mtime the way `touch -r`/rsync would.
        var original = stat()
        #expect(stat(fixture.fileURL.path, &original) == 0)

        let handle = try FileHandle(forWritingTo: fixture.fileURL)
        try handle.write(contentsOf: Data("bbbb".utf8))
        try handle.close()
        var times = [original.st_atimespec, original.st_mtimespec]
        #expect(utimensat(AT_FDCWD, fixture.fileURL.path, &times, 0) == 0)
        let after = try await service.capture(at: fixture.fileURL)

        #expect(after.byteCount == before.byteCount)
        #expect(after.contentModificationDate == before.contentModificationDate)
        #expect(after.fileResourceIdentifier == before.fileResourceIdentifier)
        #expect(counter.count == 2)
        #expect(after.sha256 != before.sha256)
        #expect(before.relationship(to: after) == .sameFileChanged)
    }

    @Test("FAT/exFAT volumes never store or serve cached digests; other volumes do",
          arguments: [("exfat", 2), ("msdos", 2), ("apfs", 1), ("smbfs", 1)])
    func volumeTypeGatesDigestCache(fileSystemType: String, expectedHashes: Int) async throws {
        let fixture = try TemporaryFixture(contents: Data("abc".utf8), extension: "jpg")
        defer { fixture.remove() }
        let counter = HashCallCounter()
        let probes = OSAllocatedUnfairLock(initialState: 0)
        let policy = SourceImageRevisionVolumeCachePolicy(probe: .init(
            device: { _ in 1 },
            fileSystemType: { _ in
                probes.withLock { $0 += 1 }
                return fileSystemType
            }))
        let service = SourceImageRevisionCaptureService(io: counter.io, volumePolicy: policy)

        _ = try await service.capture(at: fixture.fileURL)
        _ = try await service.capture(at: fixture.fileURL)

        #expect(counter.count == expectedHashes)
        // The volume type is probed once per device, not per capture.
        #expect(probes.withLock { $0 } == 1)
    }

    @Test("digest cache evicts least-recently-used entries beyond its bound")
    func digestCacheIsBounded() async throws {
        let first = try TemporaryFixture(contents: Data("one".utf8))
        let second = try TemporaryFixture(contents: Data("two".utf8))
        defer {
            first.remove()
            second.remove()
        }
        let counter = HashCallCounter()
        let service = SourceImageRevisionCaptureService(io: counter.io, digestCacheCapacity: 1)

        _ = try await service.capture(at: first.fileURL)
        _ = try await service.capture(at: second.fileURL)
        _ = try await service.capture(at: second.fileURL)
        #expect(counter.count == 2)
        _ = try await service.capture(at: first.fileURL)
        #expect(counter.count == 3)
    }
}

/// Real filesystem primitives with a counted hash, proving when bytes are actually read.
nonisolated private final class HashCallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    /// Seconds the service clock runs ahead of the file timestamps. Fixtures are written just
    /// before capture, so caching tests move the clock past the cache's settle interval.
    private let clockOffset: TimeInterval

    init(clockOffset: TimeInterval = 10) {
        self.clockOffset = clockOffset
    }

    var count: Int { lock.withLock { calls } }

    var io: SourceImageRevisionCaptureIO {
        let system = SourceImageRevisionCaptureIO.system
        return SourceImageRevisionCaptureIO(
            canonicalURL: system.canonicalURL,
            snapshot: system.snapshot,
            hash: { [self] url in
                lock.withLock { calls += 1 }
                return try system.hash(url)
            },
            now: { [clockOffset] in system.now().addingTimeInterval(clockOffset) }
        )
    }
}

@Suite("File system offline availability")
struct FileSystemOfflineAvailabilityTests {
    @Test("photo-only scans never probe or request downloads for unrelated entries")
    func skipsUnrelatedAvailabilityProbes() async throws {
        let fixture = try OfflineFileFixture()
        defer { fixture.remove() }
        let photo = try fixture.write("photo.jpg", contents: "photo")
        _ = try fixture.write("notes.txt", contents: "notes")
        _ = try fixture.write("video.mov", contents: "video")
        _ = try fixture.write("memo.wav", contents: "memo")
        let probes = DownloadRequestProbe()
        let downloads = DownloadRequestProbe()
        let service = FileSystemService(isLocallyAvailable: { url in
            probes.record(url)
            return url == fixture.directoryURL
        }, requestDownload: { downloads.record($0) })
        let result = try await service.scanFolderWithStatus(at: fixture.directoryURL)
        #expect(Set(probes.urls.map(\.standardizedFileURL)) == Set([fixture.directoryURL, photo].map(\.standardizedFileURL)))
        #expect(downloads.urls.map(\.standardizedFileURL) == [photo.standardizedFileURL])
        #expect(result.deferredICloudItemCount == 1)
        #expect(result.files.map(\.filename) == ["photo.jpg"])
    }

    @Test("an offline iCloud item is deferred and its download is requested")
    func defersOfflineItem() async throws {
        let fixture = try OfflineFileFixture()
        defer { fixture.remove() }
        let onlineURL = try fixture.write("online.jpg", contents: "online")
        let offlineURL = try fixture.write("offline.jpg", contents: "offline")
        let requests = DownloadRequestProbe()
        let service = FileSystemService(
            isLocallyAvailable: {
                $0.standardizedFileURL != offlineURL.standardizedFileURL
            },
            requestDownload: { requests.record($0) }
        )

        let result = try await service.scanFolderWithStatus(at: fixture.directoryURL)

        #expect(result.deferredICloudItemCount == 1)
        #expect(result.files.count == 2)
        #expect(
            result.files.first(where: {
                $0.url.standardizedFileURL == onlineURL.standardizedFileURL
            })?.isICloudDownloadPending == false
        )
        #expect(
            result.files.first(where: {
                $0.url.standardizedFileURL == offlineURL.standardizedFileURL
            })?.isICloudDownloadPending == true
        )
        #expect(requests.urls.map(\.standardizedFileURL) == [offlineURL.standardizedFileURL])
    }

    @Test("an offline iCloud folder returns a deferred result without enumeration")
    func defersOfflineRoot() async throws {
        let fixture = try OfflineFileFixture()
        defer { fixture.remove() }
        _ = try fixture.write("unseen.jpg", contents: "unseen")
        let requests = DownloadRequestProbe()
        let service = FileSystemService(
            isLocallyAvailable: { _ in false },
            requestDownload: { requests.record($0) }
        )

        let result = try await service.scanFolderWithStatus(at: fixture.directoryURL)

        #expect(result.files.isEmpty)
        #expect(result.deferredICloudItemCount == 1)
        #expect(requests.urls == [fixture.directoryURL])
    }

    @Test("scan resolves XMP sidecar dates from its listing exactly like a per-file stat")
    func scanSidecarDatesMatchPerFileStat() async throws {
        let fixture = try OfflineFileFixture()
        defer { fixture.remove() }
        let paired = try fixture.write("paired.jpg", contents: "photo")
        let sidecar = try fixture.write("paired.xmp", contents: "<x/>")
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: sidecar.path)
        _ = try fixture.write("raw.cr3", contents: "raw")
        _ = try fixture.write("RAW.XMP", contents: "<x/>")
        _ = try fixture.write("lonely.jpg", contents: "photo")

        let result = try await FileSystemService().scanFolderWithStatus(at: fixture.directoryURL)

        #expect(result.files.count == 3)
        for file in result.files {
            #expect(file.sidecarModified == ImageFile.sidecarModificationDate(for: file.url), "\(file.filename)")
        }
        let byName = Dictionary(uniqueKeysWithValues: result.files.map { ($0.filename, $0) })
        #expect(byName[paired.lastPathComponent]?.sidecarModified == Date(timeIntervalSince1970: 1_700_000_000))
        #expect(byName["lonely.jpg"]?.sidecarModified == nil)
    }
}

@Suite("Serialized file system service")
struct SerializedFileSystemServiceTests {
    @Test("media visibility includes videos and Photoshop documents without admitting unrelated files")
    func mediaVisibility() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for name in ["photo.jpg", "layered.psd", "retouch.PSD", "giant.psb", "clip.MOV", "clip.mp4", "notes.txt", "memo.wav"] {
            try Data().write(to: directory.appendingPathComponent(name))
        }
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("folder.mov"), withIntermediateDirectories: false)
        let service = FileSystemService()
        let photos = try await service.scanFolderWithStatus(at: directory)
        let media = try await service.scanFolderWithStatus(at: directory, includeMedia: true)
        let all = try await service.scanFolderWithStatus(at: directory, includeAllFiles: true)
        #expect(Set(photos.files.map(\.filename)) == ["photo.jpg"])
        #expect(Set(media.files.map(\.filename)) == ["photo.jpg", "layered.psd", "retouch.PSD", "giant.psb", "clip.MOV", "clip.mp4"])
        #expect(Set(all.files.map(\.filename)) == ["photo.jpg", "layered.psd", "retouch.PSD", "giant.psb", "clip.MOV", "clip.mp4", "notes.txt"])
    }

    @Test("folder mutations return immutable committed results")
    func folderMutationResults() async throws {
        let fixture = try OfflineFileFixture()
        defer { fixture.remove() }
        let service = FileSystemService()
        let createdURL = fixture.directoryURL.appendingPathComponent("Zulu", isDirectory: true)
        let renamedURL = fixture.directoryURL.appendingPathComponent("Alpha", isDirectory: true)
        let destinationURL = fixture.directoryURL.appendingPathComponent("Destination", isDirectory: true)
        try FileManager.default.createDirectory(at: destinationURL, withIntermediateDirectories: false)

        let created = try await service.createFolder(at: createdURL)
        #expect(created.kind == .create)
        #expect(created.sourceURL == nil)
        #expect(created.resultingURL == createdURL)
        #expect(created.cancellationRequestedAfterCommit == false)

        let renamed = try await service.renameFolder(at: createdURL, to: renamedURL)
        #expect(renamed.kind == .rename)
        #expect(renamed.sourceURL == createdURL)
        #expect(renamed.resultingURL == renamedURL)

        let movedURL = destinationURL.appendingPathComponent("Alpha", isDirectory: true)
        let moved = try await service.moveFolder(from: renamedURL, to: movedURL)
        #expect(moved.kind == .move)
        #expect(moved.sourceURL == renamedURL)
        #expect(moved.resultingURL == movedURL)
        #expect(FileManager.default.fileExists(atPath: movedURL.path))
    }

    @Test("listing is sorted and excludes packages and ordinary files")
    func listsSubfolders() async throws {
        let fixture = try OfflineFileFixture()
        defer { fixture.remove() }
        let service = FileSystemService()
        for name in ["Zulu", "Alpha"] {
            try FileManager.default.createDirectory(
                at: fixture.directoryURL.appendingPathComponent(name, isDirectory: true),
                withIntermediateDirectories: false
            )
        }
        try FileManager.default.createDirectory(
            at: fixture.directoryURL.appendingPathComponent("Ignored.app", isDirectory: true),
            withIntermediateDirectories: false
        )
        _ = try fixture.write("ordinary.txt", contents: "file")

        let listed = try await service.listSubfolders(at: fixture.directoryURL)

        #expect(listed.map(\.lastPathComponent) == ["Alpha", "Zulu"])
    }

    @Test("supported URL snapshot is filtered, non-recursive, and name-sorted")
    func supportedFilesSnapshot() async throws {
        let fixture = try OfflineFileFixture()
        defer { fixture.remove() }
        let nestedFolder = fixture.directoryURL.appendingPathComponent("Nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedFolder, withIntermediateDirectories: false)
        _ = try fixture.write("zulu.jpeg", contents: "image")
        _ = try fixture.write("Alpha.RAF", contents: "raw")
        _ = try fixture.write("notes.txt", contents: "ordinary")
        _ = try fixture.write(".hidden.jpg", contents: "hidden")
        try Data("nested".utf8).write(to: nestedFolder.appendingPathComponent("nested.jpg"))
        try FileManager.default.createDirectory(
            at: fixture.directoryURL.appendingPathComponent("not-a-file.jpg", isDirectory: true),
            withIntermediateDirectories: false
        )

        let snapshot = try await FileSystemService().supportedFilesSnapshot(at: fixture.directoryURL)

        #expect(snapshot.map(\.lastPathComponent) == ["Alpha.RAF", "zulu.jpeg"])
    }

    @Test("supported URL snapshot honors pre-cancellation")
    func supportedFilesSnapshotHonorsPreCancellation() async throws {
        let fixture = try OfflineFileFixture()
        defer { fixture.remove() }
        _ = try fixture.write("photo.jpg", contents: "image")
        let service = FileSystemService()
        let task = Task {
            await Task.yield()
            return try await service.supportedFilesSnapshot(at: fixture.directoryURL)
        }
        task.cancel()

        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
    }

    @Test("supported URL enumeration crosses off the main actor")
    @MainActor
    func supportedFilesSnapshotRunsOffMain() async throws {
        let fixture = try OfflineFileFixture()
        defer { fixture.remove() }
        _ = try fixture.write("photo.jpg", contents: "image")
        let probe = DirectoryEnumerationThreadProbe()
        let service = FileSystemService(supportedFilesContents: probe.contents)

        let snapshot = try await service.supportedFilesSnapshot(at: fixture.directoryURL)

        #expect(snapshot.map(\.lastPathComponent) == ["photo.jpg"])
        #expect(!probe.ranOnMainThread)
    }

    @Test("drop source snapshot freezes directories, files, and missing URLs in input order")
    func dropSourceSnapshot() async throws {
        let directory = URL(fileURLWithPath: "/virtual/folder", isDirectory: true)
        let file = URL(fileURLWithPath: "/virtual/photo.jpg")
        let missing = URL(fileURLWithPath: "/virtual/missing.jpg")
        let kinds: [URL: FileSystemService.DropSourceKind] = [
            directory: .directory,
            file: .regularFile,
            missing: .missing,
        ]
        let service = FileSystemService(classifyDropSource: { kinds[$0] ?? .missing })

        let snapshot = try await service.dropSourceSnapshot(for: [file, missing, directory])

        #expect(snapshot.directories == [directory])
        #expect(snapshot.regularFiles == [file])
        #expect(snapshot.missingURLs == [missing])
    }

    @Test("drop source probes cross off the main actor")
    @MainActor
    func dropSourceSnapshotRunsOffMain() async throws {
        let url = URL(fileURLWithPath: "/virtual/photo.jpg")
        let probe = DropSourceThreadProbe()
        let service = FileSystemService(classifyDropSource: probe.classify)

        let snapshot = try await service.dropSourceSnapshot(for: [url])

        #expect(snapshot.regularFiles == [url])
        #expect(!probe.ranOnMainThread)
    }

    @Test("pre-cancelled drop source snapshot performs no probes")
    func dropSourceSnapshotHonorsPreCancellation() async throws {
        let probe = DropSourceThreadProbe()
        let service = FileSystemService(classifyDropSource: probe.classify)
        let task = Task {
            await Task.yield()
            return try await service.dropSourceSnapshot(for: [URL(fileURLWithPath: "/virtual/photo.jpg")])
        }
        task.cancel()

        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
        #expect(probe.callCount == 0)
    }

    @Test("sidecar presence snapshot stops at the first match and freezes counts")
    func sidecarPresenceSnapshot() async {
        let first = URL(fileURLWithPath: "/virtual/first.xmp")
        let second = URL(fileURLWithPath: "/virtual/second.xmp")
        let third = URL(fileURLWithPath: "/virtual/third.xmp")
        let probe = SidecarPresenceProbe(existingURLs: [second])
        let service = FileSystemService(sidecarExists: probe.exists)

        let snapshot = await service.sidecarPresenceSnapshot(for: [first, second, third])

        #expect(snapshot.completion == .complete)
        #expect(snapshot.hasAnySidecar)
        #expect(snapshot.checkedCount == 2)
        #expect(snapshot.requestedCount == 3)
        #expect(probe.urls == [first, second])
    }

    @Test("sidecar probes cross off the main actor")
    @MainActor
    func sidecarPresenceSnapshotRunsOffMain() async {
        let url = URL(fileURLWithPath: "/virtual/photo.xmp")
        let probe = SidecarPresenceProbe(existingURLs: [url])
        let service = FileSystemService(sidecarExists: probe.exists)

        let snapshot = await service.sidecarPresenceSnapshot(for: [url])

        #expect(snapshot.completion == .complete)
        #expect(snapshot.hasAnySidecar)
        #expect(!probe.ranOnMainThread)
    }

    @Test("sidecar presence reports cancellation arriving during a blocking probe")
    func sidecarPresenceSnapshotReportsPostProbeCancellation() async {
        let probe = BlockingSidecarPresenceProbe()
        defer { probe.release() }
        let service = FileSystemService(sidecarExists: probe.exists)
        let task = Task {
            await service.sidecarPresenceSnapshot(
                for: [URL(fileURLWithPath: "/simulated-slow-volume/photo.xmp")]
            )
        }

        let didBlock = await probe.waitUntilBlocked()
        #expect(didBlock, "The simulated slow-volume probe did not start within 30 seconds")
        guard didBlock else { return }
        task.cancel()
        probe.release()

        let snapshot = await task.value
        #expect(snapshot.completion == .cancelled)
        #expect(!snapshot.hasAnySidecar)
        #expect(snapshot.checkedCount == 1)
        #expect(snapshot.requestedCount == 1)
    }

    @Test("Browser orientation snapshot is immutable and runs off the main actor")
    @MainActor
    func displayOrientationSnapshotRunsOffMainActor() async {
        let first = URL(fileURLWithPath: "/virtual/first.raw")
        let upright = URL(fileURLWithPath: "/virtual/upright.jpg")
        let missing = URL(fileURLWithPath: "/virtual/missing.jpg")
        let requestID = UUID()
        let probe = DisplayOrientationProbe(values: [first: 6, upright: 1])
        let service = FileSystemService(displayOrientation: probe.read)

        let snapshot = await service.displayOrientationSnapshot(
            for: [first, upright, missing],
            requestID: requestID
        )

        #expect(snapshot == FileSystemService.DisplayOrientationSnapshot(
            requestID: requestID,
            orientations: [first: 6],
            requestedFileCount: 3,
            completion: .complete
        ))
        #expect(probe.urls == [first, upright, missing])
        #expect(!probe.ranOnMainThread)
    }

    @Test("photos the scan saw without an .xmp skip the sidecar probe; others keep sidecar-first reads")
    @MainActor
    func displayOrientationSnapshotSkipsKnownMissingSidecars() async {
        let withSidecar = URL(fileURLWithPath: "/virtual/rotated.raw")
        let plain = URL(fileURLWithPath: "/virtual/plain.jpg")
        let requestID = UUID()
        let sidecarFirst = DisplayOrientationProbe(values: [withSidecar: 8, plain: 3])
        let embeddedOnly = DisplayOrientationProbe(values: [withSidecar: 1, plain: 6])
        let service = FileSystemService(
            displayOrientation: sidecarFirst.read,
            embeddedDisplayOrientation: embeddedOnly.read
        )

        let snapshot = await service.displayOrientationSnapshot(
            for: [withSidecar, plain],
            requestID: requestID,
            urlsWithoutSidecar: [plain]
        )

        #expect(snapshot.orientations == [withSidecar: 8, plain: 6])
        #expect(snapshot.completion == .complete)
        #expect(sidecarFirst.urls == [withSidecar])
        #expect(embeddedOnly.urls == [plain])
        #expect(!embeddedOnly.ranOnMainThread)
    }

    @Test("the eager orientation pass never overwrites an orientation an authoritative source wrote")
    @MainActor
    func eagerOrientationPassYieldsToAuthoritativeWrites() async throws {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("eager-orientation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["a.jpg", "b.jpg"] {
            try Data("x".utf8).write(to: folder.appendingPathComponent(name))
        }
        // Neither photo has an .xmp, so the pass reads the (blocked) embedded header. The
        // XMP gate holds the real metadata pass so only this test's batch apply lands.
        let embedded = BlockingDisplayOrientationProbe(orientation: 6)
        let xmpGate = BlockingDisplayOrientationProbe(orientation: nil)
        defer {
            embedded.release()
            xmpGate.release()
        }
        let model = BrowserViewModel(
            fileSystemService: FileSystemService(
                displayOrientation: { _ in 6 },
                embeddedDisplayOrientation: embedded.read
            ),
            xmpSidecarLoadService: BrowserXMPSidecarLoadService(access: .init(read: { url in
                _ = xmpGate.read(url)
                return nil
            })),
            subfolderLoader: { _ in [] },
            refreshSidecarLoader: { _ in [:] }
        )
        model.loadFolder(url: folder, revealInSidebar: false)
        let didBlock = await embedded.waitUntilBlocked()
        #expect(didBlock, "The eager orientation read did not start within 30 seconds")
        guard didBlock else { return }

        let a = try #require(model.images.first { $0.filename == "a.jpg" }?.url)
        let b = try #require(model.images.first { $0.filename == "b.jpg" }?.url)
        #expect(model.images.allSatisfy { $0.exifOrientation == 1 })

        // A metadata batch decides a's orientation is 1 — equal to the pass's starting value.
        model.applyBatchMetadataResults(
            [[MetadataDictKey.sourceFile: a.path, MetadataDictKey.orientation: 1, MetadataDictKey.rating: 4]],
            to: &model.images,
            localIndex: model.urlToImageIndex,
            nativeHDRByURL: [:]
        )
        let aIndex = try #require(model.urlToImageIndex[a])
        #expect(model.images[aIndex].starRating == .four, "the authoritative batch apply must land")

        embedded.release()
        await model.waitForEagerOrientationPass()

        let bIndex = try #require(model.urlToImageIndex[b])
        #expect(model.images[aIndex].exifOrientation == 1)
        #expect(model.images[bIndex].exifOrientation == 6, "untouched rows still get the eager value")

        xmpGate.release()
        await model.waitForFolderLoad()
    }

    @Test("pre-cancelled Browser orientation snapshot performs no reads")
    func displayOrientationSnapshotHonorsPreCancellation() async {
        let requestID = UUID()
        let probe = DisplayOrientationProbe(values: [:])
        let service = FileSystemService(displayOrientation: probe.read)
        let task = Task {
            await Task.yield()
            return await service.displayOrientationSnapshot(
                for: [URL(fileURLWithPath: "/virtual/cancelled.raw")],
                requestID: requestID
            )
        }
        task.cancel()

        let snapshot = await task.value
        #expect(snapshot == FileSystemService.DisplayOrientationSnapshot(
            requestID: requestID,
            orientations: [:],
            requestedFileCount: 1,
            completion: .cancelled(processedFileCount: 0)
        ))
        #expect(probe.urls.isEmpty)
    }

    @Test("Browser orientation snapshot reports cancellation after a blocking read")
    func displayOrientationSnapshotReportsPostReadCancellation() async {
        let url = URL(fileURLWithPath: "/simulated-slow-volume/photo.raw")
        let requestID = UUID()
        let probe = BlockingDisplayOrientationProbe(orientation: 8)
        defer { probe.release() }
        let service = FileSystemService(displayOrientation: probe.read)
        let task = Task {
            await service.displayOrientationSnapshot(for: [url], requestID: requestID)
        }

        let didBlock = await probe.waitUntilBlocked()
        #expect(didBlock, "The simulated slow-volume orientation read did not start within 30 seconds")
        guard didBlock else { return }
        task.cancel()
        probe.release()

        let snapshot = await task.value
        #expect(snapshot == FileSystemService.DisplayOrientationSnapshot(
            requestID: requestID,
            orientations: [url: 8],
            requestedFileCount: 1,
            completion: .cancelled(processedFileCount: 1)
        ))
    }

    @Test("Browser orientation reads serialize with other folder access and keep MainActor responsive")
    @MainActor
    func displayOrientationSnapshotSerializesFolderAccess() async throws {
        let orientationURL = URL(fileURLWithPath: "/simulated-slow-volume/orientation.raw")
        let folderURL = URL(fileURLWithPath: "/simulated-slow-volume", isDirectory: true)
        let probe = BlockingDisplayOrientationProbe(orientation: 6)
        defer { probe.release() }
        let service = FileSystemService(
            supportedFilesContents: probe.contents,
            displayOrientation: probe.read
        )
        let orientationTask = Task {
            await service.displayOrientationSnapshot(
                for: [orientationURL],
                requestID: UUID()
            )
        }

        let didBlock = await probe.waitUntilBlocked()
        #expect(didBlock, "The simulated slow-volume orientation read did not start within 30 seconds")
        guard didBlock else { return }
        #expect(!probe.ranOnMainThread)

        let queuedFolderRead = Task {
            try await service.supportedFilesSnapshot(at: folderURL)
        }
        queuedFolderRead.cancel()
        probe.release()

        let orientationSnapshot = await orientationTask.value
        #expect(orientationSnapshot.completion == .complete)
        await #expect(throws: CancellationError.self) {
            _ = try await queuedFolderRead.value
        }
        #expect(probe.directoryReadCount == 0)
    }

    @Test("Browser eager orientation loading uses request-tagged actor evidence")
    func browserOrientationSourceContract() throws {
        let workspace = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: workspace.appendingPathComponent(
                "Aagedal Photo Agent/ViewModels/BrowserViewModel.swift"
            ),
            encoding: .utf8
        )
        let functionStart = try #require(source.range(of: "private func loadOrientationSnapshot("))
        let functionSource = String(source[functionStart.lowerBound...])

        #expect(functionSource.contains("await fileSystemService.displayOrientationSnapshot("))
        #expect(functionSource.contains("isCurrentOrientationRequest(requestID, owner: owner)"))
        #expect(source.contains("folderOrientationLoadRequestID = nil"))
        #expect(source.contains("refreshOrientationLoadRequestID = nil"))
        #expect(functionSource.contains("snapshot.completion == .complete"))
        #expect(!source.contains("private nonisolated static func readOrientation(for url:"))
        #expect(!source.contains("withTaskGroup(of: (URL, Int)?.self)"))
    }

    @Test("Remove All IPTC preflight uses serialized sidecar evidence and rejects stale results")
    func removeIPTCPreflightSourceContract() throws {
        let workspace = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: workspace.appendingPathComponent(
                "Aagedal Photo Agent/ViewModels/BrowserViewModel.swift"
            ),
            encoding: .utf8
        )
        let start = try #require(source.range(of: "func confirmRemoveAllIPTC()"))
        let suffix = source[start.lowerBound...]
        let end = try #require(suffix.range(of: "func removeIPTCFromImageFiles"))
        let implementation = suffix[..<end.lowerBound]

        #expect(implementation.contains("sidecarPresenceSnapshot(for: sidecarURLs)"))
        #expect(implementation.contains("removeIPTCPreflightRequestID == requestID"))
        #expect(implementation.contains("selectedImageIDs == Set(urls)"))
        #expect(implementation.contains("snapshot.completion == .complete"))
        #expect(!implementation.contains("FileManager.default.fileExists"))
    }

    @Test("content-area folder drops use the serialized classification boundary")
    func contentAreaDropSourceContract() throws {
        let workspace = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: workspace.appendingPathComponent("Aagedal Photo Agent/ContentView.swift"),
            encoding: .utf8
        )
        let start = try #require(source.range(of: "private func handleDrop(providers:"))
        let suffix = source[start.lowerBound...]
        let end = try #require(suffix.range(of: "private func openSelectedInExternalEditor"))
        let implementation = suffix[..<end.lowerBound]

        #expect(implementation.contains("Task { @MainActor in"))
        #expect(implementation.contains("dropSourceSnapshot(for: [url])"))
        #expect(implementation.contains("snapshot.directories.first == url"))
        #expect(!implementation.contains("FileManager.default.fileExists"))
    }

    @Test("pre-cancelled mutation makes no filesystem change")
    func mutationHonorsPreCancellation() async throws {
        let fixture = try OfflineFileFixture()
        defer { fixture.remove() }
        let service = FileSystemService()
        let newURL = fixture.directoryURL.appendingPathComponent("Cancelled", isDirectory: true)
        let task = Task {
            await Task.yield()
            return try await service.createFolder(at: newURL)
        }
        task.cancel()

        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
        #expect(!FileManager.default.fileExists(atPath: newURL.path))
    }

    @Test("destination collision reports no partial mutation")
    func collisionHasNoPartialMutation() async throws {
        let fixture = try OfflineFileFixture()
        defer { fixture.remove() }
        let service = FileSystemService()
        let sourceURL = fixture.directoryURL.appendingPathComponent("Source", isDirectory: true)
        let destinationURL = fixture.directoryURL.appendingPathComponent("Destination", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceURL, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: destinationURL, withIntermediateDirectories: false)

        await #expect(throws: FileSystemService.Error.destinationAlreadyExists(destinationURL)) {
            _ = try await service.moveFolder(from: sourceURL, to: destinationURL)
        }
        #expect(FileManager.default.fileExists(atPath: sourceURL.path))
        #expect(FileManager.default.fileExists(atPath: destinationURL.path))
    }

    @Test("batch trash reports partial success without losing failures")
    func batchTrashPartialSuccess() async throws {
        let first = URL(fileURLWithPath: "/virtual/first.jpg")
        let second = URL(fileURLWithPath: "/virtual/second.jpg")
        let service = FileSystemService()

        let result = await service.trashItems(
            [first, second],
            using: SelectiveTrashHandler(failingURLs: [second])
        )

        #expect(result.completedSourceURLs == [first])
        #expect(result.failures.count == 1)
        #expect(result.failures.first?.sourceURL == second)
        #expect(result.failures.first?.stage == .primary)
        #expect(result.cancellationStoppedRemainingItems == false)
    }

    @Test("pre-cancelled batch trash explicitly stops all remaining items")
    func batchTrashPreCancellation() async throws {
        let url = URL(fileURLWithPath: "/virtual/cancelled.jpg")
        let service = FileSystemService()
        let task = Task {
            await Task.yield()
            return await service.trashItems([url], using: SelectiveTrashHandler())
        }
        task.cancel()

        let result = await task.value
        #expect(result.completedSourceURLs.isEmpty)
        #expect(result.failures.isEmpty)
        #expect(result.cancellationStoppedRemainingItems)
    }

    @Test("image move keeps XMP and editorial sidecars with committed primary")
    func imageMovePreservesSidecars() async throws {
        let fixture = try OfflineFileFixture()
        defer { fixture.remove() }
        let destinationFolder = fixture.directoryURL.appendingPathComponent("Destination", isDirectory: true)
        let imageURL = try fixture.write("photo.jpg", contents: "image")
        let xmpURL = imageURL.deletingPathExtension().appendingPathExtension("xmp")
        try Data("xmp".utf8).write(to: xmpURL)
        let metadataService = MetadataSidecarService()
        try metadataService.saveSidecar(
            MetadataSidecar(
                sourceFile: imageURL.lastPathComponent,
                metadata: IPTCMetadata(title: "Preserved")
            ),
            for: imageURL,
            in: fixture.directoryURL
        )

        let result = try await FileSystemService().moveImageItems(
            [imageURL],
            into: destinationFolder,
            createDestinationIfNeeded: true,
            xmpSidecarService: XMPSidecarService(),
            metadataSidecarService: metadataService
        )

        let movedImageURL = destinationFolder.appendingPathComponent("photo.jpg")
        #expect(result.movedSourceURLs == [imageURL])
        #expect(result.failures.isEmpty)
        #expect(result.destinationWasCreated)
        #expect(FileManager.default.fileExists(atPath: movedImageURL.path))
        #expect(FileManager.default.fileExists(
            atPath: movedImageURL.deletingPathExtension().appendingPathExtension("xmp").path
        ))
        #expect(metadataService.loadSidecar(for: movedImageURL, in: destinationFolder)?.metadata.title == "Preserved")
    }

    @Test("duplicate selects a unique name and copies editorial sidecar")
    func duplicatePreservesEditorialSidecar() async throws {
        let fixture = try OfflineFileFixture()
        defer { fixture.remove() }
        let imageURL = try fixture.write("photo.jpg", contents: "image")
        _ = try fixture.write("photo copy.jpg", contents: "existing")
        let metadataService = MetadataSidecarService()
        try metadataService.saveSidecar(
            MetadataSidecar(
                sourceFile: imageURL.lastPathComponent,
                metadata: IPTCMetadata(title: "Copied")
            ),
            for: imageURL,
            in: fixture.directoryURL
        )

        let metadataDirectory = fixture.directoryURL.appendingPathComponent(".photo_metadata")
        let sourceCarrier = metadataDirectory.appendingPathComponent("photo.jpg.meta.json")
        var graph = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: sourceCarrier)) as? [String: Any])
        graph["opaqueExtension"] = ["value": "preserve source only"]
        try JSONSerialization.data(withJSONObject: graph, options: .sortedKeys).write(to: sourceCarrier)
        let sourceBytes = try Data(contentsOf: sourceCarrier)
        let orphan = metadataDirectory.appendingPathComponent("photo copy 2.meta.json")
        let orphanBytes = Data(#"{"schemaVersion":99,"sourceFile":"unrelated.JPG","opaque":"keep"}"#.utf8)
        try orphanBytes.write(to: orphan)

        let result = await FileSystemService().duplicateImages(
            [.init(source: ImageFile(url: imageURL))],
            in: fixture.directoryURL,
            metadataSidecarService: metadataService
        )

        let duplicateURL = fixture.directoryURL.appendingPathComponent("photo copy 3.jpg")
        #expect(result.completed.count == 1)
        #expect(result.completed.first?.sourceURL == imageURL)
        #expect(result.completed.first?.duplicate.url == duplicateURL)
        #expect(result.failures.isEmpty)
        #expect(FileManager.default.fileExists(atPath: duplicateURL.path))
        #expect(metadataService.loadSidecar(for: duplicateURL, in: fixture.directoryURL)?.metadata.title == "Copied")
        #expect(metadataService.loadSidecar(for: duplicateURL, in: fixture.directoryURL)?.sourceFile == duplicateURL.lastPathComponent)
        #expect(try Data(contentsOf: sourceCarrier) == sourceBytes)
        #expect(try Data(contentsOf: orphan) == orphanBytes)
        let copiedGraph = try #require(JSONSerialization.jsonObject(with: Data(contentsOf:
            metadataDirectory.appendingPathComponent("photo copy 3.jpg.meta.json"))) as? [String: Any])
        #expect((copiedGraph["opaqueExtension"] as? [String: String])?["value"] == "preserve source only")
        let all = await metadataService.loadAllSidecars(in: fixture.directoryURL)
        #expect(all[imageURL]?.sourceFile == imageURL.lastPathComponent)
        #expect(all[duplicateURL]?.sourceFile == duplicateURL.lastPathComponent)
    }
}

@Suite("Slow volume responsiveness gate", .serialized)
struct SlowVolumeResponsivenessGateTests {
    @Test("filesystem read signposts keep stable privacy-safe measurement labels")
    func fileSystemReadSignpostSourceContract() throws {
        let workspace = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: workspace.appendingPathComponent(
                "Aagedal Photo Agent/Services/FileSystemService.swift"
            ),
            encoding: .utf8
        )

        #expect(source.contains("category: \"FileSystemRead\""))
        #expect(source.contains("beginInterval(\"FolderScan\""))
        #expect(source.contains("\"SupportedFilesSnapshot\","))
        #expect(source.contains("\"DropSourceClassification\","))
        #expect(source.contains(
            #"itemCount=\(files.count, privacy: .private) deferredCount=\(deferredICloudItemCount, privacy: .private)"#
        ))
        #expect(source.contains(#"itemCount=\(result.count, privacy: .private)"#))
        #expect(source.contains(#"itemCount=\(urls.count, privacy: .private)"#))
        #expect(!source.contains(#"path=\("#))
        #expect(!source.contains(#"filename=\("#))
    }

    @Test("blocked drop source probe keeps the main actor responsive and cancellation queued")
    @MainActor
    func blockedDropSourceProbeDoesNotBlockMainActor() async throws {
        let probe = BlockingDropSourceProbe()
        defer { probe.release() }
        let firstURL = URL(fileURLWithPath: "/simulated-slow-volume/first.jpg")
        let queuedURL = URL(fileURLWithPath: "/simulated-slow-volume/queued.jpg")
        let service = FileSystemService(classifyDropSource: probe.classify)
        let first = Task {
            try await service.dropSourceSnapshot(for: [firstURL])
        }

        let didBlock = await probe.waitUntilBlocked()
        #expect(didBlock, "The simulated slow-volume probe did not start within 30 seconds")
        guard didBlock else { return }

        // Reaching these assertions while the synchronous probe is still blocked proves that an
        // indefinitely slow volume cannot occupy the UI executor. A second request is queued on
        // the serialized actor and cancelled before it is allowed to touch the volume.
        #expect(probe.callCount == 1)
        #expect(!probe.ranOnMainThread)
        let queued = Task {
            try await service.dropSourceSnapshot(for: [queuedURL])
        }
        queued.cancel()
        probe.release()

        let snapshot = try await first.value
        #expect(snapshot.regularFiles == [firstURL])
        await #expect(throws: CancellationError.self) {
            _ = try await queued.value
        }
        #expect(probe.callCount == 1)
    }
}

private struct TemporaryFixture {
    let directoryURL: URL
    let fileURL: URL

    init(contents: Data, extension fileExtension: String = "bin") throws {
        let directoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("apa-source-revision-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: false
        )
        let fileURL = directoryURL.appendingPathComponent("fixture.\(fileExtension)")
        try contents.write(to: fileURL)
        self.directoryURL = directoryURL
        self.fileURL = fileURL
    }

    func remove() {
        try? FileManager.default.removeItem(at: directoryURL)
    }
}

nonisolated private final class SourceRevisionCaptureProbe: @unchecked Sendable {
    private let condition = NSCondition()
    private let blockFirstSnapshot: Bool
    private var recordedSnapshotURLs: [URL] = []
    private var recordedHashURLs: [URL] = []
    private var observedMainThread = false
    private var firstSnapshotStarted = false
    private var firstSnapshotReleased = false

    init(blockFirstSnapshot: Bool = false) {
        self.blockFirstSnapshot = blockFirstSnapshot
    }

    var io: SourceImageRevisionCaptureIO {
        SourceImageRevisionCaptureIO(
            canonicalURL: { [self] url in
                recordThread()
                return url.standardizedFileURL
            },
            snapshot: snapshot,
            hash: hash,
            now: { Date(timeIntervalSince1970: 1_788_000_000) }
        )
    }

    var snapshotURLs: [URL] {
        condition.withLock { recordedSnapshotURLs }
    }

    var hashURLs: [URL] {
        condition.withLock { recordedHashURLs }
    }

    var ranOnMainThread: Bool {
        condition.withLock { observedMainThread }
    }

    func snapshot(_ url: URL) -> SourceImageRevisionFileSnapshot {
        condition.lock()
        recordedSnapshotURLs.append(url)
        observedMainThread = observedMainThread || Thread.isMainThread
        if blockFirstSnapshot && recordedSnapshotURLs.count == 1 {
            firstSnapshotStarted = true
            condition.broadcast()
            while !firstSnapshotReleased {
                if !condition.waitBounded() { break }
            }
        }
        condition.unlock()
        return SourceImageRevisionFileSnapshot(
            isRegularFile: true,
            byteCount: 12,
            contentModificationDate: Date(timeIntervalSince1970: 1_700_000_000),
            fileResourceIdentifier: nil
        )
    }

    func hash(_ url: URL) -> Data {
        condition.withLock {
            recordedHashURLs.append(url)
            observedMainThread = observedMainThread || Thread.isMainThread
        }
        return Data(repeating: 0xab, count: 32)
    }

    func waitUntilFirstSnapshotStarts() async -> Bool {
        let deadline = ContinuousClock.now + .seconds(30)
        while !condition.withLock({ firstSnapshotStarted }) {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    func releaseFirstSnapshot() {
        condition.withLock {
            firstSnapshotReleased = true
            condition.broadcast()
        }
    }

    private func recordThread() {
        condition.withLock {
            observedMainThread = observedMainThread || Thread.isMainThread
        }
    }
}

nonisolated private final class DownloadRequestProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedURLs: [URL] = []

    var urls: [URL] {
        lock.withLock { recordedURLs }
    }

    func record(_ url: URL) {
        lock.withLock {
            recordedURLs.append(url)
        }
    }
}

nonisolated private final class DirectoryEnumerationThreadProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var observedMainThread = false

    var ranOnMainThread: Bool {
        lock.withLock { observedMainThread }
    }

    func contents(at url: URL) throws -> [URL] {
        lock.withLock {
            observedMainThread = observedMainThread || Thread.isMainThread
        }
        return try FileManager.default.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        )
    }
}

nonisolated private final class DropSourceThreadProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var observedMainThread = false
    private var recordedCallCount = 0

    var ranOnMainThread: Bool {
        lock.withLock { observedMainThread }
    }

    var callCount: Int {
        lock.withLock { recordedCallCount }
    }

    func classify(_ url: URL) -> FileSystemService.DropSourceKind {
        lock.withLock {
            observedMainThread = observedMainThread || Thread.isMainThread
            recordedCallCount += 1
        }
        return .regularFile
    }
}

nonisolated private final class SidecarPresenceProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let existingURLs: Set<URL>
    private var recordedURLs: [URL] = []
    private var observedMainThread = false

    init(existingURLs: Set<URL>) {
        self.existingURLs = existingURLs
    }

    var urls: [URL] {
        lock.withLock { recordedURLs }
    }

    var ranOnMainThread: Bool {
        lock.withLock { observedMainThread }
    }

    func exists(_ url: URL) -> Bool {
        lock.withLock {
            recordedURLs.append(url)
            observedMainThread = observedMainThread || Thread.isMainThread
            return existingURLs.contains(url)
        }
    }
}

nonisolated private final class DisplayOrientationProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let values: [URL: Int]
    private var recordedURLs: [URL] = []
    private var observedMainThread = false

    init(values: [URL: Int]) {
        self.values = values
    }

    var urls: [URL] {
        lock.withLock { recordedURLs }
    }

    var ranOnMainThread: Bool {
        lock.withLock { observedMainThread }
    }

    func read(_ url: URL) -> Int? {
        lock.withLock {
            recordedURLs.append(url)
            observedMainThread = observedMainThread || Thread.isMainThread
        }
        return values[url]
    }
}

nonisolated private final class BlockingDisplayOrientationProbe: @unchecked Sendable {
    private let condition = NSCondition()
    private let orientation: Int?
    private var isBlocked = false
    private var isReleased = false
    private var observedMainThread = false
    private var recordedDirectoryReadCount = 0

    init(orientation: Int?) {
        self.orientation = orientation
    }

    var ranOnMainThread: Bool {
        condition.withLock { observedMainThread }
    }

    var directoryReadCount: Int {
        condition.withLock { recordedDirectoryReadCount }
    }

    func read(_ url: URL) -> Int? {
        condition.lock()
        observedMainThread = observedMainThread || Thread.isMainThread
        isBlocked = true
        condition.broadcast()
        while !isReleased {
            if !condition.waitBounded() { break }
        }
        condition.unlock()
        return orientation
    }

    func contents(_ url: URL) throws -> [URL] {
        condition.withLock {
            recordedDirectoryReadCount += 1
        }
        return []
    }

    func waitUntilBlocked(timeout: TimeInterval = 30) async -> Bool {
        await Task.detached { [self] in
            waitUntilBlockedSynchronously(timeout: timeout)
        }.value
    }

    private nonisolated func waitUntilBlockedSynchronously(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        condition.lock()
        defer { condition.unlock() }
        while !isBlocked {
            guard condition.wait(until: deadline) else { return false }
        }
        return true
    }

    func release() {
        condition.withLock {
            isReleased = true
            condition.broadcast()
        }
    }
}

nonisolated private final class BlockingSidecarPresenceProbe: @unchecked Sendable {
    private let condition = NSCondition()
    private var isBlocked = false
    private var isReleased = false

    func exists(_ url: URL) -> Bool {
        condition.lock()
        isBlocked = true
        condition.broadcast()
        while !isReleased {
            if !condition.waitBounded() { break }
        }
        condition.unlock()
        return true
    }

    func waitUntilBlocked(timeout: TimeInterval = 30) async -> Bool {
        await Task.detached { [self] in
            waitUntilBlockedSynchronously(timeout: timeout)
        }.value
    }

    private func waitUntilBlockedSynchronously(timeout: TimeInterval) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while !isBlocked {
            guard condition.wait(until: deadline) else { return false }
        }
        return true
    }

    func release() {
        condition.withLock {
            isReleased = true
            condition.broadcast()
        }
    }
}

/// Deterministic stand-in for a filesystem call stalled by a network, external, or cloud volume.
/// The test controls the release explicitly instead of depending on machine timing or `sleep`.
nonisolated private final class BlockingDropSourceProbe: @unchecked Sendable {
    private let condition = NSCondition()
    private var isBlocked = false
    private var isReleased = false
    private var observedMainThread = false
    private var recordedCallCount = 0

    var ranOnMainThread: Bool {
        condition.withLock { observedMainThread }
    }

    var callCount: Int {
        condition.withLock { recordedCallCount }
    }

    func classify(_ url: URL) -> FileSystemService.DropSourceKind {
        condition.lock()
        observedMainThread = observedMainThread || Thread.isMainThread
        recordedCallCount += 1
        isBlocked = true
        condition.broadcast()
        while !isReleased {
            if !condition.waitBounded() { break }
        }
        condition.unlock()
        return .regularFile
    }

    func waitUntilBlocked(timeout: TimeInterval = 30) async -> Bool {
        await Task.detached { [self] in
            waitUntilBlockedSynchronously(timeout: timeout)
        }.value
    }

    private func waitUntilBlockedSynchronously(timeout: TimeInterval) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while !isBlocked {
            guard condition.wait(until: deadline) else { return false }
        }
        return true
    }

    func release() {
        condition.withLock {
            isReleased = true
            condition.broadcast()
        }
    }
}

nonisolated private struct SelectiveTrashHandler: ImageTrashHandling {
    var failingURLs: Set<URL> = []

    func trashItem(at url: URL) throws {
        if failingURLs.contains(url) {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}

private struct OfflineFileFixture {
    let directoryURL: URL

    init() throws {
        let temporaryDirectoryURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "apa-offline-files-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: temporaryDirectoryURL,
            withIntermediateDirectories: false
        )
        directoryURL = temporaryDirectoryURL.resolvingSymlinksInPath().standardizedFileURL
    }

    func write(_ filename: String, contents: String) throws -> URL {
        let url = directoryURL.appendingPathComponent(filename)
        try Data(contents.utf8).write(to: url)
        return url
    }

    func remove() {
        try? FileManager.default.removeItem(at: directoryURL)
    }
}

@Suite("Video timecode")
struct VideoTimecodeTests {
    @Test("JPEG XL preserves 16-bit decoded samples and embeds the source timecode")
    func highBitDepthJXL() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = fixture("high-bit-depth.mov")
        let output = directory.appendingPathComponent("still.jxl")
        let caption = "Still from high-bit-depth.mov at timecode 01:00:00:03 (source)"
        try await VideoJXLStillExporter.export(source: source, seconds: 3.0 / 25,
                                             destination: output, description: caption)
        let file = try JXLParser.parse(Data(contentsOf: output))
        let xml = try #require(file.findBox("xml ")?.data)
        #expect(try XMPReader.readFromXML(xml).description == caption)
        let executable = URL(fileURLWithPath: try #require(FFmpegService.ffmpegPath))
        let expected = directory.appendingPathComponent("source.rgb")
        let actual = directory.appendingPathComponent("still.rgb")
        for (input, target, seek) in [(source, expected, ["-ss", "0.120000"]), (output, actual, [])] {
            let args = ["-hide_banner", "-y"] + seek + ["-i", input.path, "-map", "0:v:0", "-frames:v", "1", "-pix_fmt", "rgb48le", "-f", "rawvideo", target.path]
            _ = try await Process.run(executableURL: executable, arguments: FFmpegService.localImageInvocation(arguments: args))
        }
        let pixels = try Data(contentsOf: actual)
        #expect(pixels.count == 64 * 48 * 6)
        #expect(pixels == (try Data(contentsOf: expected)))
        // A genuine high-bit-depth source must contain values beyond replicated 8-bit samples.
        #expect(stride(from: 0, to: pixels.count, by: 2).contains { pixels[$0] != pixels[$0 + 1] })
        let original = try Data(contentsOf: output)
        await #expect(throws: (any Error).self) {
            try await VideoJXLStillExporter.export(source: source, seconds: 0, destination: output, description: "overwrite")
        }
        #expect(try Data(contentsOf: output) == original)
    }

    private func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Video").appendingPathComponent(name)
    }

    @Test("source timecode agrees with the precisely extracted frame")
    func sourceFrame() async throws {
        let url = fixture("source-timecode.mov")
        let timecode = try await VideoTimecode.load(url: url)
        #expect(timecode.hasSourceTimecode)
        #expect(timecode.label(at: .zero) == "01:00:00:00")
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let result = try await generator.image(at: CMTime(value: 3, timescale: 25))
        #expect(result.image.width == 64)
        #expect(result.image.height == 48)
        #expect(timecode.label(at: result.actualTime) == "01:00:00:03")
    }

    @Test("clips without a timecode track start at zero using fractional cadence")
    func relativeFrame() async throws {
        let timecode = try await VideoTimecode.load(url: fixture("relative-timecode.mp4"))
        #expect(!timecode.hasSourceTimecode)
        #expect(timecode.label(at: .zero) == "00:00:00:00")
        #expect(timecode.label(at: CMTime(value: 3003, timescale: 30000)) == "00:00:00:03")
    }

    @Test("embedded drop-frame flags are retained")
    func embeddedDropFrame() async throws {
        let timecode = try await VideoTimecode.load(url: fixture("drop-frame-timecode.mov"))
        #expect(timecode.hasSourceTimecode)
        #expect(timecode.label(at: .zero) == "01:00:00;00")
        #expect(timecode.label(at: CMTime(value: 3003, timescale: 30000)) == "01:00:00;03")
    }

    @Test("non-drop timecode retains frame numbers and wraps at midnight")
    func nonDrop() {
        #expect(VideoTimecode.format(frame: 90003, nominalRate: 25, dropFrame: false) == "01:00:00:03")
        #expect(VideoTimecode.format(frame: 25 * 86400, nominalRate: 25, dropFrame: false) == "00:00:00:00")
    }

    @Test("drop-frame skips labels at minute boundaries except each tenth minute")
    func dropFrame() {
        #expect(VideoTimecode.format(frame: 1799, nominalRate: 30, dropFrame: true) == "00:00:59;29")
        #expect(VideoTimecode.format(frame: 1800, nominalRate: 30, dropFrame: true) == "00:01:00;02")
        #expect(VideoTimecode.format(frame: 17982, nominalRate: 30, dropFrame: true) == "00:10:00;00")
        #expect(VideoTimecode.format(frame: 107892, nominalRate: 30, dropFrame: true) == "01:00:00;00")
        #expect(VideoTimecode.format(frame: 3600, nominalRate: 60, dropFrame: true) == "00:01:00;04")
    }

    @Test("Int64.min frames and non-finite CMTime values do not trap")
    func extremeFramesAndNonFiniteTimesDoNotTrap() {
        let minLabel = VideoTimecode.format(frame: Int64.min, nominalRate: 25, dropFrame: false)
        #expect(minLabel.hasPrefix("-"))
        let tc = VideoTimecode(
            segments: [],
            relativeFrameDuration: CMTime(value: 1, timescale: 25),
            relativeNominalRate: 25
        )
        #expect(tc.label(at: .indefinite) == "00:00:00:00")
        #expect(tc.label(at: .positiveInfinity) == "00:00:00:00")
    }
}

private nonisolated enum SourceRevisionExecutorContext {
    @TaskLocal static var marker: URL?
}
